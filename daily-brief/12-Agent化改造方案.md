# 派蒙带你看世界 · Agent 化改造方案

> 状态：v1（2026-12-04，方案稿，未实施）｜ 触发：对话「答非所问 + 同问同答」，用户要求**不再预设意图，让模型自己理解并决定做什么**
> 定位：把对话链路从「意图枚举」改为「能力枚举」。本文是**实施方案**，不含代码改动；落地前需逐项确认。
> 关联：[`10-对话质量复盘`](10-对话质量复盘-20261204.md)（问题归因）、[`07 §切片6`](07-路线图与待办.md)（原定 5 项修法）、[`09-联网检索与对话流`](09-联网检索与对话流.md)（现有 A/B 链路）

---

## 0. 一页纸

| 项 | 结论 |
| --- | --- |
| 核心变化 | `route(10 个 intent) → if/elif` 改为 `agent loop(8 个 tool)` |
| 关键原则 | **枚举能力，不枚举问题**；问题无限，能力有限 |
| 混合架构 | 高频零判断操作（today/remake/runs）保留固定快通道，其余进 loop |
| 读写分离 | 读工具可自调；写工具**只出 proposal**，必须人点确认 |
| loop 放哪 | **放 A（业务服）**，B 只提供「一次带 tools 的模型调用」 |
| 工期 | Step1 抽取 0.5 天 + Step2 垂直场景 1.5 天，跑通再扩 |
| 验收 | 「游戏新闻去哪查」→ ≥5 候选、≥3 可订阅、主动问要不要加 |
| 取消 | `07` 的 6.2（新增 source_recommend 意图）由本方案替代，不再加 intent |

---

## 1. 现状与目标

### 1.1 现状链路

```
message
  → B `/v1/route`           判 10 个固定 intent 之一
  → A  if/elif              按 intent 走硬编码分支
  → B `/v1/reply(facts)`    把执行结果说成一句话（看不到本轮原句）
  → 气泡
```

### 1.2 现状的四个结构性缺陷

| # | 缺陷 | 后果 |
| --- | --- | --- |
| 1 | intent 是**问题枚举** | 第 11 类问法出现就要改 `Literal`、`INTENTS`、提示词、`if/elif`、测试五处 |
| 2 | 单 intent 无法组合动作 | 「游戏新闻去哪查」需要 查库 + 联网搜 + 验 RSS + 提议加源，任何单 intent 都装不下 |
| 3 | 执行与措辞分离 | reply 只吃 `facts`，同一 facts 必同一回答（`10 §2.1`） |
| 4 | 判不出就退 help | 「表达不满」「模棱两可」只能硬判，`10 §2.6` |

### 1.3 目标链路

```
message
  → 快通道粗筛（关键词表，0 次模型调用）
      命中 → 现有固定分支（< 2s）
      未命中 ↓
  → agent loop（最多 6 步）
      每步：B `/v1/agent/turn`（带 tools）→ 得到 tool_calls 或 content
        ├ 读工具 → A 直接执行 → 结果回灌
        └ 写工具 → 只生成 proposal → 前端确认卡 → 人点确认 → 调原写接口
  → 最终 content 进气泡 + steps 进步骤流
```

---

## 2. 混合架构：两条路的分工

| 类型 | 判定方式 | 走哪条 | 延迟目标 |
| --- | --- | --- | --- |
| 快通道 | 关键词表命中（"今天的稿""重跑""看过程""历史"） | 现有 + 固定分支 | < 2s |
| agent 通道 | 其余全部 | tool loop | < 20s |
| 澄清 | loop 首步就判"信息不足" | 返回 2 个选项 | < 3s |

**关键设计：不新增"判断走哪条"的模型调用。**

用一张关键词表做粗筛（10~15 个词），命中即快通道，剩下全部进 loop。loop 的第一步本来就是理解，不需要预判。

> 反例：如果先用一次模型调用判"该不该走 agent"，延迟直接 +1s，且引入新的不确定性。粗筛必须是纯字符串匹配。

---

## 3. 工具集（8 个 + 4 个 proposal）

### 3.1 读工具（agent 可自调，无副作用）

#### `list_sources(domain?: str)`
```json
{
  "total": 21,
  "by_domain": [{"domain": "finance", "count": 3}, {"domain": "society", "count": 4}],
  "items": [{"name": "36氪", "domain": "finance", "kind": "rss", "enabled": true, "feedUrl": "..."}]
}
```
复用 `chat.py:943-965` 的查询。`items` 上限 30，超出的只给 `total`。

