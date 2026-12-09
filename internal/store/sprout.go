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
	// 每日抽花基础权重（常规约 21%，进阶约 33%，稀有约 40%，双传说典藏约 5.4% + 10 抽硬保底）。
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
)

func isLegendarySproutVariety(id string) bool {
	return id == "golden" || id == "aurora"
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
	case score >= 260:
		return "bloom"
	case score >= 100:
		return "flourish"
	case score >= 25:
		return "sprout"
	case score >= 1:
		return "germinate"
	default:
		return "seed"
	}
}

func computeSproutScore(realUsage, eventCount int64, sessionCount int) int64 {
	if realUsage < 0 {
		realUsage = 0
	}
	if eventCount < 0 {
		eventCount = 0
	}
	if sessionCount < 0 {
		sessionCount = 0
	}
	raw := realUsage/200000 + eventCount + int64(sessionCount)*8
	if raw > 0 {
		return raw
	}
	if realUsage > 0 || eventCount > 0 || sessionCount > 0 {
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

// drawSproutVariety 执行带 10 抽双传说硬保底、未解锁加权与近 2 次防连重的抽花算法。
func drawSproutVariety(
	seed uint64,
	pityCount int,
	unlocked map[string]bool,
	recent []string,
	affinityTraits []string,
) (variety string, isPity bool) {
	if pityCount+1 >= apitypes.SproutLotteryPityTarget {
		return pickPityLegendary(seed, unlocked), true
	}

	affinitySet := make(map[string]bool, len(affinityTraits))
	for _, t := range affinityTraits {
		affinitySet[t] = true
	}
	recentSet := make(map[string]bool, len(recent))
	for _, r := range recent {
		if r != "" && !isLegendarySproutVariety(r) {
			recentSet[r] = true
		}
	}

	weights := make([]int, len(sproutVarietyDisplayOrder))
	totalWeight := 0
	for i, id := range sproutVarietyDisplayOrder {
		w := sproutLotteryBaseWeights[id]
		if isLegendarySproutVariety(id) {
			// 第 8、9 抽软保底温和抬升双传说概率，第 10 抽在上方 100% 硬保底优先补齐未解锁传说。
			switch pityCount {
			case 7:
				w = 65
			case 8:
				w = 125
			}
			if !unlocked[id] {
				w = w * 165 / 100
			}
		} else {
			if !unlocked[id] {
				w = w * 185 / 100
			}
			if affinitySet[id] {
				w = w * 125 / 100
			}
			if recentSet[id] {
				w = 0
			}
		}
		if w < 0 {
			w = 0
		}
		weights[i] = w
		totalWeight += w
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

func localTodayStr(nowUTC time.Time, tzOffsetMin int) (string, time.Time) {
	tzOff := time.Duration(clampTZOffsetMin(tzOffsetMin)) * time.Minute
	localNow := nowUTC.UTC().Add(tzOff)
	todayStr := localNow.Format("2006-01-02")
	todayDate := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, time.UTC)
	return todayStr, todayDate
}

type sproutLotteryEval struct {
	Garden            apitypes.SproutGardenResponse
	TodayScore        int64
	TodayAffinity     []string
	PityBeforeToday   int
	UnlockedBeforeNow map[string]bool
	RecentBeforeNow   []string
	AutoSettledDraws  []apitypes.SproutDayDraw
}

// evaluateSproutGarden 从起算日（profile.SinceDay）开始重放每日成长与抽花保底进度。
func evaluateSproutGarden(
	nowUTC time.Time,
	q apitypes.SproutGardenQuery,
	rawByDay map[string]*sproutDayRaw,
	profile apitypes.SproutProfile,
	notesByDay map[string]apitypes.SproutDayNote,
	drawsByDay map[string]apitypes.SproutDayDraw,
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

		todayScore        int64
		todayAffinity     []string
		pityBeforeToday   int
		unlockedBeforeNow = make(map[string]bool)
		recentBeforeNow   []string
		canDrawToday      bool
		drawnToday        bool
		todayVariety      string
		todayIsPity       bool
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
		score := computeSproutScore(m.RealUsage, m.EventCount, raw.SessionCount)
		existingDraw, hasDraw := drawsByDay[day]
		if hasDraw && isKnownSproutVariety(existingDraw.Variety) && score < 260 {
			score = 260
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

		if day == todayStr {
			todayScore = score
			todayAffinity = affinity
			pityBeforeToday = pityCount
			for k, v := range unlockedVarieties {
				if v {
					unlockedBeforeNow[k] = true
				}
			}
			recentBeforeNow = append([]string(nil), recentVarieties...)
		}

		var (
			variety     string
			drawPending bool
			isPity      bool
		)
		if stage == "bloom" {
			if hasDraw && isKnownSproutVariety(existingDraw.Variety) {
				variety = existingDraw.Variety
				isPity = existingDraw.IsPity
				recordDraw(day, variety, isPity)
				if day == todayStr {
					drawnToday = true
					todayVariety = variety
					todayIsPity = isPity
				}
			} else if day < todayStr {
				// 过去达标但未手动点击的日期自动按保底序列结算，避免漏抽损失。
				variety, isPity = drawSproutVariety(
					deterministicDaySeed(day, totalBlooms),
					pityCount,
					unlockedVarieties,
					recentVarieties,
					affinity,
				)
				autoSettled = append(autoSettled, apitypes.SproutDayDraw{
					Day:     day,
					Variety: variety,
					IsPity:  isPity,
					DrawnAt: day + "T23:59:59Z",
				})
				recordDraw(day, variety, isPity)
			} else {
				// 今日已满 260 分但尚未抽花：留给用户手动点击抽取揭晓。
				drawPending = true
				canDrawToday = true
			}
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
		if variety != "" && harvestedAt == "" && existingDraw.DrawnAt != "" {
			harvestedAt = existingDraw.DrawnAt
		}
		specimensByDay[day] = apitypes.SproutDaySpecimen{
			Day:             day,
			Score:           score,
			Stage:           stage,
			Variety:         variety,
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
			IsRecord:        isLegendarySproutVariety(variety),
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
		Version:         2,
		SinceDay:        sinceDay,
		PityCount:       pityCount,
		PityTarget:      apitypes.SproutLotteryPityTarget,
		RemainingToPity: remToPity,
		CanDrawToday:    canDrawToday,
		DrawnToday:      drawnToday,
		TodayVariety:    todayVariety,
		TodayIsPity:     todayIsPity,
	}

	todaySpec := specimensByDay[todayStr]
	forecast := buildLotteryTodayForecast(todaySpec, lottery, unlockedBeforeNow)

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
		Garden:            resp,
		TodayScore:        todayScore,
		TodayAffinity:     todayAffinity,
		PityBeforeToday:   pityBeforeToday,
		UnlockedBeforeNow: unlockedBeforeNow,
		RecentBeforeNow:   recentBeforeNow,
		AutoSettledDraws:  autoSettled,
	}
}

func buildLotteryTodayForecast(
	today apitypes.SproutDaySpecimen,
	lottery apitypes.SproutLotteryStatus,
	unlocked map[string]bool,
) apitypes.SproutTodayForecast {
	if lottery.CanDrawToday {
		if lottery.RemainingToPity <= 1 {
			if !unlocked["golden"] && unlocked["aurora"] {
				return apitypes.SproutTodayForecast{
					CandidateVariety: "golden",
					HintZh:           "今日养分已满，本次触发典藏保底，必出传说「鎏金繁花」",
				}
			}
			if unlocked["golden"] && !unlocked["aurora"] {
				return apitypes.SproutTodayForecast{
					CandidateVariety: "aurora",
					HintZh:           "今日养分已满，本次触发典藏保底，必出传说「极光星兰」",
				}
			}
			if !unlocked["golden"] && !unlocked["aurora"] {
				return apitypes.SproutTodayForecast{
					CandidateVariety: "golden",
					HintZh:           "今日养分已满，本次触发典藏保底，必出传说「鎏金繁花」",
				}
			}
			return apitypes.SproutTodayForecast{
				CandidateVariety: "aurora",
				HintZh:           "今日养分已满，本次触发典藏保底，必出传说典藏品种（鎏金繁花 / 极光星兰）",
			}
		}
		return apitypes.SproutTodayForecast{
			HintZh: fmt.Sprintf("今日已满 260 分，可抽取今日花朵（距典藏保底还差 %d 抽）", lottery.RemainingToPity),
		}
	}
	if lottery.DrawnToday {
		return apitypes.SproutTodayForecast{}
	}
	remain := int64(260) - today.Score
	if remain < 1 {
		remain = 1
	}
	if today.Score == 0 {
		return apitypes.SproutTodayForecast{
			HintZh: fmt.Sprintf("满 260 分即可抽取今日花朵（典藏保底 %d/%d）", lottery.PityCount, lottery.PityTarget),
		}
	}
	return apitypes.SproutTodayForecast{
		HintZh: fmt.Sprintf("再添 %d 分即可抽取今日花朵", remain),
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
