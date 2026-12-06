# Daily-brief unified service launcher (Windows / PowerShell 5.1+)
#
# Usage:
#   .\daily-brief.ps1 start          # B(8090) -> A(8000) -> web(5174), waits for health
#   .\daily-brief.ps1 stop           # kill the three service ports
#   .\daily-brief.ps1 status         # port + health summary
#   .\daily-brief.ps1 restart        # stop then start
#   .\daily-brief.ps1 migrate        # alembic upgrade head on server A
#   .\daily-brief.ps1 doctor         # preflight: paths, venvs, node_modules, tunnel, config drift
#   .\daily-brief.ps1 search "问题"  # smoke-test the retrieval link (B /v1/search), prints timing + hosts
#   .\daily-brief.ps1 logs B         # tail a service log
#
# Layout it expects (sibling folders, resolved from this script's own location):
#   <parent>\daily-brief              # frontend (web/) + backend A (server/)
#   <parent>\Teyvat-Guide-AISystem    # AI service B
#   MySQL on 127.0.0.1:13306          # started outside this script (SSH tunnel)

param(
    [Parameter(Position = 0)]
    [ValidateSet("start", "stop", "status", "restart", "migrate", "doctor", "search", "logs")]
    [string]$Action = "status",

    [Parameter(Position = 1)]
    [string]$Arg1,

    # Only for stop: kill a port owner even if it is not python/node.
    [switch]$Force,

    # Fire-and-forget: launch everything and return immediately, skipping the
    # health-check waits. Without this, `start` blocks for up to ~90s (25+25+40),
    # which is fine for a human and fatal for anything automating this script.
    [switch]$NoWait
)

$ErrorActionPreference = 'Stop'

# PS 5.1 encodes a string -Body as ASCII and decodes a charset-less JSON reply
# as ISO-8859-1, so every CJK query turns into '?' before it reaches B and every
# Chinese answer turns into mojibake on the way back. Force UTF-8 on both ends.
$OutputEncoding = [System.Text.Encoding]::UTF8
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    chcp 65001 > $null
} catch { }

# ---------------------------------------------------------------- paths
# Resolve from $PSScriptRoot, never from a hardcoded user profile.
# (setup-docs.ps1 is the cautionary tale: it pinned C:\Users\HONOR\... and
#  silently no-op'd on every other machine.)
$Root      = $PSScriptRoot
$Parent    = Split-Path $Root -Parent
$BriefRoot = Join-Path $Parent "daily-brief"
$B_DIR     = Join-Path $Parent "Teyvat-Guide-AISystem"
$A_DIR     = Join-Path $BriefRoot "server"
$WEB_DIR   = Join-Path $BriefRoot "web"

$A_PORT   = 8000
$B_PORT   = 8090
$WEB_PORT = 5174
$DB_PORT  = 13306

function Info($msg)  { Write-Host $msg }
function Warn($msg)  { Write-Host $msg -ForegroundColor Yellow }
function Fail($msg)  { Write-Host $msg -ForegroundColor Red }

function Test-Port([int]$Port) {
    return ($null -ne (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue))
}

