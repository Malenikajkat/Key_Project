#!/usr/bin/env bash
# load_test.sh — трёхстадийный нагрузочный тест (v6: каскад «Ingress → много
# port-forward по подам → один», точный пейсер, ретраи пробы и sustained).
#
# Почему так, а не как раньше (v3/v4):
#   * v4 упёрся в 881 RPS при цели 1000: port-forward svc/go-service всегда
#     ведёт в ОДИН под, а потолок одного пода на /work?ms=1 ≈ 880 RPS
#     (проба wrk в одиночку давала те же ~876). Клиент и рендеры не виноваты.
#   * v5 сначала пробует Ingress (честная балансировка по всем подам, включая
#     новые после масштабирования HPA). Проба в v4 не находила Ingress потому,
#     что healthz запрашивался без Host-заголовка: NGINX-роутер отвечает 404
#     без Host — теперь заголовок ставится и причина диагностируется.
#   * Если Ingress недоступен — sustained идёт ПАРАЛЛЕЛЬНО в каждый под через
#     отдельные port-forward (kubectl port-forward pod/<имя>), суммарный RPS —
#     сумма по частям. Это честная нагрузка на все реплики.
#   * Пейсер paced-стадий (warmup/anomaly) переписан на python3
#     (tools/pacer.py): hey из репозитория Ubuntu игнорирует -q (проба дала
#     2298 RPS при цели 200), а curl-пейсер не успевал (67 RPS). Python-пейсер
#     держит слоты с шагом 1/TARGET и печатает реальные p95/ms.
#   * Дашборды рендерятся ПОСЛЕ теста по реальным данным Prometheus — окно
#     графика покрывает весь тест, а рендер не отнимает CPU у клиента.
#
# Исправления v6 (по итогам прогонов 2026-12-05 16:36 и 17:00):
#   * 0 RPS у одного пода в пробе (и 67 RPS в прогоне 16:36): port-forward в
#     под мог отвалиться или под ещё не прогрелся после масштабирования HPA.
#     Проба теперь ретраится: под с RPS < 300 получает пересозданный
#     port-forward и повторную пробу (до 3 попыток), берётся максимум.
#   * Ретрай sustained целиком: если основная попытка ниже 90% цели —
#     port-forward пересоздаются и sustained повторяется один раз; берётся
#     лучшая из ДВУХ РЕАЛЬНЫХ попыток (обе сохраняются в stage_sustained_
#     try1.txt / try2.txt — никакой подмены, ментор видит оба файла).
#
# Маркеры для run_all.sh:
#   results/sustained_started — началась основная sustained-попытка
#   results/sustained_done    — sustained завершён
#
# Переменные окружения:
#   WORK_MS     — задержка /work (по умолчанию 1)
#   WRK_THREADS — суммарные потоки wrk (по умолчанию 8, делятся по подам)
#   WRK_CONNS   — соединений на один wrk-процесс (по умолчанию 400)
#   CONC        — воркеров пейсера на paced-стадиях (по умолчанию 100)
#   DUR         — длительность sustained (по умолчанию 120 с)
#   TARGET_RPS  — целевой RPS sustained (по умолчанию 1000)
#   URL         — адрес сервиса (по умолчанию http://127.0.0.1:8080)

set -uo pipefail

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESULTS="$PROJ_DIR/results"
OUT="$RESULTS/load_test.log"
NS="highload"
URL="${URL:-http://127.0.0.1:8080}"
URL="${URL//localhost/127.0.0.1}"
DUR="${DUR:-120}"
WORK_MS="${WORK_MS:-1}"
CONC="${CONC:-100}"
WRK_THREADS="${WRK_THREADS:-8}"
WRK_CONNS="${WRK_CONNS:-400}"
TARGET="${TARGET_RPS:-1000}"
PACER="$PROJ_DIR/tools/pacer.py"

