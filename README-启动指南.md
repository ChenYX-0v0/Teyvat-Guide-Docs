# Daily-brief 启动指南

一套脚本管三个服务的启动 / 停止 / 状态 / 数据库迁移，全部动作都带健康检查，不用再手动拼命令。

> 脚本位置：`teyvat-docs\daily-brief.ps1`（本仓库根目录）

## 服务一览

| 服务 | 目录 | 端口 | 启动方式 | 日志位置 |
|---|---|---|---|---|
| B · AI 服务 | `Desktop\Teyvat-Guide-AISystem` | 8090 | uvicorn **带 `--reload`**（改代码自动热载） | `.run-out.log` / `.run-err.log` |
| A · 业务后端 | `Desktop\daily-brief\server` | 8000 | uvicorn **带 `--reload`（只盯 `app/`）** | `_server.log` / `_server.err.log` |
| 前端 | `Desktop\daily-brief\web` | 5174 | `npm run dev`（vite，strictPort） | `dev-out.log` / `dev-err.log` |
| MySQL | 外部 | 13306 | 自行启动（docker 或服务） | — |

健康检查：A → `GET /api/health`；B → `GET /health`；前端 → `GET /`。

## 用法

```powershell
cd C:\Users\23548\Desktop\teyvat-docs

.\daily-brief.ps1 start      # 按 B -> A -> 前端 顺序启动，每步等健康检查通过
.\daily-brief.ps1 status     # 三个服务 + MySQL 的端口/健康一览
.\daily-brief.ps1 stop       # 全部停掉（按 前端 -> A -> B 顺序杀端口）
.\daily-brief.ps1 restart    # stop + start（改了 A 侧代码后用这个）
.\daily-brief.ps1 migrate    # 对 A 执行 alembic upgrade head（加了迁移后必跑）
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

注意：B 是 `--reload` 启动，**改 `.py` 会自动重载，但改 `.env` 不会**——改配置后用 `restart` 或手动重启 B。

## 已踩过的坑（别再踩）

- **A 侧现在开 `--reload`（2026-12-06 改）**：此前这里写的是「不要加 reload，曾导致改了代码却不生效」，那条结论没有留下可复现的成因，代价却是每次改代码都要手动重启。现在用 `--reload-dir app` **只监视源码目录**，避开 `migrations/`、日志、`.venv` 的写入触发重启风暴——那很可能就是当年「时灵时不灵」的来源。
  ⚠️ **仍然存在的代价**：出稿一轮 4~6 分钟，期间改任何 `.py` 都会重启进程、**把这一轮静默杀掉**。真要跑长链路，先别动代码。
  反过来也有个好处：reload 会重置内存里的 `_BUSY` 出稿锁，僵死锁不再需要靠重启手工解。
- **`--reload` 不重读 `.env`**：改环境变量后仍需 `restart`；

- 出稿链全站开思考（score/compose/qa），一份稿 4~6 分钟是正常耗时，超时已放宽到 A=900s / B=600s，别调回去；
- `pytest`（A 侧）直连 dev 库 `13306/daily_brief`，跑测试前确保 MySQL 在；
- 端口 8000 被别的项目占用时，`stop` 会把它杀掉——多项目共用机器时留意。
