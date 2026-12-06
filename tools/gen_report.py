#!/usr/bin/env python3
# gen_report.py — собирает отчёт docs/report.docx: титульный лист,
# архитектура, развёртывание, таблица стадий теста, скриншоты, приложения.
import glob, json, os, re, sys

try:
    import docx
    from docx.shared import Inches, Pt
except ImportError:
    sys.exit("нужен python-docx: pip3 install --user python-docx")

PROJ = sys.argv[1] if len(sys.argv) > 1 else "."
DOCS = os.path.join(PROJ, "docs")
SHOTS = os.path.join(PROJ, "results", "screenshots")
os.makedirs(DOCS, exist_ok=True)

doc = docx.Document()
st = doc.styles["Normal"]
st.font.name = "Calibri"
st.font.size = Pt(11)

def h(text, lvl=1):
    doc.add_heading(text, level=lvl)

def p(text, bold=False):
    par = doc.add_paragraph()
    run = par.add_run(text)
    run.bold = bold
    return par

def stage_table():
    rows = []
    for f in sorted(glob.glob(os.path.join(PROJ, "results", "stage_*.txt"))):
        name = os.path.basename(f)[len("stage_"):-4]
        tool = "ab"
        for line in open(f, encoding="utf-8", errors="replace"):
            if "Requests per second" in line:
                m = re.search(r":\s*([\d.]+)", line)
                rows.append((name, m.group(1) if m else "-", tool))
    if not rows:
        rows = [("нет данных", "-", "-")]
    t = doc.add_table(rows=1, cols=3)
    t.style = "Light Grid Accent 1"
    hdr = t.rows[0].cells
    for i, x in enumerate(["Стадия", "Средний RPS", "Инструмент"]):
        hdr[i].text = x
    for r in rows:
        cells = t.add_row().cells
        for i, x in enumerate(r):
            cells[i].text = str(x)

def shots_in(limit=12):
    files = sorted(glob.glob(os.path.join(SHOTS, "*.png")))[:limit]
    for f in files:
        doc.add_picture(f, width=Inches(6.1))
        doc.add_paragraph(os.path.basename(f)).alignment = 1
    return len(files)

# --- титульный лист ---
doc.add_heading("Отчёт по итоговому проекту", 0)
p("Разработка и развертывание высоконагруженного сервиса "
  "с ИИ-оптимизацией на Go в Kubernetes", bold=True)
p("Дисциплина: Высоконагруженные системы (vo_PJ)")
p("Стек: Go 1.22, Redis, Kubernetes (Minikube), Prometheus, Grafana, HPA, Ingress NGINX")

h("1. Введение", 1)
p("Цель проекта — сервис на Go для обработки потоковых метрик с аналитикой "
  "нагрузки на статистических методах, развёрнутый в Kubernetes с мониторингом, "
  "масштабированием и нагрузочным тестированием не ниже 1000 RPS. "
  "Среда выполнения: локальная ВМ Ubuntu 22.04 с Minikube (docker driver).")
p("Аналитика реализована на чистом Go: rolling average по окну 50 событий как "
  "прогноз, детекция аномалий по z-score с порогом 2. Вычисления вынесены в "
  "goroutine, обмен метриками — через channel. Кэширование среза аналитики — Redis (TTL 2 с).")

h("2. Архитектура решения", 1)
p("Компоненты: Deployment go-service (2 реплики), Redis (StatefulSet), "
  "Ingress NGINX (go-service.local), Prometheus + Grafana в namespace monitoring, "
  "HPA 2–5 реплик по CPU > 70%.")
p("Поток данных: симулятор метрик внутри сервиса и внешние клиенты (POST /ingest) "
  "-> channel -> goroutine аналитики -> Redis-снапшот; HTTP-эндпоинты /analyze, "
  "/metrics; Prometheus скрейпит поды по аннотациям; Grafana читает Prometheus.")
