# 千问生图接口契约（qwen-image-3.0-pro）

实测结论，不是抄文档。文档和运行时不一致时以这里为准。

## 路由

图像模型**不在** OpenAI compatible-mode 上，必须走原生路径：

```
{scheme}://{netloc}/api/v1/services/aigc/multimodal-generation/generation
```

`netloc` 从 `QIANWEN_BASE_URL` 推导，只取 scheme + host，丢掉它自带的 `/compatible-mode/v1` 之类前缀。
鉴权 `Authorization: Bearer <QIANWEN_API_KEY>`。

键的位置：`C:/Users/23548/Desktop/Teyvat-Guide-AISystem/.env`（B 服务）。A 的 `.env` 里没有图片键。

## 请求体

```json
{
  "model": "qwen-image-3.0-pro",
  "input": {"messages": [{"role": "user", "content": [
      {"image": "data:image/png;base64,..."},
      {"text": "提示词"}
  ]}],
  "parameters": {"size": "1536*1024", "n": 1, "prompt_extend": false,
                 "watermark": false, "negative_prompt": "..."}
}
```

- `content` 里图片项在前、文本项在后；**图片顺序就是提示词里的「图1、图2……」**。
- `size` 用星号分隔（`1536*1024`），不是 `x`。
- `prompt_extend` 置 `false`：开了会自动改写提示词，角色描述会被它改跑偏。
- `watermark` 置 `false`，否则右下角盖字。
- 同步调用，没有异步任务查询接口；一张图 30～90 秒，超时给到 180s。

## 响应与下载

```
output.choices[0].message.content[*].image   # PNG 的临时 URL
```

**URL 24 小时过期**，所以拿到就立刻落盘，绝不把 URL 当成果往外传、往外存。

## 硬限制

| 项 | 上限 | 备注 |
|---|---|---|
| 总像素 | 4,194,304 | 即 2K；`2048*2048` 正好等于上限，可用 |
| 提示词 | 1300 token | 中文按一字约一 token 估，超了静默截断 |
| 计费 | 按张 | 与 token 无关，重复生成就是重复花钱 |

## 错误

- `DataInspectionFailed`：输出侧内容审核没过。角色图偶发，重试或换构图词，不要原样死循环重试。
- HTTP 400：多半是 `size` 格式或像素超限，body 里有 `code`/`message`，取前 300 字符打出来就够定位。
- 参考图用 base64 data URL 传，别传外链——外链拉不到时报错信息不会指向真正原因。
