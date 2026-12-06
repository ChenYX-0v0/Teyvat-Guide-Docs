# 派蒙带你看世界 · 流水线与角色契约

> 状态：v3（2026-12-06，**按代码逐站校准**）｜ v2（2026-11-26）主要变化：**取消人工卡点**、新增候选池与全链路留档
>
> **v3 改了什么**：把「设计意图」和「现在真的会发生的动作」分开写。v2 里有三处描述的是计划而不是实现——质检 `block` 的剔条与补位、`[layout]` 排版站、§9 整节交付验收。每处都标了 **未实现**，不要照 §2.5/§6 的旧口径判断线上行为。
>
> 核心原则：**agent 之间只传结构化数据**（JSON）；**能用规则判断的不交给模型**；**每一站都留档**。

## 1. 一次运行

站名以 `run_log.stage` 实际写入的为准：`run`（一次运行的标记行）→ `crawl` → `domain` → `pm` → `editor` → `review`。

```
[crawl]  取料：领域 × 细分话题并发检索 → 抽正文 → URL 闸 → 标题指纹去重 → 入库
   ↓        ↑ 订阅源只作保底；抓不够会放宽窗口并在流里明说
[domain] 领域 agent：按领域**串行**打分，每领域出 12~24 条候选 → 候选池
   ↓        ↑ 某个领域失败只跳过该领域，不阻塞整条链
[pm]     PM agent：定配额与写作约束（与 [editor] 同一次 HTTP 请求，见 §2.2）
   ↓
[editor] 编辑 agent：去重合并 → 一句话化 → 排序 → 导语/金句
   ↓
[review] 审核 agent + 本地规则：**只标注，不改稿**（block 不剔条、不补位）
   ↓
[layout] 排版 stage：⚠️ **未接入流水线**（长图改由服务端 Pillow 合成，见 §2.4）
   ↓
[publish] 人工在成稿里勾 ≤15 条 → `POST /briefs/{id}/poster` 出海报长图 → 这时才落 `status=published`
```

**跑完不阻塞、也不自动发布**：整条链跑完 `brief` 停在 `draft`，条目已经落库、可读可改；`status` 翻成 `published` 发生在**出海报**那一步，不是流水线结束时。人工介入都是"事后动作"——改条目、换候选、勾选、出图。每一步都可单独重跑（`POST /briefs/{id}/remake` 指定 `fromStage`，只认 `pm | editor | review`，见 §6）。**2026-12-06 起**：筛选完直接成稿，人工勾选挪到成稿之后（勾 `brief_item.picked`），海报是勾选后的独立一步，不调模型、也不自动增删条目。

## 2. 角色与契约

### 2.1 领域 agent（AI 服 `/v1/score`）

**职责**：在自己领域内打分排序，产出候选，不改写。

输入（`pipeline._stage_domain` 实际发的字段，`pipeline.py:628`）：

```json
{
  "domain": "games",
  "date": "2026-12-06",
  "poolSize": 24,
  "focus": "这次特别关注：版号与监管",
  "region": "cn",
  "domainStandard": "…领域预设 skill.picks…",
  "domainLabel": "游戏",
  "model": "qwen3.8-flash",
  "articles": [
    { "articleId": 1001, "title": "…", "excerpt": "…（≤900 字）",
      "publishedAt": "2026-12-06T01:20:00Z", "source": "游民星空" }
  ]
}
```

`articleId` 直接用 `article.id`，B 原样回传，A 不再做映射；`excerpt` 缺省时退到正文前 900 字。**没有 `weight` 字段**——来源权重只用于 SQL 取料排序，不进模型请求。`poolSize` 由 `POOL_MIN_PER_DOMAIN(12)` 与 `POOL_PER_DOMAIN_TARGET(24)` 夹出来，比出稿条数宽一档，目的是让人有得挑。

输出：

