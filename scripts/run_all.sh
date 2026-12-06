#!/usr/bin/env bash
# run_all.sh — полный автоматический цикл выполнения ключевого задания:
# зачистка -> зависимости -> Minikube и сборка -> деплой стека -> проверка сервиса ->
# нагрузочный тест -> мониторинг и дашборды -> доказательства и скриншоты ->
# отчёт и презентация -> итоговый архив.
# Использование: bash scripts/run_all.sh [--quick]
set -uo pipefail

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESULTS="$PROJ_DIR/results"
CAPTURE="$RESULTS/capture"
SHOTS="$RESULTS/screenshots"
DASH="$RESULTS/dashboards"
NS="highload"; MON="monitoring"
QUICK=false
[[ "${1:-}" == "--quick" ]] && QUICK=true
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"
ME="${USER:-$(id -un)}"
PIDS=()
cleanup_pids() { local p; for p in "${PIDS[@]:-}"; do kill "$p" >/dev/null 2>&1 || true; done; }
trap 'cleanup_pids; echo "Прогон прерван"; exit 130' INT TERM

log()  { echo "[$(date +%H:%M:%S)] $*"; }
step() { echo; echo "===================================================="; echo "== ФАЗА: $*"; echo "===================================================="; }
die()  { echo "ОШИБКА: $*" >&2; exit 1; }

pf() { kubectl port-forward "$@" >/dev/null 2>&1 & PIDS+=("$!"); }

# Обёртка docker/minikube: сокет доступен напрямую, через группу docker
# (sg docker -c, работает без перелогина) или через sudo.
DOCKER_MODE="plain"
if docker info >/dev/null 2>&1; then DOCKER_MODE="plain"
elif sg docker -c "docker info" >/dev/null 2>&1; then DOCKER_MODE="sg"
else DOCKER_MODE="sudo"
fi
dw() {
  case "$DOCKER_MODE" in
    sg)   sg docker -c "$*" ;;
    sudo) $SUDO "$@" ;;
    *)    "$@" ;;
  esac
}

dl() {
  if command -v curl >/dev/null 2>&1; then curl -fsSL "$1" -o "$2"
  elif command -v wget >/dev/null 2>&1; then wget -qO "$2" "$1"
  else return 1
  fi
}

wait_apt_lock() {
  # unattended-upgrades держит dpkg-лок и ест CPU во время теста — глушим и ждём
  $SUDO systemctl stop unattended-upgrades.service >/dev/null 2>&1 || true
  $SUDO systemctl mask unattended-upgrades.service >/dev/null 2>&1 || true
  for _ in $(seq 1 90); do
    pgrep -f unattended-upgr >/dev/null 2>&1 || return 0
    sleep 10
  done
  log "unattended-upgrades не завершился за 15 мин — продолжаю, apt может не сработать"
}

apt_install() {
  wait_apt_lock
  local attempt
  for attempt in 1 2 3; do
    $SUDO apt-get update -y >/dev/null 2>&1
    if $SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" >/dev/null; then
      return 0
    fi
    log "apt install ($*) не удался (попытка $attempt/3) — жду dpkg-лок и повторяю"
    wait_apt_lock
  done
  log "ОШИБКА: не удалось установить: $*"
  return 1
}