#### `list_domains()`
```json
{
  "total": 6,
  "items": [{"key": "games", "name": "游戏", "summary": "新作、版本更新、商业化与社区", "quota": 1, "sourceCount": 0}]
}
```
**必须带 `sourceCount`**：这是回答「游戏栏目有源吗」的依据（现状 `games` 为 0）。

#### `search_web(query, limit=12)`
```json
{
  "answer": "150 字以内整合结论",
  "sources": [{"url": "https://...", "titleHint": "域名或路径尾段"}],
  "queries": ["模型改写的检索词"],
  "elapsedMs": 13400
}
```
复用 `/v1/search`（`09 §4`）。**单次对话最多 2 次**，超限返回 `{"error":"search_budget_exceeded"}` 让模型收尾。
注意：`sources` 只有 URL，没有标题摘要——不要假装有。

> 🔧 **2026-12-06 补充（务必先决定）**：直接复用 `/v1/search` 会**绕过 `fetch.py::_build_query`** 那套模板
> （绝对日期区间 / 「只要文章页」/ 优先覆盖事件词）。而 `13` §2.5 已查实：现有对话链路
> `chat.py:616` 与 `chat.py:906` **本来就在绕过它**，且 `ai_client.search()` 的 `max_sources` **默认只有 12**。
> 若 agent 再自带一条裸调用，同一能力就出现**三套口径**。
> **建议**：落地 Step 2 前先把 `_build_query` 提到共用位置（如 `app/search_query.py`），
> 让出稿 / 对话 / agent 三条链路都经过它——否则 agent 上线后对话侧的检索质量原封不动。


#### `probe_feed(url)`
```json
{
  "ok": true,
  "feedUrl": "https://www.ign.com/rss",
  "title": "IGN",
  "latestItemAt": "2026-12-04T02:10:00Z",
  "error": null
}
```
复用 `_find_feed_url` 的探测链，抽成**单 URL 版本**。
判定"能直接加"的唯一依据：拉得到 + 像 feed + 能解析出条目。三者缺一即为 `ok=false`。

#### `lookup_brief(date?, keyword?)`
```json
{"found": 3, "items": [{"title": "12月3日 每日新闻", "subtitle": "2026-12-03 · 8 条", "date": "2026-12-03", "itemCount": 8}]}
```

#### `today_brief()`
```json
{"hasBrief": true, "briefId": 12, "date": "2026-12-04", "items": 10, "status": "published"}
```

#### `check_news(query)`
```json
{"localHits": 0, "webHits": 12, "answer": "...", "sources": [{"url": "..."}]}
```
复用 `_check_news`。

### 3.2 写工具（**只出 proposal，绝不落库**）

| 工具 | 参数 | 产出 |
| --- | --- | --- |
| `propose_add_source` | name, feedUrl, domain | 确认卡：「新增源 IGN → 游戏，订阅地址 ...」 |
| `propose_add_domain` | name, key, focus[], quota | 确认卡：「新栏目 芯片供应链，关注 ...」 |
| `propose_crawl` | limit | 确认卡：「抓取 30 条素材，约 40 秒」 |
| `propose_generate` | domains[] | 确认卡：「按 3 个栏目出稿，约 60 秒」 |

**硬约定**

1. proposal 只写内存（第一版）或 `agent_proposal` 表（第二版），**不碰** `source` / `domain_preset` / `brief`。
2. 前端渲染确认卡，用户点「确认」后调**原有写接口**（`POST /sources`、`/crawl`、`/briefs/generate`），不走 agent。
3. 一次对话最多 3 个 proposal——防止一次塞 12 个源，人根本审不过来。
4. agent 永远不能直接执行写操作，即使它"很确定"。

---

## 4. Loop 放哪：A 侧，B 只做单次调用

### 4.1 为什么不是 B 侧

工具全部在 A（查库、探 feed、触发流水线）。loop 放 B 就要设计"B 让 A 执行工具"的回调协议：A 要暴露内网接口、加鉴权、处理超时——**多一层故障点，且 A 已有 SSE 基础设施**（`09 §3`）。

### 4.2 分工

| 侧 | 职责 |
| --- | --- |
| B | 只做「一次带 tools 的模型调用」：收 messages + tools，返回 `content` 或 `toolCalls` |
| A | 跑 loop、执行工具、管预算、收集 proposal、推 SSE |