# ---------------------------------------------------------------- stop
# Kill a port's owner **and its whole process tree**.
#
# Why the naive version failed: `uvicorn --reload` runs a reloader parent plus a
# worker child. Killing only the PID that owns the listening socket leaves the
# parent alive, and it immediately re-binds the port. Worse, after the parent
# dies, `Get-NetTCPConnection` keeps reporting the *old* PID, which no longer
# resolves to a process - so `stop` prints "STILL LISTENING" with nothing to
# show for it. Both must go together.
function Stop-PortTree([int]$Port, [string[]]$ExpectNames) {
    if (-not (Test-Port $Port)) { Info "  port $Port : not listening"; return }

    $ownerPids = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty OwningProcess -Unique

    # Also match by command line: the live worker often does NOT own the socket
    # (the reloader parent does), so the socket owner alone is not enough.
    $mine = @()
    foreach ($procId in $ownerPids) {
        $mine += $procId
        $children = Get-CimInstance Win32_Process -Filter "ParentProcessId=$procId" -ErrorAction SilentlyContinue
        foreach ($child in $children) { $mine += $child.ProcessId }
        $parent = (Get-Process -Id $procId -ErrorAction SilentlyContinue).ParentProcessId
        if ($parent -gt 0) {
            $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$parent" -ErrorAction SilentlyContinue).CommandLine
            if ($cmd -and $cmd -like "*uvicorn*app.main*:$Port*") { $mine += $parent }
        }
    }

    # Fallback: any python whose command line mentions this app on this port.
    $byCmd = Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*app.main*$Port*" -or $_.CommandLine -like "*uvicorn*$Port*" }
    foreach ($proc in $byCmd) { $mine += $proc.ProcessId }

    $killed = 0
    foreach ($procId in ($mine | Where-Object { $_ -gt 0 } | Select-Object -Unique)) {
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if (-not $proc) { continue }
        # A PID we can collect but cannot name has usually already exited;
        # reporting it as "left alone" is misleading noise.
        if (-not $proc.ProcessName) { continue }
        if ($ExpectNames -notcontains $proc.ProcessName -and -not $Force) {
            Warn "  port $Port : pid $procId is '$($proc.ProcessName)', not $($ExpectNames -join '/'). Left alone (use -Force)."
            continue
        }
        Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        $killed++
    }
    Info "  port $Port : killed $killed process(es)"
    Start-Sleep -Seconds 2
    if (Test-Port $Port) { Warn "  port $Port : STILL LISTENING" }
}

# ---------------------------------------------------------------- health
# Budget is wall-clock seconds. The previous version slept 1s per failed
# attempt while Invoke-WebRequest could itself burn 2s, so "25s" meant ~50s.
function Wait-Http([string]$Url, [int]$Seconds = 25) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $resp = Invoke-WebRequest -Uri $Url -TimeoutSec 3 -UseBasicParsing
            if ($resp.StatusCode -eq 200) { return $true }
        } catch { Start-Sleep -Milliseconds 700 }
    }
    return $false
}

function Read-EnvValue([string]$Path, [string]$Key) {
    if (-not (Test-Path $Path)) { return "" }
    foreach ($line in Get-Content $Path -Encoding UTF8) {
        $t = $line.Trim()
        if ($t.StartsWith("$Key=")) { return ($t.Split('=', 2)[1]).Trim('"').Trim("'") }
    }
    return ""
}

