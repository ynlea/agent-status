package store

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// 单次调用的速度与首字延时计算常量，全后端统一口径。
const (
	minStreamDurationMs      int64   = 500
	minStreamOutputTokens    int64   = 20
	bufferedTailMaxStreamMs  int64   = 1500
	bufferedTailMaxRatio     float64 = 0.06
	bufferedTailMinOutput    int64   = 500
	robustPeakMinStreamMs    int64   = 3000
	robustPeakMinOutput      int64   = 100
	robustPeakMinFenceCount  int     = 5
	robustPeakIQRFactor      float64 = 1.5
	maxReasonableTimingMs    int64   = 3600 * 1000
	cacheAnomalyMaxGap               = 3 * time.Minute
	cacheAnomalyMinPrevHit   int64   = 4000
	cacheAnomalyMinPrevRate  float64 = 0.50
	cacheAnomalyMinNewInput  int64   = 16000
	cacheAnomalyMaxKeepRatio float64 = 0.60
	maxSessionContextPoints  int     = 240
)

// SingleCallSpeed 封装单次调用规范化后的计时与速度派生结果。
type SingleCallSpeed struct {
	EffectiveOutput int64
	DurationMs      int64
	TTFTMs          int64
	StreamingMs     int64
	TPSDurationMs   int64
	TPS             *float64
	WholeTPS        *float64
	TPSMode         string // "stream" | "whole" | ""
	BufferedTail    bool
}

func round1(v float64) float64 {
	return math.Round(v*10) / 10
}

func clampTimingMs(ms int64) int64 {
	if ms <= 0 {
		return 0
	}
	if ms > maxReasonableTimingMs {
		return 0
	}
	return ms
}

// normalizeTimingTriple 统一规整单次调用的三元计时（duration_ms / ttft_ms / streaming_ms），
// 确保满足 ttft_ms <= duration_ms、streaming_ms <= duration_ms 且 ttft_ms + streaming_ms <= duration_ms。
func normalizeTimingTriple(durationMs, ttftMs, streamingMs int64) (dur, ttft, stream int64) {
	dur = clampTimingMs(durationMs)
	ttft = clampTimingMs(ttftMs)
	stream = clampTimingMs(streamingMs)

	if dur == 0 && ttft > 0 && stream > 0 {
		dur = clampTimingMs(ttft + stream)
	}
	if stream == 0 && dur > 0 && ttft > 0 && dur > ttft {
		stream = dur - ttft
	}
	if ttft > 0 && dur > 0 && ttft > dur {
		// 异常数据保护：首字延时不可能大于总耗时，优先以两者较大值作为总耗时。
		dur = ttft
		stream = 0
	}
	if stream > 0 && dur > 0 && stream > dur {
		if ttft > 0 {
			if sum := clampTimingMs(ttft + stream); sum > 0 {
				dur = sum
			} else {
				stream = dur - ttft
			}
		} else {
			dur = stream
		}
	}
	if ttft > 0 && stream > 0 && dur > 0 && ttft+stream > dur {
		stream = dur - ttft
	}
	return dur, ttft, stream
}

// mergeTimingTriple 将增量回填或 OTel 计时补丁合并进已有事件计时三元组，保持严格内部自洽（绝不写出 ttft_ms > duration_ms）。
func mergeTimingTriple(oldDur, oldTTFT, oldStream, newDur, newTTFT, newStream int64) (dur, ttft, stream int64, changed bool) {
	origDur, origTTFT, origStream := oldDur, oldTTFT, oldStream
	oldDur, oldTTFT, oldStream = normalizeTimingTriple(oldDur, oldTTFT, oldStream)
	newDur, newTTFT, newStream = normalizeTimingTriple(newDur, newTTFT, newStream)

	dur, ttft, stream = oldDur, oldTTFT, oldStream
	if dur == 0 && newDur > 0 {
		dur = newDur
	}
	if ttft == 0 && newTTFT > 0 {
		ttft = newTTFT
	}
	if stream == 0 && newStream > 0 {
		stream = newStream
	}
	// 当旧记录仅有粗略 duration_ms 而新回填带来更大 ttft_ms 或 ttft+stream 时，优先用更完整的 incoming duration 或收敛 streaming_ms。
	if ttft > 0 && dur > 0 && ttft > dur {
		if newDur >= ttft {
			dur = newDur
		} else {
			dur = ttft
		}
	}
	if ttft > 0 && stream > 0 && dur > 0 && ttft+stream > dur {
		if newDur >= ttft+stream {
			dur = newDur
		} else {
			stream = dur - ttft
		}
	}
	dur, ttft, stream = normalizeTimingTriple(dur, ttft, stream)
	changed = dur != origDur || ttft != origTTFT || stream != origStream
	return dur, ttft, stream, changed
}