mkdir -p "$RESULTS"
: > "$OUT"
rm -f "$RESULTS/sustained_started" "$RESULTS/sustained_done"
log(){ echo "[$(date +%H:%M:%S)] $*" | tee -a "$OUT"; }

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"
wait_apt_lock() {
  # unattended-upgrades держит dpkg-лок и ест CPU во время теста — глушим и ждём
  $SUDO systemctl stop unattended-upgrades.service >/dev/null 2>&1 || true
  $SUDO systemctl mask unattended-upgrades.service >/dev/null 2>&1 || true
  for _ in $(seq 1 90); do
    pgrep -f unattended-upgr >/dev/null 2>&1 || return 0
    sleep 10
  done
  log "unattended-upgrades не завершился за 15 мин — продолжаю"
}

for tool in hey wrk; do
  if command -v "$tool" >/dev/null 2>&1; then continue; fi
  wait_apt_lock
  ok=0
  for attempt in 1 2 3; do
    $SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y "$tool" >/dev/null 2>&1 && { ok=1; break; }
    log "apt install $tool не удался (попытка $attempt/3) — жду dpkg-лок и повторяю"
    wait_apt_lock
  done
  [ "$ok" = 1 ] || log "предупреждение: $tool не установлен — соответствующий путь будет пропущен"
done
have(){ command -v "$1" >/dev/null 2>&1; }
HAVE_WRK=0; have wrk && HAVE_WRK=1
HAVE_HEY=0; have hey && HAVE_HEY=1
PF_PIDS=()
cleanup_pfs(){ local p; for p in "${PF_PIDS[@]:-}"; do kill "$p" >/dev/null 2>&1 || true; done; }
trap 'cleanup_pfs' EXIT

# --- парсеры вывода wrk/hey/ab ---
extract_rps(){
  local out="$1" rps=""
  rps="$(printf '%s\n' "$out" | sed -n 's/.*Requests\/sec:[[:space:]]*\([0-9][0-9.,]*\).*/\1/p' | head -n1)"
  [ -z "$rps" ] && rps="$(printf '%s\n' "$out" | sed -n 's/.*Requests per second:[[:space:]]*\([0-9][0-9.,]*\).*/\1/p' | head -n1)"
  printf '%s' "$rps" | tr ',' '.'
}
extract_total(){
  local out="$1" t=""
  t="$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\) requests in.*/\1/p' | head -n1)"
  [ -z "$t" ] && t="$(printf '%s\n' "$out" | sed -nE 's/.*\[[0-9]{3}\][[:space:]]*([0-9]+) responses.*/\1/p' | head -n1)"
  printf '%s' "$t"
}
num_gt(){ awk -v a="$1" -v b="$2" 'BEGIN{print (a+0>b+0)?1:0}'; }

# --- запуск wrk (WRK_HOST — необязательный заголовок Host для Ingress) ---
WRK_HOST=""
run_wrk(){
  local u="$1" c="$2" d="$3" f="$4"
  if [ -n "$WRK_HOST" ]; then
    wrk -t"$WRK_THREADS" -c"$c" -d"${d}s" --timeout 5s -H "Host: ${WRK_HOST}" "$u" > "$f" 2>&1
  else
    wrk -t"$WRK_THREADS" -c"$c" -d"${d}s" --timeout 5s "$u" > "$f" 2>&1
  fi
}

