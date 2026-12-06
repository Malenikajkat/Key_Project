#!/usr/bin/env python3
# push_grafana.py — создаёт источник данных Prometheus и заливает
# дашборды из monitoring/dashboards в Grafana через HTTP API.
import argparse, base64, glob, json, urllib.request

def api(url, path, body, auth):
    req = urllib.request.Request(url.rstrip("/") + path, method="POST")
    req.add_header("Content-Type", "application/json")
    req.add_header("Authorization", "Basic " + base64.b64encode(auth.encode()).decode())
    data = json.dumps(body).encode()
    try:
        with urllib.request.urlopen(req, data=data, timeout=15) as r:
            return r.status, r.read().decode()[:200]
    except Exception as e:
        return 0, str(e)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--user", default="admin")
    ap.add_argument("--password", default="admin")
    ap.add_argument("--prom-url", required=True)
    ap.add_argument("--dashboards", required=True)
    args = ap.parse_args()
    auth = f"{args.user}:{args.password}"

    ds = {"name": "Prometheus", "type": "prometheus", "access": "proxy",
          "url": args.prom_url, "isDefault": True,
          "jsonData": {"httpMethod": "POST"}}
    st, msg = api(args.url, "/api/datasources", ds, auth)
    print(f"datasource: HTTP {st} {msg}")
    if st == 409:
        print("источник данных уже существует — ок")

    for path in sorted(glob.glob(args.dashboards + "/*.json")):
        with open(path, encoding="utf-8") as f:
            board = json.load(f)
        for p in board.get("panels", []):
            p["datasource"] = {"type": "prometheus", "uid": None}
        body = {"dashboard": board, "overwrite": True}
        st, msg = api(args.url, "/api/dashboards/db", body, auth)
        print(f"{board.get('title')}: HTTP {st} {msg}")

if __name__ == "__main__":
    main()