// IsBufferedTailFlush 识别缓冲瞬发毛刺：整体耗时较长，但最后极短时间内一次性刷出大量词元。
func IsBufferedTailFlush(effOut, streamingMs, durationMs int64) bool {
	return durationMs > 0 &&
		streamingMs > 0 &&
		streamingMs < bufferedTailMaxStreamMs &&
		float64(streamingMs)/float64(durationMs) < bufferedTailMaxRatio &&
		effOut >= bufferedTailMinOutput
}

// ResolveCallSpeed 计算单次调用的有效输出（含思考词元）、纯流式/含等待速度及口径标记。
func ResolveCallSpeed(outTokens, reasoningTokens, durationMs, ttftMs, streamingMs int64) SingleCallSpeed {
	if outTokens < 0 {
		outTokens = 0
	}
	if reasoningTokens < 0 {
		reasoningTokens = 0
	}
	effOut := outTokens + reasoningTokens
	dur, ttft, stream := normalizeTimingTriple(durationMs, ttftMs, streamingMs)

	buffered := IsBufferedTailFlush(effOut, stream, dur)
	isStreamed := stream >= minStreamDurationMs && effOut >= minStreamOutputTokens && !buffered

	tpsDur := dur
	if isStreamed {
		tpsDur = stream
	}

	var tpsPtr, wholePtr *float64
	mode := ""
	if effOut > 0 && dur > 0 {
		w := round1(float64(effOut) * 1000.0 / float64(dur))
		wholePtr = &w
	}
	if effOut > 0 && tpsDur > 0 {
		t := round1(float64(effOut) * 1000.0 / float64(tpsDur))
		tpsPtr = &t
		if isStreamed {
			mode = "stream"
		} else {
			mode = "whole"
		}
	}

	return SingleCallSpeed{
		EffectiveOutput: effOut,
		DurationMs:      dur,
		TTFTMs:          ttft,
		StreamingMs:     stream,
		TPSDurationMs:   tpsDur,
		TPS:             tpsPtr,
		WholeTPS:        wholePtr,
		TPSMode:         mode,
		BufferedTail:    buffered,
	}
}

type peakCandidate struct {
	effOut      int64
	streamingMs int64
	tps         float64
	wholeTPS    float64
	isStream    bool
}

// TimingAggregator 聚合一组调用记录的首字均值/分位数、加权平均速度与稳健峰值速度。
type TimingAggregator struct {
	genuineTTFT     []int64
	bufferedTTFT    []int64
	streamOut       int64
	streamMs        int64
	streamCount     int64
	wholeOut        int64
	wholeMs         int64
	wholeCount      int64
	totalDurationMs int64
	peaks           []peakCandidate
}

// Add 纳入单条调用记录。
func (a *TimingAggregator) Add(outTokens, reasoningTokens, durationMs, ttftMs, streamingMs int64) {
	if a == nil {
		return
	}
	sp := ResolveCallSpeed(outTokens, reasoningTokens, durationMs, ttftMs, streamingMs)
	a.totalDurationMs += sp.DurationMs
	if sp.TTFTMs > 0 {
		if sp.BufferedTail {
			a.bufferedTTFT = append(a.bufferedTTFT, sp.TTFTMs)
		} else {
			a.genuineTTFT = append(a.genuineTTFT, sp.TTFTMs)
		}
	}
	if sp.TPS != nil && sp.TPSDurationMs > 0 && sp.EffectiveOutput > 0 {
		if sp.TPSMode == "stream" {
			a.streamOut += sp.EffectiveOutput
			a.streamMs += sp.TPSDurationMs
			a.streamCount++
		} else {
			a.wholeOut += sp.EffectiveOutput
			a.wholeMs += sp.TPSDurationMs
			a.wholeCount++
		}
		wholeV := 0.0
		if sp.WholeTPS != nil {
			wholeV = *sp.WholeTPS
		}
		a.peaks = append(a.peaks, peakCandidate{
			effOut:      sp.EffectiveOutput,
			streamingMs: sp.StreamingMs,
			tps:         *sp.TPS,
			wholeTPS:    wholeV,
			isStream:    sp.TPSMode == "stream",
		})
	}
}

