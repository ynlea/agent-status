package store

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/fnv"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ErrSproutInvalidInput 表示轻芽温室接口入参不合法、未满抽花条件或目标外观尚未解锁。
var ErrSproutInvalidInput = errors.New("invalid sprout request")

// 品种展示顺序（从常规到双传说典藏，共 12 种）。
var (
	sproutVarietyDisplayOrder = []string{
		"sunny",
		"dew",
		"moonlight",
		"sakura",
		"twin",
		"cloud",
		"frost",
		"amber",
		"lotus",
		"wisteria",
		"golden",
		"aurora",
	}
	sproutVarietyLabels = map[string]string{
		"sunny":     "晴日青芽",
		"dew":       "晨露早芽",
		"moonlight": "月光夜芽",
		"sakura":    "绯樱轻芽",
		"twin":      "双生连理芽",
		"cloud":     "云端双栖芽",
		"frost":     "霜晶灵芽",
		"amber":     "沉思琥珀芽",
		"lotus":     "青莲静芽",
		"wisteria":  "紫藤垂芽",
		"golden":    "鎏金繁花",
		"aurora":    "极光星兰",
	}
	// 每日抽花基础权重（常规约 21%，进阶约 33%，稀有约 40%，双传说典藏约 5.4% + 15 抽硬保底）。
	sproutLotteryBaseWeights = map[string]int{
		"sunny":     220,
		"dew":       115,
		"moonlight": 115,
		"sakura":    115,
		"twin":      70,
		"cloud":     70,
		"frost":     70,
		"amber":     70,
		"lotus":     70,
		"wisteria":  70,
		"golden":    28,
		"aurora":    28,
	}
	sproutLegendaryOrder = []string{"golden", "aurora"}
	sproutDrawThresholds = []int64{
		apitypes.SproutDrawThreshold1,
		apitypes.SproutDrawThreshold2,
		apitypes.SproutDrawThreshold3,
	}
)

func isLegendarySproutVariety(id string) bool {
	return id == "golden" || id == "aurora"
}

func sproutVarietyRarityRank(id string) int {
	switch id {
	case "golden", "aurora":
		return 3
	case "twin", "cloud", "frost", "amber", "lotus", "wisteria":
		return 2
	case "dew", "moonlight", "sakura":
		return 1
	case "sunny":
		return 0
	default:
		return -1
	}
}

func isRareOrLegendarySproutVariety(id string) bool {
	return sproutVarietyRarityRank(id) >= 2
}

func sproutDrawBonusMultiplier(slot int) float64 {
	switch {
	case slot >= 3:
		return 1.5
	case slot == 2:
		return 1.2
	default:
		return 1.0
	}
}

func sproutUnlockedDrawsFromScore(score int64) int {
	unlocked := 0
	for _, th := range sproutDrawThresholds {
		if score >= th {
			unlocked++
		}
	}
	return unlocked
}

func sproutThresholdForSlot(slot int) int64 {
	if slot <= 1 {
		return sproutDrawThresholds[0]
	}
	if slot >= len(sproutDrawThresholds) {
		return sproutDrawThresholds[len(sproutDrawThresholds)-1]
	}
	return sproutDrawThresholds[slot-1]
}

func sproutNextDrawThreshold(score int64) int64 {
	for _, th := range sproutDrawThresholds {
		if score < th {
			return th
		}
	}
	return 0
}

func normalizeDayDraws(raw []apitypes.SproutDayDraw) []apitypes.SproutDayDraw {
	if len(raw) == 0 {
		return nil
	}
	filtered := make([]apitypes.SproutDayDraw, 0, len(raw))
	for _, d := range raw {
		if !isKnownSproutVariety(d.Variety) {
			continue
		}
		filtered = append(filtered, d)
	}
	if len(filtered) == 0 {
		return nil
	}
	sort.SliceStable(filtered, func(i, j int) bool {
		si, sj := filtered[i].Slot, filtered[j].Slot
		if si <= 0 {
			si = i + 1
		}
		if sj <= 0 {
			sj = j + 1
		}
		if si != sj {
			return si < sj
		}
		return filtered[i].DrawnAt < filtered[j].DrawnAt
	})
	out := make([]apitypes.SproutDayDraw, 0, minInt(len(filtered), apitypes.SproutMaxDailyDraws))
	usedSlots := make(map[int]bool, apitypes.SproutMaxDailyDraws)
	for _, d := range filtered {
		slot := d.Slot
		if slot < 1 || slot > apitypes.SproutMaxDailyDraws || usedSlots[slot] {
			slot = 0
			for candidate := 1; candidate <= apitypes.SproutMaxDailyDraws; candidate++ {
				if !usedSlots[candidate] {
					slot = candidate
					break
				}
			}
		}
		if slot == 0 {
			break
		}
		usedSlots[slot] = true
		d.Slot = slot
		out = append(out, d)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Slot < out[j].Slot })
	return out
}

// pickPrimaryDayDraw 选出当日主展示标本：最高稀有度优先，同级取最新一抽。
func pickPrimaryDayDraw(draws []apitypes.SproutDayDraw) (apitypes.SproutDayDraw, bool) {
	if len(draws) == 0 {
		return apitypes.SproutDayDraw{}, false
	}
	best := draws[0]
	bestRank := sproutVarietyRarityRank(best.Variety)
	for _, d := range draws[1:] {
		r := sproutVarietyRarityRank(d.Variety)
		if r > bestRank || (r == bestRank && d.Slot >= best.Slot) {
			best = d
			bestRank = r
		}
	}
	return best, true
}

type sproutPotSpec struct {
	ID             string
	RequiredBlooms int
}

var sproutPotSpecs = []sproutPotSpec{
	{ID: "terracotta", RequiredBlooms: 0},
	{ID: "wicker", RequiredBlooms: 2},
	{ID: "obsidian", RequiredBlooms: 5},
	{ID: "porcelain", RequiredBlooms: 10},
	{ID: "celadon", RequiredBlooms: 15},
	{ID: "glass", RequiredBlooms: 22},
	{ID: "astral", RequiredBlooms: 30},
	{ID: "moss_stone", RequiredBlooms: 45},
}

type sproutTreeTier struct {
	Level          int
	Title          string
	RequiredBlooms int
}