### 4.3 B 侧实现要点

**不要用 `ReasoningChat`**。它是手写 payload（`app/llm/thinking.py:38-56`），只为拿 `reasoning_content`；agent 模式的可观测性由 tool steps 提供，不需要推理原文。

改用 `build_llm().bind_tools(schemas)`：langchain 原生支持，改动最小。

---

## 5. Loop 执行器（A 侧）

```python
async def run_agent(message, history, ctx) -> AgentResult:
    messages = [SystemMessage(AGENT_SYSTEM), *to_messages(history), HumanMessage(message)]
    steps, proposals = [], []
    budget = Budget(max_steps=6, max_tool_calls=12, deadline=now()+45s)

    for step in range(budget.max_steps):
        resp = await ai.agent_turn(messages, TOOL_SCHEMAS, timeout=remaining())

        if not resp.tool_calls:                      # 拿到最终回答
            return AgentResult(reply=resp.content, steps=steps, proposals=proposals)

        for call in resp.tool_calls:
            if not budget.take_call():               # 预算用尽
                return AgentResult(reply=summarize(steps), steps=steps, truncated=True)

            name, args = call.name, parse_json(call.arguments)
            verdict = validate(name, args)           # 见 §5.1

            if verdict.kind == "invalid":
                result = verdict.error_payload       # 回灌错误，让模型改正
            elif verdict.kind == "write":
                result = make_proposal(name, args)   # 只出 proposal
                proposals.append(result)
            else:
                result = await registry.execute(name, args, ctx)

            steps.append({seq, name, args_summary, result_summary, ms})
            yield Event("step", steps[-1])           # SSE 推前端
            messages.append(ToolMessage(call.id, json.dumps(result)))

    return AgentResult(reply=summarize(steps), steps=steps, truncated=True)
```

### 5.1 校验层（执行前四道）

| # | 检查 | 不通过的处理 |
| --- | --- | --- |
| 1 | 工具名在注册表内 | 返回 `{"error":"unknown_tool","available":[...]}`，让模型改正，**不抛 500** |
| 2 | 参数符合 schema（required / enum / 类型） | 返回校验错误详情 |
| 3 | 同 `(name, args)` 连续 2 次 | 返回 `{"error":"loop_detected"}` 并强制收尾 |
| 4 | 是写工具 | **不执行**，转 proposal |

### 5.2 预算

| 项 | 值 | 超限行为 |
| --- | --- | --- |
| max_steps | 6 | 把已有结论说出来 + 说明没做完 |
| max_tool_calls | 12 | 同上 |
| search_web 次数 | 2 | 返回预算错误，提示用已有结果 |

> 🔧 **2026-12-06 修订（依据 `13` §7）**：**2 次这个值只适合「源发现」，不适合主题盘点类任务。**
> 实测单次 `/v1/search` 内部就会跑 3~8 轮检索、自拆 15~28 条检索词，60~157s；
> 而「近一个月国内游戏行业」这种人工盘点实际需要 8~11 次外部检索调用才够覆盖。
> **建议按任务类型分档**：`source_discovery` 保持 2；`topic_survey` 放 6~10。
> 别无差别放宽——`11` 风险表里「搜索成本失控」的顾虑是对的，只是不该用全局常数来实现。
| probe_feed 次数 | 8 | 同上 |
| 总超时 | 45s | 返回已收集的结果 |
| proposal 数 | 3 | 多余的不生成，回复里说明 |

---

## 6. Agent 提示词（B 侧 `prompts/news.json` → `agent` 场景）

```
你能调用工具完成任务。规则：

1. 先判断用户要的是「查」还是「改」。
   查 → 直接调读工具。
   改 → 只能调 propose_*，绝不能假装已经改好。

2. 一次只做必要的调用。拿到足够信息就停，不要为了完整而穷举。

3. 每个结果都要用于下一步决策：搜到的 URL 拿去 probe，不要重复搜同一条。

4. 回答只基于工具返回的真实结果。
   工具没查到的，就说没查到；不许猜，不许把「可能」写成「是」。

5. 最终回答不超过 120 字。清单类内容留给前端卡片，不要塞进回答。

6. 当用户问「某主题该去哪找 / 有没有专门做 X 的网站」时，按这个顺序做：
   a. list_sources + list_domains 先看库里有没有（能省一次搜索）
   b. 库里的不够，再 search_web（一次，query 用主题词）
   c. 对搜到的高相关站点，挑最多 6 个 probe_feed
   d. 分成两组回答：「能直接加」（probe 成功）和「仅供参考」（只有站点）
   e. 最后问一句「要不要把能加的这几个加进来」，并生成 proposal

7. 用户表达不满（「你没回答我」「答非所问」）时：
   先一句话承认没答到，再问一个具体问题确认他到底要什么。
   不要输出功能清单。
```

