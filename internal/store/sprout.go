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

// sproutVarietySpec 描述轻芽温室单品种的归属主题、稀有度、基础权重与习惯亲和键。
type sproutVarietySpec struct {
	ID            string
	LabelZh       string
	Theme         string
	Rarity        int // 0=常规, 1=进阶, 2=稀有, 3=传说
	BaseWeight    int
	AffinityTrait string
}

// 品种展示顺序（轻芽经典 12 种 + 中国传统花 20 种，共 32 种）。
var (
	sproutVarietySpecs = []sproutVarietySpec{
		// ── 轻芽经典（12 种）──
		{ID: "sunny", LabelZh: "晴日青芽", Theme: apitypes.SproutThemeClassic, Rarity: 0, BaseWeight: 220},
		{ID: "dew", LabelZh: "晨露早芽", Theme: apitypes.SproutThemeClassic, Rarity: 1, BaseWeight: 115, AffinityTrait: "dew"},
		{ID: "moonlight", LabelZh: "月光夜芽", Theme: apitypes.SproutThemeClassic, Rarity: 1, BaseWeight: 115, AffinityTrait: "moonlight"},
		{ID: "sakura", LabelZh: "绯樱轻芽", Theme: apitypes.SproutThemeClassic, Rarity: 1, BaseWeight: 115, AffinityTrait: "sakura"},
		{ID: "twin", LabelZh: "双生连理芽", Theme: apitypes.SproutThemeClassic, Rarity: 2, BaseWeight: 70, AffinityTrait: "twin"},
		{ID: "cloud", LabelZh: "云端双栖芽", Theme: apitypes.SproutThemeClassic, Rarity: 2, BaseWeight: 70, AffinityTrait: "cloud"},
		{ID: "frost", LabelZh: "霜晶灵芽", Theme: apitypes.SproutThemeClassic, Rarity: 2, BaseWeight: 70, AffinityTrait: "frost"},
		{ID: "amber", LabelZh: "沉思琥珀芽", Theme: apitypes.SproutThemeClassic, Rarity: 2, BaseWeight: 70, AffinityTrait: "amber"},
		{ID: "lotus", LabelZh: "青莲静芽", Theme: apitypes.SproutThemeClassic, Rarity: 2, BaseWeight: 70, AffinityTrait: "lotus"},
		{ID: "wisteria", LabelZh: "紫藤垂芽", Theme: apitypes.SproutThemeClassic, Rarity: 2, BaseWeight: 70, AffinityTrait: "wisteria"},
		{ID: "golden", LabelZh: "鎏金繁花", Theme: apitypes.SproutThemeClassic, Rarity: 3, BaseWeight: 28},
		{ID: "aurora", LabelZh: "极光星兰", Theme: apitypes.SproutThemeClassic, Rarity: 3, BaseWeight: 28},

		// ── 中国传统花（20 种：常规 4 / 进阶 6 / 稀有 7 / 传说 3，总权 1045 与经典池均衡）──
		{ID: "cn_yingchun", LabelZh: "金腰迎春", Theme: apitypes.SproutThemeCNTraditional, Rarity: 0, BaseWeight: 55},
		{ID: "cn_peach", LabelZh: "灼灼桃花", Theme: apitypes.SproutThemeCNTraditional, Rarity: 0, BaseWeight: 55},
		{ID: "cn_gardenia", LabelZh: "清夏栀子", Theme: apitypes.SproutThemeCNTraditional, Rarity: 0, BaseWeight: 55},
		{ID: "cn_chinarose", LabelZh: "四季月季", Theme: apitypes.SproutThemeCNTraditional, Rarity: 0, BaseWeight: 55},
		{ID: "cn_apricot", LabelZh: "春晓杏花", Theme: apitypes.SproutThemeCNTraditional, Rarity: 1, BaseWeight: 58, AffinityTrait: "dew"},
		{ID: "cn_begonia", LabelZh: "西府海棠", Theme: apitypes.SproutThemeCNTraditional, Rarity: 1, BaseWeight: 58, AffinityTrait: "wisteria"},
		{ID: "cn_azalea", LabelZh: "映山杜鹃", Theme: apitypes.SproutThemeCNTraditional, Rarity: 1, BaseWeight: 58, AffinityTrait: "sakura"},
		{ID: "cn_pomegranate", LabelZh: "绛火石榴", Theme: apitypes.SproutThemeCNTraditional, Rarity: 1, BaseWeight: 58, AffinityTrait: "twin"},
		{ID: "cn_osmanthus", LabelZh: "十里丹桂", Theme: apitypes.SproutThemeCNTraditional, Rarity: 1, BaseWeight: 58, AffinityTrait: "wisteria"},
		{ID: "cn_narcissus", LabelZh: "凌波水仙", Theme: apitypes.SproutThemeCNTraditional, Rarity: 1, BaseWeight: 58, AffinityTrait: "frost"},
		{ID: "cn_orchid", LabelZh: "空谷春兰", Theme: apitypes.SproutThemeCNTraditional, Rarity: 2, BaseWeight: 60, AffinityTrait: "lotus"},
		{ID: "cn_chrysanthemum", LabelZh: "东篱秋菊", Theme: apitypes.SproutThemeCNTraditional, Rarity: 2, BaseWeight: 60, AffinityTrait: "amber"},
		{ID: "cn_red_lotus", LabelZh: "映日芙蕖", Theme: apitypes.SproutThemeCNTraditional, Rarity: 2, BaseWeight: 60, AffinityTrait: "lotus"},
		{ID: "cn_camellia", LabelZh: "醉雪山茶", Theme: apitypes.SproutThemeCNTraditional, Rarity: 2, BaseWeight: 60, AffinityTrait: "frost"},
		{ID: "cn_magnolia", LabelZh: "望春玉兰", Theme: apitypes.SproutThemeCNTraditional, Rarity: 2, BaseWeight: 60, AffinityTrait: "dew"},
		{ID: "cn_hibiscus", LabelZh: "三醉芙蓉", Theme: apitypes.SproutThemeCNTraditional, Rarity: 2, BaseWeight: 60, AffinityTrait: "cloud"},
		{ID: "cn_wintersweet", LabelZh: "踏雪蜡梅", Theme: apitypes.SproutThemeCNTraditional, Rarity: 2, BaseWeight: 60, AffinityTrait: "moonlight"},
		{ID: "cn_plum", LabelZh: "暗香朱梅", Theme: apitypes.SproutThemeCNTraditional, Rarity: 3, BaseWeight: 19},
		{ID: "cn_peony", LabelZh: "国色牡丹", Theme: apitypes.SproutThemeCNTraditional, Rarity: 3, BaseWeight: 19},
		{ID: "cn_qionghua", LabelZh: "广陵琼花", Theme: apitypes.SproutThemeCNTraditional, Rarity: 3, BaseWeight: 19},
	}
	sproutVarietyByID         = buildSproutVarietyMap()
	sproutVarietyDisplayOrder = buildSproutVarietyOrder()
	sproutVarietyLabels       = buildSproutVarietyLabels()
	sproutLegendaryOrder      = []string{"golden", "aurora", "cn_plum", "cn_peony", "cn_qionghua"}
	sproutDrawThresholds      = []int64{
		apitypes.SproutDrawThreshold1,
		apitypes.SproutDrawThreshold2,
		apitypes.SproutDrawThreshold3,
	}

	// 中国传统花雅集徽章对应的花谱子集。
	cnGentlemenVarieties = []string{"cn_plum", "cn_orchid", "cn_chrysanthemum", "cn_wintersweet"}
	cnYutangVarieties    = []string{"cn_yingchun", "cn_begonia", "cn_magnolia", "cn_osmanthus", "cn_peony"}
	cnTopTenVarieties    = []string{
		"cn_plum", "cn_peony", "cn_chrysanthemum", "cn_orchid", "cn_chinarose",
		"cn_azalea", "cn_camellia", "cn_red_lotus", "cn_osmanthus", "cn_narcissus",
	}
	cnTwelveGodsVarieties = []string{
		"cn_plum", "cn_apricot", "cn_peach", "cn_peony", "cn_pomegranate", "cn_red_lotus",
		"cn_orchid", "cn_osmanthus", "cn_chrysanthemum", "cn_hibiscus", "cn_chinarose", "cn_wintersweet",
	}
	cnTraditionalAllVarieties = buildThemeVarieties(apitypes.SproutThemeCNTraditional)
)

