package analytics

import (
	"math"
	"sync"
)

// Параметры аналитики по заданию: окно 50 событий, порог z-score = 2.
const (
	WindowSize = 50
	ZThreshold = 2.0

	// Правило «2 из 3»: аномалия фиксируется, только если порог превышен
	// 2 и более раз из последних 3 событий. Одиночные всплески нормального
	// шума (главный источник FP) отбрасываются, инжектированные партии
	// из 20 событий детектируются по-прежнему.
	RuleWindow = 3
	RuleHits   = 2
)

// Event — одна метрика потока (от симулятора или внешнего клиента).
type Event struct {
	Timestamp int64   `json:"timestamp"`
	CPU       float64 `json:"cpu"`
	RPS       float64 `json:"rps"`
	// Injected — событие порождено инжекцией аномалии (для учёта TP/FP).
	Injected bool `json:"-"`
	// Internal — событие из внутреннего синтетического генератора.
	Internal bool `json:"-"`
}

// Stats — срез состояния аналитики для /analyze и Redis-снапшота.
type Stats struct {
	Count      int     `json:"count"`
	Mean       float64 `json:"rolling_average"`
	Prediction float64 `json:"prediction"`
	Sigma      float64 `json:"sigma"`
	ZScore     float64 `json:"z_score_last"`
	Anomaly    bool    `json:"anomaly"`
	Anomalies  int     `json:"total_anomalies"`
	Accuracy   float64 `json:"accuracy_pct"`
	FP         float64 `json:"false_positive_pct"`
}

// Analyzer считает rolling average, z-score, точность прогноза (MAPE)
// и долю ложных срабатываний на скользящем окне. Все методы потокобезопасны.
type Analyzer struct {
	mu            sync.Mutex
	vals          []float64
	lastPred      float64
	hasPred       bool
	mapeSum       float64
	mapeN         int
	anomalies     int
	injFlagged    int
	normalFlagged int
	normalTotal   int

	// Кольцевой буфер последних RuleWindow вердиктов порога.
	hits   [RuleWindow]bool
	hitN   int
	hitIdx int
}

func New() *Analyzer { return &Analyzer{} }

func accuracyFrom(mapeSum float64, mapeN int) float64 {
	if mapeN == 0 {
		return 0
	}
	return 100.0 * (1.0 - math.Min(mapeSum/float64(mapeN), 1.0))
}

func fpFrom(flagged, total int) float64 {
	if total == 0 {
		return 0
	}
	return 100.0 * float64(flagged) / float64(total)
}

// recordHit запоминает вердикт порога и возвращает итог решения «2 из 3».
func (a *Analyzer) recordHit(hit bool) bool {
	a.hits[a.hitIdx] = hit
	a.hitIdx = (a.hitIdx + 1) % RuleWindow
	if a.hitN < RuleWindow {
		a.hitN++
	}
	if a.hitN < RuleWindow {
		return false // окно правила ещё не заполнено — не аномалия
	}
	n := 0
	for _, h := range a.hits {
		if h {
			n++
		}
	}
	return n >= RuleHits
}

// Push обрабатывает очередное значение RPS и возвращает текущую статистику.
//
// Детекция односторонняя (z > 2σ): аномалией считается всплеск нагрузки.
// Это осознанное решение, а не упрощение. Rolling average по окну 50 включает
// инжектированные партии, поэтому сразу после окончания партии среднее окна
// остаётся завышенным, и обычные события получают большой ОТРИЦАТЕЛЬНЫЙ
// z-score — это восстановление окна после аномалии, а не новая аномалия.
// Раньше |z| > 2 отмечал такие события как аномалии, и они попадали в FP
// кластерами по 10–20 событий на каждую партию — это и давало 13,6% FP.
// Односторонний порог отсекает весь кластер восстановления, при этом
// инжектированные всплески (положительные z) детектируются как прежде.
func (a *Analyzer) Push(ev Event) Stats {
	a.mu.Lock()
	defer a.mu.Unlock()

	v := ev.RPS
	n := len(a.vals)

	var st Stats
	st.Count = n
	if n > 0 {
		var sum float64
		for _, x := range a.vals {
			sum += x
		}
		st.Mean = sum / float64(n)
	}
	if n >= 2 {
		var sq float64
		for _, x := range a.vals {
			sq += x * x
		}
		variance := sq/float64(n) - st.Mean*st.Mean
		if variance < 0 {
			variance = 0
		}
		st.Sigma = math.Sqrt(variance)
	}
	if n >= 2 && st.Sigma > 0 {
		st.ZScore = (v - st.Mean) / st.Sigma
		st.Anomaly = a.recordHit(st.ZScore > ZThreshold)
		if st.Anomaly {
			a.anomalies++
			if ev.Internal {
				if ev.Injected {
					a.injFlagged++
				} else {
					a.normalFlagged++
				}
			}
		}
	}

	// Точность прогноза: прошлый прогноз сравнивается с фактическим значением.
	if a.hasPred {
		mape := math.Abs(a.lastPred-v) / math.Max(math.Abs(v), 1)
		a.mapeSum += mape
		a.mapeN++
	}
	st.Accuracy = accuracyFrom(a.mapeSum, a.mapeN)
	if ev.Internal && !ev.Injected {
		a.normalTotal++
	}
	st.FP = fpFrom(a.normalFlagged, a.normalTotal)

	// Обновляем окно; прогноз на следующий шаг — среднее по окну (rolling average).
	a.vals = append(a.vals, v)
	if len(a.vals) > WindowSize {
		a.vals = a.vals[1:]
	}
	st.Prediction = st.Mean
	a.lastPred = st.Prediction
	a.hasPred = true
	return st
}

// Snapshot возвращает статистику без обработки нового события.
func (a *Analyzer) Snapshot() Stats {
	a.mu.Lock()
	defer a.mu.Unlock()

	var st Stats
	st.Count = len(a.vals)
	if st.Count > 0 {
		var sum float64
		for _, x := range a.vals {
			sum += x
		}
		st.Mean = sum / float64(st.Count)
	}
	st.Prediction = st.Mean
	st.Anomalies = a.anomalies
	st.Accuracy = accuracyFrom(a.mapeSum, a.mapeN)
	st.FP = fpFrom(a.normalFlagged, a.normalTotal)
	return st
}
