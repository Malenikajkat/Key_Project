// simple-service — high-load сервис потоковых метрик с аналитикой
// (rolling average + z-score) и кэшированием в Redis.
package main

import (
	"encoding/json"
	"fmt"
	"log"
	"math"
	"math/rand"
	"net/http"
	_ "net/http/pprof"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus/promhttp"

	"simple-service/internal/analytics"
	"simple-service/internal/cache"
	"simple-service/internal/metrics"
)

const snapshotKey = "analytics_snapshot"

var (
	spikeMu   sync.Mutex
	spikeLeft int
	startedAt = time.Now()
)

type analyzeResponse struct {
	analytics.Stats
	CacheStatus string  `json:"cache_status"`
	UptimeSec   float64 `json:"uptime_sec"`
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	redisAddr := os.Getenv("REDIS_ADDR")
	if redisAddr == "" {
		redisAddr = "redis-master.highload.svc.cluster.local:6379"
	}

	mux := http.NewServeMux()
	events := make(chan analytics.Event, 4096)
	ana := analytics.New()
	rc := cache.New(redisAddr)

	go worker(ana, rc, events)
	go syntheticGenerator(events)

	mux.HandleFunc("/healthz", withMetrics("healthz", healthz))
	mux.HandleFunc("/ingest", withMetrics("ingest", ingest(events)))
	mux.HandleFunc("/analyze", withMetrics("analyze", analyze(ana, rc)))
	mux.HandleFunc("/inject_anomaly", withMetrics("inject_anomaly", inject))
	mux.HandleFunc("/work", withMetrics("work", work))
	mux.Handle("/metrics", promhttp.Handler())
	mux.Handle("/debug/pprof/", http.DefaultServeMux)

	addr := ":" + port
	log.Printf("simple-service запущен на %s (redis=%s)", addr, redisAddr)
	if err := http.ListenAndServe(addr, mux); err != nil {
		log.Fatal(err)
	}
}

// worker читает события из channel и прогоняет их через аналитику,
// обновляя Redis-снапшот для быстрого ответа /analyze.
func worker(ana *analytics.Analyzer, rc *cache.Client, ch <-chan analytics.Event) {
	for ev := range ch {
		st := ana.Push(ev)
		metrics.EventsTotal.Inc()
		if st.Anomaly {
			metrics.AnomaliesTotal.Inc()
		}
		if b, err := json.Marshal(st); err == nil && rc.Available() {
			_ = rc.Set(snapshotKey, string(b), 2*time.Second)
		}
	}
}

// syntheticGenerator имитирует поток метрик IoT-устройств: базовая
// синусоида нагрузки + нормальный шум; при инжекции — выброс.
func syntheticGenerator(ch chan<- analytics.Event) {
	rnd := rand.New(rand.NewSource(time.Now().UnixNano()))
	for i := 1; ; i++ {
		base := 500 + 150*math.Sin(float64(i)/20.0)
		spikeMu.Lock()
		spike := spikeLeft > 0
		if spike {
			spikeLeft--
		}
		spikeMu.Unlock()

		rps := base + rnd.NormFloat64()*40
		cpu := 20 + 25*rps/650 + rnd.NormFloat64()*2
		if spike {
			rps = base*3 + rnd.NormFloat64()*100
			cpu = 90 + rnd.NormFloat64()*5
		}
		cpu = math.Min(math.Max(cpu, 0), 100)

		ch <- analytics.Event{
			Timestamp: time.Now().UnixMilli(),
			CPU:       cpu,
			RPS:       rps,
			Injected:  spike,
			Internal:  true,
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func healthz(w http.ResponseWriter, r *http.Request) {
	w.WriteHeader(http.StatusOK)
	fmt.Fprint(w, "ok")
}

type ingestPayload struct {
	Timestamp int64   `json:"timestamp"`
	CPU       float64 `json:"cpu"`
	RPS       float64 `json:"rps"`
}

func ingest(ch chan<- analytics.Event) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "метод не поддерживается", http.StatusMethodNotAllowed)
			return
		}
		var p ingestPayload
		if err := json.NewDecoder(r.Body).Decode(&p); err != nil {
			http.Error(w, "неверный JSON: "+err.Error(), http.StatusBadRequest)
			return
		}
		if p.Timestamp == 0 {
			p.Timestamp = time.Now().UnixMilli()
		}
		metrics.IngestTotal.Inc()
		ch <- analytics.Event{Timestamp: p.Timestamp, CPU: p.CPU, RPS: p.RPS}
		w.WriteHeader(http.StatusAccepted)
		fmt.Fprint(w, `{"status":"accepted"}`)
	}
}

func analyze(ana *analytics.Analyzer, rc *cache.Client) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		resp := analyzeResponse{UptimeSec: time.Since(startedAt).Seconds()}
		if rc.Available() {
			if cached, err := rc.Get(snapshotKey); err == nil && cached != "" {
				if err := json.Unmarshal([]byte(cached), &resp.Stats); err == nil {
					resp.CacheStatus = "hit"
					_ = json.NewEncoder(w).Encode(resp)
					return
				}
			}
		}
		resp.Stats = ana.Snapshot()
		resp.CacheStatus = "miss"
		_ = json.NewEncoder(w).Encode(resp)
	}
}

func inject(w http.ResponseWriter, r *http.Request) {
	spikeMu.Lock()
	spikeLeft = 20
	spikeMu.Unlock()
	metrics.InjectTotal.Inc()
	w.WriteHeader(http.StatusOK)
	fmt.Fprint(w, `{"status":"injected","events":20}`)
}

// work имитирует полезную обработку запроса (нагрузка на CPU),
// чтобы HPA видел реальную утилизацию под нагрузочным тестом.
func work(w http.ResponseWriter, r *http.Request) {
	ms := 2
	if v, err := strconv.Atoi(r.URL.Query().Get("ms")); err == nil && v >= 0 && v <= 50 {
		ms = v
	}
	burnCPU(ms)
	w.WriteHeader(http.StatusOK)
	fmt.Fprint(w, "worked")
}

func burnCPU(ms int) {
	if ms <= 0 {
		return
	}
	deadline := time.Now().Add(time.Duration(ms) * time.Millisecond)
	x := 1.0001
	for time.Now().Before(deadline) {
		for i := 0; i < 1000; i++ {
			x = math.Sqrt(x*x + 1)
			if x > 1e9 {
				x = 1.0001
			}
		}
	}
}

func withMetrics(name string, next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		next(w, r)
		metrics.Latency.WithLabelValues(name).Observe(time.Since(start).Seconds())
	}
}