func buildSproutVarietyMap() map[string]sproutVarietySpec {
	m := make(map[string]sproutVarietySpec, len(sproutVarietySpecs))
	for _, sp := range sproutVarietySpecs {
		m[sp.ID] = sp
	}
	return m
}

func buildSproutVarietyOrder() []string {
	out := make([]string, len(sproutVarietySpecs))
	for i, sp := range sproutVarietySpecs {
		out[i] = sp.ID
	}
	return out
}

func buildSproutVarietyLabels() map[string]string {
	m := make(map[string]string, len(sproutVarietySpecs))
	for _, sp := range sproutVarietySpecs {
		m[sp.ID] = sp.LabelZh
	}
	return m
}

func buildThemeVarieties(theme string) []string {
	var out []string
	for _, sp := range sproutVarietySpecs {
		if sp.Theme == theme {
			out = append(out, sp.ID)
		}
	}
	return out
}

func isValidSproutDrawPool(raw string) bool {
	switch strings.TrimSpace(strings.ToLower(raw)) {
	case apitypes.SproutPoolAll, apitypes.SproutPoolClassic, apitypes.SproutPoolCNTraditional:
		return true
	default:
		return false
	}
}

func normalizeSproutDrawPool(raw string) string {
	switch strings.TrimSpace(strings.ToLower(raw)) {
	case apitypes.SproutPoolClassic:
		return apitypes.SproutPoolClassic
	case apitypes.SproutPoolCNTraditional:
		return apitypes.SproutPoolCNTraditional
	default:
		return apitypes.SproutPoolAll
	}
}