```json
{
  "candidates": [
    { "articleId": 1001, "score": 86, "keyFact": "某模型发布，上下文 1M，定价 $2/百万 token", "reason": "官方一手、有价格与规格" }
  ]
}
```

约束：`candidates.length <= poolSize`；`score` 0–100；同一事件只留一条（提示词硬性要求）。

### 2.2 PM agent（AI 服 `/v1/compose` 第一步，场景 `compose.pm`）

**职责**：把栏目配置翻成**可执行的写作约束**，并决定最终配额。不写正文。

**实现口径**：`[pm]` 与 `[editor]` 在 A 侧是**一次 HTTP 请求**（`/v1/compose`），两步都发生在 B 内部；A 只是分两段往流里报进度（`stage=pm` / `stage=editor`）。所以「从 pm 重跑」和「从 editor 重跑」跑的是同一站，差别只在是否保留现有条目——见 §6。

输入：`profile`（密度、口吻、是否要 why）+ 已勾选候选。**配额不再来自栏目配置**：`domains`（领域 → 条数）与 `count`（总条数）由这次请求决定，两者都没给就按默认 15 条混排；`profile_snapshot` 里存的是这份稿实际用的配额。

输出：

```json
{
  "quota": { "ai-infra": 6, "hardware": 4 },
  "style": {
    "maxHeadlineChars": 45, "maxFactChars": 120, "maxWhyChars": 60,
    "mustContainNumber": true, "tone": "neutral", "totalCharsBudget": 640
  }
}
```

### 2.3 编辑 agent（AI 服 `/v1/compose` 第二步，场景 `compose.editor`）

**职责**：合并同事件、改写、排序、导语与金句。

输出：

```json
{
  "title": "11月26日 每日新闻",
  "quote": "把注意力放在能改变结果的事上",
  "items": [
    { "articleId": 1001, "rank": 1, "domain": "ai-infra",
      "headline": "某模型开放 1M 上下文，价格降到每百万 token 2 美元",
      "fact": "官方博客称上下文窗口扩至 100 万 token，API 定价下调 50%，今日起生效。",
      "why": "长上下文从演示走向可用，直接冲击 RAG 方案。" }
  ]
}
```

硬约束的**判定方在 AI 服**（`chains/compose.py`），不在业务服——业务侧没有 `rules.py`，只有展示用的指标统计。不靠模型自觉这条仍然成立，只是校验跑在 B：

| 规则 | 判定 | 不过怎么办 |
|---|---|---|
| `articleId` 必须在候选池内 | 集合校验 | **直接丢该条**（编造的 id 一律不进稿），不记 block |
| 字段非空 / 无重复条目 | 逐条判 | 丢该条 |
| `headline` ≤ `maxHeadlineChars` | 字符计 | 标进 `violations[]`，**原样返回**，由人决定留哪版 |
| `fact` ≤ `maxFactChars` | 字符计 | 同上 |
| `fact` 含硬信息 | 数字 / 时间词 | 同上 |
| `why` 非空（`want_why=1`） | — | 同上 |
| 总字数 ≤ `totalCharsBudget` | — | **不截断**：这是软目标，试验阶段刻意不装箱丢条、不从文本中间切断 |

自检后若有 `violations` 且 `compose_max_rewrites > 0`，B 回编辑**重写一次**（重写本身不再重试，避免吃穿超时预算）；仍超限就带着 `violations` 返回。A 收到后只做两件事：把 `violations` 写进 `run_artifact` 留档（`pipeline.py:907`），以及在过程页算 `avgChars` / `withNumberRatio`（`routers/briefs.py:84`）。**不阻塞流程**。

### 2.4 排版 stage（AI 服 `/v1/layout`，模板渲染非 LLM）——**未接入**

`ai_client.layout()` 把这个接口封装好了，但**流水线里没有任何调用方**。长图实际由业务服自己画：`server/app/poster.py` 用 Pillow 合成（1080 宽、高度随条目与折行变化），图形素材固定在 `app/poster_assets/`，出图这一步不调模型。前端 `html-to-image` 方案已作废（中文折行禁则与字体不可控）。生图与排版的完整规范在项目 skill `news-poster-imagegen`。