// AddEvent 直接纳入一条 UsageEvent。
func (a *TimingAggregator) AddEvent(e apitypes.UsageEvent) {
	a.Add(e.OutputTokens, e.ReasoningTokens, e.DurationMs, e.TTFTMs, e.StreamingMs)
}

// ApplyTo 将聚合结果写入 UsageMetrics（无样本字段保持 nil）。
func (a *TimingAggregator) ApplyTo(m *apitypes.UsageMetrics) {
	if a == nil || m == nil {
		return
	}
	m.TotalDurationMs = a.totalDurationMs

	ttftPool := a.genuineTTFT
	if len(ttftPool) == 0 {
		ttftPool = a.bufferedTTFT
	}
	if len(ttftPool) > 0 {
		sorted := make([]int64, len(ttftPool))
		copy(sorted, ttftPool)
		sort.Slice(sorted, func(i, j int) bool { return sorted[i] < sorted[j] })
		var sum int64
		for _, v := range sorted {
			sum += v
		}
		avg := int64(math.Round(float64(sum) / float64(len(sorted))))
		p50 := percentileInt64(sorted, 0.50)
		p90 := percentileInt64(sorted, 0.90)
		m.AvgTTFTMs = &avg
		m.P50TTFTMs = &p50
		m.P90TTFTMs = &p90
		m.TTFTCount = int64(len(sorted))
	}

	if a.streamMs > 0 && a.streamOut > 0 {
		avg := round1(float64(a.streamOut) * 1000.0 / float64(a.streamMs))
		m.AvgTPS = &avg
		m.TPSMode = "stream"
		m.TPSCount = a.streamCount
	} else if a.wholeMs > 0 && a.wholeOut > 0 {
		avg := round1(float64(a.wholeOut) * 1000.0 / float64(a.wholeMs))
		m.AvgTPS = &avg
		m.TPSMode = "whole"
		m.TPSCount = a.wholeCount
	}

	if pk, ok := robustPeakTPS(a.peaks); ok {
		v := round1(pk)
		m.PeakTPS = &v
	}
}

// ApplyQuantilesAndPeakOnly 仅用有界近期样本补齐分位数（P50/P90）与稳健峰值，保留物化表已算好的全量精确均值。
func (a *TimingAggregator) ApplyQuantilesAndPeakOnly(m *apitypes.UsageMetrics) {
	if a == nil || m == nil {
		return
	}
	ttftPool := a.genuineTTFT
	if len(ttftPool) == 0 {
		ttftPool = a.bufferedTTFT
	}
	if len(ttftPool) > 0 {
		sorted := make([]int64, len(ttftPool))
		copy(sorted, ttftPool)
		sort.Slice(sorted, func(i, j int) bool { return sorted[i] < sorted[j] })
		p50 := percentileInt64(sorted, 0.50)
		p90 := percentileInt64(sorted, 0.90)
		m.P50TTFTMs = &p50
		m.P90TTFTMs = &p90
	}
	if pk, ok := robustPeakTPS(a.peaks); ok {
		v := round1(pk)
		m.PeakTPS = &v
	}
}

func percentileInt64(sorted []int64, p float64) int64 {
	if len(sorted) == 0 {
		return 0
	}
	if len(sorted) == 1 {
		return sorted[0]
	}
	pos := float64(len(sorted)-1) * p
	lo := int(math.Floor(pos))
	hi := int(math.Ceil(pos))
	if lo == hi {
		return sorted[lo]
	}
	v := float64(sorted[lo]) + float64(sorted[hi]-sorted[lo])*(pos-float64(lo))
	return int64(math.Round(v))
}

func quantileFloat64(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	if len(sorted) == 1 {
		return sorted[0]
	}
	pos := float64(len(sorted)-1) * p
	lo := int(math.Floor(pos))
	hi := int(math.Ceil(pos))
	if lo == hi {
		return sorted[lo]
	}
	return sorted[lo] + (sorted[hi]-sorted[lo])*(pos-float64(lo))
}

