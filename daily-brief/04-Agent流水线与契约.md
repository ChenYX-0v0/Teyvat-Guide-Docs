# 派蒙带你看世界 · 流水线与角色契约

> 状态：v2（2026-11-26）｜ 主要变化：**取消人工卡点**、新增候选池与全链路留档
>
> 核心原则：**agent 之间只传结构化数据**（JSON）；**能用规则判断的不交给模型**；**每一站都留档**。

## 1. 一次运行

```
[crawl]  抓取 → 去重 → 入库
   ↓
[domain] 领域 agent：每领域出 20 条候选（带分数与理由）→ 候选池
   ↓        ↑ 人工可随时勾选/取消，改完从 [pm] 重跑；候选池不再是成稿的前置门槛
[pm]     PM agent：按栏目定配额与写作约束
   ↓
[editor] 编辑 agent：去重合并 → 一句话化 → 排序 → 导语/金句
   ↓
[layout] 排版 stage：生成版式 JSON（非 LLM）
   ↓
[review] 规则校验 + 审核 agent：**自动处置**（丢弃/降级/放行）
   ↓
[publish] 自动落 published_at → 人工在成稿里勾 ≤15 条 → `POST /briefs/{id}/poster` 出海报长图
```

**没有人工卡点**：整条链跑完即为可发布状态；人工介入是"事后微调"——改条目、换候选、重新出图。每一步都可单独重跑（`POST /runs` 指定 `fromStage`）。**2026-12-06 起**：筛选完直接成稿，人工勾选挪到成稿之后（勾 `brief_item.picked`），海报是勾选后的独立一步，不调模型、也不自动增删条目。

## 2. 角色与契约

### 2.1 领域 agent（AI 服 `/v1/score`）

**职责**：在自己领域内打分排序，产出候选，不改写。

输入：

```json
{
  "domain": "ai-infra",
  "date": "2026-11-26",
  "poolSize": 20,
  "articles": [
    { "id": 1001, "title": "...", "excerpt": "...", "publishedAt": "2026-11-26T01:20:00Z", "source": "OpenAI Blog", "weight": 120 }
  ]
}
```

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

输入：`profile`（领域配额、密度、口吻、是否要 why）+ 已勾选候选。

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

硬约束（`rules.py` 事后校验，不靠模型自觉）：

| 规则 | 判定 | 不过怎么办 |
|---|---|---|
| `headline` ≤ `maxHeadlineChars` | rune 计 | 回编辑重写 1 次 |
| `fact` ≤ `maxFactChars` | rune 计 | 同上 |
| `fact` 含硬信息 | 正则数字 或 时间词 | 同上，理由写"缺硬信息" |
| `why` 非空（`want_why=1`） | — | 同上 |
| `articleId` 必须在候选池内 | 集合校验 | 丢弃该条，记 `block` |
| 总字数 ≤ `totalCharsBudget` | 求和 | 按 rank 截断 |

重写最多 1 次；仍不过则保留最长一版并记 `warn`，**不阻塞流程**。

### 2.4 排版 stage（AI 服 `/v1/layout`，模板渲染非 LLM）

输出纯数据（日期、金句、按领域分组的条目、页脚声明），前端据此渲染长图。不做 AI 生图。

### 2.5 审核 stage：自动处置（AI 服 `/v1/qa` + 业务服 `rules.py`）

**职责**：事实核对 + 合规风险 + 文风，输出可定位到条目的问题，并**自己决定怎么处置**。

| 级别 | 处置（自动） | 是否阻塞发布 |
|---|---|---|
| `block`（事实错误 / 敏感 / 无来源） | **丢弃该条**，从候选池替补下一条（最多补 3 次） | 否 |
| `warn`（措辞不确定 / 数字口径模糊） | 保留，标记到 `review_issue`，图中不影响 | 否 |
| `info`（文风重复） | 保留，仅记录 | 否 |

**安全阀**：若最终条目数 < 配额的 60%（例如要 10 条只剩 5 条），则整体降级为"短版"——按剩余条数出图，标题注明"今日短版"，**不允许空缺或发旧闻**。

审核 agent 输出：