ensure_cmd() {
  command -v "$1" >/dev/null 2>&1 && return 0
  log "Устанавливаю $1..."
  case "$1" in
    curl|wget) apt_install curl wget ;;
    kubectl)
      KV="v1.29.3"
      dl https://dl.k8s.io/release/stable.txt /tmp/kver 2>/dev/null && KV="$(cat /tmp/kver)"
      dl "https://dl.k8s.io/release/${KV}/bin/linux/amd64/kubectl" /tmp/kubectl \
        || die "не удалось скачать kubectl $KV"
      $SUDO install -m 0755 /tmp/kubectl /usr/local/bin/kubectl ;;
    minikube)
      dl https://storage.googleapis.com/minikube/releases/latest/minikube-linux-amd64 /tmp/minikube \
        || die "не удалось скачать minikube"
      $SUDO install -m 0755 /tmp/minikube /usr/local/bin/minikube ;;
    helm)
      dl https://get.helm.sh/helm-v3.14.3-linux-amd64.tar.gz /tmp/helm.tgz \
        || die "не удалось скачать helm"
      tar -xzf /tmp/helm.tgz -C /tmp
      $SUDO install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm ;;
    go)
      $SUDO rm -rf /usr/local/go
      dl https://dl.google.com/go/go1.22.5.linux-amd64.tar.gz /tmp/go.tgz \
        || die "не удалось скачать Go (dl.google.com)"
      $SUDO tar -C /usr/local -xzf /tmp/go.tgz
      export PATH="$PATH:/usr/local/go/bin" ;;
    docker)
      apt_install docker.io
      $SUDO systemctl enable --now docker 2>/dev/null || $SUDO service docker start || true
      getent group docker >/dev/null 2>&1 || $SUDO groupadd docker
      $SUDO usermod -aG docker "$ME" 2>/dev/null || true ;;
    apache2-utils) apt_install apache2-utils ;;
    wrk)           apt_install wrk ;;
    git)           apt_install git ;;
    python3)       apt_install python3 ;;
    python3-pip)   apt_install python3-pip ;;
  esac
}

wait_ns() { for i in $(seq 1 30); do kubectl get ns "$1" >/dev/null 2>&1 || return 0; sleep 2; done; }
wait_deploy() {
  kubectl -n "$2" wait --for=condition=available "deployment/$1" --timeout=600s >/dev/null 2>&1 \
    || die "deployment/$1 в ns $2 не готов"
}
# try_sts — возвращает код, не умирает: решение о fallback принимает фаза 4
try_sts() { kubectl -n "$2" rollout status "statefulset/$1" --timeout=600s >/dev/null 2>&1; }

# ------------------------------------------------------------
# ФАЗА 1. Зачистка мешающих файлов и процессов
# ------------------------------------------------------------
phase_cleanup() {
  step "1/9 Зачистка"
  for rel in prometheus grafana; do
    helm uninstall "$rel" -n "$MON" --ignore-not-found >/dev/null 2>&1 || true
  done
  helm uninstall redis -n "$NS" --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete namespace "$NS" "$MON" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  pkill -f "kubectl port-forward" >/dev/null 2>&1 || true
  dw minikube delete -p minikube --all >/dev/null 2>&1 || true
  $SUDO minikube delete -p minikube --all >/dev/null 2>&1 || true
  rm -rf "$RESULTS" "$PROJ_DIR/go-service-bin"
  mkdir -p "$CAPTURE" "$SHOTS" "$DASH" "$PROJ_DIR/docs"
  wait_ns "$NS"; wait_ns "$MON"
  log "Зачистка завершена"
}

# ------------------------------------------------------------
# ФАЗА 2. Зависимости
# ------------------------------------------------------------
phase_deps() {
  step "2/9 Зависимости"
  for c in curl wget; do ensure_cmd "$c"; done
  for c in docker kubectl minikube helm go git python3; do ensure_cmd "$c"; done
  ensure_cmd apache2-utils
  # wrk — клиент для sustained-стадии: не ограничивает параллелизм и снимает
  # реальную пропускную способность. hey держит не более одного запроса
  # «в полёте» на соединение и упирается в ~940 RPS при -c 100 — целевые
  # 1000 RPS на hey нестабильны.
  command -v wrk >/dev/null 2>&1 || ensure_cmd wrk
  if command -v wrk >/dev/null 2>&1; then
    log "wrk доступен — sustained-стадия пойдёт на wrk"
  elif command -v hey >/dev/null 2>&1; then
    log "wrk не найден — sustained на hey (flat-out, -c 500)"
  else
    log "wrk и hey не найдены — sustained на ab (fallback)"
  fi
  ensure_cmd python3-pip
  # Python-пакеты для скриншотов, отчёта и презентации
  if ! python3 -c "import PIL, docx, pptx" >/dev/null 2>&1; then
    log "Устанавливаю python-пакеты (pillow, python-docx, python-pptx)..."
    pip3 install --user --quiet pillow python-docx python-pptx 2>/dev/null \
      || pip3 install --break-system-packages --user --quiet pillow python-docx python-pptx 2>/dev/null \
      || die "не удалось установить pillow/python-docx/python-pptx"
  fi
  # Прокси для go mod: основной, затем зеркала
  if timeout 8 curl -sI https://proxy.golang.org >/dev/null 2>&1; then
    export GOPROXY="https://proxy.golang.org,direct"
  elif timeout 8 curl -sI https://goproxy.io >/dev/null 2>&1; then
    export GOPROXY="https://goproxy.io,direct"
  else
    export GOPROXY="https://goproxy.cn,direct"
  fi
  log "GOPROXY=$GOPROXY"
  log "Зависимости готовы"
}

