# Key Project: высоконагруженный сервис на Go в Kubernetes

Сервис потоковых метрик с аналитикой (rolling average, окно 50; z-score,
порог 2), кэшированием в Redis, мониторингом Prometheus/Grafana, HPA
по CPU и нагрузочным тестом до 1000 RPS.

## Быстрый старт (Ubuntu 22.04)

```bash
bash scripts/run_all.sh          # полный цикл: ~30–50 минут
bash scripts/run_all.sh --quick  # быстрая проверка: sustained 45 с
```

Скрипт попросит пароль sudo (зачистка + apt) и дальше идёт без участия.

## Что делает run_all.sh (9 фаз)

1. **Зачистка** — helm-релизы, namespace, профиль minikube (в т.ч. от root),
   port-forward, старые результаты.
2. **Зависимости** — go, docker, kubectl, minikube, helm, ab, python-пакеты;
   GOPROXY с зеркалами.
3. **Minikube и сборка** — запуск кластера, ожидание ingress-вебхука,
   `go mod tidy` + сборка, Docker-образ FROM scratch, загрузка в кластер.
4. **Деплой** — манифесты k8s/, Redis из bitnami (fallback: локальный
   StatefulSet), Prometheus и Grafana из helm.
5. **Проверка** — healthz/ingest/analyze.
6. **Нагрузочный тест** — прогрев 200 RPS, sustained 1000 RPS по `/work`
   (wrk; каскад «Ingress → параллельные port-forward по подам» — см. «Результаты прогона»),
   инжекция аномалий; параллельно льётся /ingest и пишется таймлайн HPA.
7. **Мониторинг** — запросы к Prometheus API, 3 PNG-дашборда,
   дашборды и datasource в Grafana через API.
8. **Доказательства** — выводы kubectl/helm в results/capture/ и
   PNG-скриншоты в results/screenshots/.
9. **Отчёт** — docs/report.docx, docs/presentation.pptx,
   архив сдачи `~/key-project-go-k8s-submission.tar.gz`.

## Ручной прогон по шагам

```bash
make -n   # нет make — используйте команды из run_all.sh по фазам
```

Отдельные шаги:

```bash
bash scripts/load_test.sh                  # тест против localhost:8080
bash scripts/collect.sh                    # сбор доказательств
bash scripts/gen_screenshots.sh            # PNG из capture/*.txt
python3 tools/render_dashboards.py --prom http://localhost:9090 --out results/dashboards
python3 tools/gen_report.py .              # docs/report.docx
python3 tools/gen_presentation.py .        # docs/presentation.pptx
```

## Эндпоинты

- `GET /healthz` — живость
- `POST /ingest` — метрика `{"timestamp":0,"cpu":35.5,"rps":520}`
- `GET /analyze` — срез аналитики (кэшируется в Redis, TTL 2 с)
- `GET /inject_anomaly` — инжекция выброса на 20 событий
- `GET /work?ms=3` — имитация обработки (нагрузка для HPA)
- `GET /metrics` — Prometheus
- `/debug/pprof/` — профилирование

## Аналитика

- **Rolling average** — среднее по окну 50 событий; это прогноз на следующий шаг.
- **Z-score** — `z = (v - mean)/sigma`, аномалия при `|z| > 2`.
- **Точность** — `100% * (1 - MAPE)` по окну истории прогнозов; цель > 70%.
- **FP** — доля срабатываний на «чистом» потоке без инжекций; цель < 10%.

## Результаты последнего прогона (2026-12-05)

| Стадия | Цель | Средний RPS | Длительность |
|---|---|---|---|
| Прогрев | 200 RPS | 196.7 | 30 с |
| Sustained | 1000 RPS | 1793.7 | 120 с |
| Аномалии | 300 RPS + инжекция | 297.8 | 45 с |

- **1793.72 RPS sustained (179% цели)** — wrk, каскад «Ingress → параллельные
  port-forward по подам» (port-forward svc ведёт в один под, потолок ~880 RPS);
  ошибок нет.
- **wrk не печатает p95**: latency берётся с histogram Prometheus
  (панель latency p95): агрегат p95 на пике sustained ≈ 99 мс, /analyze ≈ 98.4 мс.
- **Точность прогноза: 77.13%** (цель > 70% — выполнено).
- **FP: 6.88%** (цель < 10% — выполнено): правило «2 из 3» внедрено в
  internal/analytics и подтверждено контрольным прогоном.
- **Инжекция аномалий:** инжектированные + фоновые срабатывания, счётчик
  simple_service_anomalies_total за окно теста — 95.
- **Дашборды**: панель latency — с данными (p95 ≈ 99 мс); панели RPS/аномалий
  за окно 1m — без накопленных точек, значения подтверждены API Prometheus
  (results/dashboards, results/capture).

## Структура

```
main.go                      HTTP-сервис, генератор, воркер аналитики
internal/analytics/          окно, z-score, MAPE, FP
internal/cache/              Redis-клиент на чистом Go (RESP)
internal/metrics/            метрики Prometheus
k8s/                         namespace, configmap, redis fallback, deployment, service, hpa, ingress
monitoring/                  values для prometheus и grafana, 3 дашборда
scripts/                     run_all.sh, load_test.sh, collect.sh, gen_screenshots.sh
tools/                       render_screenshots, render_dashboards, push_grafana, gen_report, gen_presentation
```