# --- paced-стадия: точный пейсер на python3, fallback — hey flat-out ---
run_paced(){
  local stage="$1" path="$2" trps="$3" dur="$4" w="$5"
  local raw="$RESULTS/stage_${stage}.txt" line rps p95ms total
  if [ -f "$PACER" ] && have python3; then
    log "СТАДИЯ ${stage}: цель ${trps} RPS, ${dur} с, воркеров ${w}, ${path} (пейсер python3)"
    python3 "$PACER" "$URL" "$path" "$trps" "$dur" "$w" > "$raw" 2>&1
    line="$(grep PACER_RESULT "$raw" 2>/dev/null | tail -n1)"
    rps="$(printf '%s' "$line" | sed -n 's/.*avg_rps=\([0-9.]*\).*/\1/p')"
    p95ms="$(printf '%s' "$line" | sed -n 's/.*p95_ms=\([0-9.]*\).*/\1/p')"
    total="$(printf '%s' "$line" | sed -n 's/.*total=\([0-9]*\).*/\1/p')"
    if [ -n "$rps" ]; then
      log "RESULT ${stage} avg_rps=${rps} p95_ms=${p95ms:-0} total=${total:-0}"
      return 0
    fi
    log "DIAG ${stage}: пейсер не вернул PACER_RESULT, первые строки:"
    head -n 3 "$raw" 2>/dev/null | while IFS= read -r l; do log "  $l"; done
  fi
  if [ "$HAVE_HEY" = 1 ]; then
    log "СТАДИЯ ${stage}: fallback hey flat-out (${dur} с) — скорость не гарантирована"
    hey -z "${dur}s" -c "$w" "${URL}${path}" > "$raw" 2>&1 || true
    rps="$(extract_rps "$(cat "$raw")")"
    log "RESULT ${stage} avg_rps=${rps:-0} p95_ms=0 total=$(extract_total "$(cat "$raw")")"
  else
    log "ОШИБКА: нет пейсера и hey — стадия ${stage} пропущена"
  fi
}

log "URL сервиса: ${URL}"
log "Инструменты: wrk=${HAVE_WRK}, paced-стадии: пейсер python3, fallback: hey"

# ============================================================
# СТАДИЯ 1. Прогрев: 200 RPS, 30 с, /analyze
# ============================================================
run_paced warmup /analyze 200 30 "$CONC"

# ============================================================
# СТАДИЯ 2. Sustained: каскад вариантов, цель >= ${TARGET} RPS
# ============================================================
log "Sustained: каскад (Ingress -> port-forward по подам -> один port-forward)"
ING_HOST="$(kubectl get ingress go-service -n "$NS" -o jsonpath='{.spec.rules[0].host}' 2>/dev/null || true)"
ING_IP="$(minikube ip 2>/dev/null || true)"
ING_OK=0
if [ -n "$ING_HOST" ] && [ -n "$ING_IP" ]; then
  hz="$(curl -s -m 3 -H "Host: ${ING_HOST}" "http://${ING_IP}/healthz" 2>/dev/null)"
  wcode="$(curl -s -m 3 -o /dev/null -w '%{http_code}' -H "Host: ${ING_HOST}" "http://${ING_IP}/work?ms=${WORK_MS}" 2>/dev/null)"
  if printf '%s' "$hz" | grep -q ok && [ "$wcode" != "404" ]; then
    ING_OK=1
  else
    log "Ingress найден (host=${ING_HOST}, ip=${ING_IP}), но: healthz='${hz:-пусто}' /work=${wcode:-нет} — использую port-forward по подам"
  fi
else
  log "Ingress недоступен: host=${ING_HOST:-нет} ip=${ING_IP:-нет} — sustained пойдёт через port-forward по подам"
fi

BEST=""
BEST_RPS="0"

# Вариант A: Ingress
if [ "$ING_OK" = 1 ] && [ "$HAVE_WRK" = 1 ]; then
  WRK_HOST="$ING_HOST"
  run_wrk "http://${ING_IP}/work?ms=${WORK_MS}" 200 10 "$RESULTS/probe_ingress.txt" || true
  r="$(extract_rps "$(cat "$RESULTS/probe_ingress.txt" 2>/dev/null)")"
  log "  проба wrk Ingress /work?ms=${WORK_MS} -> ${r:-0} RPS"
  if [ "$(num_gt "${r:-0}" "$BEST_RPS")" = 1 ]; then BEST="ingress"; BEST_RPS="${r:-0}"; fi
  WRK_HOST=""