var sproutTreeTiers = []sproutTreeTier{
	{Level: 1, Title: "萌芽见习", RequiredBlooms: 0},
	{Level: 2, Title: "晨露园丁", RequiredBlooms: 5},
	{Level: 3, Title: "温室主理人", RequiredBlooms: 15},
	{Level: 4, Title: "繁森守护者", RequiredBlooms: 30},
	{Level: 5, Title: "常青林主", RequiredBlooms: 60},
	{Level: 6, Title: "星海花匠", RequiredBlooms: 100},
}

var sproutBadgeOrder = []string{
	"first_bloom",
	"streak_7",
	"garden_30",
	"forest_100",
	"cache_master",
	"multi_device",
	"multi_agent",
	"record_breaker",
}

// sproutDayRaw 保存单自然日聚合后的原始行为指标（不含隐私对话内容）。
type sproutDayRaw struct {
	Day               string
	InputTokens       int64
	OutputTokens      int64
	ReasoningTokens   int64
	CacheWriteTokens  int64
	CacheHitTokens    int64
	EventCount        int64
	NightTokens       int64
	NightEvents       int64
	MorningTokens     int64
	MorningEvents     int64
	MachineUsage      map[string]int64
	MachineEvents     map[string]int64
	AgentUsage        map[string]int64
	AgentEvents       map[string]int64
	ProjectUsage      map[string]int64
	SessionCount      int
	LongestSessionSec int64
}

func newSproutDayRaw(day string) *sproutDayRaw {
	return &sproutDayRaw{
		Day:           day,
		MachineUsage:  make(map[string]int64),
		MachineEvents: make(map[string]int64),
		AgentUsage:    make(map[string]int64),
		AgentEvents:   make(map[string]int64),
		ProjectUsage:  make(map[string]int64),
	}
}

func (d *sproutDayRaw) addHourBucket(
	localHour int,
	machineID, agent string,
	inTok, outTok, reasonTok, cwTok, chTok, events int64,
) {
	if events <= 0 && inTok == 0 && outTok == 0 && reasonTok == 0 && cwTok == 0 && chTok == 0 {
		return
	}
	d.InputTokens += inTok
	d.OutputTokens += outTok
	d.ReasoningTokens += reasonTok
	d.CacheWriteTokens += cwTok
	d.CacheHitTokens += chTok
	d.EventCount += events

	m := metricsFromParts(inTok, outTok, reasonTok, cwTok, chTok, events)
	usage := m.RealUsage

	if localHour == 23 || (localHour >= 0 && localHour <= 4) {
		d.NightTokens += usage
		d.NightEvents += events
	}
	if localHour >= 5 && localHour <= 9 {
		d.MorningTokens += usage
		d.MorningEvents += events
	}
	if mid := strings.TrimSpace(machineID); mid != "" {
		d.MachineUsage[mid] += usage
		d.MachineEvents[mid] += events
	}
	if ag := strings.ToLower(strings.TrimSpace(agent)); ag != "" {
		d.AgentUsage[ag] += usage
		d.AgentEvents[ag] += events
	}
}

func sproutStageFromScore(score int64) string {
	switch {
	case score >= apitypes.SproutDrawThreshold1:
		return "bloom"
	case score >= 75:
		return "flourish"
	case score >= 25:
		return "sprout"
	case score >= 1:
		return "germinate"
	default:
		return "seed"
	}
}

// computeSproutScore 按等效产出加权计算单日成长分：
// - 输出与推理每满 10,000 记 1 分
// - 新输入与缓存写入每满 200,000 记 1 分
// - 缓存命中每满 5,000,000 记 1 分（大幅降权避免大上下文刷屏虚高）
// - 有效调用每 2 次记 1 分，主会话每个记 8 分；有任意活跃保底 1 分
func computeSproutScore(
	inputTokens, outputTokens, reasoningTokens, cacheWriteTokens, cacheHitTokens, eventCount int64,
	sessionCount int,
) int64 {
	if inputTokens < 0 {
		inputTokens = 0
	}
	if outputTokens < 0 {
		outputTokens = 0
	}
	if reasoningTokens < 0 {
		reasoningTokens = 0
	}
	if cacheWriteTokens < 0 {
		cacheWriteTokens = 0
	}
	if cacheHitTokens < 0 {
		cacheHitTokens = 0
	}
	if eventCount < 0 {
		eventCount = 0
	}
	if sessionCount < 0 {
		sessionCount = 0
	}
	raw := (outputTokens+reasoningTokens)/10000 +
		(inputTokens+cacheWriteTokens)/200000 +
		cacheHitTokens/5000000 +
		eventCount/2 +
		int64(sessionCount)*8
	if raw > 0 {
		return raw
	}
	if inputTokens > 0 || outputTokens > 0 || reasoningTokens > 0 ||
		cacheWriteTokens > 0 || cacheHitTokens > 0 || eventCount > 0 || sessionCount > 0 {
		return 1
	}
	return 0
}

func countActiveEntities(usageMap, eventMap map[string]int64) int {
	active := 0
	seen := make(map[string]struct{}, len(usageMap)+len(eventMap))
	for k := range usageMap {
		seen[k] = struct{}{}
	}
	for k := range eventMap {
		seen[k] = struct{}{}
	}
	for k := range seen {
		if eventMap[k] >= 3 || usageMap[k] >= 500000 {
			active++
		}
	}
	if active == 0 && len(seen) > 0 {
		return len(seen)
	}
	return active
}

func topMapKey(usageMap, eventMap map[string]int64) string {
	bestKey := ""
	var bestUsage int64 = -1
	var bestEvents int64 = -1
	for k := range usageMap {
		u := usageMap[k]
		e := eventMap[k]
		if u > bestUsage || (u == bestUsage && (e > bestEvents || (e == bestEvents && k < bestKey))) {
			bestKey = k
			bestUsage = u
			bestEvents = e
		}
	}
	if bestKey == "" {
		for k, e := range eventMap {
			if e > bestEvents || (e == bestEvents && (bestKey == "" || k < bestKey)) {
				bestKey = k
				bestEvents = e
			}
		}
	}
	return bestKey
}

func computeDayTimeRatios(raw *sproutDayRaw, realUsage int64) (nightRatio, morningRatio float64) {
	if realUsage > 0 {
		return float64(raw.NightTokens) / float64(realUsage),
			float64(raw.MorningTokens) / float64(realUsage)
	}
	if raw.EventCount > 0 {
		return float64(raw.NightEvents) / float64(raw.EventCount),
			float64(raw.MorningEvents) / float64(raw.EventCount)
	}
	return 0, 0
}

