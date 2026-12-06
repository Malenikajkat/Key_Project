#!/usr/bin/env python3
# render_screenshots.py — превращает текстовый вывод команды в PNG
# «скриншот терминала»: тёмное окно, моноширинный шрифт, перенос строк.
# Использование: render_screenshots.py input.txt output.png
import sys, os

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    sys.exit("нужен pillow: pip3 install --user pillow")

FONT_CANDIDATES = [
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/ubuntu-mono/UbuntuMono-R.ttf",
]

def load_font(size):
    for p in FONT_CANDIDATES:
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()

def main(src, dst):
    with open(src, encoding="utf-8", errors="replace") as f:
        text = f.read()
    title = os.path.basename(src)
    fs = 15
    font, small = load_font(fs), load_font(fs - 2)
    cols = 100
    lines = []
    for raw in text.splitlines()[:400]:
        while len(raw) > cols:
            lines.append(raw[:cols])
            raw = raw[cols:]
        lines.append(raw)
    lh = fs + 6
    pad = 24
    bar = 34
    w = cols * fs // 2 + 2 * pad
    h = bar + 2 * pad + lh * max(len(lines), 3)
    img = Image.new("RGB", (w, h), (24, 26, 37))
    d = ImageDraw.Draw(img)
    d.rectangle([0, 0, w, bar], fill=(49, 52, 71))
    r = 7
    for i, col in enumerate(["#ff5f56", "#ffbd2e", "#27c93f"]):
        cx = pad + 10 + i * 22
        d.ellipse([cx, bar // 2 - r, cx + 2 * r, bar // 2 + r], fill=col)
    d.text((pad + 80, (bar - fs) // 2), f"терминал — {title}", font=small, fill=(160, 165, 190))
    y = bar + pad
    for ln in lines:
        d.text((pad, y), ln, font=font, fill=(225, 228, 240))
        y += lh
    img.save(dst)
    print(dst)

if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("использование: render_screenshots.py input.txt output.png")
    main(sys.argv[1], sys.argv[2])