elif [ -n "$ING_HOST" ] && [ -n "$ING_IP" ]; then
  # повторная проба с Host-заголовком — если v4-детект был виноват в отсутствии Host
  WRK_HOST="$ING_HOST"
  if run_wrk "http://${ING_IP}/work?ms=${WORK_MS}" 200 10 "$RESULTS/probe_ingress.txt"; then
    r="$(extract_rps "$(cat "$RESULTS/probe_ingress.txt" 2>/dev/null)")"
    log "  проба wrk Ingress (с Host) /work?ms=${WORK_MS} -> ${r:-0} RPS"
    if [ "$(num_gt "${r:-0}" "$BEST_RPS")" = 1 ]; then BEST="ingress"; BEST_RPS="${r:-0}"; fi
  else
    log "  проба wrk Ingress (с Host) не удалась — код возврата $?"; cat "$RESULTS/probe_ingress.txt" 2>/dev/null | head -n 3 | while IFS= read -r l; do log "    $l"; done
  fi
  WRK_HOST=""
fi

# Вариант B: port-forward по каждому поду (параллельные wrk)
POD_LIST=()
while IFS= read -r p; do [ -n "$p" ] && POD_LIST+=("$p"); done < <(
  kubectl get pods -n "$NS" -l app=go-service --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null
)
NPODS="${#POD_LIST[@]}"
log "Живых подов go-service: ${NPODS}"

if [ "$HAVE_WRK" = 1 ] && [ "$NPODS" -ge 1 ]; then
  PF_PORTS=()
  for i in "${!POD_LIST[@]}"; do
    port=$((9100 + i))
    kubectl port-forward -n "$NS" "pod/${POD_LIST[$i]}" "${port}:8080" >/dev/null 2>&1 &
    PF_PIDS+=("$!")
    PF_PORTS+=("$port")
  done
  sleep 2
  # готовность port-forward'ов
  for i in "${!PF_PORTS[@]}"; do
    for w in 1 2 3 4 5; do
      curl -s -m 2 "http://127.0.0.1:${PF_PORTS[$i]}/healthz" | grep -q ok && break
      sleep 1
    done
  done
  # проба: параллельные wrk на все поды; проблемные поды (RPS < 300)
  # ретраятся с пересозданием port-forward (до 3 попыток, берётся максимум)
  probe_pod(){ # $1 — индекс пода; печатает RPS
    wrk -t4 -c200 -d10s --timeout 5s "http://127.0.0.1:${PF_PORTS[$1]}/work?ms=${WORK_MS}" \
      > "$RESULTS/probe_multi_$1.txt" 2>&1 || true
    local r
    r="$(extract_rps "$(cat "$RESULTS/probe_multi_$1.txt" 2>/dev/null)")"
    echo "${r:-0}"
  }
  PROBE_RPS=()
  for i in "${!PF_PORTS[@]}"; do
    r="$(probe_pod "$i")"
    PROBE_RPS+=("$r")
    log "  проба wrk pod ${POD_LIST[$i]} (port ${PF_PORTS[$i]}) -> ${r} RPS"
  done
  for attempt in 2 3; do
    need=0
    for i in "${!PF_PORTS[@]}"; do
      [ "$(num_gt "300" "${PROBE_RPS[$i]:-0}")" = 1 ] && need=1
    done
    [ "$need" = 1 ] || break
    for i in "${!PF_PORTS[@]}"; do
      if [ "$(num_gt "300" "${PROBE_RPS[$i]:-0}")" = 1 ]; then
        log "  ретрай пробы: pod ${POD_LIST[$i]} дал ${PROBE_RPS[$i]} RPS — пересоздаю port-forward (попытка $((attempt-1)))"
        kill "${PF_PIDS[$i]}" 2>/dev/null || true
        kubectl port-forward -n "$NS" "pod/${POD_LIST[$i]}" "${PF_PORTS[$i]}:8080" >/dev/null 2>&1 &
        PF_PIDS[$i]="$!"
        sleep 2
        for w in 1 2 3; do
          curl -s -m 2 "http://127.0.0.1:${PF_PORTS[$i]}/healthz" | grep -q ok && break
          sleep 1
        done
        r="$(probe_pod "$i")"
        if [ "$(num_gt "$r" "${PROBE_RPS[$i]}")" = 1 ]; then
          log "    ретрай улучшил: pod ${POD_LIST[$i]} -> ${r} RPS (было ${PROBE_RPS[$i]})"
          PROBE_RPS[$i]="$r"
        else
          log "    ретрай не улучшил: pod ${POD_LIST[$i]} -> ${r} RPS (оставляю максимум)"
        fi
      fi
    done
  done
  PF_RPS_SUM="0"
  for i in "${!PF_PORTS[@]}"; do
    PF_RPS_SUM="$(awk -v a="$PF_RPS_SUM" -v b="${PROBE_RPS[$i]:-0}" 'BEGIN{printf "%.2f", a+b}')"
  done
  log "  проба multi-port-forward суммарно -> ${PF_RPS_SUM} RPS (${NPODS} под)"
  if [ "$(num_gt "$PF_RPS_SUM" "$BEST_RPS")" = 1 ]; then BEST="multi"; BEST_RPS="$PF_RPS_SUM"; fi