// qualifyDayAffinity 计算当日达标的协作特征（用于徽章点亮与轻微抽花亲和加成，不再强制锁死品种）。
func qualifyDayAffinity(
	raw *sproutDayRaw,
	m apitypes.UsageMetrics,
	machineCount, agentCount, streakDays int,
) []string {
	var traits []string
	if m.CacheHitRate != nil && *m.CacheHitRate >= 0.75 && m.RealUsage >= 10000000 {
		traits = append(traits, "frost")
	}
	if (raw.ReasoningTokens >= 20000 && raw.ReasoningTokens*5 >= raw.OutputTokens) ||
		raw.LongestSessionSec >= 5400 {
		traits = append(traits, "amber")
	}
	if machineCount >= 2 {
		traits = append(traits, "cloud")
	}
	if agentCount >= 2 {
		traits = append(traits, "twin")
	}
	if isSingleProjectDeepFocus(raw.ProjectUsage, m.RealUsage) {
		traits = append(traits, "lotus")
	}
	if streakDays >= 3 {
		traits = append(traits, "wisteria")
	}
	if raw.SessionCount >= 4 {
		traits = append(traits, "sakura")
	}
	nightRatio, morningRatio := computeDayTimeRatios(raw, m.RealUsage)
	if nightRatio >= 0.35 {
		traits = append(traits, "moonlight")
	}
	if morningRatio >= 0.35 {
		traits = append(traits, "dew")
	}
	return traits
}

func isSingleProjectDeepFocus(projectUsage map[string]int64, realUsage int64) bool {
	if realUsage < 12000000 || len(projectUsage) == 0 {
		return false
	}
	var total, top int64
	for _, u := range projectUsage {
		if u <= 0 {
			continue
		}
		total += u
		if u > top {
			top = u
		}
	}
	return total > 0 && top*100 >= total*85
}

func deterministicDaySeed(day string, ordinal int) uint64 {
	h := fnv.New64a()
	_, _ = h.Write([]byte("qingya-sprout-v2:" + day))
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], uint64(ordinal))
	_, _ = h.Write(b[:])
	return h.Sum64()
}

func cryptoRandSeed() uint64 {
	var b [8]byte
	if _, err := rand.Read(b[:]); err == nil {
		return binary.LittleEndian.Uint64(b[:])
	}
	return uint64(time.Now().UnixNano())
}

// pickPityLegendary 在双传说保底池中优先选出尚未解锁的传说品种（鎏金繁花 / 极光星兰）。
func pickPityLegendary(seed uint64, unlocked map[string]bool) string {
	var missing []string
	for _, id := range sproutLegendaryOrder {
		if !unlocked[id] {
			missing = append(missing, id)
		}
	}
	if len(missing) == 1 {
		return missing[0]
	}
	if len(missing) > 1 {
		return missing[0]
	}
	return sproutLegendaryOrder[int(seed%uint64(len(sproutLegendaryOrder)))]
}

// drawSproutVariety 执行带 15 抽双传说硬保底、档位稀有加成（1.0x/1.2x/1.5x）、未解锁加权、近 2 抽防连重与同日防重的抽花算法。
func drawSproutVariety(
	seed uint64,
	pityCount int,
	unlocked map[string]bool,
	recent []string,
	sameDayUsed []string,
	affinityTraits []string,
	drawSlot int,
) (variety string, isPity bool) {
	if pityCount+1 >= apitypes.SproutLotteryPityTarget {
		return pickPityLegendary(seed, unlocked), true
	}

	affinitySet := make(map[string]bool, len(affinityTraits))
	for _, t := range affinityTraits {
		affinitySet[t] = true
	}
	blockedSet := make(map[string]bool, len(recent)+len(sameDayUsed))
	for _, r := range recent {
		if r != "" && !isLegendarySproutVariety(r) {
			blockedSet[r] = true
		}
	}
	for _, s := range sameDayUsed {
		if s != "" && !isLegendarySproutVariety(s) {
			blockedSet[s] = true
		}
	}

	bonusPct := 100
	switch {
	case drawSlot >= 3:
		bonusPct = 150
	case drawSlot == 2:
		bonusPct = 120
	}

	buildWeights := func(ignoreBlocked bool) ([]int, int) {
		weights := make([]int, len(sproutVarietyDisplayOrder))
		totalWeight := 0
		for i, id := range sproutVarietyDisplayOrder {
			w := sproutLotteryBaseWeights[id]
			if isLegendarySproutVariety(id) {
				// 第 13、14 抽软保底温和抬升双传说概率，第 15 抽在上方 100% 硬保底优先补齐未解锁传说。
				switch pityCount {
				case apitypes.SproutLotteryPityTarget - 3:
					w = 65
				case apitypes.SproutLotteryPityTarget - 2:
					w = 125
				}
				if bonusPct > 100 {
					w = w * bonusPct / 100
				}
				if !unlocked[id] {
					w = w * 165 / 100
				}
			} else {
				if isRareOrLegendarySproutVariety(id) && bonusPct > 100 {
					w = w * bonusPct / 100
				}
				if !unlocked[id] {
					w = w * 185 / 100
				}
				if affinitySet[id] {
					w = w * 125 / 100
				}
				if !ignoreBlocked && blockedSet[id] {
					w = 0
				}
			}
			if w < 0 {
				w = 0
			}
			weights[i] = w
			totalWeight += w
		}
		return weights, totalWeight
	}

	weights, totalWeight := buildWeights(false)
	if totalWeight <= 0 {
		weights, totalWeight = buildWeights(true)
	}
	if totalWeight <= 0 {
		return "sunny", false
	}
	pick := int(seed % uint64(totalWeight))
	acc := 0
	for i, w := range weights {
		acc += w
		if pick < acc {
			return sproutVarietyDisplayOrder[i], false
		}
	}
	return "sunny", false
}

func isKnownSproutVariety(id string) bool {
	_, ok := sproutVarietyLabels[strings.TrimSpace(id)]
	return ok
}

func resolveTreeTier(totalBlooms int) (level int, title string, nextBlooms int) {
	cur := sproutTreeTiers[0]
	next := 0
	for i, tier := range sproutTreeTiers {
		if totalBlooms >= tier.RequiredBlooms {
			cur = tier
			if i+1 < len(sproutTreeTiers) {
				next = sproutTreeTiers[i+1].RequiredBlooms
			} else {
				next = 0
			}
		}
	}
	return cur.Level, cur.Title, next
}

func normalizeSproutWindowDays(days int) int {
	if days <= 0 {
		return 90
	}
	if days > 365 {
		return 365
	}
	return days
}