// robustPeakTPS 优先筛选持续流式样本，再通过 IQR 四分位距过滤异常高尖刺后取最大值。
func robustPeakTPS(candidates []peakCandidate) (float64, bool) {
	if len(candidates) == 0 {
		return 0, false
	}
	sustained := make([]peakCandidate, 0, len(candidates))
	for _, c := range candidates {
		if c.isStream && c.streamingMs >= robustPeakMinStreamMs && c.effOut >= robustPeakMinOutput {
			sustained = append(sustained, c)
		}
	}
	pool := sustained
	if len(pool) == 0 {
		pool = candidates
	}
	maxOf := func(list []peakCandidate) (float64, bool) {
		if len(list) == 0 {
			return 0, false
		}
		best := list[0].tps
		for _, item := range list[1:] {
			if item.tps > best {
				best = item.tps
			}
		}
		return best, best > 0 && !math.IsNaN(best) && !math.IsInf(best, 0)
	}
	if len(pool) < robustPeakMinFenceCount {
		return maxOf(pool)
	}
	sorted := make([]float64, len(pool))
	for i, c := range pool {
		sorted[i] = c.tps
	}
	sort.Float64s(sorted)
	q1 := quantileFloat64(sorted, 0.25)
	q3 := quantileFloat64(sorted, 0.75)
	fence := math.Max(q3+robustPeakIQRFactor*(q3-q1), q3*1.25)
	accepted := make([]peakCandidate, 0, len(pool))
	for _, c := range pool {
		if c.tps <= fence || (c.wholeTPS > 0 && c.wholeTPS >= c.tps*0.5) {
			accepted = append(accepted, c)
		}
	}
	if len(accepted) > 0 {
		return maxOf(accepted)
	}
	last := sorted[len(sorted)-1]
	return last, last > 0
}

// hourlyTimingSums 保存按小时物化汇总表中可直接累加的计时与吞吐量总和。
type hourlyTimingSums struct {
	TTFTSumMs    int64
	TTFTCount    int64
	BufTTFTSumMs int64
	BufTTFTCount int64
	StreamOut    int64
	StreamMs     int64
	StreamCnt    int64
	WholeOut     int64
	WholeMs      int64
	WholeCnt     int64
	DurationMs   int64
}

func (h *hourlyTimingSums) add(o hourlyTimingSums) {
	h.TTFTSumMs += o.TTFTSumMs
	h.TTFTCount += o.TTFTCount
	h.BufTTFTSumMs += o.BufTTFTSumMs
	h.BufTTFTCount += o.BufTTFTCount
	h.StreamOut += o.StreamOut
	h.StreamMs += o.StreamMs
	h.StreamCnt += o.StreamCnt
	h.WholeOut += o.WholeOut
	h.WholeMs += o.WholeMs
	h.WholeCnt += o.WholeCnt
	h.DurationMs += o.DurationMs
}

func (h *hourlyTimingSums) addCall(outTokens, reasoningTokens, durationMs, ttftMs, streamingMs int64) {
	sp := ResolveCallSpeed(outTokens, reasoningTokens, durationMs, ttftMs, streamingMs)
	h.DurationMs += sp.DurationMs
	if sp.TTFTMs > 0 {
		if sp.BufferedTail {
			h.BufTTFTSumMs += sp.TTFTMs
			h.BufTTFTCount++
		} else {
			h.TTFTSumMs += sp.TTFTMs
			h.TTFTCount++
		}
	}
	if sp.TPS != nil && sp.TPSDurationMs > 0 && sp.EffectiveOutput > 0 {
		if sp.TPSMode == "stream" {
			h.StreamOut += sp.EffectiveOutput
			h.StreamMs += sp.TPSDurationMs
			h.StreamCnt++
		} else {
			h.WholeOut += sp.EffectiveOutput
			h.WholeMs += sp.TPSDurationMs
			h.WholeCnt++
		}
	}
}

func (h hourlyTimingSums) totalTimedSamples() int64 {
	n := h.TTFTCount + h.BufTTFTCount
	if tps := h.StreamCnt + h.WholeCnt; tps > n {
		n = tps
	}
	return n
}

