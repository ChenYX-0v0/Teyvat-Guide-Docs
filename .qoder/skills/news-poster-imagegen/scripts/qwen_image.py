"""千问原生 multimodal-generation 生图客户端（文生图 / 多图 i2i）。

图像模型不在 OpenAI compatible-mode 上，必须走原生路径；返回的是 24 小时过期的
URL，所以脚本落地即下载，绝不把 URL 当结果往外传。

用法：
    python qwen_image.py --prompt-file p.txt --refs bear.png paimon.png --out duo.png
    python qwen_image.py --prompt "一只挥手的黑白熊" --size 1024*1024 --out bear.png

--refs 的顺序就是提示词里的「图1、图2……」，所以描述角色时必须按这个顺序对齐。
"""

import argparse
import base64
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import urlsplit

# Windows 控制台默认 GBK，中文提示会糊成问号；脚本输出是给 agent 读的，强制 UTF-8。
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        _stream.reconfigure(encoding="utf-8", errors="replace")

API_PATH = "/api/v1/services/aigc/multimodal-generation/generation"
DEFAULT_MODEL = "qwen-image-3.0-pro"
MAX_PIXELS = 4_194_304  # 2K 总像素上限，超了服务端直接报错
PROMPT_WARN = 1200  # 提示词 token 上限 1300，中文按一字约一 token 估
DEFAULT_ENV = Path(r"C:/Users/23548/Desktop/Teyvat-Guide-AISystem/.env")
DEFAULT_NEG = "文字,字母,数字,水印,标志,横幅,签名,多余肢体,畸形的手,写实照片,模糊"


def load_env(path):
    """从 .env 取 QIANWEN_API_KEY / QIANWEN_BASE_URL，进程环境变量优先。"""
    kv = {}
    if path and Path(path).exists():
        for line in Path(path).read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                kv[k.strip()] = v.strip().strip('"').strip("'")
    return os.environ.get("QIANWEN_API_KEY") or kv.get("QIANWEN_API_KEY"), \
        os.environ.get("QIANWEN_BASE_URL") or kv.get("QIANWEN_BASE_URL")


def native_url(base):
    u = urlsplit(base)
    return f"{u.scheme}://{u.netloc}{API_PATH}"


def data_url(path):
    return "data:image/png;base64," + base64.b64encode(Path(path).read_bytes()).decode()


def parse_size(text):
    w, h = (int(x) for x in text.lower().replace("x", "*").split("*"))
    if w * h > MAX_PIXELS:
        raise SystemExit(f"fail: {w}*{h}={w * h} 像素超过上限 {MAX_PIXELS}（2K）")
    return f"{w}*{h}"


def gen(prompt, refs, out, size, key, base, negative, n, timeout, model):
    content = [{"image": data_url(r)} for r in refs]
    content.append({"text": prompt})
    body = {
        "model": model,
        "input": {"messages": [{"role": "user", "content": content}]},
        "parameters": {
            "size": size,
            "n": n,
            "prompt_extend": False,
            "watermark": False,
            "negative_prompt": negative,
        },
    }
    req = urllib.request.Request(
        native_url(base),
        data=json.dumps(body).encode("utf-8"),
        method="POST",
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            reply = json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:300]
        raise SystemExit(f"fail: HTTP {e.code} {detail}")

    try:
        urls = [c["image"] for c in reply["output"]["choices"][0]["message"]["content"] if "image" in c]
    except KeyError:
        raise SystemExit(f"fail: 响应结构异常 {json.dumps(reply, ensure_ascii=False)[:300]}")

    stem = Path(out)
    saved = []
    for i, u in enumerate(urls, 1):
        dst = stem if len(urls) == 1 else stem.with_name(f"{stem.stem}_{i}{stem.suffix}")
        with urllib.request.urlopen(u, timeout=120) as r:
            dst.write_bytes(r.read())
        saved.append(dst)
    return saved


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--prompt", help="提示词正文")
    g.add_argument("--prompt-file", help="提示词文件（UTF-8）")
    ap.add_argument("--refs", nargs="*", default=[], help="参考图，顺序即提示词里的图1、图2……")
    ap.add_argument("--out", required=True)
    ap.add_argument("--size", default="1024*1024")
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--negative", default=DEFAULT_NEG)
    ap.add_argument("--n", type=int, default=1)
    ap.add_argument("--env", default=str(DEFAULT_ENV))
    ap.add_argument("--timeout", type=int, default=180)
    a = ap.parse_args(argv)

    text = a.prompt if a.prompt else Path(a.prompt_file).read_text(encoding="utf-8").strip()
    if len(text) > PROMPT_WARN:
        print(f"warn: 提示词 {len(text)} 字，接近 1300 token 上限，可能被截", file=sys.stderr)
    for r in a.refs:
        if not Path(r).exists():
            raise SystemExit(f"fail: 参考图不存在 {r}")

    key, base = load_env(a.env)
    if not key or not base:
        raise SystemExit(f"fail: 没拿到 QIANWEN_API_KEY / QIANWEN_BASE_URL（{a.env}）")

    saved = gen(text, a.refs, a.out, parse_size(a.size), key, base, a.negative, a.n,
                a.timeout, a.model)
    for p in saved:
        print("ok", p, p.stat().st_size // 1024, "KB")


if __name__ == "__main__":
    main()