func normalizeSproutDay(raw string) (string, error) {
	d := strings.TrimSpace(raw)
	parsed, err := time.Parse("2006-01-02", d)
	if err != nil || parsed.Format("2006-01-02") != d {
		return "", fmt.Errorf("%w: invalid day %q (expected YYYY-MM-DD)", ErrSproutInvalidInput, raw)
	}
	return d, nil
}

func normalizeSproutNote(raw string) string {
	s := strings.TrimSpace(raw)
	if utf8.RuneCountInString(s) > 140 {
		s = string([]rune(s)[:140])
	}
	return s
}

func isKnownSproutPot(id string) bool {
	for _, p := range sproutPotSpecs {
		if p.ID == id {
			return true
		}
	}
	return false
}

func isKnownSproutBadge(id string) bool {
	for _, b := range sproutBadgeOrder {
		if b == id {
			return true
		}
	}
	return false
}

// validateAndNormalizeShowcaseSlots 校验用户提交的精选陈列架槽位（自由排序 + 单盆独立花器）。
func validateAndNormalizeShowcaseSlots(
	slots []apitypes.SproutShowcaseSlot,
	pots []apitypes.SproutPotStatus,
	sinceDay string,
) ([]apitypes.SproutShowcaseSlot, error) {
	if len(slots) > apitypes.SproutMaxShowcaseSlots {
		return nil, fmt.Errorf(
			"%w: showcase_slots cannot exceed %d items",
			ErrSproutInvalidInput,
			apitypes.SproutMaxShowcaseSlots,
		)
	}
	potUnlocked := make(map[string]bool, len(pots))
	for _, p := range pots {
		potUnlocked[p.ID] = p.Unlocked
	}
	seen := make(map[string]bool, len(slots))
	out := make([]apitypes.SproutShowcaseSlot, 0, len(slots))
	for _, item := range slots {
		normDay, err := normalizeSproutDay(item.Day)
		if err != nil {
			return nil, err
		}
		if sinceDay != "" && normDay < sinceDay {
			return nil, fmt.Errorf("%w: showcase day %q is before reset date %q", ErrSproutInvalidInput, normDay, sinceDay)
		}
		drawSlot := item.DrawSlot
		if drawSlot < 0 || drawSlot > apitypes.SproutMaxDailyDraws {
			return nil, fmt.Errorf("%w: invalid showcase draw_slot %d", ErrSproutInvalidInput, drawSlot)
		}
		key := fmt.Sprintf("%s#%d", normDay, drawSlot)
		if seen[key] {
			return nil, fmt.Errorf("%w: duplicate showcase slot %s", ErrSproutInvalidInput, key)
		}
		seen[key] = true

		potID := strings.TrimSpace(item.Pot)
		if potID != "" {
			if !isKnownSproutPot(potID) {
				return nil, fmt.Errorf("%w: unknown pot %q", ErrSproutInvalidInput, potID)
			}
			if !potUnlocked[potID] {
				return nil, fmt.Errorf("%w: pot %q is not unlocked yet", ErrSproutInvalidInput, potID)
			}
		}
		out = append(out, apitypes.SproutShowcaseSlot{
			Day:      normDay,
			DrawSlot: drawSlot,
			Pot:      potID,
		})
	}
	return out, nil
}

