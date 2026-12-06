#!/usr/bin/env bash
# collect.sh — сбор доказательств работы кластера в results/capture/.
# Дополнительно фиксирует живые данные сервиса (/metrics, /analyze),
# стадии нагрузочного теста и лог живого рендера дашбордов.
set -uo pipefail
PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CAPTURE="$PROJ_DIR/results/capture"
RESULTS="$PROJ_DIR/results"
NS="highload"; MON="monitoring"
mkdir -p "$CAPTURE"
cap(){ local f="$CAPTURE/$1.txt"; { echo "# $2 — $(date +%H:%M:%S)"; shift 2; "$@"; } > "$f" 2>&1; }

cap pods       "kubectl get pods -n highload -o wide" kubectl get pods -n "$NS" -o wide
cap monitoring "kubectl get pods -n monitoring -o wide" kubectl get pods -n "$MON" -o wide
cap deploy     "kubectl get deploy -n highload"        kubectl get deploy -n "$NS"
cap svc        "kubectl get svc -n highload"           kubectl get svc -n "$NS"
cap ingress    "kubectl get ingress -n highload"       kubectl get ingress -n "$NS"
cap hpa        "kubectl get hpa -n highload"           kubectl get hpa -n "$NS"
cap hpa_describe     "kubectl describe hpa -n highload"      kubectl describe hpa -n "$NS"
cap ingress_describe "kubectl describe ingress -n highload"  kubectl describe ingress -n "$NS"
cap helm_list  "helm list -A"                          helm list -A
cap top_pods   "kubectl top pods -n highload"          kubectl top pods -n "$NS"
cap top_nodes  "kubectl top nodes"                     kubectl top nodes
cap events     "kubectl get events -n highload --sort-by=.lastTimestamp" kubectl get events -n "$NS" --sort-by=.lastTimestamp
cap configmaps "kubectl get configmap -n highload"     kubectl get configmap -n "$NS"
cap svc_yaml   "kubectl get deploy go-service -n highload -o yaml" kubectl get deploy go-service -n "$NS" -o yaml
# Живые данные сервиса: port-forward 8080 остаётся поднятым с фазы 5 run_all.sh
cap analyze_now  "GET /analyze — финальный срез аналитики" curl -s http://localhost:8080/analyze
cap metrics_head "GET /metrics — первые 80 строк" bash -c "curl -s http://localhost:8080/metrics | head -80"
cap dashboards_ls "Список отрисованных дашбордов" ls -la "$RESULTS/dashboards"
cap metrics_names "Имена метрик simple_service* (экспорт сервиса)" bash -c "curl -s http://127.0.0.1:8080/metrics | grep -E '^# HELP simple|^simple_service' | awk '{print \$1, \$2}' | sort -u"
cap ingress_probe "GET /healthz через Ingress (с Host-заголовком)" bash -c 'H="$(kubectl get ingress go-service -n highload -o jsonpath="{.spec.rules[0].host}" 2>/dev/null)"; IP="$(minikube ip 2>/dev/null)"; if [ -n "$H" ] && [ -n "$IP" ]; then curl -s -m 5 -H "Host: $H" "http://$IP/healthz" || echo "healthz не ответил"; else echo "ingress недоступен: host=${H:-нет} ip=${IP:-нет}"; fi'

kubectl logs -n "$NS" -l app=go-service --tail=300 > "$CAPTURE/service_logs.txt" 2>&1
kubectl logs -n "$MON" -l app.kubernetes.io/name=prometheus --tail=50 > "$CAPTURE/prometheus_logs.txt" 2>&1
kubectl logs -n "$MON" -l app.kubernetes.io/name=grafana --tail=50 > "$CAPTURE/grafana_logs.txt" 2>&1

cp "$RESULTS/load_test.log"      "$CAPTURE/load_test.log"      2>/dev/null || true
cp "$RESULTS/hpa_timeline.txt"   "$CAPTURE/hpa_timeline.txt"   2>/dev/null || true
cp "$RESULTS/prom_queries.txt"   "$CAPTURE/prom_queries.txt"   2>/dev/null || true
cp "$RESULTS/dashboards_live.log" "$CAPTURE/dashboards_live.log" 2>/dev/null || true
for s in warmup sustained anomaly; do
  cp "$RESULTS/stage_$s.txt" "$CAPTURE/stage_$s.txt" 2>/dev/null || true
done
echo "Доказательства собраны в $CAPTURE"
