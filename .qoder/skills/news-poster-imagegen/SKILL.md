---
name: news-poster-imagegen
description: 生成或修改「派蒙带你看世界」每日新闻长图海报，并复用千问 qwen-image-3.0-pro 原生 multimodal-generation 接口出图。Use when 生图、出海报、每日新闻长图、黑白熊/派蒙立绘、海报素材、AI 出图、qwen-image、通义万相、图生图参考图、角色形象漂移、CJK 折行/禁则/豆腐块、纸纹理、海报版式配色, or when changing poster copy, mascot assets, card layout, fonts, or image size.
---

# 每日新闻海报生图

## Overview

分工口径，实测得出，不要反过来：

- **AI 只出图形**：纸纹理、吉祥物立绘、地球这类**不含任何文字**的素材。
- **程序出文字与版式**：卡片几何、编号、标题、事实句、日期、配色。

生图模型在彩色渐变底上渲染大字号必崩、编号必错乱，所以文字一旦交给 AI 就等着返工。成品长图
1080 宽、15 条约 6718 高，全部文字由 `compose_poster.py` 画。

## 两条命令

解释器固定用 A 的 venv（里面有 Pillow；B 的 venv 没有）：

```bash
PY=C:/Users/23548/Desktop/daily-brief/server/.venv/Scripts/python.exe
# 这个 skill 在两个仓各有一份，内容一致，用哪份都行
SK=C:/Users/23548/Desktop/teyvat-docs/.qoder/skills/news-poster-imagegen

# 1) 合成成品长图（不花钱，改了文案/版式只跑这条）
$PY "$SK/scripts/compose_poster.py" --items items.json --date 12月6日 --out POSTER.png

# 2) 出素材（按张计费，只在形象或构图要变时跑）
$PY "$SK/scripts/qwen_image.py" --prompt-file p.txt \
    --refs "$SK/assets/mascot_i2i.png" "$SK/assets/paimon_ref_card.png" \
    --out duo_wave.png --size 1536*1024
```

`items.json` 是数组，每项 `{"headline": "...", "fact": "..."}`，顺序即卡片编号顺序。

## 五条纪律

1. **角色必须带参考图**。只写文字描述一定漂——派蒙曾经因为没有参考图被画成金发蓝袍的原创小孩。
   `--refs` 的顺序就是提示词里的「图1、图2……」，描述要按这个顺序对齐。
2. **拿到 URL 立即下载**。响应里的图片 URL 24 小时过期，只把本地路径当成果。
3. **改一张只重跑那一张**。头图和页脚是两次独立生成，一起重出等于多花一倍钱，还会让没动的那张漂移。
4. **提示词里必须写「画面没有任何文字、字母、数字、标志」**，并且 `prompt_extend=false`、
   `watermark=false`。文字由程序画。
5. **出图后人眼验收再替换 `assets/`**。抠图、比例、形象一致性这三项看过了才算数。

## 出图后必查

- 数字没被拆行：`4.0%`、`15.2万人`、`10-Q`、`12月6日` 都必须在同一行内。
- 中文标点没落在行首（`，。、` 开头即为错）。
- 标题末两行没有一字孤尾。
- 角色形象和设计稿一致，尤其发色、头饰、披风内衬。
- 白底抠图干净，且角色自身的白色部分没被抠穿。
- 总高、条数、日期这三项对得上。

看局部用切片，不要整张 6718px 的图直接读进上下文：

```bash
$PY -c "from PIL import Image; im=Image.open('POSTER.png'); im.crop((0,0,1080,640)).save('h.png'); im.crop((0,im.height-560,1080,im.height)).save('f.png')"
```

## 环境

- 千问键在 B 的 `.env`：`QIANWEN_API_KEY`、`QIANWEN_BASE_URL`（脚本自己推导原生路径，兼容模式上没有图像模型）。
- 字体依赖系统里的 Noto Serif SC VF + Noto Sans SC，缺了脚本直接报错退出。
- 图像模型**不在** OpenAI 兼容模式上，走原生 `multimodal-generation/generation`，同步调用，30～90 秒一张。
- 硬限制：总像素 ≤ 4,194,304（`2048*2048` 正好卡边界），提示词 1300 token，按张计费。

## Resources

- `scripts/qwen_image.py` — 通用生图客户端：文生图 / 多图 i2i，参数守卫 + 立即下载。
- `scripts/compose_poster.py` — 参考实现合成器：卡片几何、CJK 折行禁则、白底泛洪抠图。
- `references/qwen-image-api.md` — 接口契约、请求体、限制、错误码。改调用方式前读它。
- `references/character-assets.md` — 角色设定词、素材清单、提示词四段式、换素材流程。动形象前读它。
- `references/typography.md` — 字体坑、折行四条规则、版式常量表、配色、长度调节。动版式前读它。
- `assets/` — 参考图（熊、派蒙）、已验收的素材（挥手、看地球）、纸纹理。