// sanitizeShowcaseSlots 在读取快照时清理失效的展示架槽位与未解锁花盆。
func sanitizeShowcaseSlots(
	slots []apitypes.SproutShowcaseSlot,
	potUnlocked map[string]bool,
	sinceDay string,
) []apitypes.SproutShowcaseSlot {
	if len(slots) == 0 {
		return nil
	}
	seen := make(map[string]bool, len(slots))
	out := make([]apitypes.SproutShowcaseSlot, 0, minInt(len(slots), apitypes.SproutMaxShowcaseSlots))
	for _, item := range slots {
		if len(out) >= apitypes.SproutMaxShowcaseSlots {
			break
		}
		normDay, err := normalizeSproutDay(item.Day)
		if err != nil {
			continue
		}
		if sinceDay != "" && normDay < sinceDay {
			continue
		}
		drawSlot := item.DrawSlot
		if drawSlot < 0 || drawSlot > apitypes.SproutMaxDailyDraws {
			drawSlot = 0
		}
		key := fmt.Sprintf("%s#%d", normDay, drawSlot)
		if seen[key] {
			continue
		}
		seen[key] = true
		potID := strings.TrimSpace(item.Pot)
		if potID != "" && (!isKnownSproutPot(potID) || !potUnlocked[potID]) {
			potID = ""
		}
		out = append(out, apitypes.SproutShowcaseSlot{
			Day:      normDay,
			DrawSlot: drawSlot,
			Pot:      potID,
		})
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func clampRatio01(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

// buildTodayTraitProgress 构造当日习惯亲和度进度列表，驱动「今日花缘微气候」提示与图鉴实时联动。
func buildTodayTraitProgress(
	raw *sproutDayRaw,
	m apitypes.UsageMetrics,
	machineCount, agentCount, streakDays int,
) []apitypes.SproutTraitProgress {
	if raw == nil {
		return nil
	}
	var traits []apitypes.SproutTraitProgress

	if m.CacheHitRate != nil && m.RealUsage > 0 {
		rate := *m.CacheHitRate
		qualified := rate >= 0.75 && m.RealUsage >= 10_000_000
		ratio := clampRatio01(rate / 0.75)
		if m.RealUsage < 10_000_000 {
			usageRatio := clampRatio01(float64(m.RealUsage) / 10_000_000.0)
			if usageRatio < ratio {
				ratio = usageRatio
			}
		}
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "frost",
			LabelZh:     "高缓存命中",
			CurrentText: fmt.Sprintf("缓存 %.0f%% / 75%%", rate*100),
			Ratio:       ratio,
			Qualified:   qualified,
		})
	}

	if agentCount > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "twin",
			LabelZh:     "多工具协同",
			CurrentText: fmt.Sprintf("%d / 2 工具", agentCount),
			Ratio:       clampRatio01(float64(agentCount) / 2.0),
			Qualified:   agentCount >= 2,
		})
	}

	if machineCount > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "cloud",
			LabelZh:     "多端接力",
			CurrentText: fmt.Sprintf("%d / 2 设备", machineCount),
			Ratio:       clampRatio01(float64(machineCount) / 2.0),
			Qualified:   machineCount >= 2,
		})
	}

	if raw.ReasoningTokens > 0 || raw.LongestSessionSec >= 1800 {
		qualified := (raw.ReasoningTokens >= 20_000 && raw.ReasoningTokens*5 >= raw.OutputTokens) ||
			raw.LongestSessionSec >= 5400
		ratio := clampRatio01(float64(raw.ReasoningTokens) / 20_000.0)
		durRatio := clampRatio01(float64(raw.LongestSessionSec) / 5400.0)
		if durRatio > ratio {
			ratio = durRatio
		}
		if qualified {
			ratio = 1.0
		}
		curText := fmt.Sprintf("推理 %dk / 20k", raw.ReasoningTokens/1000)
		if raw.LongestSessionSec >= 5400 || (raw.ReasoningTokens < 20_000 && raw.LongestSessionSec >= 1800) {
			curText = fmt.Sprintf("专注 %d / 90 分钟", raw.LongestSessionSec/60)
		}
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "amber",
			LabelZh:     "深度推演",
			CurrentText: curText,
			Ratio:       ratio,
			Qualified:   qualified,
		})
	}

	if raw.SessionCount > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "sakura",
			LabelZh:     "顺滑多轮",
			CurrentText: fmt.Sprintf("%d / 4 会话", raw.SessionCount),
			Ratio:       clampRatio01(float64(raw.SessionCount) / 4.0),
			Qualified:   raw.SessionCount >= 4,
		})
	}

	if streakDays > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "wisteria",
			LabelZh:     "连续活跃",
			CurrentText: fmt.Sprintf("连击 %d / 3 天", streakDays),
			Ratio:       clampRatio01(float64(streakDays) / 3.0),
			Qualified:   streakDays >= 3,
		})
	}

	nightRatio, morningRatio := computeDayTimeRatios(raw, m.RealUsage)
	if morningRatio > 0.05 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "dew",
			LabelZh:     "清晨灵感",
			CurrentText: fmt.Sprintf("晨间 %.0f%% / 35%%", morningRatio*100),
			Ratio:       clampRatio01(morningRatio / 0.35),
			Qualified:   morningRatio >= 0.35,
		})
	}
	if nightRatio > 0.05 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     "moonlight",
			LabelZh:     "深夜专注",
			CurrentText: fmt.Sprintf("深夜 %.0f%% / 35%%", nightRatio*100),
			Ratio:       clampRatio01(nightRatio / 0.35),
			Qualified:   nightRatio >= 0.35,
		})
	}

	if len(raw.ProjectUsage) > 0 && m.RealUsage > 0 {
		var total, top int64
		for _, u := range raw.ProjectUsage {
			if u <= 0 {
				continue
			}
			total += u
			if u > top {
				top = u
			}
		}
		if total > 0 {
			share := float64(top) / float64(total)
			qualified := isSingleProjectDeepFocus(raw.ProjectUsage, m.RealUsage)
			ratio := clampRatio01(share / 0.85)
			if m.RealUsage < 12_000_000 {
				uRatio := clampRatio01(float64(m.RealUsage) / 12_000_000.0)
				if uRatio < ratio {
					ratio = uRatio
				}
			}
			traits = append(traits, apitypes.SproutTraitProgress{
				Variety:     "lotus",
				LabelZh:     "单项目深耕",
				CurrentText: fmt.Sprintf("专注度 %.0f%% / 85%%", share*100),
				Ratio:       ratio,
				Qualified:   qualified,
			})
		}
	}

	sort.SliceStable(traits, func(i, j int) bool {
		if traits[i].Qualified != traits[j].Qualified {
			return traits[i].Qualified
		}
		return traits[i].Ratio > traits[j].Ratio
	})
	return traits
}

func localTodayStr(nowUTC time.Time, tzOffsetMin int) (string, time.Time) {
	tzOff := time.Duration(clampTZOffsetMin(tzOffsetMin)) * time.Minute
	localNow := nowUTC.UTC().Add(tzOff)
	todayStr := localNow.Format("2006-01-02")
	todayDate := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, time.UTC)
	return todayStr, todayDate
}

type sproutLotteryEval struct {
	Garden             apitypes.SproutGardenResponse
	TodayScore         int64
	TodayAffinity      []string
	PityBeforeNext     int
	UnlockedBeforeNext map[string]bool
	RecentBeforeNext   []string
	SameDayBeforeNext  []string
	AutoSettledDraws   []apitypes.SproutDayDraw
}

