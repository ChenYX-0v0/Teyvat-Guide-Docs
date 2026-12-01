# 09 · 可借鉴模式（对照 MoAI）

> **来源**：`C:\Users\23548\Desktop\MoAI` —— 自托管 Agent 平台（Go/Hertz + Eino 编排、React 前端、Python BGE 向量服务、Doris 存储、K3s 发布）。规模比我们大一个数量级，但**形态同构**：业务与 Agent 运行分离、模型调用集中、按证据验收交付。
> **为什么看它**：它是**它自己内部的生产系统**，文档里写的是「实际怎么做的」而不是「demo 怎么演的」；尤其**验收、成本、SSE 续传**三块，正是我们文档里最薄的地方。
> **状态**：🟡 v1（2026-12-01）。每条都标了「它怎么做（文件:行）/ 我们落到哪」。

---

## 0. 一句话：它最值得抄的是「三道闸」

它的核心主张写在 `backend/internal/domain/delivery/report.go:1-2` 的包注释里：

> **绝不把模型自己的断言或评审打分当作证据。**

三道闸依次是：

```
① 证据从存储重算（不信模型自述）      report.go:20-113
② 机器检查全过 + 人工逐项勾选         delivery_review.go:150-160
③ 摘要 digest 变了 ⇒ 旧验收作废 409   delivery_review.go:108-114
```

我们现在的「`block` 必须带证据」只是第①步的一半，**第②③步完全没有**——改稿之后旧质检结论还静悄悄地留着，这正是最容易出事的地方。

---

## 1. 交付验收（最高价值，本次已落文档）

| | 内容 |
| --- | --- |
| 它怎么做 | 交付报告结构固定：`{profile, runId, checks[{id,label,state}], manualChecks[], machinePassed, evidence[], unknownOperations, digest}`；`digest` 由 `billing.Digest` 对 `{profile, run, events, status, checks}` 做 SHA-256 —— **证据摘要本身就是验收凭据** |
| 硬约束 | ① `decision=accepted` 要求 `machinePassed=true` **且**人工清单逐项为 true；② 有未知副作用操作时还必须 `unknownEffectsVerified=true`；③ 提交的 `digest`/`runId` 与当前重算值不一致 → **409**；④ Agent 配了 `acceptanceProfile` 时**不验收就不能标记完成** |
| 我们的缺口 | `brief` 只有 `status=draft/published`，**没有验收这一层**；改稿后 `review_issue` 也不会失效 |
| 我们怎么落 | 新增「交付验收」：`checks[]`（每条新闻 4 项硬检查）+ `digest` + 人工确认；**改稿/换候选后 digest 变化 ⇒ 验收自动作废，必须重新确认** |
| 落点 | [`daily-brief/04`](../daily-brief/04-Agent流水线与契约.md) §9 新增；`daily-brief/03` 加 `brief.digest` / `accepted_at` |

**为什么这条对我们特别重要**：我们的流程是**无人工卡点、自动发布**的。没有验收闸，一次模型抽风就会直接发到朋友圈。验收闸把「自动」与「可信」解耦：流程仍然自动，但**发图前必须机器全过**。

---

## 2. SSE：增量帧 + 游标续传 + 幂等提交

| | 内容 |
| --- | --- |
| 它怎么做 | 帧格式 `event: <name>\ndata: <json>\n\n`（`transport/httpapi/server.go:253-289`），心跳 `: keepalive`，每帧前设写超时；**只有两种帧名** `event` / `event_delta`，增量帧只带 `{baseLength, append}`（`domain/conversation/patches.go:18-47`），且偏移按 **UTF-16**（JS 语义），遇 UTF-8 续字节回退全量；断线用 `GET /live-events?after=<seq>` 续传（`docs/architecture/conversation.md:33`），**断线只断订阅、服务端任务继续跑**；提交幂等靠 `clientMessageId` 重发校验输入指纹 |
| 我们的现状 | `06-接口与页面` 前端**每 1.5s 轮询** `GET /runs/{id}`；断线只能重轮询，增量靠整包重取 |
| 我们怎么落 | 生成过程改 SSE：`GET /briefs/{id}/stream?after=<seq>`；每站开始/结束推 `event`，正文流式时用 `event_delta{baseLength, append}`；断线重连带 `after`；`POST /briefs/generate` 带 `clientRequestId` 幂等 |
| 落点 | [`daily-brief/06`](../daily-brief/06-接口与页面.md) §1.3 / §4 |

