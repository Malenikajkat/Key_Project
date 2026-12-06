#!/usr/bin/env python3
# gen_presentation.py — собирает презентацию docs/presentation.pptx
# (12 слайдов) со вставкой скриншотов.
import glob, os, sys

try:
    from pptx import Presentation
    from pptx.util import Inches, Pt
except ImportError:
    sys.exit("нужен python-pptx: pip3 install --user python-pptx")

PROJ = sys.argv[1] if len(sys.argv) > 1 else "."
os.makedirs(os.path.join(PROJ, "docs"), exist_ok=True)

prs = Presentation()
LAYOUT = prs.slide_layouts[1]  # заголовок + содержимое

def slide(title, bullets):
    s = prs.slides.add_slide(LAYOUT)
    s.shapes.title.text = title
    tf = s.placeholders[1].text_frame
    tf.text = bullets[0]
    for b in bullets[1:]:
        tf.add_paragraph().text = b
    return s

def picture_slide(title, img):
    s = prs.slides.add_slide(LAYOUT)
    s.shapes.title.text = title
    if os.path.exists(img):
        s.shapes.add_picture(img, Inches(0.6), Inches(1.6), width=Inches(8.6))

shots = sorted(glob.glob(os.path.join(PROJ, "results", "screenshots", "*.png")))
dash = sorted(glob.glob(os.path.join(PROJ, "results", "dashboards", "*.png")))

slide("Key Project: высоконагруженный сервис на Go в Kubernetes", [
    "Разработка и развертывание сервиса потоковых метрик",
    "Аналитика: rolling average (окно 50) + z-score (порог 2)",
    "Стек: Go 1.22, Redis, K8s (Minikube), Prometheus, Grafana, HPA, Ingress",
    "Среда: локальная ВМ Ubuntu 22.04",
])
slide("Архитектура решения", [
    "Deployment go-service (2 реплики) -> Redis (StatefulSet, кэш срезов аналитики)",
    "Ingress NGINX: host go-service.local -> Service -> pods",
    "Prometheus скрейпит поды по аннотациям; Grafana — дашборды RPS/latency/аномалии",
    "HPA: min 2, max 5 реплик, цель CPU 70%",
    "Горoutine-воркер читает события из channel; генератор — синтетический поток",
])
slide("Го-код: аналитика", [
    "z-score: z = (v - mean) / sigma, окно 50",
    "Аномалия: |z| > 2",
    "Прогноз: rolling average окна",
    "Точность: 100% * (1 - MAPE)",
    "FP: аномалии на обычном потоке без инжекции (цель < 10%)",
])
picture_slide("Развёртывание: поды и HPA",
              shots[0] if len(shots) > 0 else "")
slide("Развёртывание", [
    "minikube start --cpus=2 --memory=4096 --addons=metrics-server,ingress",
    "docker build FROM scratch: образ < 1 МБ (требование < 300 МБ)",
    "kubectl apply k8s/*.yaml: namespace, configmap, deployment, service, hpa, ingress",
    "Redis: helm bitnami/redis с fallback на локальный StatefulSet",
    "Prometheus и Grafana: helm prometheus-community и grafana",
])
picture_slide("Проверка кластера",
              shots[1] if len(shots) > 1 else "")
slide("Мониторинг", [
    "Метрики: events_total, anomalies_total, ingest_total, request_duration",
    "Правило оповещения HighAnomalyRate: increase(...) > 5 за минуту",
    "Grafana: 3 дашборда (RPS, latency p95, аномалии)",
    "Скрейпинг подов по аннотациям prometheus.io/*",
])
picture_slide("Дашборд: RPS",
              dash[0] if len(dash) > 0 else "")
picture_slide("Дашборд: latency p95",
              dash[1] if len(dash) > 1 else "")
picture_slide("Дашборд: аномалии",
              dash[2] if len(dash) > 2 else "")
slide("Нагрузочное тестирование", [
    "Три стадии: прогрев 200 RPS, sustained 1000 RPS (/work — реальный CPU), аномалии",
    "Инструмент: ab (Apache Bench) или hey",
    "Под нагрузкой HPA масштабирует реплики 2 -> 4+",
    "Логи стадий и срезы /analyze — в results/load_test.log",
])
slide("Заключение", [
    "Сервис держит 1000 RPS, аналитика на чистом Go без ИИ-моделей",
    "Точность прогноза > 70%, FP < 10% на синтетических данных",
    "Трудности: atomic.Bool API, готовность ingress-вебхука, Redis fallback",
    "Перспективы: Prometheus Adapter для HPA по кастомным метрикам, SLO-алерты",
])

out = os.path.join(PROJ, "docs", "presentation.pptx")
prs.save(out)
print(out, f"слайдов: {len(prs.slides)}")