// evaluateSproutGarden 从起算日（profile.SinceDay）开始重放每日成长与多抽保底进度。
func evaluateSproutGarden(
	nowUTC time.Time,
	q apitypes.SproutGardenQuery,
	rawByDay map[string]*sproutDayRaw,
	profile apitypes.SproutProfile,
	notesByDay map[string]apitypes.SproutDayNote,
	drawsByDay map[string][]apitypes.SproutDayDraw,
) sproutLotteryEval {
	windowDays := normalizeSproutWindowDays(q.Days)
	todayStr, todayDate := localTodayStr(nowUTC, q.TZOffsetMin)
	sinceDay := strings.TrimSpace(profile.SinceDay)

	allDayKeys := make([]string, 0, len(rawByDay)+len(drawsByDay)+1)
	seenDay := make(map[string]bool, len(rawByDay)+len(drawsByDay)+1)
	for day := range rawByDay {
		if day <= todayStr && (sinceDay == "" || day >= sinceDay) {
			allDayKeys = append(allDayKeys, day)
			seenDay[day] = true
		}
	}
	for day := range drawsByDay {
		if day <= todayStr && (sinceDay == "" || day >= sinceDay) && !seenDay[day] {
			allDayKeys = append(allDayKeys, day)
			seenDay[day] = true
		}
	}
	if !seenDay[todayStr] {
		allDayKeys = append(allDayKeys, todayStr)
	}
	sort.Strings(allDayKeys)

	specimensByDay := make(map[string]apitypes.SproutDaySpecimen, len(allDayKeys))
	unlockedVarieties := make(map[string]bool)
	almanacMap := make(map[string]*apitypes.SproutVarietyProgress, len(sproutVarietyDisplayOrder))
	for _, id := range sproutVarietyDisplayOrder {
		almanacMap[id] = &apitypes.SproutVarietyProgress{ID: id}
	}

	var (
		totalBlooms     int
		totalActiveDays int
		totalScore      int64
		bestDayScore    int64
		bestDay         string
		prevActiveDate  time.Time
		runningStreak   int
		longestStreak   int
		pityCount       int
		recentVarieties []string
		autoSettled     []apitypes.SproutDayDraw

		streak7Day     string
		firstBloomDay  string
		garden30Day    string
		forest100Day   string
		cacheMasterDay string
		multiDeviceDay string
		multiAgentDay  string
		goldenBloomDay string
		activeDaySet   = make(map[string]bool)

		todayScore          int64
		todayAffinity       []string
		todayRawRef         *sproutDayRaw
		todayMetricsRef     apitypes.UsageMetrics
		todayMachineCount   int
		todayAgentCount     int
		pityBeforeNext      int
		unlockedBeforeNext  = make(map[string]bool)
		recentBeforeNext    []string
		sameDayBeforeNext   []string
		todayDrawsUnlocked  int
		todayDrawsUsed      int
		todayDrawsRemaining int
		todayDraws          []apitypes.SproutDayDraw
		canDrawToday        bool
		drawnToday          bool
		todayVariety        string
		todayIsPity         bool
	)

	pushRecent := func(v string) {
		if v == "" {
			return
		}
		recentVarieties = append(recentVarieties, v)
		if len(recentVarieties) > 2 {
			recentVarieties = recentVarieties[len(recentVarieties)-2:]
		}
	}

	recordDraw := func(day, variety string, isPity bool) {
		totalBlooms++
		if firstBloomDay == "" {
			firstBloomDay = day
		}
		if totalBlooms == 30 && garden30Day == "" {
			garden30Day = day
		}
		if totalBlooms == 100 && forest100Day == "" {
			forest100Day = day
		}
		unlockedVarieties[variety] = true
		if isLegendarySproutVariety(variety) {
			pityCount = 0
			if goldenBloomDay == "" {
				goldenBloomDay = day
			}
		} else {
			pityCount++
		}
		pushRecent(variety)
		if entry := almanacMap[variety]; entry != nil {
			entry.Unlocked = true
			entry.Count++
			if entry.FirstDay == "" {
				entry.FirstDay = day
			}
			entry.LastDay = day
		}
	}

	for _, day := range allDayKeys {
		raw := rawByDay[day]
		if raw == nil {
			raw = newSproutDayRaw(day)
		}
		m := metricsFromParts(
			raw.InputTokens,
			raw.OutputTokens,
			raw.ReasoningTokens,
			raw.CacheWriteTokens,
			raw.CacheHitTokens,
			raw.EventCount,
		)
		score := computeSproutScore(
			raw.InputTokens,
			raw.OutputTokens,
			raw.ReasoningTokens,
			raw.CacheWriteTokens,
			raw.CacheHitTokens,
			m.EventCount,
			raw.SessionCount,
		)
		dayDraws := normalizeDayDraws(drawsByDay[day])
		if len(dayDraws) > 0 {
			minFloor := sproutThresholdForSlot(len(dayDraws))
			if score < minFloor {
				score = minFloor
			}
		}
		unlockedDraws := sproutUnlockedDrawsFromScore(score)
		if len(dayDraws) > unlockedDraws {
			unlockedDraws = len(dayDraws)
		}
		stage := sproutStageFromScore(score)
		machineCount := countActiveEntities(raw.MachineUsage, raw.MachineEvents)
		agentCount := countActiveEntities(raw.AgentUsage, raw.AgentEvents)
		topAgent := topMapKey(raw.AgentUsage, raw.AgentEvents)
		topProject := topMapKey(raw.ProjectUsage, nil)
		// 先预推当日连击天数，供紫藤垂芽的连续活跃亲和判断使用。
		projectedStreak := 0
		if score >= 1 {
			if parsed, err := time.Parse("2006-01-02", day); err == nil {
				if !prevActiveDate.IsZero() && parsed.Sub(prevActiveDate) == 24*time.Hour {
					projectedStreak = runningStreak + 1
				} else {
					projectedStreak = 1
				}
			}
		}
		affinity := qualifyDayAffinity(raw, m, machineCount, agentCount, projectedStreak)

		sameDayVarieties := make([]string, 0, apitypes.SproutMaxDailyDraws)
		for _, d := range dayDraws {
			recordDraw(day, d.Variety, d.IsPity)
			sameDayVarieties = append(sameDayVarieties, d.Variety)
		}

		// 过去自然日若已达标但存在未手动抽取的档位，按保底序列自动补齐结算，避免漏抽损失。
		if day < todayStr && len(dayDraws) < unlockedDraws {
			for slot := len(dayDraws) + 1; slot <= unlockedDraws; slot++ {
				v, pity := drawSproutVariety(
					deterministicDaySeed(day, totalBlooms),
					pityCount,
					unlockedVarieties,
					recentVarieties,
					sameDayVarieties,
					affinity,
					slot,
				)
				settled := apitypes.SproutDayDraw{
					Day:     day,
					Slot:    slot,
					Variety: v,
					IsPity:  pity,
					DrawnAt: fmt.Sprintf("%sT23:59:%02dZ", day, 50+slot),
				}
				dayDraws = append(dayDraws, settled)
				autoSettled = append(autoSettled, settled)
				recordDraw(day, v, pity)
				sameDayVarieties = append(sameDayVarieties, v)
			}
		}

		drawsRemaining := unlockedDraws - len(dayDraws)
		if drawsRemaining < 0 {
			drawsRemaining = 0
		}

		primaryDraw, hasPrimary := pickPrimaryDayDraw(dayDraws)
		variety := ""
		isPity := false
		hasLegendary := false
		if hasPrimary {
			variety = primaryDraw.Variety
			isPity = primaryDraw.IsPity
			for _, d := range dayDraws {
				if d.IsPity {
					isPity = true
				}
				if isLegendarySproutVariety(d.Variety) {
					hasLegendary = true
				}
			}
		}
		drawPending := day == todayStr && drawsRemaining > 0

		if day == todayStr {
			todayScore = score
			todayAffinity = affinity
			todayRawRef = raw
			todayMetricsRef = m
			todayMachineCount = machineCount
			todayAgentCount = agentCount
			todayDrawsUnlocked = unlockedDraws
			todayDrawsUsed = len(dayDraws)
			todayDrawsRemaining = drawsRemaining
			todayDraws = append([]apitypes.SproutDayDraw(nil), dayDraws...)
			canDrawToday = drawsRemaining > 0
			drawnToday = len(dayDraws) > 0
			todayVariety = variety
			todayIsPity = isPity
			pityBeforeNext = pityCount
			for k, v := range unlockedVarieties {
				if v {
					unlockedBeforeNext[k] = true
				}
			}
			recentBeforeNext = append([]string(nil), recentVarieties...)
			sameDayBeforeNext = append([]string(nil), sameDayVarieties...)
		}

		for _, t := range affinity {
			switch t {
			case "frost":
				if cacheMasterDay == "" {
					cacheMasterDay = day
				}
			case "cloud":
				if multiDeviceDay == "" {
					multiDeviceDay = day
				}
			case "twin":
				if multiAgentDay == "" {
					multiAgentDay = day
				}
			}
		}

		if score >= 1 {
			totalActiveDays++
			totalScore += score
			activeDaySet[day] = true
			if score > bestDayScore {
				bestDayScore = score
				bestDay = day
			}
			if parsed, err := time.Parse("2006-01-02", day); err == nil {
				if !prevActiveDate.IsZero() && parsed.Sub(prevActiveDate) == 24*time.Hour {
					runningStreak++
				} else {
					runningStreak = 1
				}
				prevActiveDate = parsed
				if runningStreak > longestStreak {
					longestStreak = runningStreak
				}
				if runningStreak >= 7 && streak7Day == "" {
					streak7Day = day
				}
			}
		}

		noteEntry := notesByDay[day]
		harvestedAt := noteEntry.HarvestedAt
		if variety != "" && harvestedAt == "" && primaryDraw.DrawnAt != "" {
			harvestedAt = primaryDraw.DrawnAt
		}
		specimensByDay[day] = apitypes.SproutDaySpecimen{
			Day:             day,
			Score:           score,
			Stage:           stage,
			Variety:         variety,
			Draws:           append([]apitypes.SproutDayDraw(nil), dayDraws...),
			DrawCount:       len(dayDraws),
			DrawsUnlocked:   unlockedDraws,
			DrawsRemaining:  drawsRemaining,
			Traits:          affinity,
			DrawPending:     drawPending,
			IsPity:          isPity,
			RealUsage:       m.RealUsage,
			EventCount:      m.EventCount,
			SessionCount:    raw.SessionCount,
			CacheHitRate:    m.CacheHitRate,
			ReasoningTokens: raw.ReasoningTokens,
			MachineCount:    machineCount,
			AgentCount:      agentCount,
			TopAgent:        topAgent,
			TopProject:      topProject,
			IsRecord:        hasLegendary,
			Note:            noteEntry.Note,
			HarvestedAt:     harvestedAt,
			Pinned:          noteEntry.Pinned,
		}
	}

	currentStreak := 0
	cursor := todayDate
	if !activeDaySet[cursor.Format("2006-01-02")] {
		cursor = cursor.AddDate(0, 0, -1)
	}
	for activeDaySet[cursor.Format("2006-01-02")] {
		currentStreak++
		cursor = cursor.AddDate(0, 0, -1)
	}

	treeLevel, treeTitle, nextLevelBlooms := resolveTreeTier(totalBlooms)

	equippedPot := strings.TrimSpace(profile.EquippedPot)
	if !isKnownSproutPot(equippedPot) {
		equippedPot = "terracotta"
	}
	potUnlocked := make(map[string]bool, len(sproutPotSpecs))
	for _, spec := range sproutPotSpecs {
		potUnlocked[spec.ID] = totalBlooms >= spec.RequiredBlooms
	}
	if !potUnlocked[equippedPot] {
		equippedPot = "terracotta"
	}
	pots := make([]apitypes.SproutPotStatus, 0, len(sproutPotSpecs))
	for _, spec := range sproutPotSpecs {
		pots = append(pots, apitypes.SproutPotStatus{
			ID:             spec.ID,
			RequiredBlooms: spec.RequiredBlooms,
			Unlocked:       potUnlocked[spec.ID],
			Equipped:       spec.ID == equippedPot,
		})
	}

	badgeDefs := []struct {
		id       string
		progress int
		target   int
		day      string
	}{
		{"first_bloom", minInt(totalBlooms, 1), 1, firstBloomDay},
		{"streak_7", minInt(longestStreak, 7), 7, streak7Day},
		{"garden_30", minInt(totalBlooms, 30), 30, garden30Day},
		{"forest_100", minInt(totalBlooms, 100), 100, forest100Day},
		{"cache_master", boolToInt(cacheMasterDay != ""), 1, cacheMasterDay},
		{"multi_device", boolToInt(multiDeviceDay != ""), 1, multiDeviceDay},
		{"multi_agent", boolToInt(multiAgentDay != ""), 1, multiAgentDay},
		{"record_breaker", boolToInt(goldenBloomDay != ""), 1, goldenBloomDay},
	}
	featuredBadge := strings.TrimSpace(profile.FeaturedBadge)
	badges := make([]apitypes.SproutBadgeStatus, 0, len(badgeDefs))
	featuredValid := false
	for _, bd := range badgeDefs {
		unlocked := bd.progress >= bd.target
		if unlocked && bd.id == featuredBadge {
			featuredValid = true
		}
		badges = append(badges, apitypes.SproutBadgeStatus{
			ID:          bd.id,
			Unlocked:    unlocked,
			Progress:    bd.progress,
			Target:      bd.target,
			UnlockedDay: bd.day,
			Featured:    unlocked && bd.id == featuredBadge,
		})
	}
	if !featuredValid {
		featuredBadge = ""
	}

	startDate := todayDate.AddDate(0, 0, -(windowDays - 1))
	windowList := make([]apitypes.SproutDaySpecimen, 0, windowDays)
	for i := 0; i < windowDays; i++ {
		dayKey := startDate.AddDate(0, 0, i).Format("2006-01-02")
		if sp, ok := specimensByDay[dayKey]; ok && (sinceDay == "" || dayKey >= sinceDay) {
			windowList = append(windowList, sp)
		} else {
			var noteEntry apitypes.SproutDayNote
			if sinceDay == "" || dayKey >= sinceDay {
				noteEntry = notesByDay[dayKey]
			}
			windowList = append(windowList, apitypes.SproutDaySpecimen{
				Day:         dayKey,
				Stage:       "seed",
				Note:        noteEntry.Note,
				HarvestedAt: noteEntry.HarvestedAt,
				Pinned:      noteEntry.Pinned,
			})
		}
	}

	almanac := make([]apitypes.SproutVarietyProgress, 0, len(sproutVarietyDisplayOrder))
	for _, id := range sproutVarietyDisplayOrder {
		almanac = append(almanac, *almanacMap[id])
	}

	remToPity := apitypes.SproutLotteryPityTarget - pityCount
	if remToPity < 1 {
		remToPity = 1
	}
	lottery := apitypes.SproutLotteryStatus{
		Version:             3,
		SinceDay:            sinceDay,
		PityCount:           pityCount,
		PityTarget:          apitypes.SproutLotteryPityTarget,
		RemainingToPity:     remToPity,
		MaxDrawsPerDay:      apitypes.SproutMaxDailyDraws,
		DrawThresholds:      append([]int64(nil), sproutDrawThresholds...),
		TodayDrawsUnlocked:  todayDrawsUnlocked,
		TodayDrawsUsed:      todayDrawsUsed,
		TodayDrawsRemaining: todayDrawsRemaining,
		NextDrawScore:       sproutNextDrawThreshold(todayScore),
		TodayDraws:          todayDraws,
		CanDrawToday:        canDrawToday,
		DrawnToday:          drawnToday,
		TodayVariety:        todayVariety,
		TodayIsPity:         todayIsPity,
	}

	todaySpec := specimensByDay[todayStr]
	todayTraits := buildTodayTraitProgress(todayRawRef, todayMetricsRef, todayMachineCount, todayAgentCount, currentStreak)
	forecast := buildLotteryTodayForecast(todaySpec, lottery, unlockedBeforeNext, todayAffinity, todayTraits)
	sanitizedShowcase := sanitizeShowcaseSlots(profile.ShowcaseSlots, potUnlocked, sinceDay)

	resp := apitypes.SproutGardenResponse{
		Today:      todayStr,
		WindowDays: windowDays,
		Summary: apitypes.SproutGardenSummary{
			TotalBlooms:     totalBlooms,
			TotalActiveDays: totalActiveDays,
			TotalScore:      totalScore,
			CurrentStreak:   currentStreak,
			LongestStreak:   longestStreak,
			BestDayScore:    bestDayScore,
			BestDay:         bestDay,
			TreeLevel:       treeLevel,
			TreeTitle:       treeTitle,
			NextLevelBlooms: nextLevelBlooms,
		},
		Profile: apitypes.SproutProfile{
			EquippedPot:   equippedPot,
			FeaturedBadge: featuredBadge,
			ShowcaseSlots: sanitizedShowcase,
			SinceDay:      sinceDay,
			UpdatedAt:     profile.UpdatedAt,
		},
		Lottery:       lottery,
		TodayForecast: forecast,
		Days:          windowList,
		Almanac:       almanac,
		Pots:          pots,
		Badges:        badges,
	}

	return sproutLotteryEval{
		Garden:             resp,
		TodayScore:         todayScore,
		TodayAffinity:      todayAffinity,
		PityBeforeNext:     pityBeforeNext,
		UnlockedBeforeNext: unlockedBeforeNext,
		RecentBeforeNext:   recentBeforeNext,
		SameDayBeforeNext:  sameDayBeforeNext,
		AutoSettledDraws:   autoSettled,
	}
}