### 2.5 审核 stage：只标注，不改稿（AI 服 `/v1/qa` + 业务服本地规则）

**职责**：事实核对 + 时效 + 合规风险 + 文风，输出可定位到条目的问题。

⚠️ **和 v2 最大的差别**：`block` **不会剔条，也不会补位**。判定成立时业务服只做两件事——写一行 `review_issue`（`resolved=1`）并把该条 `edited_by` 标成 `human` 让它在页面上醒目，进度流里明说「判为不可发（未自动删除）」。理由：**人工勾选之后程序不再擅自增删条目**，这条口径优先级高于"审核自动处置"。

| 级别 | 实际处置 | 是否阻塞发布 |
|---|---|---|
| `block`（事实错误 / 过期 / 敏感 / 无来源） | 记 `review_issue` + 标注条目，**保留在稿里**，删或改由人做（`PATCH /briefs/{id}/items/{item_id}` 改完只重跑质检） | 否 |
| `warn`（措辞不确定 / 数字口径模糊） | 保留，标记到 `review_issue` | 否 |
| `info`（文风重复） | 保留，仅记录 | 否 |

**安全阀（本地算，不问模型）**：条目数 < 本次配额合计的 60% ⇒ `brief.is_short=1`（`SHORT_VERSION_RATIO`）。⚠️ v2 写的"标题注明今日短版"**没实现**——目前只有标记位，前端显示短版靠读 `is_short`。

审核 agent 输出：

```json
{
  "issues": [
    { "itemRank": 2, "severity": "block", "kind": "fact", "message": "「40%」原文为「30%」" },
    { "itemRank": 4, "severity": "warn", "kind": "compliance", "message": "涉及未公开数据，建议改为「据官网」" }
  ]
}
```

规则：`block` 判定必须附原文片段（`evidenceId`）；**无证据的判定在 AI 服侧就地降级成 `warn`**（回传时带 `downgradedFrom`），业务服只做计数与留档，不重复判一遍。质检**分批送**（每批 12 条，串行）：整批一次塞几十条 × 1500 字证据会超出动态预算被静默截断，那比报错更糟。跨条目重复不靠模型——由标题指纹确定性地判（`_flag_duplicate_items`）。

## 3. 候选池（业务核心，已退成"回看"位）

- 领域 agent 的产出**全部入库**（`candidate` 表），但**不是默认全选**：按配额 + 每话题上限（`compose_facet_cap`，默认 4）+ 地域优先自动勾上一批（`selected=1`），落选的也留着，供人改勾；用户手动勾过之后，任何配额都不得推翻他的选择。
- 页面按领域分组展示，显示分数、`keyFact`、`titleCn`、来源与时间，以及是否已出图（按 `article_id` 回连 `brief_item.generated_at`）。
- 勾选变化不立即重跑，点「重新成稿」从 `[pm]` 起跑（`PATCH /briefs/{id}/candidates` + `POST /briefs/{id}/remake`）。
- 自 2026-12-06 起，出稿不再停在候选池等人工挑，所以这里退成「回看来源与打分理由」的地方；海报勾选在成稿里做。
- **没有候选清理**：v2 写的"保留 24 小时"没实现，候选按 brief 隔离一直留着（`article` 的 90 天保留也只是规划）。

## 4. 个性化：栏目配置怎么影响结果

| 配置 | 落点 | 可观测 |
|---|---|---|
| `domains`（领域 + 配额） | PM 配额 → 条数与顺序 | 各领域条数 |
| `density`（compact 35 / standard 45） | `maxHeadlineChars`、`totalCharsBudget` | 平均字数、超限率 |
| `tone` | 编辑提示词文风块 | 抽检文案 |
| `want_why` | 每条是否要 `why` | 字段完整率 |