**效果**：把「6 站 × 每 1.5s 一次整包查询」压成一条长连接；正文增量省 90% 带宽（它自己的长会话窗口化还顺带把 DOM 从 19535 降到 805）。

---

## 3. 契约：幂等键 + 版本钉住 + 上下文摘要 + 限额 + 取消/恢复

`protocols/agent-v2.schema.json` 与 `agent-v2.openapi.json` 是**设计草案**（文件自称 design draft），但字段设计非常值得改：

| 字段 | 它的含义 | 我们对应 |
| --- | --- | --- |
| `operationId` | UUID，**幂等键**，重发同 ID 不重复执行 | 我们每个 `/v1/score` 等请求加 `operationId`（业务服生成） |
| `agentVersion` | 钉住 Agent 版本，保证重跑可复现 | 钉住 `sceneVersion`（提示词版本） |
| `contextDigest` | 64 位 hex，**冻结上下文内容**，可比对 | 候选列表 / 待检条目的摘要，用于「这次和上次输入是否一致」 |
| `limits{turnLimit≤24, callLimit≤32, deadlineAt}` | 调用方给上限，AI 侧不许自行放大 | 我们加 `maxCalls`（一次请求内最多几次模型调用）与 `deadlineAt` |
| `GET .../events?after=` | 游标读已提交事件 | 同上，用于进度补拉 |
| `POST .../cancel` / `POST .../resume` | 只取消"新工作"；resume **带核对语义**恢复同一个 operation | 我们只需要 `cancel`（长流水线中断）；`resume` 二期 |

它还有一条**很好但容易被忽略**的设计：**RunRequest 全字段 required + `additionalProperties: false`**。契约收紧之后，「调用方悄悄多传一个字段」这种事在解析阶段就失败，不会悄悄影响行为。

> 注意：它用了 `bindingId` / `toolBindingId` / `X-MoAI-Binding` 这套**多租户绑定**模型——我们只有一个业务服一个 AI 服，**这层不要抄**，删掉反而更清晰。

---

## 4. 成本：整数计价 + 费率快照 + 预留/结算 + 熔断

| | 内容 |
| --- | --- |
| 它怎么做 | `type Money int64`，单位**纳元**，上限 100 万；只接受十进制字符串、≤9 位小数，**拒绝 float**（`domain/billing/money.go:13-55`）。`Cost` 分「未命中/输出/缓存命中」三段乘加后**向上取整**（`:105-122`）；`Charge` 先在"分"层面乘 BPS 再一次性取整（`:124-145`）。`Reserve` **一律按峰值价保守预留**（`billing/ledger.go:35-43`）；账本条目带 hash 链，可校验、可重放（`:45-173`）。预算熔断（`service/executionbudget/service.go`）：每次调用前登记 reservation，限额由**首次调用钉死**、子 Agent 不能放大；`blocked=true` 后**所有后续调用一律拒绝**（`:100-109`）；结算时「实际 > 预留」或「成功但没有权威 usage」都标 `blocked`（`:147-169`） |
| 我们的缺口 | `05` 已有「日预算熔断」，但：① 钱用浮点算；② 只有**事后累加**，没有**事先预留**，并发时可能一起冲过线；③ 没有「无 usage 视为未知」的处置 |
| 我们怎么落 | ① 金额一律整数（我们取「1e-9 元」或更简单的「分」，**写死一处换算函数**）；② 每次调用前先 `reserve(预估最大值)`，结算时回写实际，超出即 `blocked`；③ 供应商没回 usage 时按**预留值**结算并记 `unknown`，不按 0 元 |
| 落点 | [`ai/05`](05-LLM调用与成本治理.md) §5.5 新增 |

---

## 5. Prompt 分层：段偏移让前缀稳定