```json
{
  "issues": [
    { "itemRank": 2, "severity": "block", "kind": "fact", "message": "「40%」原文为「30%」" },
    { "itemRank": 4, "severity": "warn", "kind": "compliance", "message": "涉及未公开数据，建议改为「据官网」" }
  ]
}
```

规则：`block` 判定必须附原文片段；无依据只允许给 `warn`。

## 3. 候选池（新增，业务核心）

- 领域 agent 的产出**全部入库**（`candidate` 表），默认全选；
- 页面按领域分组展示，显示分数、`keyFact`、来源与时间；
- 勾选变化不立即重跑，点「重新成稿」从 `[pm]` 开始重跑；
- 候选池保留 24 小时内的全部候选（不只被选中的），方便换稿。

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

| 场景 | 处理 |
|---|---|
| 某源抓取失败 | 记 `source.last_error`，不影响其他源 |
| 某领域候选为空 | 配额转给其他领域，记 `warn` |
| LLM 返回非 JSON | 重试 1 次，仍失败则该 stage `failed`，整体不出图并告警 |
| 编辑重写后仍超限 | 记 `warn` 放行 |
| 审核 `block` 补位用尽 | 先判断缺额：**> 40% 且模式为 `deep`** ⇒ 触发一次返工（见下行）；否则出"短版"，标题注明 |
| 返工（REWORK） | **只重跑一站**：事实类 block 重跑 `[domain]` 换候选，措辞类 block 重跑 `[pm]`/`[editor]`。最多 1 轮，前后各写一条 `run_log`，`detail` 记 `reworkFrom / issuesResolved / delta`。仍不足 ⇒ 出短版。**不做第二轮重新抓取**（抓取失败是源的问题，重跑成本高且大概率无效） |
| 全部条目被丢弃 | 当天不出图，页面显示原因（这是唯一允许"断更"的情况） |

## 7. 留档（`run_artifact`）

每个 stage 结束时写一行 `run_artifact`：`run_id / stage / input_json / output_json / created_at`。

| stage | 留什么 | 用途 |
|---|---|---|
| crawl | 源列表、抓取条数、失败源、去重丢弃明细 | 排查"今天为什么没东西" |
| domain | 候选池全量（含分数/理由/未入选） | 事后换稿、看选题偏差 |
| pm | 配额与写作约束 | 解释"为什么只有 10 条" |
| editor | 成稿 + 重写次数与失败原因 | 改稿参考 |
| layout | 版式 JSON | 重新出图 |
| review | 问题清单 + 处置动作（丢弃了哪条、补位了哪条） | 追溯"这条为什么没了" |

> 留档是"方便后续修改"的实现方式：任何一天的结果都能回到任意一站重跑，且能看到当时的输入。

## 8. 提示词约定

**提示词不在本仓**：全部在 AI 服（`Teyvat-Guide-AISystem` 的 `prompts/*.json`），按 `scene_key + version + enabled` 版本化，规范见 [`../ai/03-Prompt工程.md`](../ai/03-Prompt工程.md)。

本仓只负责三件事：

- 决定**发什么素材**（候选列表、待检条目、原文摘录）与**字数/条数等硬参数**；
- 用 `rules.py` 做**确定性校验**（字数、含数字、`articleId` 在候选池内），不相信模型自述「已合规」；
- 把 AI 服返回的 `violations[]` 转成 `warn` 并留档。

契约层面的三条约定：

| 约定 | 说明 |
|---|---|
| 场景 key | `score.<domain>` / `compose.pm` / `compose.editor` / `qa.check` / `layout.render` |
| 输出 | 只接受 JSON，字段见 [`../ai/02-新闻Agent设计.md`](../ai/02-新闻Agent设计.md) |
| 文风禁令 | 写进 AI 服的提示词：不用"据悉/值得一提的是/赋能/闭环"，不堆形容词，不复述标题 |

## 9. 交付验收（发布闸门）

> 借鉴 MoAI 的交付报告机制（见 [`../ai/09-可借鉴模式-MoAI.md`](../ai/09-可借鉴模式-MoAI.md) §1）：**证据从存储重算、摘要即凭据、改稿即作废**。

### 9.1 与「无人工卡点」的关系（先说清，否则会打架）

产品原则是**跑完即发布，不设人工卡点**（见 `01-产品与范围`）。验收**不阻塞发布**，它做两件事：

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