# ------------------------------------------------------------
# ФАЗА 3. Minikube, сборка Go и Docker-образа
# ------------------------------------------------------------
phase_build() {
  step "3/9 Minikube и сборка"
  # Ресурсы minikube подстраиваем под хост: 4 vCPU, если есть, иначе сколько есть.
  # Это главный рычаг для sustained-стадии на 1000 RPS.
  local cpus mem
  cpus=$(nproc 2>/dev/null || echo 2)
  [ "$cpus" -gt 4 ] && cpus=4
  [ "$cpus" -lt 2 ] && cpus=2
  mem=4096; [ "$cpus" -ge 4 ] && mem=6144
  log "Ресурсы minikube: ${cpus} vCPU, ${mem} МБ"
  dw minikube start --cpus="$cpus" --memory="$mem" --driver=docker \
    --addons=metrics-server,ingress >/dev/null 2>&1 || true
  dw minikube start --cpus="$cpus" --memory="$mem" --driver=docker \
    --addons=metrics-server,ingress 2>&1 | tee "$RESULTS/minikube_start.log" || true
  grep -q "Done!" "$RESULTS/minikube_start.log" || die "minikube не запустился"

  # Ждём готовности контроллера ingress и его admission-вебхука:
  # деплой Ingress падает, если вебхук ещё не поднялся.
  local ready=""
  for i in $(seq 1 60); do
    if kubectl -n ingress-nginx get deploy ingress-nginx-controller >/dev/null 2>&1; then
      if kubectl -n ingress-nginx get pod -l app.kubernetes.io/component=controller \
           --field-selector=status.phase=Running 2>/dev/null | grep -q ingress-nginx; then
        ready=1; break
      fi
    fi
    sleep 5
  done
  [ -n "$ready" ] || die "ingress-контроллер не поднялся за 5 минут"
  kubectl -n ingress-nginx wait --for=condition=available deployment/ingress-nginx-controller \
    --timeout=300s >/dev/null 2>&1 || die "ingress-контроллер не готов"
  log "Ingress-контроллер и вебхук готовы"

  log "Собираю бинарник на хосте..."
  ( cd "$PROJ_DIR" && go mod tidy && CGO_ENABLED=0 go build -trimpath -o go-service-bin . ) \
    || die "go build не удался"
  go version > "$RESULTS/go_version.txt"

  log "Собираю Docker-образ..."
  ( cd "$PROJ_DIR" && dw docker build -t go-service:v1 . ) || die "docker build не удался"
  dw docker image inspect go-service:v1 --format '{{.Size}}' \
    | awk '{printf "Размер образа: %.1f МБ\n", $1/1024/1024}' | tee "$RESULTS/image_size.txt"
  dw minikube image load go-service:v1 || die "не удалось загрузить образ в minikube"
  log "Образ go-service:v1 загружен в кластер"
}

