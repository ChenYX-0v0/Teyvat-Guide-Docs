# Daily-brief 启动指南

一套脚本管三个服务的启动 / 停止 / 状态 / 体检 / 数据库迁移 / 检索调试 / 追日志，动作都带健康检查，不用再手动拼命令。

> 脚本位置：`teyvat-docs\daily-brief.ps1`（本仓库根目录）
> 路径全部从 `$PSScriptRoot` 推导，换机器不用改脚本。

## 服务一览

| 服务 | 目录 | 端口 | 启动方式 | 日志位置 |
|---|---|---|---|---|
| B · AI 服务 | `Desktop\Teyvat-Guide-AISystem` | 8090 | uvicorn **`--reload --reload-dir app --reload-dir prompts`** | `.run-out.log` / `.run-err.log` |
| A · 业务后端 | `Desktop\daily-brief\server` | 8000 | uvicorn **`--reload --reload-dir app`**（只盯 `app/`） | `_server.log` / `_server.err.log` |
| 前端 | `Desktop\daily-brief\web` | 5174 | `npm run dev`（vite，strictPort，显式绑 `127.0.0.1`） | `dev-out.log` / `dev-err.log` |
| MySQL | **脚本不管** | 13306 | 自己起 SSH 隧道：`craftpm\platform\scripts\tunnel-remote.ps1` | — |

健康检查：A → `GET /api/health`；B → `GET /health`；前端 → `GET /`。

## 用法

```powershell
cd C:\Users\23548\Desktop\teyvat-docs

.\daily-brief.ps1 start          # 先跑体检，再按 B -> A -> 前端 启动，每步等健康检查通过
.\daily-brief.ps1 start -NoWait  # 起完立即返回，不等健康检查（给自动化用；start 默认阻塞约 90s）
.\daily-brief.ps1 status         # 三个服务 + MySQL 的端口/健康一览
.\daily-brief.ps1 doctor         # 只做体检，不改任何东西：路径/venv/node_modules/隧道端口/两侧 .env（密钥只报长度），
                                 # 并把「源码比进程新」的文件点出来（见文末 reload 那条）
.\daily-brief.ps1 stop           # 全部停掉（按 前端 -> A -> B 顺序杀端口）
.\daily-brief.ps1 stop -Force    # 端口被非 python/node 进程占着时也杀
.\daily-brief.ps1 restart        # stop + start（改 .env 之后要这个，reload 不重读环境变量）
.\daily-brief.ps1 migrate        # 对 A 执行 alembic upgrade head（加了迁移后必跑）
.\daily-brief.ps1 search "关键词"  # 直接打 B 的 /v1/search，验证联网检索链
.\daily-brief.ps1 logs A         # 追 A 的错误日志（A|B|web，tail -f）
```

启动顺序是有讲究的：A 启动后所有 AI 能力都走 B（`AI_BASE_URL=http://127.0.0.1:8090`），B 没起来时 chat 会降级成规则兜底、出稿直接失败，所以先 B 后 A。

## 首次准备（新机器）

1. **MySQL**：保证 `127.0.0.1:13306/daily_brief` 可连（建表脚本 `daily-brief\scripts\create-database.sql`）。
2. **A 侧依赖**：
   ```powershell
   cd C:\Users\23548\Desktop\daily-brief\server
   python -m venv .venv
   .\.venv\Scripts\pip install -e .
   .\.venv\Scripts\python.exe -m alembic upgrade head   # 或用 .\daily-brief.ps1 migrate
   ```
3. **B 侧依赖**：
   ```powershell
   cd C:\Users\23548\Desktop\Teyvat-Guide-AISystem
   python -m venv .venv
   .\.venv\Scripts\pip install -e .
   ```
4. **前端依赖**：
   ```powershell
   cd C:\Users\23548\Desktop\daily-brief\web
   npm install
   ```

## 环境变量（改配置看这里）

| 文件 | 内容 |
|---|---|
| `daily-brief\.env`（仓库根） | `AI_TIMEOUT_SECONDS=900`（出稿全站开思考后的总超时）、`AI_SERVICE_KEY` 等 |
| `Teyvat-Guide-AISystem\.env` | 两家模型的 API Key、`LLM_TIMEOUT_SECONDS=600`、`SEARCH_BACKEND=auto` |
| `daily-brief\server\app\config.py` | 默认值兜底（`.env` 优先） |

注意：两侧都是 `--reload` 启动，**改 `.env` 一定不生效**（reload 不重读环境变量），改完用 `restart`。
改 `.py` / `prompts/*.json` 理论上会自动热载，但**本机实测热载不可信**——见下一节第一条。

## 已踩过的坑（别再踩）

- **⚠️ `--reload` 在这台机器上不可信（2026-12-06 实测）**：第一轮 reload 之后，WatchFiles 观察者彻底静默——再动被监视的 `.py`，日志里一行新的都没有，而 reloader 父进程和 worker 都还活着。这个坑吃掉两轮「改了代码为什么没效果」的调试。
  所以 `doctor` 会拿 `app/**/*.py` 和 `prompts/*.json` 的 mtime 和**进程启动时间**比：只要源码比进程新，就直接报「--reload did NOT pick them up. Run: restart」。改完代码别靠猜，跑 `doctor`。
  监视范围收到 `--reload-dir app`（B 另加 `prompts`）：避开 `migrations/`、日志、`.venv` 的写入触发重启风暴。
  代价仍在：出稿一轮 4~6 分钟，期间真触发重启会**把这一轮静默杀掉**。跑长链路前先别动代码。
  反过来也有个好处：重启会重置内存里的 `_BUSY` 出稿锁，僵死锁不用手工解。
- 出稿链全站开思考（score/compose/qa），一份稿 4~6 分钟是正常耗时，超时已放宽到 A=900s / B=600s，别调回去；
- **数据库隧道不由本脚本负责**：13306 掉了先起 `craftpm\platform\scripts\tunnel-remote.ps1`（`teyvat-docs` 根下那份副本的钥匙路径写死在旧机器上，别用）；
- `pytest`（A 侧）直连 dev 库 `13306/daily_brief`，跑测试前确保隧道在；
- 端口 8000 被别的项目占用时，`stop` 会把它杀掉——多项目共用机器时留意。