偏好只有一来源：`brief.profile_snapshot`；历史只读快照。

## 5. 信息密度：可量化定义

> 密度 = 一条要闻里"能验证的硬信息"数量 / 字数。

- 硬信息 = 数字、金额、比例、时间点、明确主体动作；
- 规则兜底（正则数字 + 时间词），LLM 只负责把硬信息写进句子；
- 页面显示：平均每条字数、含数字条目占比；低于阈值时在生成结果上标黄（不阻塞）。

## 6. 失败与重试

| 场景 | **实际**处理 |
|---|---|
| 某路检索失败 / 超时 | 单路独立 deadline（`fetch_per_route_deadline_seconds=180`）到点就丢这一路，其余照常入库；失败原因此前会被后一路覆盖，改进方案见 `07 §7.5` |
| 某源抓取失败 | 记 `source.last_error`，不影响其他源 |
| 某领域一篇素材都没有 | 记进 `snapshot.missingDomains` 并在流里明说「本次跳过」；**配额不转移**（v2 写的"转给其他领域"没实现） |
| 某领域打分失败 | 跳过该领域，继续下一个，不阻塞整条链 |
| LLM 返回非 JSON / 上游 5xx | `ai_client._call_with_retry(retries=1)` 重试一次；**打分站刻意 `retries=0`**（一次 20~58s，重试会把预算吃穿）；仍失败则该站 `failed`、整体不出稿并告警 |
| 编辑自检重写后仍超限 | 带 `violations[]` 原样返回，条目保留，只留档 |
| 审核判 `block` | **只标注**（见 §2.5），不剔条、不补位 |
| 返工（REWORK） | ⚠️ **A 侧的重跑循环未实现**，但 `REWORK` 这个字确实会出现：它是 `editor` span 的 decision，含义是「AI 服在 compose 内部自我重写了一次」（`pipeline.py:884`，`composed.rewrites` 非空即置位），过程页的黄色圆点就是它。**不代表这一站被重跑过**。真正的"只重跑某站"：`from_stage` 只认 `pm | editor | review`，没有"只重跑打分站"这一档；想换选题要么改候选后 remake，要么整轮 `generate` |
| 条目不足配额 60% | `is_short=1`，前端据此标短版；**标题不会自动写"短版"** |
| 一条候选都没产出 | `raise 40000 打分阶段没有产出任何候选`；此时这条 `brief` 会被回滚删除，避免挡住"再生成一次" |
| 成稿一条都没产出 | `raise 40000 成稿阶段一条都没产出，请重试或换候选`，已落候选的 `brief` 保留，可改勾选后 remake |
| 连点两次出稿 | 进程内 `_BUSY` 挡第二次，返回 `40900`（单进程部署够用，多副本要换 DB 锁） |

## 7. 留档（`run_artifact` / `run_log` / `run_span`）

每次 LLM 调用写一行 `run_span`，每站结束写一行 `run_artifact` + 一行 `run_log`。实况只有三站真正落 `run_artifact`：

| stage | `run_artifact` | `run_log` | 留什么 | 用途 |
|---|---|---|---|---|
| `run` | — | ✅ 一行标记 | `runId` + `from` | 泳道按这次运行切片（没有这行标记就只能按时间猜） |
| `crawl` | — | —（**不挂这份 brief**） | 统计进 `brief.profile_snapshot.fetch`，明细只走 SSE | `crawl/runner.py` 确实写了 `run_log(stage='crawl')`，但那行**没有 `brief_id`**，而 `/briefs/{id}/runs` 按 `brief_id` 过滤，所以过程页看不到它。刷新页面后按路统计丢失，是 `07 §7.5` 待办 |
| `domain` | ✅ | ✅ | 该领域输入素材 + 候选全量（分数 / `keyFact` / 理由 / 未入选） | 事后换稿、看选题偏差 |
| `pm` | — | — | 只往流里报进度（PM 与编辑同一次请求，见 §2.2） | 「为什么只有 N 条」要看 editor 的输入 |
| `editor` | ✅ | ✅ | 成稿 + `rewrites` + `violations` | 改稿参考 |
| `review` | ✅ | ✅ | 问题清单 + 计数（`blocked / dropped / duplicated / downgraded`） | 追溯"这条为什么被标" |
| `layout` | ⚠️ 未接入 | — | — | 见 §2.4 |