func sproutVarietyMatchesPool(sp sproutVarietySpec, pool string) bool {
	switch normalizeSproutDrawPool(pool) {
	case apitypes.SproutPoolClassic:
		return sp.Theme == apitypes.SproutThemeClassic
	case apitypes.SproutPoolCNTraditional:
		return sp.Theme == apitypes.SproutThemeCNTraditional
	default:
		return true
	}
}

func sproutLegendariesInPool(pool string) []string {
	p := normalizeSproutDrawPool(pool)
	var out []string
	for _, id := range sproutLegendaryOrder {
		if sp, ok := sproutVarietyByID[id]; ok && sproutVarietyMatchesPool(sp, p) {
			out = append(out, id)
		}
	}
	return out
}

func isLegendarySproutVariety(id string) bool {
	sp, ok := sproutVarietyByID[strings.TrimSpace(id)]
	return ok && sp.Rarity == 3
}

func sproutVarietyRarityRank(id string) int {
	sp, ok := sproutVarietyByID[strings.TrimSpace(id)]
	if !ok {
		return -1
	}
	return sp.Rarity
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

const sproutMaxStoredDrawsPerDay = 200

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
	capN := minInt(len(filtered), sproutMaxStoredDrawsPerDay)
	out := make([]apitypes.SproutDayDraw, 0, capN)
	usedSlots := make(map[int]bool, capN)
	nextFree := 1
	for _, d := range filtered {
		if len(out) >= sproutMaxStoredDrawsPerDay {
			break
		}
		slot := d.Slot
		if slot < 1 || slot > sproutMaxStoredDrawsPerDay || usedSlots[slot] {
			for usedSlots[nextFree] {
				nextFree++
			}
			slot = nextFree
		}
		usedSlots[slot] = true
		d.Slot = slot
		out = append(out, d)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Slot < out[j].Slot })
	return out
}

// buildDailySproutQuests 生成当日可领取花种券的 5 项每日任务，领得的券永久留存支持单抽与五连抽。
func buildDailySproutQuests(
	todayScore int64,
	todayEvents int64,
	todayNote string,
	claimed map[string]string,
) ([]apitypes.SproutDailyQuest, int) {
	hasNote := strings.TrimSpace(todayNote) != ""
	activityProg := todayEvents
	if hasNote && activityProg < 20 {
		activityProg = 20
	}
	if activityProg > 20 {
		activityProg = 20
	}
	defs := []struct {
		id     string
		title  string
		desc   string
		reward int
		prog   int64
		target int64
	}{
		{
			id:     "daily_checkin",
			title:  "推开温室门",
			desc:   "每日造访轻芽温室即可领取花种祈愿券",
			reward: 1,
			prog:   1,
			target: 1,
		},
		{
			id:     "daily_score_150",
			title:  "晨露破土",
			desc:   "今日温室成长分达到 150 分",
			reward: 1,
			prog:   minInt64(todayScore, apitypes.SproutDrawThreshold1),
			target: apitypes.SproutDrawThreshold1,
		},
		{
			id:     "daily_score_500",
			title:  "枝叶繁茂",
			desc:   "今日温室成长分达到 500 分",
			reward: 1,
			prog:   minInt64(todayScore, apitypes.SproutDrawThreshold2),
			target: apitypes.SproutDrawThreshold2,
		},
		{
			id:     "daily_score_1200",
			title:  "满园盛放",
			desc:   "今日温室成长分达到 1200 分（双倍花种券）",
			reward: 2,
			prog:   minInt64(todayScore, apitypes.SproutDrawThreshold3),
			target: apitypes.SproutDrawThreshold3,
		},
		{
			id:     "daily_care_note",
			title:  "温室留墨",
			desc:   "今日活跃调用满 20 次或写下今日标本手记",
			reward: 1,
			prog:   activityProg,
			target: 20,
		},
	}

	quests := make([]apitypes.SproutDailyQuest, 0, len(defs))
	claimable := 0
	for _, d := range defs {
		claimedAt := ""
		if claimed != nil {
			claimedAt = claimed[d.id]
		}
		isClaimed := strings.TrimSpace(claimedAt) != ""
		completed := d.prog >= d.target
		if completed && !isClaimed {
			claimable++
		}
		quests = append(quests, apitypes.SproutDailyQuest{
			ID:            d.id,
			TitleZh:       d.title,
			DescZh:        d.desc,
			RewardTickets: d.reward,
			Progress:      d.prog,
			Target:        d.target,
			Completed:     completed,
			Claimed:       isClaimed,
			ClaimedAt:     claimedAt,
		})
	}
	return quests, claimable
}