| | 内容 |
| --- | --- |
| 它怎么做 | `domain/promptcontext/sections.go:14-42` 12 个 `Source`（agent_instructions / platform_rules / skill_catalog / knowledge_* / handoff_evidence / personal_memory…）+ `TrimPriority`（Skill/Knowledge 描述先砍 → 记忆 → 参考资料 → 其余受保护）；`Message` 记录每段的**字节偏移 layout**（`:44-62`），让检查点只存一份拼装后文本、**前缀稳定可复用缓存**；`Parts` 可逆还原（`:64-93`） |
| 我们的现状 | `03` 已有「稳定段在前、动态段在后 + 按预算裁剪」，但**没有段偏移**，也没定义裁剪优先级 |
| 我们怎么落 | ① 明确裁剪优先级：`fewshot` 先砍 → 检索注入 → 素材尾部 → 规则不动；② 拼装后计算 `layout`（每段 `[start,end)`），存进 `run_span.prompt_digest` 旁的 `layout_json`，用于「这条 span 到底吃了哪几段」 |
| 落点 | [`ai/03`](03-Prompt工程.md) §1（已加裁剪顺序说明）；`run_span` 增 `layout_json` |

---

## 6. 模型阶段路由（同一任务内换模型）

| | 内容 |
| --- | --- |
| 它怎么做 | `agent/model_route.go:10-93`：按**主机观测到的阶段**选模型——`planning` → 有工具结果后 `execution` → 指定工具 `verification` → 协议修复 `repair`；切换次数受 `maxSwitches(0..8)` 限制，超限保持原模型；返回**有序候选**（选定在前，其余为备用） |
| 我们的现状 | `05` 的档位是**按接口静态指定**（`score` 用小模型、`compose` 用大模型），没有「同一接口内按阶段换模型」 |
| 我们怎么落 | 暂不引入。我们的四个接口本身就是阶段边界，**跨接口换模型已经等价**。只有出现「`qa` 首轮用便宜模型、block 复核用贵模型」时再借这套 |
| 判断 | 🟡 记着，不实现——**为了用而用会变成两套路由规则打架** |

---

## 7. 工具参数校验（派发前）

| | 内容 |
| --- | --- |
| 它怎么做 | `agent/tool_schema.go:14-77`：**派发前**用真实发现的 `input_schema` 校验；契约 > 256KB 直接拒；自定义 loader 让外部 `$ref` **一律失败**（防 SSRF）；按 SHA-256 缓存编译结果（一个 run 只编一次）。校验失败标 `not_dispatched`；已派发但没回执的**写操作标 `unknown` 且禁止换 ID 重放** |
| 我们怎么落 | 我们目前没有工具调用，但**将来抓取参数**（`{source, dateFrom, limit}`）与**检索参数**应由业务服校验后再用，不用模型自述。`not_dispatched` / `unknown` 这套语义直接可用在 `run_span.status` |
| 落点 | 记在本文档；`02` 的失败处置表已覆盖「校验失败不派发」的思想 |

---

## 8. 工程与验收纪律（可直接抄的制度）

| 做法 | 我们的搬法 |
| --- | --- |
| `Makefile:22-34` 把 `test` / `business-eval` / `performance-check` **分别点名** | 我们也分三个入口：`pytest`（单元）/ `pytest -m business`（验收用例集，如「10 条全过规则校验」）/ `pytest -m perf`（抓取 50 条耗时） |
| 配置**物理分离**：`config/moai.example.json`（业务）与 `config/inference.example.json`（推理），并要求 Python 拒绝业务字段 | 我们已经两服务分离；再加一条：**AI 服的请求模型 `additionalProperties:false`**，业务字段传进来直接 400 |
| 验收用**一次性临时空间**，`deleteSpaceOnExit`，禁止整库 reset，只删有明确标记的对象（`docs/operations/verification.md:41-54, 80-90`） | 我们的验收库：`brief_date` 打特殊标记 + 跑完删有标记的 `brief/run_*`，**绝不 `TRUNCATE`** |
| 发布前门禁脚本：`scripts/check_secrets.py`、`check_production_data.py`（`verification.md:88`） | **必须抄**：我们刚把 `_DEV.pem` 从工作区挪走才没出事。加一个提交前检查：`*.pem/*.key/.env`、疑似密钥串（`sk-`、`AKIA`、`BEGIN PRIVATE KEY`）一律拒绝 |
| schema 用 `//go:embed schema.sql` 编进二进制 + `admin migrate` 幂等执行 | 我们用 Alembic（有版本表，比它更规范），**这条不抄**；但「schema 与代码同源、测试复用同一份」我们要保持 |
| 三栈一起 `make test`（Python unittest + `go test -race` + executor） | 我们是 Python + TS：后端 `pytest` + 前端 `tsc --noEmit && npm run build`（已在各自 README 约定） |

