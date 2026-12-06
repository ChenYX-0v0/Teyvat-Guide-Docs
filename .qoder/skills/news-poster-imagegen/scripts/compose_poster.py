"""「每日新闻」长图合成：AI 只出图形，文字与版式全部由程序画。

分工口径（实测得出）：
    AI  —— 纸纹理、吉祥物立绘等不含任何文字的图形
    程序 —— 卡片几何、编号、标题、事实句、日期
文字交给程序，是因为生图模型在彩色渐变底上渲染大字号必崩、编号必错乱。

用法：
    python compose_poster.py --items items.json --date 12月6日 --out POSTER.png

items.json 是数组，每项至少要有 headline 和 fact 两个字段。
"""

import argparse
import json
import re
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

# Windows 控制台默认 GBK，中文报错会糊成问号；脚本输出是给 agent 读的，强制 UTF-8。
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

W = 1080
MARGIN = 56
CARD_PAD = 34
GAP = 26
HEADER_H = 560
FOOTER_H = 470
INDENT = 86  # 编号栏宽度，正文一律从这条竖线右侧起排
LH_TITLE = 58
LH_FACT = 42

# 微软雅黑是系统 UI 字体，海报感弱。思源宋体 Heavy 那个 ttf 缺全部中文标点（实测出豆腐块），
# 所以标题用 Noto Serif SC 可变字体拉 wght=800，正文用 Noto Sans SC。
FONTS = {
    "title": "C:/Windows/Fonts/NotoSerifSC-VF.ttf",
    "text": "C:/Windows/Fonts/Noto Sans SC (TrueType).otf",
    "bold": "C:/Windows/Fonts/Noto Sans SC Bold (TrueType).otf",
}

INK = (18, 18, 18)
BODY = (74, 74, 72)
PAPER = (246, 246, 244)
CARD_A = (255, 255, 255)
HAIR = (222, 222, 218)
ACCENT = (200, 36, 36)  # 全图唯一强调色，结构本身保持黑白


def check_fonts():
    missing = [p for p in FONTS.values() if not Path(p).exists()]
    if missing:
        raise SystemExit("fail: 缺字体 " + "、".join(missing) + "（不要用微软雅黑/思源 Heavy ttf，见 references/typography.md）")


def font(key, size, weight=None):
    f = ImageFont.truetype(FONTS[key], size)
    if weight is not None:
        f.set_variation_by_axes([weight])
    return f


def _width(text, f):
    box = f.getbbox(text)
    return box[2] - box[0]


def fit_font(text, key, size, max_w, min_size=18):
    """缩到放得下为止：header 的黑白硬边界上，任何一行都不许越界。"""
    while size > min_size and _width(text, font(key, size)) > max_w:
        size -= 2
    return font(key, size)


_NO_HEAD = "，。、；：？！）】》”’,.;:!?)"
_NO_TAIL = "（【《“‘「『(["
_DATE_RE = r"(?:[0-9]+[年月日时])+"


def _tokens(text):
    """数字串和日期时间当一个整体，绝不拆行。"""
    return re.findall(_DATE_RE + r"|[A-Za-z0-9.%\-+:/,]+|\s+|.", text)


def _atoms(text):
    return re.findall(_DATE_RE + r"|[A-Za-z0-9.%\-+:/,]+|.", text)