func minInt64(a, b int64) int64 {
	if a < b {
		return a
	}
	return b
}

// upgradeGuaranteedUncommonOrRare 用于五连抽全部常规时的保底升档（至少出进阶或稀有品种）。
func upgradeGuaranteedUncommonOrRare(seed uint64, pool string) string {
	var candidates []string
	for _, sp := range sproutVarietySpecs {
		if sproutVarietyMatchesPool(sp, pool) && sp.Rarity >= 1 && sp.Rarity <= 2 {
			candidates = append(candidates, sp.ID)
		}
	}
	if len(candidates) == 0 {
		return "dew"
	}
	return candidates[int(seed%uint64(len(candidates)))]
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
	Theme          string
	UnlockKind     string
	RequiredBlooms int
}

var sproutPotSpecs = []sproutPotSpec{
	// 轻芽经典 8 款（按累计开花数解锁）
	{ID: "terracotta", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 0},
	{ID: "wicker", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 2},
	{ID: "obsidian", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 5},
	{ID: "porcelain", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 10},
	{ID: "celadon", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 15},
	{ID: "glass", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 22},
	{ID: "astral", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 30},
	{ID: "moss_stone", Theme: apitypes.SproutThemeClassic, UnlockKind: apitypes.SproutPotUnlockBlooms, RequiredBlooms: 45},
	// 中国传统花 5 款（按本主题图鉴收录种数解锁：2 / 6 / 10 / 15 / 20）
	{ID: "cn_zisha", Theme: apitypes.SproutThemeCNTraditional, UnlockKind: apitypes.SproutPotUnlockThemeVarieties, RequiredBlooms: 2},
	{ID: "cn_geyao", Theme: apitypes.SproutThemeCNTraditional, UnlockKind: apitypes.SproutPotUnlockThemeVarieties, RequiredBlooms: 6},
	{ID: "cn_junyao", Theme: apitypes.SproutThemeCNTraditional, UnlockKind: apitypes.SproutPotUnlockThemeVarieties, RequiredBlooms: 10},
	{ID: "cn_tihong", Theme: apitypes.SproutThemeCNTraditional, UnlockKind: apitypes.SproutPotUnlockThemeVarieties, RequiredBlooms: 15},
	{ID: "cn_cloisonne", Theme: apitypes.SproutThemeCNTraditional, UnlockKind: apitypes.SproutPotUnlockThemeVarieties, RequiredBlooms: 20},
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
	"cn_gentlemen",
	"cn_yutang",
	"cn_top_ten",
	"cn_twelve_gods",
	"cn_full_almanac",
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

// pickPityLegendary 在当前抽花池的传说典藏池中优先选出尚未解锁的传说品种。
func pickPityLegendary(seed uint64, unlocked map[string]bool, pool string) string {
	candidates := sproutLegendariesInPool(pool)
	if len(candidates) == 0 {
		candidates = sproutLegendaryOrder
	}
	var missing []string
	for _, id := range candidates {
		if !unlocked[id] {
			missing = append(missing, id)
		}
	}
	if len(missing) > 0 {
		return missing[0]
	}
	return candidates[int(seed%uint64(len(candidates)))]
}

// drawSproutVariety 在全部主题池中执行抽花（向后兼容调用入口）。
func drawSproutVariety(
	seed uint64,
	pityCount int,
	unlocked map[string]bool,
	recent []string,
	sameDayUsed []string,
	affinityTraits []string,
	drawSlot int,
) (variety string, isPity bool) {
	return drawSproutVarietyInPool(seed, pityCount, unlocked, recent, sameDayUsed, affinityTraits, drawSlot, apitypes.SproutPoolAll)
}

// drawSproutVarietyInPool 按所选主题池执行带 15 抽传说硬保底、档位稀有加成（1.0x/1.2x/1.5x）、未解锁加权、近 2 抽防连重与同日防重的抽花算法。
func drawSproutVarietyInPool(
	seed uint64,
	pityCount int,
	unlocked map[string]bool,
	recent []string,
	sameDayUsed []string,
	affinityTraits []string,
	drawSlot int,
	pool string,
) (variety string, isPity bool) {
	activePool := normalizeSproutDrawPool(pool)
	if pityCount+1 >= apitypes.SproutLotteryPityTarget {
		return pickPityLegendary(seed, unlocked, activePool), true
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

	poolSpecs := make([]sproutVarietySpec, 0, len(sproutVarietySpecs))
	legendaryCount := 0
	for _, sp := range sproutVarietySpecs {
		if sproutVarietyMatchesPool(sp, activePool) {
			poolSpecs = append(poolSpecs, sp)
			if sp.Rarity == 3 {
				legendaryCount++
			}
		}
	}
	if len(poolSpecs) == 0 {
		poolSpecs = sproutVarietySpecs
		legendaryCount = len(sproutLegendaryOrder)
	}
	if legendaryCount < 1 {
		legendaryCount = 1
	}

	// 计算软保底档位下单个传说品种的目标基础权重，保持不同主题池的软保底概率一致。
	softPityWeight := func() int {
		poolScale := 1
		if activePool == apitypes.SproutPoolAll {
			poolScale = 2
		}
		switch pityCount {
		case apitypes.SproutLotteryPityTarget - 3:
			return maxInt(20, (130*poolScale)/legendaryCount)
		case apitypes.SproutLotteryPityTarget - 2:
			return maxInt(40, (250*poolScale)/legendaryCount)
		default:
			return 0
		}
	}
	softW := softPityWeight()

	buildWeights := func(ignoreBlocked bool) ([]int, int) {
		weights := make([]int, len(poolSpecs))
		totalWeight := 0
		for i, sp := range poolSpecs {
			w := sp.BaseWeight
			if sp.Rarity == 3 {
				// 第 13、14 抽软保底温和抬升传说概率，第 15 抽在上方 100% 硬保底优先补齐池内未解锁传说。
				if softW > w {
					w = softW
				}
				if bonusPct > 100 {
					w = w * bonusPct / 100
				}
				if !unlocked[sp.ID] {
					w = w * 165 / 100
				}
			} else {
				if sp.Rarity >= 2 && bonusPct > 100 {
					w = w * bonusPct / 100
				}
				if !unlocked[sp.ID] {
					w = w * 185 / 100
				}
				if affinitySet[sp.ID] || (sp.AffinityTrait != "" && affinitySet[sp.AffinityTrait]) {
					w = w * 125 / 100
				}
				if !ignoreBlocked && blockedSet[sp.ID] {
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
		return poolSpecs[0].ID, false
	}
	pick := int(seed % uint64(totalWeight))
	acc := 0
	for i, w := range weights {
		acc += w
		if pick < acc {
			return poolSpecs[i].ID, false
		}
	}
	return poolSpecs[0].ID, false
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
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

func traitVarietyForPool(classicTrait, activePool string) string {
	if normalizeSproutDrawPool(activePool) != apitypes.SproutPoolCNTraditional {
		return classicTrait
	}
	switch classicTrait {
	case "frost":
		return "cn_narcissus"
	case "twin":
		return "cn_pomegranate"
	case "cloud":
		return "cn_hibiscus"
	case "amber":
		return "cn_chrysanthemum"
	case "sakura":
		return "cn_azalea"
	case "wisteria":
		return "cn_osmanthus"
	case "dew":
		return "cn_apricot"
	case "moonlight":
		return "cn_wintersweet"
	case "lotus":
		return "cn_orchid"
	default:
		return classicTrait
	}
}

func qualifyingVarietiesForAffinity(affinity []string, activePool string) []string {
	if len(affinity) == 0 {
		return nil
	}
	traitSet := make(map[string]bool, len(affinity))
	for _, t := range affinity {
		traitSet[t] = true
	}
	var out []string
	for _, sp := range sproutVarietySpecs {
		if !sproutVarietyMatchesPool(sp, activePool) {
			continue
		}
		if traitSet[sp.ID] || (sp.AffinityTrait != "" && traitSet[sp.AffinityTrait]) {
			out = append(out, sp.ID)
		}
	}
	return out
}

// buildTodayTraitProgress 构造当日习惯亲和度进度列表，驱动「今日花缘微气候」提示与图鉴实时联动。
func buildTodayTraitProgress(
	raw *sproutDayRaw,
	m apitypes.UsageMetrics,
	machineCount, agentCount, streakDays int,
	activePool string,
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
			Variety:     traitVarietyForPool("frost", activePool),
			LabelZh:     "高缓存命中",
			CurrentText: fmt.Sprintf("缓存 %.0f%% / 75%%", rate*100),
			Ratio:       ratio,
			Qualified:   qualified,
		})
	}

	if agentCount > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     traitVarietyForPool("twin", activePool),
			LabelZh:     "多工具协同",
			CurrentText: fmt.Sprintf("%d / 2 工具", agentCount),
			Ratio:       clampRatio01(float64(agentCount) / 2.0),
			Qualified:   agentCount >= 2,
		})
	}

	if machineCount > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     traitVarietyForPool("cloud", activePool),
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
			Variety:     traitVarietyForPool("amber", activePool),
			LabelZh:     "深度推演",
			CurrentText: curText,
			Ratio:       ratio,
			Qualified:   qualified,
		})
	}

	if raw.SessionCount > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     traitVarietyForPool("sakura", activePool),
			LabelZh:     "顺滑多轮",
			CurrentText: fmt.Sprintf("%d / 4 会话", raw.SessionCount),
			Ratio:       clampRatio01(float64(raw.SessionCount) / 4.0),
			Qualified:   raw.SessionCount >= 4,
		})
	}

	if streakDays > 0 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     traitVarietyForPool("wisteria", activePool),
			LabelZh:     "连续活跃",
			CurrentText: fmt.Sprintf("连击 %d / 3 天", streakDays),
			Ratio:       clampRatio01(float64(streakDays) / 3.0),
			Qualified:   streakDays >= 3,
		})
	}

	nightRatio, morningRatio := computeDayTimeRatios(raw, m.RealUsage)
	if morningRatio > 0.05 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     traitVarietyForPool("dew", activePool),
			LabelZh:     "清晨灵感",
			CurrentText: fmt.Sprintf("晨间 %.0f%% / 35%%", morningRatio*100),
			Ratio:       clampRatio01(morningRatio / 0.35),
			Qualified:   morningRatio >= 0.35,
		})
	}
	if nightRatio > 0.05 {
		traits = append(traits, apitypes.SproutTraitProgress{
			Variety:     traitVarietyForPool("moonlight", activePool),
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
				Variety:     traitVarietyForPool("lotus", activePool),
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
	return evaluateSproutGardenWithQuests(nowUTC, q, rawByDay, profile, notesByDay, drawsByDay, nil)
}

func evaluateSproutGardenWithQuests(
	nowUTC time.Time,
	q apitypes.SproutGardenQuery,
	rawByDay map[string]*sproutDayRaw,
	profile apitypes.SproutProfile,
	notesByDay map[string]apitypes.SproutDayNote,
	drawsByDay map[string][]apitypes.SproutDayDraw,
	claimedQuestsToday map[string]string,
) sproutLotteryEval {
	windowDays := normalizeSproutWindowDays(q.Days)
	todayStr, todayDate := localTodayStr(nowUTC, q.TZOffsetMin)
	sinceDay := strings.TrimSpace(profile.SinceDay)
	activePool := normalizeSproutDrawPool(profile.DrawPool)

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
	almanacMap := make(map[string]*apitypes.SproutVarietyProgress, len(sproutVarietySpecs))
	for _, sp := range sproutVarietySpecs {
		almanacMap[sp.ID] = &apitypes.SproutVarietyProgress{
			ID:    sp.ID,
			Theme: sp.Theme,
		}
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
		if len(dayDraws) > 0 && len(dayDraws) <= apitypes.SproutMaxDailyDraws {
			minFloor := sproutThresholdForSlot(len(dayDraws))
			if score < minFloor {
				score = minFloor
			}
		}
		scoreUnlockedDraws := sproutUnlockedDrawsFromScore(score)
		unlockedDraws := scoreUnlockedDraws
		if len(dayDraws) > unlockedDraws && len(dayDraws) <= apitypes.SproutMaxDailyDraws {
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

		// 过去自然日若已达标但存在未手动抽取的档位，按当前主题池与保底序列自动补齐结算，避免漏抽损失。
		if day < todayStr && len(dayDraws) < unlockedDraws {
			for slot := len(dayDraws) + 1; slot <= unlockedDraws; slot++ {
				v, pity := drawSproutVarietyInPool(
					deterministicDaySeed(day, totalBlooms),
					pityCount,
					unlockedVarieties,
					recentVarieties,
					sameDayVarieties,
					affinity,
					slot,
					activePool,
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

		drawsRemaining := scoreUnlockedDraws - len(dayDraws)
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
	themeUnlockedCounts := make(map[string]int, 2)
	for _, sp := range sproutVarietySpecs {
		if unlockedVarieties[sp.ID] {
			themeUnlockedCounts[sp.Theme]++
		}
	}
	potUnlocked := make(map[string]bool, len(sproutPotSpecs))
	pots := make([]apitypes.SproutPotStatus, 0, len(sproutPotSpecs))
	for _, spec := range sproutPotSpecs {
		progress := totalBlooms
		if spec.UnlockKind == apitypes.SproutPotUnlockThemeVarieties {
			progress = themeUnlockedCounts[spec.Theme]
		}
		isUnlocked := progress >= spec.RequiredBlooms
		potUnlocked[spec.ID] = isUnlocked
		pots = append(pots, apitypes.SproutPotStatus{
			ID:             spec.ID,
			Theme:          spec.Theme,
			UnlockKind:     spec.UnlockKind,
			RequiredBlooms: spec.RequiredBlooms,
			Progress:       minInt(progress, spec.RequiredBlooms),
			Target:         spec.RequiredBlooms,
			Unlocked:       isUnlocked,
			Equipped:       false,
		})
	}
	if !potUnlocked[equippedPot] {
		equippedPot = "terracotta"
	}
	for i := range pots {
		pots[i].Equipped = pots[i].ID == equippedPot
	}

	evalVarietySetBadge := func(reqIDs []string) (int, int, string) {
		target := len(reqIDs)
		prog := 0
		latestDay := ""
		for _, id := range reqIDs {
			if entry := almanacMap[id]; entry != nil && entry.Unlocked {
				prog++
				if entry.FirstDay > latestDay {
					latestDay = entry.FirstDay
				}
			}
		}
		if prog < target {
			return prog, target, ""
		}
		return prog, target, latestDay
	}

	cnGentProg, cnGentTarget, cnGentDay := evalVarietySetBadge(cnGentlemenVarieties)
	cnYutangProg, cnYutangTarget, cnYutangDay := evalVarietySetBadge(cnYutangVarieties)
	cnTopTenProg, cnTopTenTarget, cnTopTenDay := evalVarietySetBadge(cnTopTenVarieties)
	cnTwelveProg, cnTwelveTarget, cnTwelveDay := evalVarietySetBadge(cnTwelveGodsVarieties)
	cnFullProg, cnFullTarget, cnFullDay := evalVarietySetBadge(cnTraditionalAllVarieties)

	badgeDefs := []struct {
		id       string
		theme    string
		progress int
		target   int
		day      string
	}{
		{"first_bloom", apitypes.SproutThemeClassic, minInt(totalBlooms, 1), 1, firstBloomDay},
		{"streak_7", apitypes.SproutThemeClassic, minInt(longestStreak, 7), 7, streak7Day},
		{"garden_30", apitypes.SproutThemeClassic, minInt(totalBlooms, 30), 30, garden30Day},
		{"forest_100", apitypes.SproutThemeClassic, minInt(totalBlooms, 100), 100, forest100Day},
		{"cache_master", apitypes.SproutThemeClassic, boolToInt(cacheMasterDay != ""), 1, cacheMasterDay},
		{"multi_device", apitypes.SproutThemeClassic, boolToInt(multiDeviceDay != ""), 1, multiDeviceDay},
		{"multi_agent", apitypes.SproutThemeClassic, boolToInt(multiAgentDay != ""), 1, multiAgentDay},
		{"record_breaker", apitypes.SproutThemeClassic, boolToInt(goldenBloomDay != ""), 1, goldenBloomDay},
		{"cn_gentlemen", apitypes.SproutThemeCNTraditional, cnGentProg, cnGentTarget, cnGentDay},
		{"cn_yutang", apitypes.SproutThemeCNTraditional, cnYutangProg, cnYutangTarget, cnYutangDay},
		{"cn_top_ten", apitypes.SproutThemeCNTraditional, cnTopTenProg, cnTopTenTarget, cnTopTenDay},
		{"cn_twelve_gods", apitypes.SproutThemeCNTraditional, cnTwelveProg, cnTwelveTarget, cnTwelveDay},
		{"cn_full_almanac", apitypes.SproutThemeCNTraditional, cnFullProg, cnFullTarget, cnFullDay},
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
			Theme:       bd.theme,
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

	ticketBalance := profile.TicketBalance
	if ticketBalance < 0 {
		ticketBalance = 0
	}
	todayNoteText := notesByDay[todayStr].Note
	dailyQuests, claimableQuests := buildDailySproutQuests(
		todayScore,
		todayMetricsRef.EventCount,
		todayNoteText,
		claimedQuestsToday,
	)
	availableDraws := todayDrawsRemaining + ticketBalance
	if availableDraws > 0 {
		canDrawToday = true
	}

	remToPity := apitypes.SproutLotteryPityTarget - pityCount
	if remToPity < 1 {
		remToPity = 1
	}
	lottery := apitypes.SproutLotteryStatus{
		Version:             3,
		SinceDay:            sinceDay,
		ActivePool:          activePool,
		PityCount:           pityCount,
		PityTarget:          apitypes.SproutLotteryPityTarget,
		RemainingToPity:     remToPity,
		MaxDrawsPerDay:      apitypes.SproutMaxDailyDraws,
		DrawThresholds:      append([]int64(nil), sproutDrawThresholds...),
		TodayDrawsUnlocked:  todayDrawsUnlocked,
		TodayDrawsUsed:      todayDrawsUsed,
		TodayDrawsRemaining: todayDrawsRemaining,
		TicketBalance:       ticketBalance,
		AvailableDraws:      availableDraws,
		ClaimableQuestCount: claimableQuests,
		NextDrawScore:       sproutNextDrawThreshold(todayScore),
		TodayDraws:          todayDraws,
		CanDrawToday:        canDrawToday,
		DrawnToday:          drawnToday,
		TodayVariety:        todayVariety,
		TodayIsPity:         todayIsPity,
	}

	todaySpec := specimensByDay[todayStr]
	todayTraits := buildTodayTraitProgress(todayRawRef, todayMetricsRef, todayMachineCount, todayAgentCount, currentStreak, activePool)
	forecast := buildLotteryTodayForecast(todaySpec, lottery, unlockedBeforeNext, todayAffinity, todayTraits, activePool)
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
			DrawPool:      activePool,
			ShowcaseSlots: sanitizedShowcase,
			TicketBalance: ticketBalance,
			SinceDay:      sinceDay,
			UpdatedAt:     profile.UpdatedAt,
		},
		Lottery:       lottery,
		DailyQuests:   dailyQuests,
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
	activePool string,
) apitypes.SproutTodayForecast {
	qualifying := qualifyingVarietiesForAffinity(affinity, activePool)
	nextSlot := lottery.TodayDrawsUsed + 1
	bonus := sproutDrawBonusMultiplier(nextSlot)
	bonusSuffix := ""
	if bonus > 1.0 {
		bonusSuffix = fmt.Sprintf("（稀有与传说 %.1f×）", bonus)
	}

	if lottery.CanDrawToday {
		if lottery.RemainingToPity <= 1 {
			poolLegendaries := sproutLegendariesInPool(activePool)
			for _, id := range poolLegendaries {
				if !unlocked[id] {
					label := sproutVarietyLabels[id]
					return apitypes.SproutTodayForecast{
						CandidateVariety:    id,
						QualifyingVarieties: qualifying,
						HintZh:              fmt.Sprintf("今日养分已达标，本次触发典藏保底，必出传说「%s」", label),
						Traits:              traits,
					}
				}
			}
			fallbackCand := "aurora"
			if len(poolLegendaries) > 0 {
				fallbackCand = poolLegendaries[len(poolLegendaries)-1]
			}
			return apitypes.SproutTodayForecast{
				CandidateVariety:    fallbackCand,
				QualifyingVarieties: qualifying,
				HintZh:              "今日养分已达标，本次触发典藏保底，必出当前池传说典藏品种",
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