> 第 6 条是**偏好引导，不是硬编码**。模型可以不照做，但绝大多数会。这样既保证常见场景走对，又不把路径焊死——这正是「枚举能力」相对「枚举问题」的收益。

---

## 7. 可观测性与前端

### 7.1 步骤流（替代 4 站进度条）

```
[1] 理解       用户想找游戏类信息源
[2] list_sources + list_domains    → 库里 21 个源，games 0 个
[3] search_web("游戏新闻网站")     → 12 个候选站
[4] probe_feed × 6（并发）         → 4 个可订阅，2 个仅站点
[5] 结论       4 个能直接加，2 个仅供参考
    ┌ 确认卡 ────────────────────────────┐
    │ ☑ IGN 游戏     ign.com/rss         │
    │ ☑ GameSpot     gamespot.com/rss    │
    │ ☐ 机核         仅站点，无 RSS       │
    │        [加入选中的 2 个]            │
    └────────────────────────────────────┘
```

### 7.2 数据结构

```ts
type AgentStep = {
  seq: number;
  type: "thought" | "tool";
  name?: string;
  argsSummary: string;      // "query=游戏新闻网站"
  resultSummary: string;    // "12 个候选"
  state: "running" | "done" | "error";
  ms: number;
};
```

### 7.3 是否落库

**第一版不落库**，只走 SSE。理由：loop 的 trace 语义和 `run_span`（流水线）不同，先验证有效再建表，避免建了不用。

第二版若要回放，再建 `agent_trace`，复用 `08` 的 span 思路。

---

## 8. 改动清单

### 8.1 B 侧（Teyvat-Guide-AISystem）

| # | 文件 | 改动 | 规模 |
| --- | --- | --- | --- |
| 1 | `app/schemas/agent.py`（新） | `AgentTurnRequest{messages, tools, toolChoice}` / `AgentTurnData{content, toolCalls[], usage}` | ~80 行 |
| 2 | `app/chains/agent.py`（新） | `build_llm().bind_tools()` 单次调用，返回 content 或 toolCalls | ~120 行 |
| 3 | `app/api/tasks.py` | 加 `POST /v1/agent/turn` | ~30 行 |
| 4 | `prompts/news.json` | 新增 `agent` 场景（v1） | 提示词 |

**不动** `ReasoningChat`、`/v1/route`、`/v1/reply`。route/reply 继续服务快通道。

### 8.2 A 侧（daily-brief）

| # | 文件 | 改动 | 规模 |
| --- | --- | --- | --- |
| 1 | `server/app/agent/tools.py`（新） | 8 个工具函数 + schema + 注册表 | ~350 行 |
| 2 | `server/app/agent/loop.py`（新） | 执行器、预算、校验、proposal | ~200 行 |
| 3 | `server/app/agent/prompts.py`（新） | agent system 提示词（或在 B 侧） | 小 |
| 4 | `server/app/routers/chat.py` | `_chat_once` 前加分流；SSE 加 `step` 事件 | ~80 行 |
| 5 | `server/app/ai_client.py` | 新增 `agent_turn()` | ~40 行 |
| 6 | `web/src/pages/Chat.tsx` | 渲染 steps + proposal 确认卡 | ~150 行 |
| 7 | `web/src/api/chat.ts` | 事件类型加 `step` | 小 |

### 8.3 数据

| 项 | 第一版 | 第二版 |
| --- | --- | --- |
| proposal | 内存（单进程，TTL 10 分钟） | `agent_proposal` 表 |
| trace | 只推 SSE | `agent_trace` 表 |

---

## 9. 分步实施

### Step 1：抽工具，不改调度（0.5 天）

- 把现有 `if/elif` 的执行体抽成独立函数，统一签名 `(args, ctx) -> dict`
- 写注册表 + JSON schema
- `_chat_once` 仍按 intent 分派，但改为调注册表同名函数
- **验收：现有全部测试通过，行为零变化**（这是纯重构，必须可回退）