func buildLotteryTodayForecast(
	today apitypes.SproutDaySpecimen,
	lottery apitypes.SproutLotteryStatus,
	unlocked map[string]bool,
	affinity []string,
	traits []apitypes.SproutTraitProgress,
) apitypes.SproutTodayForecast {
	qualifying := append([]string(nil), affinity...)
	nextSlot := lottery.TodayDrawsUsed + 1
	bonus := sproutDrawBonusMultiplier(nextSlot)
	bonusSuffix := ""
	if bonus > 1.0 {
		bonusSuffix = fmt.Sprintf("（稀有与传说 %.1f×）", bonus)
	}

	if lottery.CanDrawToday {
		if lottery.RemainingToPity <= 1 {
			if !unlocked["golden"] && unlocked["aurora"] {
				return apitypes.SproutTodayForecast{
					CandidateVariety:    "golden",
					QualifyingVarieties: qualifying,
					HintZh:              "今日养分已达标，本次触发典藏保底，必出传说「鎏金繁花」",
					Traits:              traits,
				}
			}
			if unlocked["golden"] && !unlocked["aurora"] {
				return apitypes.SproutTodayForecast{
					CandidateVariety:    "aurora",
					QualifyingVarieties: qualifying,
					HintZh:              "今日养分已达标，本次触发典藏保底，必出传说「极光星兰」",
					Traits:              traits,
				}
			}
			if !unlocked["golden"] && !unlocked["aurora"] {
				return apitypes.SproutTodayForecast{
					CandidateVariety:    "golden",
					QualifyingVarieties: qualifying,
					HintZh:              "今日养分已达标，本次触发典藏保底，必出传说「鎏金繁花」",
					Traits:              traits,
				}
			}
			return apitypes.SproutTodayForecast{
				CandidateVariety:    "aurora",
				QualifyingVarieties: qualifying,
				HintZh:              "今日养分已达标，本次触发典藏保底，必出传说典藏品种（鎏金繁花 / 极光星兰）",
				Traits:              traits,
			}
		}
		return apitypes.SproutTodayForecast{
			QualifyingVarieties: qualifying,
			HintZh:              fmt.Sprintf("可抽取今日第 %d 朵花%s（距典藏保底还差 %d 抽）", nextSlot, bonusSuffix, lottery.RemainingToPity),
			Traits:              traits,
		}
	}
	if lottery.TodayDrawsUsed >= apitypes.SproutMaxDailyDraws {
		return apitypes.SproutTodayForecast{
			QualifyingVarieties: qualifying,
			HintZh:              fmt.Sprintf("今日 %d 抽已全部完成（典藏保底 %d/%d）", apitypes.SproutMaxDailyDraws, lottery.PityCount, lottery.PityTarget),
			Traits:              traits,
		}
	}
	nextTarget := sproutThresholdForSlot(nextSlot)
	remain := nextTarget - today.Score
	if remain < 1 {
		remain = 1
	}
	if today.Score == 0 {
		return apitypes.SproutTodayForecast{
			QualifyingVarieties: qualifying,
			HintZh: fmt.Sprintf("满 %d 分即可抽取第 1 朵花，每日最多 %d 抽（典藏保底 %d/%d）",
				apitypes.SproutDrawThreshold1, apitypes.SproutMaxDailyDraws, lottery.PityCount, lottery.PityTarget),
			Traits: traits,
		}
	}
	return apitypes.SproutTodayForecast{
		QualifyingVarieties: qualifying,
		HintZh:              fmt.Sprintf("再添 %d 分即可解锁第 %d 抽%s", remain, nextSlot, bonusSuffix),
		Traits:              traits,
	}
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}
