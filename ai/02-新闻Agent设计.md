# 02 · 新闻 Agent 设计

> **状态**：🟡 v1（2026-12-01）—— 全部为设计，代码未实现。
> **上游文档**：业务侧流水线见 [`daily-brief/04`](../daily-brief/04-Agent流水线与契约.md)（站点顺序、候选池、留档）；本文只写 **AI 服这一侧**的入参、出参、校验与失败处置。
> **原则**：**能用规则判断的不交给模型**；**模型只说结构，不说「我已检查通过」**。

---

## 1. 四个 Agent 与业务站的映射

| AI 服接口 | 业务站（`daily-brief/04`） | 是否调模型 | 档位 |
| --- | --- | --- | --- |
| `/v1/score` | `[domain]` 领域 agent | ✅ | `score` |
| `/v1/compose` | `[pm]` + `[editor]` 两站合并 | ✅（内部两次调用） | `write` |
| `/v1/qa` | `[review]` 审核 stage | ✅ | `qa` |
| `/v1/layout` | `[layout]` 排版 stage | ❌（模板渲染，预留模型口径） | `layout` |

`[crawl]` 与 `[publish]` 完全在业务服，AI 服不参与。

---

## 2. `/v1/score` · 领域打分

**职责**：在一个领域内给文章打分排序，产出候选；**不改写标题、不写正文**。

```json
// 请求
{
  "requestId": "r-20261201-ai-1",
  "domain": "ai-infra",
  "date": "2026-12-01",
  "poolSize": 20,
  "articles": [
    { "articleId": 1001, "title": "…", "excerpt": "…（≤ 400 字）",
      "publishedAt": "2026-12-01T01:20:00Z", "source": "OpenAI Blog", "weight": 120 }
  ]
}
```

```json
// 响应 data
{
  "domain": "ai-infra",
  "candidates": [
    { "articleId": 1001, "score": 86,
      "keyFact": "上下文 1M，定价 $2/百万 token，今日生效",
      "reason": "官方一手，含规格与价格" }
  ],
  "dropped": [ { "articleId": 1004, "reason": "与 1001 同一事件" } ]
}
```

| 校验（B 侧，不通过即重试 1 次） | 规则 |
| --- | --- |
| JSON 可解析 + 过 pydantic | 必须 |
| `candidates.length ≤ poolSize` | 超出直接截断（不算失败） |
| `score ∈ [0,100]` | 越界条目丢弃 |
| `articleId` 必须在请求里 | 编造的 id 丢弃并记 `warn` |
| 同事件去重 | 同一条 `keyFact` 的近似重复只留分数最高者 |

**批量策略**：单次最多 30 条文章。源多时按 `weight` 截断到 30，避免一次请求吃满上下文。

---

## 3. `/v1/compose` · 成稿

**职责**：先定「写几条、多长、什么口吻」，再写。内部**两次调用**，对 A 只暴露一次请求。

```json
// 请求
{
  "requestId": "r-20261201-compose",
  "date": "2026-12-01",
  "profile": { "domains": { "ai-infra": 6, "hardware": 4 },
               "density": "standard", "tone": "neutral", "wantWhy": true },
  "candidates": [
    { "articleId": 1001, "domain": "ai-infra", "score": 86,
      "keyFact": "…", "reason": "…", "title": "…", "source": "OpenAI Blog" }
  ]
}
```

```json
// 响应 data（与业务站 [editor] 契约一致）
{
  "title": "12月1日 每日新闻",
  "quote": "把注意力放在能改变结果的事上",
  "items": [
    { "articleId": 1001, "rank": 1, "domain": "ai-infra",
      "headline": "…（≤ maxHeadlineChars）",
      "fact": "…（≤ maxFactChars，必须含数字或时间点）",
      "why": "…（≤ maxWhyChars）" }
  ],
  "constraints": { "maxHeadlineChars": 45, "maxFactChars": 120,
                   "maxWhyChars": 60, "totalCharsBudget": 640 },
  "rewrites": 0
}
```

### 3.1 两步拆解

| 步 | 场景 key | 产出 |
| --- | --- | --- |
| 1. PM | `compose.pm` | `{quota, style:{maxHeadlineChars, maxFactChars, maxWhyChars, mustContainNumber, tone, totalCharsBudget}}` |
| 2. 编辑 | `compose.editor` | `{title, quote, items[]}`，输入带上第 1 步的 `style` 作为硬约束 |

> 为什么拆：把「约束」显式化后，**业务服可以用同一份约束做确定性校验**（`rules.py`），不必相信模型说「我遵守了」。

### 3.2 字数不达标怎么办（边界明确）

- B **只做一次自检 + 一次重写**：把超限条目和原因回灌给模型；
- 仍超限：**原样返回**并标 `violations[]`，由 A 的 `rules.py` 决定「保留最长一版 + 记 warn」；
- **B 不做「按 rank 截断总字数」**——那是业务规则，见 `daily-brief/04` §2.3。