---

## 9. 明确不抄

| 不抄 | 原因 |
| --- | --- |
| Doris `records(kind,payload)` JSON 单表 + `chunks` 向量列 | 我们是 MySQL：没有 `ARRAY<FLOAT>` / `inner_product`。**可借的只有「新 revision 不可见 → 原子切换可见版本」这个索引版本化思路**（`service/knowledge/indexer.go:11-52`） |
| Go/Eino/Hertz 那一整套 | 语言与框架都不通用；可借的是**概念**（阶段路由、检查点、工具批次修正），不是代码 |
| 无 rerank 的检索链路 | 它明确没有 rerank；**我们新闻场景需要**（按权威性与时效重排），这层只能自己做（`04` §5.2 已列） |
| 三套沙箱（容器 / K3s Job / SSH Runner） | 我们只做 HTTP 抓取与文本处理，不需要执行任意代码。要的是**出站域名白名单 + 超时 + 体积上限** |
| Agent 发布/草稿/双跑对照全链路（约 1500 行） | 服务于「终端用户在线编辑 Agent」的产品形态。我们的提示词由研发改，**引入它是过度工程**；只保留「验收标准注入 prompt + 证据仅作数据」的思想 |
| 多租户绑定（`bindingId` / `X-MoAI-Binding`） | 我们只有一个业务服一个 AI 服 |
| 灰度发布 | 它也没有（只有发布前双跑对照）。我们的提示词灰度仍是二期（`03` §2） |

---

## 10. 落地清单

| 改动 | 落到 | 状态 |
| --- | --- | --- |
| 交付验收（`checks[] + digest + 人工逐项`，改稿作废） | `daily-brief/04` §9、`daily-brief/03` | ✅ 本次补 |
| SSE 增量帧 + `after` 游标续传 + `clientRequestId` 幂等 | `daily-brief/06` | ✅ 本次补 |
| 契约加 `operationId` / `sceneVersion` / `contextDigest` / `limits` / `cancel` | `ai/01` §4.3 | ✅ 本次补 |
| 整数计价 + 预留/结算 + `blocked` 熔断 + 无 usage 视为未知 | `ai/05` §5.5 | ✅ 本次补 |
| prompt 裁剪优先级 | `ai/03` §1 | 🟡 表述已有，优先级顺序待细化 |
| 提交前密钥检查脚本 | `daily-brief` 仓 | 🟡 待写 |
| 验收库临时标记 + 只删有标记数据 | `daily-brief/02` 或运维约定 | 🟡 待写 |

---

## 11. 与「青野 Verda」那套的关系

两篇不冲突，正好互补：

| 维度 | 青野 Verda（`08`） | MoAI（本文） |
| --- | --- | --- |
| 证据 | 证据**先入库**、Claim 挂 `evidence_ids` | 证据**从存储重算**、摘要是验收凭据 |
| 验收 | 无（靠质检返工） | **有明确闸门**：机器 + 人工 + digest |
| 返工 | REWORK 信封打回补采 | 重试只重算受影响子图 |
| 观测 | TraceSpan 按 `seq` 回放 | 业务事件流与系统 OTel **两条线分开** |

> 合起来的结论：**证据链**（Verda 的数据结构）→ **验收闸**（MoAI 的三道闸）→ **回放**（两者的 trace 合并）——这三件事做完，「每条结论都有出处」才算真的落地。
