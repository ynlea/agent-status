package store

import (
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

// ErrSproutInvalidInput 表示轻芽温室接口入参不合法或目标外观尚未解锁。
var ErrSproutInvalidInput = errors.New("invalid sprout request")

// 品种定义与顺序（按稀有度从高到低匹配，图鉴展示按从常规到传说排序）。
var (
	sproutVarietyDisplayOrder = []string{
		"sunny",
		"dew",
		"moonlight",
		"twin",
		"cloud",
		"frost",
		"amber",
		"golden",
	}
	sproutVarietyPriority = []string{
		"golden",
		"frost",
		"amber",
		"cloud",
		"twin",
		"moonlight",
		"dew",
		"sunny",
	}
	sproutVarietyLabels = map[string]string{
		"sunny":     "晴日青芽",
		"dew":       "晨露早芽",
		"moonlight": "月光夜芽",
		"twin":      "双生连理芽",
		"cloud":     "云端双栖芽",
		"frost":     "霜晶灵芽",
		"amber":     "沉思琥珀芽",
		"golden":    "鎏金繁花",
	}
)

type sproutPotSpec struct {
	ID             string
	RequiredBlooms int
}

var sproutPotSpecs = []sproutPotSpec{
	{ID: "terracotta", RequiredBlooms: 0},
	{ID: "obsidian", RequiredBlooms: 5},
	{ID: "celadon", RequiredBlooms: 15},
	{ID: "astral", RequiredBlooms: 30},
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
	// 同时满足至少 3 次调用或 500k 用量，避免偶发心跳误触多端/多工具变体。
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

func qualifyDayTraits(
	raw *sproutDayRaw,
	m apitypes.UsageMetrics,
	score int64,
	prevBloomCount int,
	prevBestBloomScore int64,
	machineCount, agentCount int,
) (traits []string, isRecord bool) {
	if score >= 520 || (prevBloomCount >= 3 && score >= 360 && prevBestBloomScore >= 260 && score > prevBestBloomScore) {
		traits = append(traits, "golden")
		isRecord = true
	}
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
	nightRatio, morningRatio := computeDayTimeRatios(raw, m.RealUsage)
	if nightRatio >= 0.35 {
		traits = append(traits, "moonlight")
	}
	if morningRatio >= 0.35 {
		traits = append(traits, "dew")
	}
	return traits, isRecord
}

func pickPrimaryVariety(traits []string, unlocked map[string]bool) string {
	if len(traits) == 0 {
		return "sunny"
	}
	traitSet := make(map[string]bool, len(traits))
	for _, t := range traits {
		traitSet[t] = true
	}
	// 新鲜感优先：如果当天达标的稀有特征里有尚未点亮的品种，优先结出最高稀有度的新品种。
	for _, v := range sproutVarietyPriority {
		if traitSet[v] && !unlocked[v] {
			return v
		}
	}
	// 若全部已解锁，按稀有度优先级择一主品种。
	for _, v := range sproutVarietyPriority {
		if traitSet[v] {
			return v
		}
	}
	return "sunny"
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

// buildSproutGarden 从按日汇总的原始记录、同步装扮和每日手记推导完整温室快照。
func buildSproutGarden(
	nowUTC time.Time,
	q apitypes.SproutGardenQuery,
	rawByDay map[string]*sproutDayRaw,
	profile apitypes.SproutProfile,
	notesByDay map[string]apitypes.SproutDayNote,
) apitypes.SproutGardenResponse {
	windowDays := normalizeSproutWindowDays(q.Days)
	tzOff := time.Duration(clampTZOffsetMin(q.TZOffsetMin)) * time.Minute
	localNow := nowUTC.UTC().Add(tzOff)
	todayStr := localNow.Format("2006-01-02")
	todayDate := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, time.UTC)

	// 收集所有有记录的历史日期并按时间正序推进，保证品种解锁和历史破纪录完全确定性。
	allDayKeys := make([]string, 0, len(rawByDay)+1)
	seenDay := make(map[string]bool, len(rawByDay)+1)
	for day := range rawByDay {
		if day <= todayStr {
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
		prevBestBloom   int64
		prevActiveDate  time.Time
		runningStreak   int
		longestStreak   int
		streak7Day      string
		firstBloomDay   string
		garden30Day     string
		forest100Day    string
		cacheMasterDay  string
		multiDeviceDay  string
		multiAgentDay   string
		recordBreakDay  string
		activeDaySet    = make(map[string]bool)
	)

	var todayRaw *sproutDayRaw
	var todayMetrics apitypes.UsageMetrics
	var todayTraits []string
	var todayMachineCount, todayAgentCount int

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
		stage := sproutStageFromScore(score)
		machineCount := countActiveEntities(raw.MachineUsage, raw.MachineEvents)
		agentCount := countActiveEntities(raw.AgentUsage, raw.AgentEvents)
		topAgent := topMapKey(raw.AgentUsage, raw.AgentEvents)
		topProject := topMapKey(raw.ProjectUsage, nil)

		traits, isRecord := qualifyDayTraits(raw, m, score, totalBlooms, prevBestBloom, machineCount, agentCount)
		if day == todayStr {
			todayRaw = raw
			todayMetrics = m
			todayTraits = traits
			todayMachineCount = machineCount
			todayAgentCount = agentCount
		}

		variety := ""
		if stage == "bloom" {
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
			variety = pickPrimaryVariety(traits, unlockedVarieties)
			unlockedVarieties[variety] = true
			if entry := almanacMap[variety]; entry != nil {
				entry.Unlocked = true
				entry.Count++
				if entry.FirstDay == "" {
					entry.FirstDay = day
				}
				entry.LastDay = day
			}
			if score > prevBestBloom {
				prevBestBloom = score
			}
		}

		// 效率与协同类徽章只要当天达成特征即点亮，避免被主品种覆盖。
		for _, t := range traits {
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
			case "golden":
				if stage == "bloom" && recordBreakDay == "" {
					recordBreakDay = day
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

		var secondaryTraits []string
		for _, t := range traits {
			if t != variety {
				secondaryTraits = append(secondaryTraits, t)
			}
		}

		noteEntry := notesByDay[day]
		specimensByDay[day] = apitypes.SproutDaySpecimen{
			Day:             day,
			Score:           score,
			Stage:           stage,
			Variety:         variety,
			Traits:          secondaryTraits,
			RealUsage:       m.RealUsage,
			EventCount:      m.EventCount,
			SessionCount:    raw.SessionCount,
			CacheHitRate:    m.CacheHitRate,
			ReasoningTokens: raw.ReasoningTokens,
			MachineCount:    machineCount,
			AgentCount:      agentCount,
			TopAgent:        topAgent,
			TopProject:      topProject,
			IsRecord:        isRecord && stage == "bloom",
			Note:            noteEntry.Note,
			HarvestedAt:     noteEntry.HarvestedAt,
		}
	}

	// 计算当前连胜（若今日尚未开工但昨日活跃，保留昨日连胜直到今晚，避免早晨归零挫败感）。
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

	// 组装花盆解锁状态，并校验当前装备是否合法。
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

	// 组装 8 枚里程碑徽章。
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
		{"record_breaker", boolToInt(recordBreakDay != ""), 1, recordBreakDay},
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

	// 组装窗口内近 N 天的每日标本（按日期正序排列，缺失日补齐休眠种，方便花圃网格直接渲染）。
	startDate := todayDate.AddDate(0, 0, -(windowDays - 1))
	windowList := make([]apitypes.SproutDaySpecimen, 0, windowDays)
	for i := 0; i < windowDays; i++ {
		dayKey := startDate.AddDate(0, 0, i).Format("2006-01-02")
		if sp, ok := specimensByDay[dayKey]; ok {
			windowList = append(windowList, sp)
		} else {
			noteEntry := notesByDay[dayKey]
			windowList = append(windowList, apitypes.SproutDaySpecimen{
				Day:         dayKey,
				Stage:       "seed",
				Note:        noteEntry.Note,
				HarvestedAt: noteEntry.HarvestedAt,
			})
		}
	}

	almanac := make([]apitypes.SproutVarietyProgress, 0, len(sproutVarietyDisplayOrder))
	for _, id := range sproutVarietyDisplayOrder {
		almanac = append(almanac, *almanacMap[id])
	}

	todaySpecimen := specimensByDay[todayStr]
	forecast := buildTodayForecast(
		todaySpecimen,
		todayRaw,
		todayMetrics,
		todayTraits,
		unlockedVarieties,
		prevBestBloom,
		todayMachineCount,
		todayAgentCount,
	)

	return apitypes.SproutGardenResponse{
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
			UpdatedAt:     profile.UpdatedAt,
		},
		TodayForecast: forecast,
		Days:          windowList,
		Almanac:       almanac,
		Pots:          pots,
		Badges:        badges,
	}
}

func buildTodayForecast(
	today apitypes.SproutDaySpecimen,
	raw *sproutDayRaw,
	m apitypes.UsageMetrics,
	traits []string,
	unlocked map[string]bool,
	prevBestBloom int64,
	machineCount, agentCount int,
) apitypes.SproutTodayForecast {
	if raw == nil {
		return apitypes.SproutTodayForecast{
			CandidateVariety: "sunny",
			HintZh:           "开启第一轮会话唤醒种子，达到 260 分即可绽放收进温室",
		}
	}
	if today.Stage == "bloom" {
		label := sproutVarietyLabels[today.Variety]
		if label == "" {
			label = "晴日青芽"
		}
		if today.Variety == "golden" {
			return apitypes.SproutTodayForecast{
				CandidateVariety:    "golden",
				QualifyingVarieties: traits,
				HintZh:              "今日已绽放传说「鎏金繁花」，高光标本已收入温室",
			}
		}
		target := int64(520)
		if prevBestBloom >= 260 && prevBestBloom+1 < target {
			target = prevBestBloom + 1
		}
		remain := target - today.Score
		if remain > 0 {
			return apitypes.SproutTodayForecast{
				CandidateVariety:    today.Variety,
				QualifyingVarieties: traits,
				HintZh:              fmt.Sprintf("今日已开出「%s」，再冲 %d 分可进阶传说「鎏金繁花」", label, remain),
			}
		}
		return apitypes.SproutTodayForecast{
			CandidateVariety:    today.Variety,
			QualifyingVarieties: traits,
			HintZh:              fmt.Sprintf("今日已开出「%s」，可在下方一键采撷并留下手记", label),
		}
	}

	if today.Score == 0 {
		return apitypes.SproutTodayForecast{
			CandidateVariety: "sunny",
			HintZh:           "开启今天的第一轮会话破土发芽，满 260 分可解锁当日品种",
		}
	}

	candidate := pickPrimaryVariety(traits, unlocked)
	label := sproutVarietyLabels[candidate]
	if len(traits) > 0 {
		remain := 260 - today.Score
		newTag := ""
		if !unlocked[candidate] {
			newTag = "新品种"
		}
		return apitypes.SproutTodayForecast{
			CandidateVariety:    candidate,
			QualifyingVarieties: traits,
			HintZh:              fmt.Sprintf("再添 %d 分满级，今日有望开出%s「%s」", remain, newTag, label),
		}
	}

	// 尚未达标任何稀有特征时，挑一条最贴近当下行为的温和提示。
	nightRatio, morningRatio := computeDayTimeRatios(raw, m.RealUsage)
	if nightRatio >= 0.18 && !unlocked["moonlight"] {
		return apitypes.SproutTodayForecast{
			CandidateVariety: "moonlight",
			HintZh:           fmt.Sprintf("深夜占比已达 %d%%，达到 35%% 并满级可开出「月光夜芽」", int(nightRatio*100)),
		}
	}
	if morningRatio >= 0.18 && !unlocked["dew"] {
		return apitypes.SproutTodayForecast{
			CandidateVariety: "dew",
			HintZh:           fmt.Sprintf("清晨占比已达 %d%%，达到 35%% 并满级可开出「晨露早芽」", int(morningRatio*100)),
		}
	}
	if m.CacheHitRate != nil && *m.CacheHitRate >= 0.65 && !unlocked["frost"] {
		return apitypes.SproutTodayForecast{
			CandidateVariety: "frost",
			HintZh:           fmt.Sprintf("当前缓存命中率 %d%%，保持 75%% 以上并满级可开出「霜晶灵芽」", int(*m.CacheHitRate*100)),
		}
	}
	if agentCount == 1 && !unlocked["twin"] && today.Score >= 25 {
		return apitypes.SproutTodayForecast{
			CandidateVariety: "twin",
			HintZh:           "今日再协作 1 种工具并满级，即可解锁「双生连理芽」",
		}
	}
	if machineCount == 1 && !unlocked["cloud"] && today.Score >= 50 {
		return apitypes.SproutTodayForecast{
			CandidateVariety: "cloud",
			HintZh:           "多台设备同日接力满级，可解锁「云端双栖芽」",
		}
	}
	return apitypes.SproutTodayForecast{
		CandidateVariety: "sunny",
		HintZh:           fmt.Sprintf("距今日「繁芽初绽」还差 %d 分，继续稳步推进", 260-today.Score),
	}
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func boolToInt(v bool) int {
	if v {
		return 1
	}
	return 0
}