### Step 2：源发现场景切 agent（1.5 天）

- B：`/v1/agent/turn`
- A：loop + 4 个读工具（list_sources / list_domains / search_web / probe_feed）+ 1 个 proposal
- 前端：step 流 + 确认卡
- 启用条件：问法粗筛命中「源 / 网站 / 哪里查 / 订阅 / RSS / 加个 / 有没有专门」
- **验收见 §10**

### Step 3：验证后扩到 news_check / lookup（按需）

前提：Step 2 连续 1 周没有出现"该调工具没调"或"乱调工具"。

---

## 10. 验收用例（固定测试，每项都要过）

| # | 输入 | 期望 |
| --- | --- | --- |
| 1 | 游戏新闻应该去哪些网站查 | 调 list_sources / list_domains；search_web ≥1；probe_feed ≥3；≥5 候选；≥3 标"可订阅"；末尾问要不要加 |
| 2 | 有没有专门做游戏新闻的网站 | 同 1 但**不复述上一轮**；换问法给不同角度 |
| 3 | 我想加个 IGN 的源 | 直接 probe，**不调 search_web**（已知名字，省一次搜索） |
| 4 | 现在有哪些源 | **只调 list_sources**，不调 search（省钱） |
| 5 | 游戏栏目有源吗 | list_domains + list_sources(games) → 回答"栏目在、源 0 个" |
| 6 | 帮我把这些加上 | 基于上轮 proposal 出确认卡，**不直接写库** |
| 7 | 你好 | 不调任何工具，直接回答 |
| 8 | 同一问题连问 3 次 | 工具调用次数递减（用 history，不重复搜） |
| 9 | 你没回答我的问题 | 承认没答到 + 问一个具体问题，**不输出功能清单** |
| 10 | 就那个 | 结合 history 复用实体，或给 2 个选项 |

> 用例 3、4、8 是"省钱"验收：agent 很容易过度调用，必须用测试锁住。

---

## 11. 风险与对策

| 风险 | 影响 | 对策 |
| --- | --- | --- |
| 延迟 5–15s | 用户以为卡死 | 流式推 step；快通道不走 loop |
| 搜索成本失控 | 一次对话烧 5 次检索 | search_web ≤ 2 次/对话；超限强制收尾 |
| 模型发明工具 | 500 或静默失败 | 未知工具返回可用列表，不抛错 |
| 死循环 | 一直调同一个工具 | 同 (name,args) 连续 2 次打断；max_steps=6 |
| 自己写库 | 数据被污染 | 写工具只出 proposal，物理上无写权限 |
| 编造事实 | 比"复读"更糟 | 提示词第 4 条；工具结果未覆盖的一律不允许 |
| 过度调用 | 钱和时间都浪费 | 用例 3/4/8 锁死；预算闸门 |
| 可观测性不足 | 出问题查不到 | step 流必须推 SSE，含 args/result/ms |

---

## 12. 与既有方案的关系

| 项 | 处理 |
| --- | --- |
| `07` 的 **6.2**（新增 source_recommend 意图） | **取消**。由 Step 2 替代，不再加 intent |
| `07` 的 **6.1**（reply 加 message） | **降级为可选**。快通道仍走 reply，可顺手加，但不再是前置 |
| `07` 的 **6.3**（reply 与 results 对齐） | **保留**，快通道仍需要 |
| `07` 的 **6.4**（领域两套词） | **保留**，但 agent 场景里由 `list_domains` 统一给中文名，天然规避 |
| `07` 的 **6.5**（澄清出口） | 由 loop 首步的"信息不足"自然覆盖，可延后 |
| `10 §7.3`（不照抄通用助手） | 继续有效：只给"能拉到 RSS"，不说"最好用" |

---

## 13. 明确不做

| 不做 | 原因 |
| --- | --- |
| 多 agent 协作 / 角色分工 | 一个 loop 够用，加角色只是 token 成本 |
| 长期记忆 / 向量库 | 8 句 history 够接"那个""第二条" |
| 自动发布 / 自动加源 | 写操作必须人确认，这是产品底线 |
| 上 LangGraph | 自研约 200 行 loop 足够，且和现有 SSE/trace 好接 |
| 把 intent 全删 | 快通道需要它；today/remake 等 2s 内必须响应 |
| 逐字 prompt 回放 | 沿用 `08 §8` 的结论 |