func (h hourlyTimingSums) applyAveragesTo(m *apitypes.UsageMetrics) {
	if m == nil {
		return
	}
	if h.DurationMs > 0 && m.TotalDurationMs == 0 {
		m.TotalDurationMs = h.DurationMs
	}
	if m.AvgTTFTMs == nil {
		if h.TTFTCount > 0 {
			avg := int64(math.Round(float64(h.TTFTSumMs) / float64(h.TTFTCount)))
			m.AvgTTFTMs = &avg
			m.TTFTCount = h.TTFTCount
		} else if h.BufTTFTCount > 0 {
			avg := int64(math.Round(float64(h.BufTTFTSumMs) / float64(h.BufTTFTCount)))
			m.AvgTTFTMs = &avg
			m.TTFTCount = h.BufTTFTCount
		}
	}
	if m.AvgTPS == nil {
		if h.StreamMs > 0 && h.StreamOut > 0 {
			avg := round1(float64(h.StreamOut) * 1000.0 / float64(h.StreamMs))
			m.AvgTPS = &avg
			m.TPSMode = "stream"
			m.TPSCount = h.StreamCnt
		} else if h.WholeMs > 0 && h.WholeOut > 0 {
			avg := round1(float64(h.WholeOut) * 1000.0 / float64(h.WholeMs))
			m.AvgTPS = &avg
			m.TPSMode = "whole"
			m.TPSCount = h.WholeCnt
		}
	}
}

// BuildSessionContextTrace 构建会话逐次上下文轨迹并检测短时间内疑似缓存失效跳变。
func BuildSessionContextTrace(events []apitypes.UsageEvent) ([]apitypes.SessionContextPoint, int) {
	if len(events) == 0 {
		return nil, 0
	}
	type prevState struct {
		at       time.Time
		cacheHit int64
		rate     float64
	}
	lastByKey := map[string]prevState{}
	points := make([]apitypes.SessionContextPoint, 0, len(events))
	anomalies := 0

	for _, e := range events {
		ctxTok := e.InputTokens + e.CacheHitTokens + e.CacheWriteTokens
		var ratePtr *float64
		rate := 0.0
		if ctxTok > 0 {
			r := float64(e.CacheHitTokens) / float64(ctxTok)
			rate = r
			ratePtr = &r
		}
		tier := PromptContextTier(e.InputTokens, e.CacheHitTokens, e.CacheWriteTokens)
		sp := ResolveCallSpeed(e.OutputTokens, e.ReasoningTokens, e.DurationMs, e.TTFTMs, e.StreamingMs)

		pt := apitypes.SessionContextPoint{
			At:             e.OccurredAt.UTC(),
			Model:          e.Model,
			ContextTokens:  ctxTok,
			InputTokens:    e.InputTokens,
			CacheHitTokens: e.CacheHitTokens,
			CacheHitRate:   ratePtr,
			PromptTier:     tier,
			TTFTMs:         sp.TTFTMs,
			TPS:            sp.TPS,
			TPSMode:        sp.TPSMode,
		}

		// 按 (子会话, 模型) 独立追踪，避免子代理与主会话交替触发误报。
		trackKey := e.SessionID + "\x00" + strings.ToLower(strings.TrimSpace(e.Model))
		if prev, ok := lastByKey[trackKey]; ok && ctxTok > 0 {
			gap := e.OccurredAt.Sub(prev.at)
			if gap >= 0 && gap <= cacheAnomalyMaxGap &&
				prev.cacheHit >= cacheAnomalyMinPrevHit &&
				prev.rate >= cacheAnomalyMinPrevRate &&
				e.InputTokens >= cacheAnomalyMinNewInput &&
				rate < prev.rate*cacheAnomalyMaxKeepRatio {
				anomalies++
				pr := prev.rate
				pt.CacheAnomaly = true
				pt.PrevCacheRate = &pr
				pt.AnomalyReason = fmt.Sprintf(
					"%.0f%% → %.0f%%（新增未命中 %s）",
					prev.rate*100, rate*100, formatCompactTokenCount(e.InputTokens),
				)
			}
		}
		if ctxTok > 0 {
			lastByKey[trackKey] = prevState{
				at:       e.OccurredAt,
				cacheHit: e.CacheHitTokens,
				rate:     rate,
			}
		}
		points = append(points, pt)
	}

	if len(points) <= maxSessionContextPoints {
		return points, anomalies
	}
	// 超长会话保留首尾与全部缓存异常点，其余按均匀步长下采样，控制响应体积。
	keep := make([]bool, len(points))
	keep[0] = true
	keep[len(points)-1] = true
	for i, pt := range points {
		if pt.CacheAnomaly {
			keep[i] = true
		}
	}
	step := float64(len(points)-1) / float64(maxSessionContextPoints-1)
	for k := 0; k < maxSessionContextPoints; k++ {
		idx := int(math.Round(float64(k) * step))
		if idx >= 0 && idx < len(points) {
			keep[idx] = true
		}
	}
	out := make([]apitypes.SessionContextPoint, 0, maxSessionContextPoints)
	for i, pt := range points {
		if keep[i] {
			out = append(out, pt)
		}
	}
	return out, anomalies
}

