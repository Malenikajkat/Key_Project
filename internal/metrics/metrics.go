package metrics

import (
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
)

// Экспортируемые метрики сервиса для Prometheus.
var (
	EventsTotal = promauto.NewCounter(prometheus.CounterOpts{
		Name: "simple_service_events_total",
		Help: "Всего событий, обработанных аналитикой",
	})
	AnomaliesTotal = promauto.NewCounter(prometheus.CounterOpts{
		Name: "simple_service_anomalies_total",
		Help: "Всего обнаруженных аномалий (z-score > порога)",
	})
	IngestTotal = promauto.NewCounter(prometheus.CounterOpts{
		Name: "simple_service_ingest_total",
		Help: "Всего метрик, принятых через POST /ingest",
	})
	InjectTotal = promauto.NewCounter(prometheus.CounterOpts{
		Name: "simple_service_injections_total",
		Help: "Всего инжекций аномалий через /inject_anomaly",
	})
	Latency = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "simple_service_request_duration_seconds",
		Help:    "Задержка HTTP-обработки в секундах",
		Buckets: prometheus.DefBuckets,
	}, []string{"endpoint"})
)