def wrap(text, f, max_w, min_tail=0):
    """折行：ASCII 词不拆，行首不落中文标点，末两行做视觉配平。"""
    raw, cur = [], ""
    for tk in _tokens(text):
        if cur and _width(cur + tk, f) > max_w and not tk.isspace():
            raw.append(cur)
            cur = tk.lstrip()
        else:
            cur += tk
    if cur.strip():
        raw.append(cur.strip())

    fixed = []
    for line in raw:
        if fixed:
            while line and line[0] in _NO_HEAD:
                line, fixed[-1] = line[1:], fixed[-1] + line[0]
        fixed.append(line)
    fixed = [l for l in fixed if l] or [""]

    if min_tail and len(fixed) > 1:
        head, tail = fixed[-2], fixed[-1]
        while True:
            too_short = _width(tail, f) < min_tail
            unbalanced = _width(head, f) - _width(tail, f) > f.size * 2
            if not (too_short or unbalanced):
                break
            a = _atoms(head)
            if len(a) < 2 or a[-1] in _NO_HEAD or a[-2] in _NO_TAIL:
                break
            nxt_head, nxt_tail = "".join(a[:-1]), a[-1] + tail
            if _width(nxt_tail, f) > max_w:
                break
            head, tail = nxt_head, nxt_tail
            while tail[0] in _NO_HEAD and len(_atoms(head)) > 1:
                a = _atoms(head)
                head, tail = "".join(a[:-1]), a[-1] + tail
        fixed[-2], fixed[-1] = head, tail
    return fixed