> 留档是"方便后续修改"的实现方式：任何一天的结果都能回到 `pm` / `editor` / `review` 任一站重跑，且能看到当时的输入。**`domain` 站不能单独重跑**（`from_stage` 不认它），要重打分只能整轮 `generate`。

## 8. 提示词约定

**提示词不在本仓**：全部在 AI 服（`Teyvat-Guide-AISystem` 的 `prompts/*.json`），按 `scene_key + version + enabled` 版本化，规范见 [`../ai/03-Prompt工程.md`](../ai/03-Prompt工程.md)。

本仓（业务服）只做确定性的事，**没有 `rules.py` 这个文件**：

- 决定**发什么素材**（候选列表、待检条目、原文摘录）与**条数 / 池宽 / 地域口径**等硬参数；
- 自己算的：URL 闸（`urlfilter.py`）、标题指纹去重与同稿转载（`conflicts.py`）、时效窗口与放宽、无日期素材的占比上限、短版判定（`is_short`）、`credibility`、过程页的 `avgChars` / `withNumberRatio`；
- AI 服返回的 `violations[]` **只留档**（进 `run_artifact`），不自动转成 `warn`；字数与硬信息的判定在 B 的 `chains/compose.py` 里做，那边不相信模型自述「已合规」。

契约层面的约定（场景名以 B `/health` 回的真实清单为准：`score` / `compose.pm` / `compose.editor` / `qa` / `route` / `reply`）：

| 约定 | 说明 |
|---|---|
| 场景 key | `score.<domain>`（按领域取提示词）· `compose.pm` · `compose.editor` · `qa` · `route` · `reply`；`layout.render` **没有对应场景** |
| 输出 | 只接受 JSON，字段见 [`../ai/02-新闻Agent设计.md`](../ai/02-新闻Agent设计.md) |
| 文风禁令 | 写进 AI 服的提示词：不用"据悉/值得一提的是/赋能/闭环"，不堆形容词，不复述标题 |
| 提示词位置 | 领域口径一律在 `domain_preset.skill`（库里），**不允许把某个领域的提示词写进共享后端代码** |

### 8.1 关于「交付验收」（原 §9）

⚠️ **原 §9 那一整套交付报告 / 机器闸 / 人工签收机制未实现**，为避免照它判断线上行为，这里只保留结论，细节移进待办：

- 表里有列：`brief.digest` / `accepted_at` / `accepted_by`（见 `03`），**没有任何代码写它们**；
- 没有 `GET /briefs/{id}/delivery`、`POST /briefs/{id}/accept`；没有 `checks` 重算、没有 excerptHash、没有"改稿即作废"；
- 现在实际存在的闸门只有 §2.5 的审核标注 + §6 的失败处理，**出图不做验收校验**：勾选合法就出图，不看机器闸结果。

要落这套（照 MoAI 三道闸）需要先补：证据摘要可重算（`evidence.excerpt_hash`）、`/delivery` 组装、签收接口与前端角标。**已挂到 [`07-路线图与待办.md`](07-路线图与待办.md) 的「切片 8」**（2026-12-06 那批缺口，含条目微调没接前端、`from_stage=domain`、打分并发、robots 与敏感清单无闸等）。

## 9. 交付验收（发布闸门）——**设计稿，本节全部未实现**

> ⚠️ 看这节前先读 §8.1：接口、机器闸、签收、digest 都还没有，只有三个空列。以下是**目标设计**，不是现状。
>
> 借鉴 MoAI 的交付报告机制（见 [`../ai/09-可借鉴模式-MoAI.md`](../ai/09-可借鉴模式-MoAI.md) §1）：**证据从存储重算、摘要即凭据、改稿即作废**。