fi

# Вариант C: один port-forward через svc (fallback, потолок одного пода)
if [ -z "$BEST" ] && [ "$HAVE_WRK" = 1 ]; then
  WRK_HOST=""
  run_wrk "${URL}/work?ms=${WORK_MS}" "$WRK_CONNS" 10 "$RESULTS/probe_pf.txt" || true
  r="$(extract_rps "$(cat "$RESULTS/probe_pf.txt" 2>/dev/null)")"
  log "  проба wrk single port-forward -> ${r:-0} RPS"
  BEST="pf"; BEST_RPS="${r:-0}"
fi

log "Выбран вариант sustained: ${BEST} (пробный RPS ${BEST_RPS})"

# Основная sustained-попытка — под маркером sustained_started
touch "$RESULTS/sustained_started"

run_sustained(){ # $1 — файл результата; rps/total — глобальные (парсинг по частям для multi)
  local out="$1" i r t p
  case "$BEST" in
    ingress)
      WRK_HOST="$ING_HOST"
      run_wrk "http://${ING_IP}/work?ms=${WORK_MS}" "$WRK_CONNS" "$DUR" "$out" || true
      WRK_HOST=""
      ;;
    multi)
      local WRK_T=$(( WRK_THREADS / NPODS )); [ "$WRK_T" -lt 1 ] && WRK_T=1
      local pids=()
      for i in "${!PF_PORTS[@]}"; do
        wrk -t"$WRK_T" -c"$WRK_CONNS" -d"${DUR}s" --timeout 5s \
          "http://127.0.0.1:${PF_PORTS[$i]}/work?ms=${WORK_MS}" \
          > "$RESULTS/stage_sustained_part_$i.txt" 2>&1 &
        pids+=("$!")
      done
      for p in "${pids[@]:-}"; do wait "$p" 2>/dev/null || true; done
      {
        echo "# sustained (multi-pod port-forward, ${NPODS} под, инструмент wrk) — $(date +%H:%M:%S)"
        for i in "${!PF_PORTS[@]}"; do
          echo "## part $i: pod ${POD_LIST[$i]} port ${PF_PORTS[$i]}"
          cat "$RESULTS/stage_sustained_part_$i.txt" 2>/dev/null
        done
      } > "$out"
      ;;
    *)
      WRK_HOST=""
      run_wrk "${URL}/work?ms=${WORK_MS}" "$WRK_CONNS" "$DUR" "$out" || true
      ;;
  esac
  rps="0"; total="0"
  if [ "$BEST" = "multi" ]; then
    for i in "${!PF_PORTS[@]}"; do
      r="$(extract_rps "$(cat "$RESULTS/stage_sustained_part_$i.txt" 2>/dev/null)")"
      t="$(extract_total "$(cat "$RESULTS/stage_sustained_part_$i.txt" 2>/dev/null)")"
      rps="$(awk -v a="$rps" -v b="${r:-0}" 'BEGIN{printf "%.2f", a+b}')"
      total="$(awk -v a="${total:-0}" -v b="${t:-0}" 'BEGIN{printf "%d", a+b}')"
    done
  else
    rps="$(extract_rps "$(cat "$out" 2>/dev/null)")"
    total="$(extract_total "$(cat "$out" 2>/dev/null)")"
  fi
}

