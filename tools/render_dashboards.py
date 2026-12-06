#!/usr/bin/env python3
# render_dashboards.py — запрашивает Prometheus API и рисует 3 дашборда
# в PNG: RPS, p95 latency, аномалии в минуту. Только PIL, без matplotlib.
# Использование: render_dashboards.py --prom http://localhost:9090 --out DIR
import argparse, json, math, os, time, urllib.parse, urllib.request

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    raise SystemExit("нужен pillow: pip3 install --user pillow")

FONT_CANDIDATES = [
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
]
def load_font(size):
    for p in FONT_CANDIDATES:
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()

def query_range(prom, expr, minutes):
    end = int(time.time())
    start = end - minutes * 60
    params = urllib.parse.urlencode({
        "query": expr, "start": start, "end": end, "step": "15s"})
    url = f"{prom}/api/v1/query_range?{params}"
    try:
        with urllib.request.urlopen(url, timeout=15) as r:
            data = json.loads(r.read().decode())
    except Exception as e:
        print(f"  запрос не удался ({e}) — пустой график")
        return []
    series = []
    for res in data.get("data", {}).get("result", []):
        pts = [(float(t), float(v)) for t, v in res.get("values", [])]
        label = res.get("metric", {}).get("instance", res.get("metric", {}).get("endpoint", ""))
        series.append({"label": label or "series", "points": pts})
    return series

def draw_chart(title, subtitle, series, path, width=1280, height=560):
    img = Image.new("RGB", (width, height), (255, 255, 255))
    d = ImageDraw.Draw(img)
    f_title, f_axis, f_leg = load_font(26), load_font(16), load_font(16)
    d.text((30, 20), title, font=f_title, fill=(30, 30, 40))
    d.text((30, 56), subtitle, font=f_axis, fill=(110, 110, 130))
    ml, mr, mt, mb = 70, 30, 100, 60
    gw, gh = width - ml - mr, height - mt - mb
    d.rectangle([ml, mt, ml + gw, mt + gh], outline=(180, 180, 200))
    for i in range(1, 5):
        y = mt + gh * i // 5
        d.line([ml, y, ml + gw, y], fill=(235, 235, 245))
    if not series:
        d.text((ml + gw // 2 - 90, mt + gh // 2), "нет данных", font=f_axis, fill=(150, 150, 170))
        img.save(path); print(path); return
    all_pts = [p for s in series for p in s["points"]]
    vmax = max((v for _, v in all_pts), default=1.0)
    vmin = min((v for _, v in all_pts), default=0.0)
    if vmax == vmin: vmax = vmin + 1.0
    pad = (vmax - vmin) * 0.08
    vmin, vmax = vmin - pad, vmax + pad
    for i in range(6):
        val = vmin + (vmax - vmin) * i / 5
        y = mt + gh - gh * i / 5
        d.text((8, y - 8), f"{val:.1f}", font=f_axis, fill=(120, 120, 140))
    colors = [(31, 119, 180), (255, 127, 14), (44, 160, 44), (214, 39, 40), (148, 103, 189)]
    for k, s in enumerate(series):
        if len(s["points"]) < 2:
            continue
        t0, t1 = s["points"][0][0], s["points"][-1][0]
        if t1 == t0: continue
        color = colors[k % len(colors)]
        prev = None
        for t, v in s["points"]:
            x = ml + gw * (t - t0) / (t1 - t0)
            y = mt + gh - gh * (v - vmin) / (vmax - vmin)
            if prev: d.line([prev[0], prev[1], x, y], fill=color, width=2)
            prev = (x, y)
        d.rectangle([ml + gw - 10, mt + 14 + k * 20, ml + gw, mt + 24 + k * 20], fill=color)
        d.text((ml + gw - 220, mt + 10 + k * 20), s["label"][:30], font=f_leg, fill=(60, 60, 80))
    img.save(path)
    print(path)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--prom", default="http://localhost:9090")
    ap.add_argument("--out", required=True)
    ap.add_argument("--minutes", type=int, default=15)
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    mins = args.minutes
    draw_chart(
        "RPS (requests per second)",
        "sum(rate(simple_service_request_duration_seconds_count[1m]))",
        query_range(args.prom,
            "sum by (endpoint) (rate(simple_service_request_duration_seconds_count[1m]))", mins),
        os.path.join(args.out, "dashboard_rps.png"))
    draw_chart(
        "Latency p95 (seconds)",
        "histogram_quantile(0.95, ...)",
        query_range(args.prom,
            "histogram_quantile(0.95, sum by (le, endpoint) (rate(simple_service_request_duration_seconds_bucket[5m])))", mins),
        os.path.join(args.out, "dashboard_latency_p95.png"))
    draw_chart(
        "Аномалий в минуту (z-score > 2)",
        "increase(simple_service_anomalies_total[1m])",
        query_range(args.prom, "increase(simple_service_anomalies_total[1m])", mins),
        os.path.join(args.out, "dashboard_anomalies.png"))

if __name__ == "__main__":
    main()