### 9.1 与「无人工卡点」的关系（先说清，否则会打架）

产品原则是**跑完不需要人点头就能要**（见 `01-产品与范围`；实现上跑完停在 `draft`，`published` 在出海报那一步才落，见 §1）。验收**不阻塞出图**，它做两件事：

| 动作 | 时机 | 作用 |
|---|---|---|
| **机器闸**（`checks`） | 出图前自动跑 | 不过 ⇒ **不出图**（或降级短版），这是唯一会阻塞的环节，且它是代码不是人 |
| **人工签收**（`accepted`） | 发布后，你扫一眼再点 | 给这张图打「已人工核对」标记；不签收也能看、能导出，只是页面显示「未核对」 |

这样既保住"每天 3 分钟"的产品目标，又不会让一次模型抽风直接变成朋友圈事故。

### 9.2 交付报告结构

```json
{
  "briefId": 12,
  "runId": "r-20261201-1",
  "checks": [
    { "id": "source",  "label": "每条都有原文 URL 与抓取时间", "state": "pass" },
    { "id": "quote",   "label": "每条 fact 的证据 quote 逐字存在于原文段落", "state": "pass" },
    { "id": "confidence", "label": "无 unverified 条目", "state": "pass" },
    { "id": "digest",  "label": "证据摘要可重算且与出图时一致", "state": "pass" }
  ],
  "manualChecks": [
    { "id": "fact",       "label": "数字与主体没有明显错误" },
    { "id": "timeliness", "label": "都是近 24 小时的新闻" },
    { "id": "tone",       "label": "没有不该出现的表述" }
  ],
  "machinePassed": true,
  "evidence": [
    { "itemRank": 1, "evidenceId": "e-1001-3", "url": "https://…",
      "capturedAt": "2026-12-01T01:20:00Z", "excerptHash": "9f2c…" }
  ],
  "digest": "b1f0c2…（64 位 hex）"
}
```

`digest` = `sha256(规范化(brief 字段 + items + 全部 evidence 的 id/url/capturedAt/excerptHash + checks))`。

### 9.3 四项机器检查（代码判定，不看模型怎么说）

| id | 判定 | 不过怎么办 |
|---|---|---|
| `source` | 每条 `brief_item` 都能追到 `article.url` + `fetched_at` | 缺的直接丢该条（等于 block），补位 |
| `quote` | `review_issue.quote` 逐字出现在对应 `evidence.excerpt` 中（字符串包含，不是模型判断） | 该条降级 `warn`，不允许 `block` |
| `confidence` | 无 `confidence='unverified'` 的条目 | 降级为短版 |
| `digest` | 重算摘要 == 保存的 `brief.digest` | 说明证据被改过 ⇒ 拒绝导出，要求重跑 |

### 9.4 三条硬规则（照抄 MoAI 的三道闸）

| # | 规则 |
|---|---|
| 1 | `accepted=true` 要求 `machinePassed=true` **且** `manualChecks` 逐项为真（缺项视为未确认） |
| 2 | **改稿 / 换候选 / 重跑 = digest 变化 ⇒ 签收自动作废**，回到 `pending`（前端提示「已改稿，请重新核对」） |
| 3 | 提交签收时若 `digest` 与实际不一致 ⇒ `40900`，**不自动接受**（防前端拿旧页签签收） |

### 9.5 落点

| 项 | 位置 |
|---|---|
| `brief.digest` / `brief.accepted_at` / `brief.accepted_by` | `03-数据模型` |
| `GET /briefs/{id}/delivery`、`POST /briefs/{id}/accept` | `06-接口与页面` |
| 前端「未核对」角标 + 逐项勾选面板 | `06-接口与页面` §3.4 |
| 验收不通过时的降级（短版/不出图） | 本文 §6 |