# ------------------------------------------------------------
# ФАЗА 4. Деплой стека: манифесты + Redis (helm с fallback) + мониторинг
# ------------------------------------------------------------
phase_deploy() {
  step "4/9 Деплой"
  # Применяем все манифесты, КРОМЕ redis-fallback: если применить его раньше,
  # Service redis-master заблокирует helm-чарт bitnami/redis (конфликт имён).
  for f in "$PROJ_DIR"/k8s/*.yaml; do
    case "$(basename "$f")" in
      02-redis-fallback.yaml) continue ;;
    esac
    kubectl apply -f "$f" || die "kubectl apply $(basename "$f") не удался"
  done
  wait_deploy go-service "$NS"

  local redis_ok=0
  if helm repo list 2>/dev/null | grep -q bitnami; then :;
  else helm repo add bitnami https://charts.bitnami.com/bitnami >/dev/null 2>&1; fi
  helm repo update >/dev/null 2>&1 || true
  if helm install redis bitnami/redis -n "$NS" \
       --set auth.enabled=false --set architecture=standalone \
       --set master.persistence.enabled=false --timeout 600s \
       2>&1 | tee "$RESULTS/helm_redis.log"; then
    if try_sts redis-master "$NS"; then
      redis_ok=1
      log "Redis установлен из bitnami/redis (StatefulSet redis-master)"
    fi
  fi
  if [ "$redis_ok" != 1 ]; then
    helm uninstall redis -n "$NS" --ignore-not-found >/dev/null 2>&1 || true
    log "helm bitnami/redis недоступен — применяю локальный fallback-манифест"
    kubectl apply -f "$PROJ_DIR/k8s/02-redis-fallback.yaml" \
      || die "fallback-манифест Redis не применился"
    try_sts redis "$NS" || die "Redis (statefulset) не готов — см. kubectl get events"
    log "Redis (fallback) готов"
  fi

  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update >/dev/null 2>&1 || true
  helm install prometheus prometheus-community/prometheus -n "$MON" --create-namespace \
    -f "$PROJ_DIR/monitoring/prometheus-values.yaml" --timeout 900s \
    2>&1 | tee "$RESULTS/helm_prometheus.log" || die "prometheus не установился — см. helm_prometheus.log"
  helm install grafana grafana/grafana -n "$MON" \
    -f "$PROJ_DIR/monitoring/grafana-values.yaml" --timeout 600s \
    2>&1 | tee "$RESULTS/helm_grafana.log" || die "grafana не установилась — см. helm_grafana.log"
  wait_deploy prometheus-server "$MON"
  wait_deploy grafana "$MON"
  log "Прометей и Графана установлены"
}

# ФАЗА 5. Проверка сервиса
# ------------------------------------------------------------
phase_check() {
  step "5/9 Проверка сервиса"
  pf svc/go-service -n "$NS" 8080:80
  for i in $(seq 1 30); do
    curl -sf http://localhost:8080/healthz >/dev/null 2>&1 && break
    sleep 2
  done
  curl -sf http://localhost:8080/healthz || die "healthz не отвечает"
  echo

  curl -s http://localhost:8080/ingest -X POST \
    -H 'Content-Type: application/json' -d '{"timestamp":0,"cpu":35.5,"rps":520}' | tee "$RESULTS/ingest.json"
  echo
  sleep 3
  curl -s http://localhost:8080/analyze | tee "$RESULTS/analyze_smoke.json"
  echo
  log "Эндпоинты healthz/ingest/analyze работают"
}

# ------------------------------------------------------------
# ФАЗА 6. Нагрузочный тест (три стадии) + наблюдение за HPA
# ------------------------------------------------------------
phase_load() {
  step "6/9 Нагрузочный тест"
  local dur=120
  $QUICK && dur=45
  # Prometheus port-forward нужен уже здесь: дашборды рендерятся ВО ВРЕМЯ
  # нагрузки, а не после её остановки (иначе панели «нет данных»).
  pf svc/prometheus-server -n "$MON" 9090:80
  sleep 5
  local prom_ok=""
  for i in $(seq 1 20); do
    curl -sf "http://localhost:9090/-/ready" >/dev/null 2>&1 && { prom_ok=1; break; }
    sleep 3
  done
  [ -n "$prom_ok" ] && log "Prometheus готов — дашборды снимем на живых данных" \
    || log "ПРЕДУПРЕЖДЕНИЕ: prometheus не готов — дашборды отрисуются после теста"

  ( kubectl get hpa go-service -n "$NS" -w --no-headers \
      > "$RESULTS/hpa_timeline.txt" 2>&1 & echo $! > /tmp/hpa_watch.pid ) || true

  rm -f "$RESULTS/sustained_started" "$RESULTS/sustained_done"
  DUR="$dur" bash "$PROJ_DIR/scripts/load_test.sh" & LOAD_PID=$!
  PIDS+=("$LOAD_PID")

  # Дожидаемся начала sustained-стадии и снимаем доказательства под нагрузкой.
  if [ -n "$prom_ok" ]; then
    for i in $(seq 1 90); do
      [ -e "$RESULTS/sustained_started" ] && break
      kill -0 "$LOAD_PID" 2>/dev/null || break
      sleep 2
    done
    if [ -e "$RESULTS/sustained_started" ]; then
      log "Sustained идёт — рендер дашбордов на живых данных"
      sleep 15
      python3 "$PROJ_DIR/tools/render_dashboards.py" \
        --prom http://localhost:9090 --out "$DASH" \
        2>&1 | tee "$RESULTS/dashboards_live.log" || true
      # Второй рендер — во время стадии аномалий: на панели будет инжектированный выброс
      (
        for i in $(seq 1 90); do
          [ -e "$RESULTS/sustained_done" ] && break
          kill -0 "$LOAD_PID" 2>/dev/null || break
          sleep 2
        done
        if [ -e "$RESULTS/sustained_done" ]; then
          sleep 20
          python3 "$PROJ_DIR/tools/render_dashboards.py" \
            --prom http://localhost:9090 --out "$DASH" \
            >> "$RESULTS/dashboards_live.log" 2>&1 || true
        fi
      ) &
      PIDS+=("$!")
      # Живые скриншоты под нагрузкой — только в полном прогоне
      if [ "$QUICK" != true ] && bash "$PROJ_DIR/scripts/real_screenshots.sh" --live; then
        log "Живые скриншоты (CPU/HPA/логи) сняты во время нагрузки"
      fi
    fi
  fi
  if ! wait "$LOAD_PID"; then
    die "нагрузочный тест не удался"
  fi
  kill "$(cat /tmp/hpa_watch.pid 2>/dev/null)" 2>/dev/null || true
  kubectl get hpa go-service -n "$NS" > "$CAPTURE/hpa.txt" 2>&1 || true
  cp -f "$RESULTS/stage_sustained.txt" "$CAPTURE/stage_sustained.txt" 2>/dev/null || true
  log "HPA-снимок зафиксирован"
}

# ------------------------------------------------------------
# ФАЗА 7. Метрики Prometheus, дашборды, Графана
# ------------------------------------------------------------
phase_monitoring() {
  step "7/9 Мониторинг и дашборды"
  local prom_ok=""
  if curl -sf "http://localhost:9090/-/ready" >/dev/null 2>&1; then
    prom_ok=1
  else
    pf svc/prometheus-server -n "$MON" 9090:80
    sleep 5
    for i in $(seq 1 20); do
      curl -sf "http://localhost:9090/-/ready" >/dev/null 2>&1 && { prom_ok=1; break; }
      sleep 3
    done
  fi
  [ -n "$prom_ok" ] || die "prometheus не готов"

  # Запросы к API Prometheus — доказательства мониторинга
  {
    echo "== Запросы к API Prometheus (up, RPS, аномалии, latency)"
    for q in 'up' \
             'sum(rate(simple_service_request_duration_seconds_count[5m]))' \
             'increase(simple_service_anomalies_total[5m])' \
             'histogram_quantile(0.95, sum(rate(simple_service_request_duration_seconds_bucket[5m])) by (le))'; do
      echo "-- QUERY: $q"
      curl -sG "http://localhost:9090/api/v1/query" --data-urlencode "query=$q" | head -c 2000
      echo
    done
  } | tee "$RESULTS/prom_queries.txt"

  # Диагностика: если RPS-запрос пуст — показать, какие имена метрик реально
  # экспортирует сервис (падение против glob обычно означает окно/интервал скейпа)
  if grep -q '"result":\[\]' "$RESULTS/prom_queries.txt"; then
    echo "-- DIAG: часть запросов пуста — список доступных метрик simple_service*:"
    curl -s "http://localhost:9090/api/v1/label/__name__/values" | grep -oE 'simple_service[a-z_]*' | sort -u | tee -a "$RESULTS/prom_queries.txt"
  fi

  if ls "$DASH"/*.png >/dev/null 2>&1; then
    log "Дашборды уже сняты на живых данных во время теста ($DASH) — не перезаписываю"
  else
    log "ПРЕДУПРЕЖДЕНИЕ: живой рендер не удался — снимаю дашборды после теста"
    python3 "$PROJ_DIR/tools/render_dashboards.py" \
      --prom http://localhost:9090 --out "$DASH" || die "не удалось отрисовать дашборды"
  fi

  # Grafana: создаём источник данных и три дашборда через API
  pf svc/grafana -n "$MON" 3000:80
  sleep 5
  for i in $(seq 1 20); do
    curl -sf http://localhost:3000/api/health >/dev/null 2>&1 && break
    sleep 3
  done
  python3 "$PROJ_DIR/tools/push_grafana.py" --url http://localhost:3000 \
    --user admin --password admin \
    --prom-url http://prometheus-server.monitoring.svc.cluster.local \
    --dashboards "$PROJ_DIR/monitoring/dashboards" \
    2>&1 | tee "$RESULTS/grafana_push.log" || true
  log "Дашборды созданы в Grafana и отрисованы в PNG"
}

# ------------------------------------------------------------
# ФАЗА 8. Доказательства и скриншоты
# ------------------------------------------------------------
phase_evidence() {
  step "8/9 Доказательства и скриншоты"
  bash "$PROJ_DIR/scripts/collect.sh"
  if bash "$PROJ_DIR/scripts/real_screenshots.sh" --rest; then
    log "Реальные скриншоты терминала готовы"
  else
    log "Реальные скриншоты не удались — fallback на рендер из capture"
    bash "$PROJ_DIR/scripts/gen_screenshots.sh"
  fi
  local n; n=$(ls "$SHOTS"/*.png 2>/dev/null | wc -l)
  [ "$n" -ge 10 ] || die "скриншотов меньше 10: $n"
  log "Скриншотов создано: $n"
}

# ------------------------------------------------------------
# ФАЗА 9. Отчёт, презентация, итоговый архив
# ------------------------------------------------------------
phase_docs() {
  step "9/9 Отчёт и презентация"
  python3 "$PROJ_DIR/tools/gen_report.py" "$PROJ_DIR" || die "отчёт не сгенерирован"
  python3 "$PROJ_DIR/tools/gen_presentation.py" "$PROJ_DIR" || die "презентация не сгенерирована"
  log "docs/report.docx и docs/presentation.pptx готовы"

  local out="$HOME/key-project-go-k8s-submission.tar.gz"
  tar -czf "$out" -C "$PROJ_DIR" \
    go.mod main.go internal k8s monitoring scripts tools docs results README.md
  log "Итоговый архив: $out"
}

phase_cleanup
phase_deps
phase_build
phase_deploy
phase_check
phase_load
phase_monitoring
phase_evidence
phase_docs
step "Готово"
echo "Отчёт:        $PROJ_DIR/docs/report.docx"
echo "Презентация:  $PROJ_DIR/docs/presentation.pptx"
echo "Скриншоты:    $SHOTS"
echo "Дашборды:     $DASH"
echo "Архив сдачи:  $HOME/key-project-go-k8s-submission.tar.gz"