def cutout_mascot(path, target_h):
    """把纯白底抠成透明，再按内容包围盒裁紧。"""
    im = Image.open(path).convert("RGBA")
    px = im.load()
    w, h = im.size
    # 从四边泛洪，只去掉与边框连通的白，避免把角色自己的白色部分抠穿
    seen, stack = set(), []
    for x in range(w):
        stack += [(x, 0), (x, h - 1)]
    for y in range(h):
        stack += [(0, y), (w - 1, y)]
    while stack:
        x, y = stack.pop()
        if (x, y) in seen or not (0 <= x < w and 0 <= y < h):
            continue
        r, g, b, a = px[x, y]
        if min(r, g, b) < 232:
            continue
        seen.add((x, y))
        stack += [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
    for x, y in seen:
        px[x, y] = (0, 0, 0, 0)
    bbox = im.getbbox()
    im = im.crop(bbox) if bbox else im
    return im.resize((int(im.width * target_h / im.height), target_h), Image.LANCZOS)


def _card_h(tl, fl):
    return CARD_PAD * 2 + len(tl) * LH_TITLE + 12 + len(fl) * LH_FACT + 6


def load_assets(d):
    d = Path(d)
    return {
        "paper": Image.open(d / "paper_bg.jpg").convert("RGB"),
        "duo": cutout_mascot(d / "duo_wave.png", 362),
        "globe": cutout_mascot(d / "duo_globe.png", 300),
    }


def build(items, date, assets, out, brand="派蒙带你看世界"):
    f_title = font("title", 42, 800)
    f_fact = font("text", 30)
    f_sub = font("text", 28)
    f_no = font("bold", 46)
    text_w = W - MARGIN * 2 - CARD_PAD * 2 - INDENT
    fact_w = int(text_w * 0.84)  # 29 字一行的报纸栏宽在手机上是灾难，收到 22 字
    black_w = int(W * 0.44)

    blocks = []
    for i, it in enumerate(items, 1):
        tl = wrap(it["headline"], f_title, text_w, f_title.size * 4)
        fl = wrap(it["fact"], f_fact, fact_w)
        blocks.append((i, tl, fl, _card_h(tl, fl)))

    total = HEADER_H + sum(b[3] + GAP for b in blocks) + FOOTER_H
    canvas = Image.new("RGB", (W, total), PAPER)

    paper = assets["paper"].resize((W, total), Image.LANCZOS)
    canvas.paste(paper, (0, 0))
    canvas = Image.blend(canvas.convert("RGB"), paper.convert("RGB"), 0.55)

    d = ImageDraw.Draw(canvas)

    # ---------- 头部：左侧黑块报名，右侧两个角色向观众打招呼 ----------
    d.rectangle([0, 0, black_w, HEADER_H], fill=(14, 14, 14))
    for i in range(30):
        c = int(14 + (246 - 14) * (i / 29) ** 1.5)
        d.rectangle([black_w + i, 0, black_w + i + 1, HEADER_H], fill=(c, c, c))

    duo = assets["duo"]
    canvas.paste(duo, (W - duo.width - 16, HEADER_H - duo.height - 14), duo)

    safe_w = black_w - MARGIN - 16
    d.text((MARGIN, 64), brand, font=fit_font(brand, "title", 56, safe_w, min_size=36),
           fill=(252, 252, 250))
    d.rectangle([MARGIN, 150, MARGIN + 64, 155], fill=ACCENT)
    d.text((MARGIN, 240), f"{date} · {len(items)} 条", font=f_sub, fill=(204, 204, 200))
    meta = "AI 检索改写 · 程序排版"
    d.text((MARGIN, 292), meta, font=fit_font(meta, "text", 24, safe_w), fill=(160, 160, 156))

    # ---------- 卡片 ----------
    y = HEADER_H + 8
    for no, tl, fl, ch in blocks:
        x0, x1 = MARGIN, W - MARGIN
        shadow = Image.new("RGBA", (W, total), (0, 0, 0, 0))
        sd = ImageDraw.Draw(shadow)
        sd.rounded_rectangle([x0 + 4, y + 8, x1 + 4, y + ch + 10], 22, fill=(0, 0, 0, 60))
        shadow = shadow.filter(ImageFilter.GaussianBlur(9))
        canvas.paste(Image.composite(shadow, canvas.convert("RGBA"), shadow).convert("RGB"), (0, 0))
        d = ImageDraw.Draw(canvas)

        d.rounded_rectangle([x0, y, x1, y + ch], 22, fill=CARD_A, outline=HAIR, width=2)
        d.rectangle([x0, y + 14, x0 + 10, y + ch - 14], fill=(20, 20, 20))

        d.text((x0 + 22, y + CARD_PAD - 4), f"{no:02d}", font=f_no, fill=ACCENT)

        ty = y + CARD_PAD
        for line in tl:
            d.text((x0 + INDENT, ty), line, font=f_title, fill=INK)
            ty += LH_TITLE
        ty += 8
        for line in fl:
            d.text((x0 + INDENT, ty), line, font=f_fact, fill=BODY)
            ty += LH_FACT
        y += ch + GAP

    # ---------- 页脚：两个角色低头观察地球 ----------
    d.line([(MARGIN, y + 16), (W - MARGIN, y + 16)], fill=HAIR, width=2)
    globe = assets["globe"]
    canvas.paste(globe, ((W - globe.width) // 2, y + 44), globe)
    d = ImageDraw.Draw(canvas)
    d.text((W // 2, y + 372), f"{brand} · 每天 8:00 更新", font=font("bold", 30),
           fill=INK, anchor="mm")
    d.text((W // 2, y + 418), "来源见每条候选原文 · 数字与口径以原文为准", font=font("text", 24),
           fill=(150, 150, 146), anchor="mm")

    canvas.save(out)
    print("saved", out, canvas.size)
    return canvas.size


def main(argv=None):
    here = Path(__file__).resolve().parent
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--items", required=True, help="JSON 数组，每项含 headline 与 fact")
    ap.add_argument("--date", required=True, help="报名下方那行日期，如 12月6日")
    ap.add_argument("--out", required=True)
    ap.add_argument("--assets-dir", default=str(here.parent / "assets"))
    ap.add_argument("--brand", default="派蒙带你看世界")
    a = ap.parse_args(argv)

    check_fonts()
    items = json.loads(Path(a.items).read_text(encoding="utf-8"))
    if not items:
        raise SystemExit("fail: items 是空的")
    miss = [k for k in ("headline", "fact") if k not in items[0]]
    if miss:
        raise SystemExit(f"fail: items 缺字段 {miss}，需要 headline/fact")
    build(items, a.date, load_assets(a.assets_dir), a.out, a.brand)


if __name__ == "__main__":
    main()