# ---------------------------------------------------------------- doctor
function Invoke-Doctor {
    $bad = 0
    Info "Paths (resolved from $Root):"
    foreach ($p in @($A_DIR, $B_DIR, $WEB_DIR)) {
        if (Test-Path $p) { Info "  ok    $p" } else { Fail "  miss  $p"; $bad++ }
    }
    Info "Runtimes:"
    foreach ($py in @((Join-Path $A_DIR ".venv\Scripts\python.exe"), (Join-Path $B_DIR ".venv\Scripts\python.exe"))) {
        if (Test-Path $py) { Info "  ok    $py -> $(& $py -V 2>&1)" } else { Fail "  miss  $py (run: python -m venv .venv)"; $bad++ }
    }
    if (Test-Path (Join-Path $WEB_DIR "node_modules")) { Info "  ok    web/node_modules" }
    else { Fail "  miss  web/node_modules (run: npm install in $WEB_DIR)"; $bad++ }

    Info "Tunnel / DB:"
    if (Test-Port $DB_PORT) { Info "  ok    MySQL reachable on 127.0.0.1:$DB_PORT" }
    else { Warn "  port $DB_PORT not listening - start the SSH tunnel first, A will boot with db=down"; $bad++ }

    Info "Config (values masked):"
    $bEnv = Join-Path $B_DIR ".env"
    foreach ($k in @("QIANWEN_API_KEY", "DEEPSEEK_API_KEY", "QIANWEN_BASE_URL", "LLM_TIMEOUT_SECONDS", "SEARCH_BACKEND")) {
        $v = Read-EnvValue $bEnv $k
        if ($k -like "*KEY*") { $v = if ($v) { "set ($($v.Length) chars)" } else { "EMPTY" } }
        if (-not $v) { $v = "(unset -> settings.py default)" }
        Info ("  B {0,-22} {1}" -f $k, $v)
    }
    $aEnv = Join-Path $BriefRoot ".env"
    foreach ($k in @("AI_BASE_URL", "AI_TIMEOUT_SECONDS", "AI_SERVICE_KEY")) {
        $v = Read-EnvValue $aEnv $k
        if ($k -like "*KEY*") { $v = if ($v) { "set ($($v.Length) chars)" } else { "EMPTY" } }
        if (-not $v) { $v = "(unset)" }
        Info ("  A {0,-22} {1}" -f $k, $v)
    }

    # ---------------------------------------------------------------- stale code check
    # Why this exists: `--reload` on this machine is NOT trustworthy. Measured on
    # 2026-12-06: after the very first reload the WatchFiles observer stopped
    # emitting anything - touching a watched .py produced zero new log lines while
    # the reloader parent and worker were both still alive. Two debugging rounds
    # were then wasted on "the change had no effect" when the change was simply
    # never loaded. So: compare the running process against source mtimes and say
    # it out loud instead of letting people chase phantoms.
    foreach ($svc in @(
        @{ Name = "A"; Port = $A_PORT; Root = $A_DIR },
        @{ Name = "B"; Port = $B_PORT; Root = $B_DIR }
    )) {
        $conn = Get-NetTCPConnection -LocalPort $svc.Port -State Listen -ErrorAction SilentlyContinue
        if (-not $conn) { continue }
        $proc = Get-Process -Id $conn[0].OwningProcess -ErrorAction SilentlyContinue
        if (-not $proc) { continue }

        $sources = Get-ChildItem -Path (Join-Path $svc.Root "app") -Recurse -Include *.py -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notlike "*\.venv\*" }
        $prompts = Get-ChildItem -Path (Join-Path $svc.Root "prompts") -Include *.json -Recurse -ErrorAction SilentlyContinue
        $newest = @($sources) + @($prompts) | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $ahead = @($sources; $prompts) | Where-Object { $_.LastWriteTime -gt $proc.StartTime }

        if ($ahead.Count -gt 0) {
            Warn ("  {0}: {1} source file(s) are NEWER than the running process (started {2}) -- --reload did NOT pick them up. Run: restart" -f `
                $svc.Name, $ahead.Count, $proc.StartTime.ToString('HH:mm:ss'))
            if ($newest) { Warn ("      newest: {0}" -f $newest.Name) }
            $bad++
        }

        # .env is never hot-reloaded regardless of the watcher.
        $envFile = Join-Path $svc.Root ".env"
        $envWrite = (Get-Item $envFile -ErrorAction SilentlyContinue).LastWriteTime
        if ($envWrite -and $envWrite -gt $proc.StartTime) {
            Warn "  $($svc.Name): .env edited after process start -> restart required"
            $bad++
        }
    }
    if ($bad -eq 0) { Info "`nPreflight clean." } else { Warn "`n$bad preflight issue(s) above." }
    return $bad
}


# ---------------------------------------------------------------- start
function Start-B {
    if (Test-Port $B_PORT) { Info "  [B] AI service already on $B_PORT"; return }
    $py = Join-Path $B_DIR ".venv\Scripts\python.exe"
    if (-not (Test-Path $py)) { Fail "  [B] no venv at $py - run '.\daily-brief.ps1 doctor'"; return }
    Info "  [B] starting AI service on $B_PORT (hot-reload on app/ AND prompts/)..."
    # prompts/ 必须一起监视：提示词迭代是这台服务最常改的东西，只盯 app/ 会造成
    # 「改了 news.json 但行为没变」的假象（实测踩过一次，只能靠重启解决）。
    Start-Process -FilePath $py `
        -ArgumentList "-m", "uvicorn", "app.main:app", "--host", "127.0.0.1", "--port", "$B_PORT", "--reload", "--reload-dir", "app", "--reload-dir", "prompts" `
        -WorkingDirectory $B_DIR -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $B_DIR ".run-out.log") `
        -RedirectStandardError  (Join-Path $B_DIR ".run-err.log")
    if ($NoWait) { Info "  [B] launched (health check skipped; run 'status' shortly)"; return }
    if (Wait-Http "http://127.0.0.1:$B_PORT/health") { Info "  [B] up (health ok)" }
    else { Fail "  [B] FAILED - see $B_DIR\.run-err.log" }

}

function Start-A {
    if (Test-Port $A_PORT) { Info "  [A] backend already on $A_PORT"; return }
    $py = Join-Path $A_DIR ".venv\Scripts\python.exe"
    if (-not (Test-Path $py)) { Fail "  [A] no venv at $py - run '.\daily-brief.ps1 doctor'"; return }
    Info "  [A] starting backend on $A_PORT (hot-reload on app/)..."
    # --reload-dir 只盯 app/：不限定的话 migrations/、日志、.venv 的写入都会触发重启,
    # 会出现「改一次代码重启七八遍」的重启风暴。
    Start-Process -FilePath $py `
        -ArgumentList "-m", "uvicorn", "app.main:app", "--host", "127.0.0.1", "--port", "$A_PORT", "--reload", "--reload-dir", "app" `
        -WorkingDirectory $A_DIR -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $A_DIR "_server.log") `
        -RedirectStandardError  (Join-Path $A_DIR "_server.err.log")
    if ($NoWait) { Info "  [A] launched (health check skipped)"; return }
    if (Wait-Http "http://127.0.0.1:$A_PORT/api/health") {
        try {

            $h = (Invoke-RestMethod "http://127.0.0.1:$A_PORT/api/health" -TimeoutSec 5).data
            if ($h.db -eq "ok") { Info "  [A] up (health ok, db ok)" }
            else { Warn "  [A] up but db=$($h.db) - check the tunnel on :$DB_PORT" }
        } catch { Info "  [A] up" }
    } else { Fail "  [A] FAILED - see $A_DIR\_server.err.log" }
}

function Start-Web {
    if (Test-Port $WEB_PORT) { Info "  [web] frontend already on $WEB_PORT"; return }
    if (-not (Test-Path (Join-Path $WEB_DIR "node_modules"))) { Fail "  [web] no node_modules - run npm install"; return }
    Info "  [web] starting vite dev server on $WEB_PORT..."
    Start-Process -FilePath "npm.cmd" -ArgumentList "run", "dev" `
        -WorkingDirectory $WEB_DIR -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $WEB_DIR "dev-out.log") `
        -RedirectStandardError  (Join-Path $WEB_DIR "dev-err.log")
    if ($NoWait) { Info "  [web] launched (health check skipped)"; return }
    if (Wait-Http "http://127.0.0.1:$WEB_PORT" -Seconds 40) { Info "  [web] up" }
    else { Fail "  [web] FAILED - see $WEB_DIR\dev-err.log" }

}

function Invoke-Stop {
    Info "Stopping web / A / B..."
    Stop-PortTree $WEB_PORT @("node")
    Stop-PortTree $A_PORT @("python")
    Stop-PortTree $B_PORT @("python")
}

function Invoke-Status {
    foreach ($svc in @(
        @{ Name = "web (vite)";  Port = $WEB_PORT; Health = "http://127.0.0.1:$WEB_PORT";           Names = @("node") },
        @{ Name = "A (backend)"; Port = $A_PORT;   Health = "http://127.0.0.1:$A_PORT/api/health";  Names = @("python") },
        @{ Name = "B (AI svc)";  Port = $B_PORT;   Health = "http://127.0.0.1:$B_PORT/health";      Names = @("python") }
    )) {
        if (-not (Test-Port $svc.Port)) { Write-Host ("  {0,-12} :{1,-5} DOWN" -f $svc.Name, $svc.Port); continue }
        $ok = Wait-Http $svc.Health -Seconds 4
        $state = if ($ok) { "UP (health ok)" } else { "LISTENING but health failed" }
        Write-Host ("  {0,-12} :{1,-5} {2}" -f $svc.Name, $svc.Port, $state)
    }
    if (Test-Port $DB_PORT) { Write-Host "  MySQL $DB_PORT : UP" } else { Write-Host "  MySQL $DB_PORT : DOWN (start the tunnel)" }
}

# ---------------------------------------------------------------- search probe
# The retrieval link is the thing docs 10/13 keep blaming, and it had no smoke
# test. This calls B /v1/search directly and prints what actually came back.
function Invoke-Search([string]$Query) {
    if (-not (Test-Port $B_PORT)) { Fail "B is not listening on $B_PORT - run '.\daily-brief.ps1 start' first"; return }
    $key = Read-EnvValue (Join-Path $B_DIR ".env") "AI_SERVICE_KEY"
    if (-not $key) { Fail "AI_SERVICE_KEY not found in $B_DIR\.env"; return }
    if (-not $Query) { $Query = "收集最近30天的国内游戏行业新闻报道，只要具体文章页" }

    Info "query: $Query"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $payload = @{
        requestId = "smoke-" + [guid]::NewGuid().ToString("N").Substring(0, 8)
        query     = $Query
        maxSources = 24
    } | ConvertTo-Json -Compress

    try {
        # Body as UTF-8 bytes, reply decoded from raw bytes - not via PS string coercion.
        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $wr = Invoke-WebRequest -Uri "http://127.0.0.1:$B_PORT/v1/search" -Method Post `
            -Headers @{ "X-AI-Key" = $key } `
            -ContentType "application/json; charset=utf-8" `
            -Body $bodyBytes -UseBasicParsing -TimeoutSec 600
        $resp = [System.Text.Encoding]::UTF8.GetString($wr.RawContentStream.ToArray()) | ConvertFrom-Json
    } catch { Fail "request failed: $($_.Exception.Message)"; return }
    $sw.Stop()

    if ($resp.code -ne 0) { Fail "code=$($resp.code) message=$($resp.message)"; return }
    $d = $resp.data
    $urls = @($d.sources | ForEach-Object { $_.url } | Where-Object { $_ })
    $hosts = $urls | ForEach-Object { ([uri]$_).Host -replace '^www\.', '' } | Group-Object | Sort-Object Count -Descending
    Info ("elapsed {0:N1}s | sources {1} | hosts {2} | searchRounds {3} | model {4}" -f `
        ($sw.Elapsed.TotalSeconds), $urls.Count, $hosts.Count, $d.webSearchRequests, $d.model)
    Info "queries issued upstream:"
    foreach ($q in @($d.queries)) { Info "  - $q" }
    Info "host distribution:"
    foreach ($g in $hosts) { Info ("  {0,-28} {1}" -f $g.Name, $g.Count) }
    Info "answer:"
    Info ("  " + (($d.answer -split "`n" | Select-Object -First 12) -join "`n  "))
    # Recall ceiling check from doc 13: hitting exactly the requested maxSources
    # means upstream found more and the surplus was dropped silently.
    if ($urls.Count -ge 24) { Warn "sources hit the maxSources=24 cap -> recall is quota-bound, not search-bound (see daily-brief/13)" }
}

switch ($Action) {
    "start" {
        if (Invoke-Doctor) { Warn "`nPreflight reported issues; continuing anyway." }
        Info "`nStarting services (order: B -> A -> web)..."
        Start-B
        Start-A
        Start-Web
        Info ""; Invoke-Status
    }
    "stop"    { Invoke-Stop }
    "restart" {
        # Both A and B now hot-reload, so a restart is rarely needed for code changes.
        # It IS needed for .env edits (reload does not re-read env) and for DB tunnels.
        Warn "Note: A and B run with --reload, so editing .py already takes effect on its own."
        Warn "      Restart anyway will KILL any generation currently in flight (one run is 4~6 min)."
        Invoke-Stop; Info ""; Invoke-Doctor | Out-Null; Start-B; Start-A; Start-Web; Info ""; Invoke-Status
    }

    "status"  { Invoke-Status }
    "doctor"  { Invoke-Doctor | Out-Null }
    "migrate" {
        if (-not (Test-Port $DB_PORT)) { Fail "MySQL tunnel :$DB_PORT is down - migrate would hit the wrong DB."; return }
        Push-Location $A_DIR
        try { & .\.venv\Scripts\python.exe -m alembic upgrade head } finally { Pop-Location }
    }
    "search"  { Invoke-Search $Arg1 }
    "logs" {
        $map = @{ A = (Join-Path $A_DIR "_server.err.log"); B = (Join-Path $B_DIR ".run-err.log"); web = (Join-Path $WEB_DIR "dev-err.log") }
        $target = $map[$Arg1]
        if (-not $target) { Fail "usage: .\daily-brief.ps1 logs A|B|web"; return }
        if (-not (Test-Path $target)) { Fail "no log yet: $target"; return }
        Get-Content $target -Tail 60 -Wait
    }
}