---

## 4. `/v1/qa` · 质检

**职责**：核对事实与合规，给出**可定位**的问题；`block` 必须附原文证据。

```json
// 请求
{
  "requestId": "r-20261201-qa",
  "items": [
    { "itemRank": 2, "headline": "…", "fact": "…",
      "evidenceCandidates": [
        { "evidenceId": "e-1001-3", "text": "…（≤ 500 字，单段落原文）" },
        { "evidenceId": "e-1001-4", "text": "…" }
      ] }
  ]
}
```

```json
// 响应 data
{
  "issues": [
    { "itemRank": 2, "severity": "block", "kind": "fact",
      "message": "「40%」原文为「30%」",
      "evidenceId": "e-1001-3", "quote": "较上季度增长 30%" },
    { "itemRank": 4, "severity": "warn", "kind": "compliance",
      "message": "涉及未公开数据，建议改为「据官网」", "evidenceId": null }
  ]
}
```

| 规则 | 说明 |
| --- | --- |
| `severity ∈ {block, warn, info}` | 其他值降级为 `info` |
| `block` 必须带 `evidenceId` + `quote` | 缺任一项的 `block` **自动降级为 `warn`**（防模型随口毙稿） |
| `evidenceId` 必须在请求的 `evidenceCandidates` 内 | 编造 id ⇒ 降级 `warn` |
| `quote` 必须逐字出现在该证据段落里 | 不逐字 ⇒ 降级 `warn` |
| 不评判文风好坏 | 文风问题只能 `info` |
| 一条最多 3 个 issue | 防输出膨胀 |

**证据以 id 引用，不复制正文**：业务服把候选段落（`evidence` 表，见 [`../daily-brief/03`](../daily-brief/03-数据模型.md)）随请求带入，AI 服只回 `evidenceId + quote`。这样 `review_issue.evidence_id` 能直接落库回指，前端可点开原文——这是「无证据不立论」从提示词落到表结构的关键一步（见 [`08`](08-可借鉴模式.md) §1）。

**取证依赖检索**：正文超长时业务服先用检索裁到「最相关段落」，见 [`04`](04-RAG与检索增强.md) §2。

---

## 5. `/v1/layout` · 排版

**职责**：把成稿转成前端可直接渲染的版式 JSON。**不调模型**（纯模板）。保留模型口径是为了将来做「自动配色/分栏建议」。

```json
// 响应 data
{
  "date": "2026-12-01",
  "header": { "title": "12月1日 每日新闻", "quote": "…" },
  "sections": [
    { "domain": "ai-infra", "label": "AI 基建",
      "items": [ { "rank": 1, "headline": "…", "fact": "…", "why": "…", "source": "OpenAI Blog" } ] }
  ],
  "footer": "内容由 AI 汇总，事实以原文为准",
  "shortVersion": false
}
```

`shortVersion=true` 时由 A 传入（条目数 < 配额 60%），B 只负责在 `header` 加标注。

---

## 6. 失败与降级（AI 服侧）

| 情况 | B 的动作 | A 看到的结果 |
| --- | --- | --- |
| 模型输出非 JSON | 内部重试 1 次（附「只输出 JSON」纠偏） | 成功，或 `50000` + `data.raw` |
| JSON 合法但 schema 不合格 | 同上，重试时带上校验错误 | 同上 |
| 上游超时 | 不重试，直接返回 | `50400`，A 决定是否整链失败 |
| 上游限流 | 指数退避 1 次 | `50300` |
| 单领域候选为空 | 正常返回 `candidates: []` | A 把配额转给其他领域（业务规则） |
| 日 token 预算耗尽 | 拒绝新请求 | `50300` + `reason=budget` |

**绝不返回「看起来正常但缺字段」的 JSON**：宁可报错，让 A 侧显式处理。

---

## 7. 并发与幂等

| 项 | 值 |
| --- | --- |
| 全局上游并发 | `Semaphore(32)`（已实现） |
| 单请求内部并发 | 1（`compose` 的两步串行，避免风格漂移） |
| 多领域打分 | A 侧并发调 `/v1/score`，每领域一次；B 不合并 |
| 幂等 | `requestId` 仅用于日志关联；**B 不做结果缓存**（缓存属 A 或二期 Redis） |
| 重试安全 | 四个接口都是纯生成、无副作用，重试安全 |

---

## 8. 明确不做

| 不做 | 原因 |
| --- | --- |
| 让模型自己判断「这条能不能发」 | 发布权在业务服，B 只给建议 |
| 在 B 侧做 block 后的候选补位 | B 不知道候选池 |
| 让 QA 顺手改写稿件 | 会掩盖问题；改稿是人工或重新 compose |
| 输出 Markdown/HTML | 只输出 JSON，渲染在前端 |
| 一次请求跑完五站 | 无法单站重跑、无法人工换稿 |