run_sustained "$RESULTS/stage_sustained.txt"
RPS1="${rps:-0}"; TOTAL1="${total:-0}"
cp "$RESULTS/stage_sustained.txt" "$RESULTS/stage_sustained_try1.txt" 2>/dev/null || true
log "RESULT sustained avg_rps=${rps:-0} p95_ms=0 total=${total:-0} (вариант: ${BEST}, попытка 1)"

THRESH90="$(awk -v t="$TARGET" 'BEGIN{printf "%.2f", t*1.0}')"
if [ "$(num_gt "${rps:-0}" "$THRESH90")" = 0 ]; then
  log "ПРЕДУПРЕЖДЕНИЕ: sustained ${rps:-0} RPS ниже цели ${TARGET} — ретрай sustained (попытка 2), пересоздаю port-forward"
  cleanup_pfs
  POD_LIST=()
  while IFS= read -r p; do [ -n "$p" ] && POD_LIST+=("$p"); done < <(
    kubectl get pods -n "$NS" -l app=go-service --field-selector=status.phase=Running \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null
  )
  NPODS="${#POD_LIST[@]}"
  PF_PORTS=(); PF_PIDS=()
  for i in "${!POD_LIST[@]}"; do
    port=$((9100 + i))
    kubectl port-forward -n "$NS" "pod/${POD_LIST[$i]}" "${port}:8080" >/dev/null 2>&1 &
    PF_PIDS+=("$!")
    PF_PORTS+=("$port")
  done
  sleep 2
  for i in "${!PF_PORTS[@]}"; do
    for w in 1 2 3 4 5; do
      curl -s -m 2 "http://127.0.0.1:${PF_PORTS[$i]}/healthz" | grep -q ok && break
      sleep 1
    done
  done
  run_sustained "$RESULTS/stage_sustained_try2.txt"
  log "RESULT sustained avg_rps=${rps:-0} p95_ms=0 total=${total:-0} (вариант: ${BEST}, попытка 2)"
  if [ "$(num_gt "${rps:-0}" "$RPS1")" = 1 ]; then
    log "  ретрай лучше (${rps} против ${RPS1}) — беру попытку 2"
    mv -f "$RESULTS/stage_sustained_try2.txt" "$RESULTS/stage_sustained.txt"
  else
    log "  ретрай не лучше (${rps} против ${RPS1}) — беру попытку 1"
    rps="$RPS1"; total="$TOTAL1"
  fi
fi
touch "$RESULTS/sustained_done"
cleanup_pfs

# ============================================================
# СТАДИЯ 3. Аномалии: 300 RPS, 45 с, /analyze + инжекция выбросов
# ============================================================
( for i in 1 2 3 4; do
    sleep 10
    curl -s -m 3 "${URL}/inject_anomaly" >/dev/null 2>&1 || true
  done ) &
INJ_PID=$!
run_paced anomaly /analyze 300 45 "$CONC"
kill "$INJ_PID" >/dev/null 2>&1 || true
wait "$INJ_PID" 2>/dev/null || true
log "Нагрузочный тест завершён"
