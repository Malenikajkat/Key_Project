#!/usr/bin/env bash
# real_screenshots.sh — НАСТОЯЩИЕ скриншоты терминала вместо отрисованных PNG (v4).
# Как работает:
#   1. Открывает реальное окно терминала (gnome-terminal); если графической
#      сессии нет — поднимает Xvfb + xterm.
#   2. Набирает команды через xdotool, дожидается вывода и снимает окно
#      scrot'ом (fallback: gnome-screenshot).
#   3. Сохраняет PNG в results/screenshots/ под теми же именами, что раньше,
#      поэтому gen_report.py и gen_presentation.py менять не нужно.
#
# Исправления v4 (по итогам прогона 2026-12-05 13:10):
#   * Xvfb поднимается сразу, если DISPLAY недоступен (раньше сначала пытались
#      gnome-terminal, а Xvfb включался уже после переключения — с ОДНОРАЗОВЫМ
#      поиском окна, в которое xterm не успевал отрисоваться).
#   * Xvfb поднимается с перебором дисплеев (:99/:98/:97) и проверкой готовности;
#      поиск окна — с ретраями (до 15 с); xterm перезапускается до 3 раз,
#      ошибка запуска пишется в /tmp/xterm_err.log.
#   * Перед запуском xterm ставятся xfonts-base (xterm не стартует без
#      bitmap-шрифтов).
#   * Если окно так и не нашлось — НЕ ПАДАЕМ (exit 1 ронял фазу 6 run_all.sh
#      через wait), а делаем fallback на gen_screenshots.sh и выходим с 0.
#
# Режимы запуска (используются run_all.sh):
#   --live  — только кадры, которые имеют смысл ПОД НАГРУЗКОЙ: pods,
#             top с пиковым CPU, HPA в момент масштабирования, живой лог теста.
#             Вызывается из фазы 6 во время sustained-стадии.
#   --rest  — только кадры после теста (манифесты, события, логи мониторинга).
#             Вызывается из фазы 8.
#   all     — всё подряд (режим по умолчанию, для ручного запуска).
set -uo pipefail

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESULTS="$PROJ_DIR/results"
SHOTS="$RESULTS/screenshots"
mkdir -p "$SHOTS"

MODE="${1:-all}"
case "$MODE" in
  --live) MODE=live ;;
  --rest) MODE=rest ;;
  all|live|rest) ;;
  *) echo "использование: $0 [all|live|rest]" >&2; exit 1 ;;
esac
in_live(){ case "$MODE" in live|all) return 0 ;; *) return 1 ;; esac; }
in_rest(){ case "$MODE" in rest|all) return 0 ;; *) return 1 ;; esac; }

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"
log(){ echo "[$(date +%H:%M:%S)] $*"; }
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
have(){ command -v "$1" >/dev/null 2>&1; }

for c in xdotool scrot; do
  have "$c" || { log "Устанавливаю $c..."; apt_install "$c"; }
done

XVPID=""
XTERM_PID=""
cleanup_x(){
  [ -n "$XTERM_PID" ] && kill "$XTERM_PID" >/dev/null 2>&1
  [ -n "$XVPID" ] && kill "$XVPID" >/dev/null 2>&1
  return 0
}
trap cleanup_x EXIT