func formatCompactTokenCount(n int64) string {
	switch {
	case n >= 1_000_000:
		return fmt.Sprintf("%.1fM", float64(n)/1_000_000.0)
	case n >= 1_000:
		return fmt.Sprintf("%.1fK", float64(n)/1_000.0)
	default:
		return fmt.Sprintf("%d", n)
	}
}

const timingPatchMatchWindow = 15 * time.Second

// sanitizeTimingPatch 校验并规整 OTel 计时补丁。
func sanitizeTimingPatch(raw apitypes.UsageTimingPatch) (apitypes.UsageTimingPatch, bool) {
	p := raw
	p.Agent = strings.ToLower(strings.TrimSpace(p.Agent))
	if p.Agent == "" || p.OccurredAt.IsZero() {
		return p, false
	}
	p.Model = strings.TrimSpace(p.Model)
	p.ResponseModel = sanitizeResponseModel(p.ResponseModel)
	p.SessionID = strings.TrimSpace(p.SessionID)
	p.DurationMs, p.TTFTMs, p.StreamingMs = normalizeTimingTriple(p.DurationMs, p.TTFTMs, p.StreamingMs)
	if p.DurationMs == 0 && p.TTFTMs == 0 && p.StreamingMs == 0 && p.ResponseModel == "" {
		return p, false
	}
	return p, true
}

func timingModelsCompatible(a, b string) bool {
	la := strings.ToLower(strings.TrimSpace(a))
	lb := strings.ToLower(strings.TrimSpace(b))
	if la == "" || lb == "" || isUnknownUsageModel(la) || isUnknownUsageModel(lb) {
		return true
	}
	if la == lb {
		return true
	}
	if i := strings.LastIndex(la, "/"); i >= 0 {
		la = la[i+1:]
	}
	if i := strings.LastIndex(lb, "/"); i >= 0 {
		lb = lb[i+1:]
	}
	return la == lb || strings.HasPrefix(la, lb) || strings.HasPrefix(lb, la)
}

// scoreTimingPatchCandidate 返回匹配分值（<0 表示不可匹配），用于避免并发调用错误串绑。
func scoreTimingPatchCandidate(
	patch apitypes.UsageTimingPatch,
	evModel, evResponseModel, evSessionID string,
	evOccurredAt time.Time,
	evOut, evReason, evDur, evTTFT, evStream int64,
) (score int, diffMs int64) {
	// 至少要能补全一个缺失字段（耗时指标或上游返回模型）
	canFill := (evDur == 0 && patch.DurationMs > 0) ||
		(evTTFT == 0 && patch.TTFTMs > 0) ||
		(evStream == 0 && patch.StreamingMs > 0) ||
		(evResponseModel == "" && patch.ResponseModel != "")
	if !canFill {
		return -1, 0
	}
	diff := evOccurredAt.Sub(patch.OccurredAt)
	if diff < 0 {
		diff = -diff
	}
	if diff > timingPatchMatchWindow {
		return -1, 0
	}
	if patch.SessionID != "" && evSessionID != "" && patch.SessionID != evSessionID {
		return -1, 0
	}
	modelMatch := timingModelsCompatible(patch.Model, evModel) ||
		(patch.ResponseModel != "" && timingModelsCompatible(patch.ResponseModel, evModel))
	if !modelMatch {
		return -1, 0
	}
	score = 100
	if patch.SessionID != "" && evSessionID == patch.SessionID {
		score += 500
	}
	if (patch.Model != "" && !isUnknownUsageModel(patch.Model) && strings.EqualFold(patch.Model, evModel)) ||
		(patch.ResponseModel != "" && strings.EqualFold(patch.ResponseModel, evModel)) {
		score += 300
	}
	effOut := evOut + evReason
	if patch.OutputTokens > 0 && effOut > 0 {
		if patch.OutputTokens == evOut || patch.OutputTokens == effOut {
			score += 1000
		} else {
			tol := effOut / 10
			if tol < 10 {
				tol = 10
			}
			d1 := patch.OutputTokens - evOut
			if d1 < 0 {
				d1 = -d1
			}
			d2 := patch.OutputTokens - effOut
			if d2 < 0 {
				d2 = -d2
			}
			if d1 <= tol || d2 <= tol {
				score += 200
			} else {
				return -1, 0
			}
		}
	}
	return score, diff.Milliseconds()
}