h("Эндпоинты", 2)
for line in [
    "GET  /healthz         — проверка живости",
    "POST /ingest          — приём метрики JSON {timestamp, cpu, rps}",
    "GET  /analyze         — срез аналитики (rolling average, z-score, точность, FP)",
    "GET  /inject_anomaly  — инжекция аномалии в синтетический поток (20 событий)",
    "GET  /work?ms=N       — имитация полезной обработки (нагрузка на CPU для HPA)",
    "GET  /metrics         — метрики Prometheus",
]:
    doc.add_paragraph(line, style="List Bullet")

h("3. Развертывание", 1)
p("Порядок: зачистка -> установка зависимостей (go, docker, minikube, helm, ab) "
  "-> minikube start (2 CPU, 4 ГБ, addons metrics-server, ingress) -> сборка "
  "бинарника и Docker-образа FROM scratch (< 1 МБ) -> загрузка образа в кластер "
  "-> kubectl apply манифестов -> Redis из bitnami/redis (fallback: локальный "
  "StatefulSet) -> Prometheus и Grafana из helm -> проверка эндпоинтов и Ingress.")
p("Все команды автоматизированы в scripts/run_all.sh (9 фаз, см. README).")

h("4. Мониторинг и нагрузочное тестирование", 1)
p("Метрики сервиса: simple_service_events_total, simple_service_anomalies_total, "
  "simple_service_ingest_total, simple_service_request_duration_seconds. "
  "Правило оповещения HighAnomalyRate: increase(...)>5 за минуту. Дашборды: RPS, "
  "latency p95, аномалии (как PNG в results/dashboards, так и в Grafana).")
p("Тест: три стадии — прогрев 200 RPS (30 с), sustained 1000 RPS "
  "(длительность из run_all.sh), стадия аномалий с инжекцией. "
  "Инструменты: ab (Apache Bench) или hey.")
h("Результаты стадий", 2)
stage_table()
h("Скриншоты", 2)
n = shots_in()
p(f"Вставлено скриншотов: {n}. Полный набор — в архиве сдачи (results/screenshots).")

h("5. Оптимизация", 1)
p("Профилирование: pprof-эндпоинты доступны на /debug/pprof/. Тюнинг Redis: "
  "eviction policy allkeys-lru и ограничение maxmemory 200 МБ заданы в "
  "манифесте/чарте. Кэш среза аналитики (TTL 2 с) снимает повторные вызовы "
  "/analyze с горячего пути вычислений.")

h("6. Заключение", 1)
p("Сервис обрабатывает поток метрик со скользящим прогнозом (окно 50), детекцией "
  "аномалий по z-score > 2, масштабируется HPA по CPU и под мониторингом "
  "Prometheus/Grafana. Возникшие сложности и решения: несовместимость "
  "atomic.Bool.Set -> Store (исправлено), ожидание готовности admission-вебхука "
  "Ingress перед применением манифестов, fallback Redis-чарта на локальный "
  "манифест, ожидание StatefulSet вместо Deployment.")

h("7. Ссылки", 1)
for s in ["Prometheus client_golang: https://github.com/prometheus/client_golang",
          "Minikube: https://minikube.sigs.k8s.io",
          "Bitnami Redis chart: https://github.com/bitnami/charts",
          "HPA: https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/"]:
    doc.add_paragraph(s, style="List Bullet")

h("8. Приложения", 1)
h("8.1. YAML-манифесты", 2)
for f in sorted(glob.glob(os.path.join(PROJ, "k8s", "*.yaml"))):
    doc.add_heading(os.path.basename(f), level=3)
    doc.add_paragraph(open(f, encoding="utf-8").read())
h("8.2. Исходный код Go", 2)
for f in ["main.go", "internal/analytics/analytics.go", "internal/cache/redis.go",
          "internal/metrics/metrics.go"]:
    fp = os.path.join(PROJ, f)
    if os.path.exists(fp):
        doc.add_heading(f, level=3)
        doc.add_paragraph(open(fp, encoding="utf-8").read())
h("8.3. Выводы команд (доказательства)", 2)
for f in sorted(glob.glob(os.path.join(PROJ, "results", "capture", "*.txt"))):
    doc.add_heading(os.path.basename(f), level=3)
    text = open(f, encoding="utf-8", errors="replace").read()
    doc.add_paragraph(text[:3000])

out = os.path.join(DOCS, "report.docx")
doc.save(out)
print(out)