fallback_render(){
  log "Скриншоты терминала недоступны — отрисовываю PNG из results/capture/*.txt"
  if [ -f "$PROJ_DIR/scripts/gen_screenshots.sh" ]; then
    bash "$PROJ_DIR/scripts/gen_screenshots.sh" || true
  else
    local f name
    for f in "$RESULTS/capture"/*.txt; do
      [ -s "$f" ] || continue
      name="$(basename "$f" .txt)"
      python3 "$PROJ_DIR/tools/render_screenshots.py" "$f" "$SHOTS/$name.png" >/dev/null 2>&1 || true
    done
  fi
  log "Fallback завершён; PNG в $SHOTS"
  exit 0
}

start_xvfb(){
  have Xvfb || apt_install xvfb
  have xterm || apt_install xterm xfonts-base
  log "Графической сессии нет — поднимаю Xvfb + xterm"
  local d ok=0 i
  for d in 99 98 97; do
    Xvfb ":$d" -screen 0 1280x900x24 >/dev/null 2>&1 &
    XVPID=$!
    sleep 1
    if kill -0 "$XVPID" 2>/dev/null; then
      export DISPLAY=":$d"
      ok=1
      break
    fi
  done
  [ "$ok" = 1 ] || { log "Xvfb не поднялся ни на одном дисплее"; return 1; }
  if ! xdotool getdisplaygeometry >/dev/null 2>&1; then
    log "Xvfb поднялся, но дисплей не отвечает"
    return 1
  fi
  for i in 1 2 3; do
    xterm -geometry 110x34+0+0 -fs 11 -bg '#1e1e1e' -fg '#e8e8e8' >/tmp/xterm_err.log 2>&1 &
    XTERM_PID=$!
    sleep 2
    if [ -n "$(xdotool search --onlyvisible --class xterm 2>/dev/null | tail -n1)" ]; then
      return 0
    fi
    if grep -qiE 'font|fixed' /tmp/xterm_err.log 2>/dev/null; then
      log "xterm жалуется на шрифты — ставлю xfonts-base и перезапускаю"
      apt_install xfonts-base
    fi
  done
  log "xterm не запустился: $(tail -n 3 /tmp/xterm_err.log 2>/dev/null | tr '\n' ' ')"
  return 1
}

MODE_X="x11"
WCLASS="gnome-terminal"
if [ -z "${DISPLAY:-}" ] || ! xdotool getdisplaygeometry >/dev/null 2>&1; then
  MODE_X="xvfb"; WCLASS="xterm"
  start_xvfb || fallback_render
fi

if [ "$MODE_X" = "x11" ]; then
  if have gnome-terminal; then
    gnome-terminal >/dev/null 2>&1 || true
  fi
  sleep 2
fi

WIN=""
for i in $(seq 1 15); do
  WIN="$(xdotool search --onlyvisible --class "$WCLASS" 2>/dev/null | tail -n1)"
  [ -n "$WIN" ] && break
  sleep 1
done

# gnome-terminal не видно xdotool (Wayland-сессия) — переходим на Xvfb
if [ -z "$WIN" ] && [ "$MODE_X" = "x11" ]; then
  log "Окно gnome-terminal не найдено (возможно, Wayland) — переключаюсь на Xvfb"
  MODE_X="xvfb"; WCLASS="xterm"
  if start_xvfb; then
    for i in $(seq 1 15); do
      WIN="$(xdotool search --onlyvisible --class "$WCLASS" 2>/dev/null | tail -n1)"
      [ -n "$WIN" ] && break
      sleep 1
    done
  fi
fi
if [ -z "$WIN" ]; then
  fallback_render
fi

xdotool windowactivate "$WIN" 2>/dev/null || true
xdotool windowsize "$WIN" 1150 850 2>/dev/null || true
sleep 1

# Русская раскладка исказит набор команд — временно переключаемся на us
OLD_LAYOUT=""
LAYOUT_SWITCHED=0
if have setxkbmap; then
  OLD_LAYOUT="$(setxkbmap -query 2>/dev/null | awk '/^layout/{print $2}')"
  case "$OLD_LAYOUT" in
    *ru*) setxkbmap us >/dev/null 2>&1 && LAYOUT_SWITCHED=1 ;;
  esac
fi

capture(){ # $1 — путь к png
  local out="$1"
  if scrot -u -o "$out" >/dev/null 2>&1 && [ -s "$out" ]; then return 0; fi
  if [ "$MODE_X" = "xvfb" ] && scrot -o "$out" >/dev/null 2>&1 && [ -s "$out" ]; then return 0; fi
  if gnome-screenshot -w -f "$out" >/dev/null 2>&1 && [ -s "$out" ]; then return 0; fi
  return 1
}

shot(){ # $1 — имя png, $2 — пауза после команды (сек), $3 — команда
  local name="$1"
  local pause="$2"
  local cmd="$3"
  local out="$SHOTS/$name.png"
  xdotool windowactivate "$WIN" 2>/dev/null || true
  xdotool type --clearmodifiers --delay 15 "clear" 2>/dev/null
  xdotool key --clearmodifiers Return
  sleep 1
  xdotool type --clearmodifiers --delay 15 "$cmd" 2>/dev/null
  xdotool key --clearmodifiers Return
  sleep "$pause"
  if capture "$out"; then
    log "скриншот: $name"
  else
    log "не удалось снять $name"
    return 1
  fi
}

# --- Живые кадры: снимаются ВО ВРЕМЯ sustained-стадии (run_all.sh, фаза 6) ---
if in_live; then
  shot pods             5 "kubectl get pods -n highload -o wide"
  shot monitoring       5 "kubectl get pods -n monitoring -o wide"
  shot top_pods         6 "kubectl top pods -n highload"
  shot top_nodes        6 "kubectl top nodes"
  shot hpa              4 "kubectl get hpa -n highload"
  shot hpa_timeline     4 "cat $PROJ_DIR/results/hpa_timeline.txt"
  shot load_summary     5 "tail -n 40 $PROJ_DIR/results/load_test.log"
  shot service_logs     5 "kubectl logs -n highload -l app=go-service --tail=300"
fi

# --- Остальные кадры: после теста (run_all.sh, фаза 8) ---
if in_rest; then
  shot deploy           4 "kubectl get deploy -n highload"
  shot svc              4 "kubectl get svc -n highload"
  shot ingress          4 "kubectl get ingress -n highload"
  shot hpa_describe     5 "kubectl describe hpa -n highload"
  shot ingress_describe 5 "kubectl describe ingress -n highload"
  shot helm_list        4 "helm list -A"
  shot events           4 "kubectl get events -n highload --sort-by=.lastTimestamp | tail -n 30"
  shot configmaps       4 "kubectl get configmap -n highload"
  shot svc_yaml         5 "kubectl get deploy go-service -n highload -o yaml | head -n 70"
  shot analyze_now      4 "curl -s http://127.0.0.1:8080/analyze"
  shot prometheus_logs  4 "kubectl logs -n monitoring -l app.kubernetes.io/name=prometheus --tail=50"
  shot grafana_logs     4 "kubectl logs -n monitoring -l app.kubernetes.io/name=grafana --tail=50"
fi

if [ "$LAYOUT_SWITCHED" = 1 ]; then
  setxkbmap "$OLD_LAYOUT" >/dev/null 2>&1 || true
fi

log "Готово: скриншоты в $SHOTS"
