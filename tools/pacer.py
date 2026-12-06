#!/usr/bin/env python3
"""pacer.py — точный пейсер paced-стадий нагрузочного теста (warmup, anomaly).

Зачем: hey из репозитория Ubuntu не ограничивает скорость (-q игнорируется),
а пейсер на curl-процессах не успевал (67 RPS вместо 200). Python-пейсер
держит заданную суммарную скорость через расписание слотов: каждый запрос
получает слот с шагом interval = 1/TARGET, воркеры дремлют до своего слота.
Латентности считаются по-настоящему, в конце печатается строка:

  PACER_RESULT avg_rps=<X> p95_ms=<X> total=<N> errors=<N>

Аргументы: BASE_URL PATH TARGET_RPS DURATION WORKERS
"""
import sys
import threading
import time
import urllib.request


def main():
    if len(sys.argv) != 6:
        print("usage: pacer.py BASE_URL PATH TARGET_RPS DURATION WORKERS", file=sys.stderr)
        return 2
    base, path = sys.argv[1], sys.argv[2]
    target, dur, workers = float(sys.argv[3]), float(sys.argv[4]), int(sys.argv[5])
    url = base.rstrip('/') + path
    interval = 1.0 / max(target, 1.0)

    counter = 0
    counter_lock = threading.Lock()
    lat = []
    lat_lock = threading.Lock()
    errors = 0
    start = time.monotonic()

    def worker():
        nonlocal counter, errors
        while True:
            with counter_lock:
                idx = counter
                counter += 1
            wake = start + idx * interval
            now = time.monotonic()
            if wake - now > 0:
                time.sleep(wake - now)
            if time.monotonic() - start >= dur:
                return
            t0 = time.monotonic()
            try:
                req = urllib.request.Request(url, headers={'Connection': 'close'})
                with urllib.request.urlopen(req, timeout=5) as resp:
                    resp.read(256)
            except Exception:
                with lat_lock:
                    errors += 1
            with lat_lock:
                lat.append((time.monotonic() - t0) * 1000.0)

    threads = [threading.Thread(target=worker, daemon=True) for _ in range(workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(dur + 10.0)
    elapsed = max(time.monotonic() - start, 0.001)
    total = len(lat) + errors
    rps = total / elapsed
    if lat:
        s = sorted(lat)
        p95 = s[min(len(s) - 1, int(0.95 * len(s)))]
        mean = sum(s) / len(s)
    else:
        p95 = mean = 0.0
    print("PACER_RESULT avg_rps=%.2f p95_ms=%.2f mean_ms=%.2f total=%d errors=%d" %
          (rps, p95, mean, total, errors))


if __name__ == '__main__':
    sys.exit(main())
