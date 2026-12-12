package apitypes

import "time"

// 轻芽温室抽花与保底核心常量（新等效产出计分 + 每日最多 3 抽 + 15 抽传说典藏硬保底 + 主题池切换）。
const (
	// SproutLotteryPityTarget 是必出当前池传说典藏品种的保底抽数。
	SproutLotteryPityTarget = 15
	// SproutMaxDailyDraws 是单自然日最多可抽取的花朵次数。
	SproutMaxDailyDraws = 3
	// SproutDrawThreshold1/2/3 是单日解锁第 1/2/3 次抽花对应的成长分阈值。
	SproutDrawThreshold1 int64 = 150
	SproutDrawThreshold2 int64 = 500
	SproutDrawThreshold3 int64 = 1200
	// SproutMaxShowcaseSlots 是精选陈列展示架最大槽位数。
	SproutMaxShowcaseSlots = 5

	// 轻芽温室主题与抽花池标识。
	SproutThemeClassic       = "classic"
	SproutThemeCNTraditional = "cn_traditional"
	SproutPoolAll            = "all"
	SproutPoolClassic        = "classic"
	SproutPoolCNTraditional  = "cn_traditional"

	// 花盆解锁类型标识。
	SproutPotUnlockBlooms         = "blooms"
	SproutPotUnlockThemeVarieties = "theme_varieties"
)

// SproutShowcaseSlot 描述精选陈列展示架上的单个槽位（支持自由排序与单盆独立花器）。
type SproutShowcaseSlot struct {
	Day      string `json:"day"`
	DrawSlot int    `json:"draw_slot,omitempty"` // 1..3，0 表示当日主展示品种
	Pot      string `json:"pot,omitempty"`       // 为空时跟随全局 equipped_pot
}

// SproutGardenQuery 是 GET /api/v1/sprout/garden 的查询参数。
type SproutGardenQuery struct {
	Days        int // 回溯自然天数，默认 90，范围 1..365
	TZOffsetMin int // 客户端相对 UTC 的分钟偏移（如东八区 +480）
}

// SproutProfile 保存轻芽温室的双端同步装扮偏好、主题抽花池、展示架槽位与起算日期。
type SproutProfile struct {
	EquippedPot   string               `json:"equipped_pot"`
	FeaturedBadge string               `json:"featured_badge,omitempty"`
	DrawPool      string               `json:"draw_pool,omitempty"`
	ShowcaseSlots []SproutShowcaseSlot `json:"showcase_slots,omitempty"`
	TicketBalance int                  `json:"ticket_balance,omitempty"`
	SinceDay      string               `json:"since_day,omitempty"`
	UpdatedAt     time.Time            `json:"updated_at"`
}

// SproutProfileUpdateRequest 是 PUT /api/v1/sprout/profile 的请求体。
type SproutProfileUpdateRequest struct {
	EquippedPot   *string               `json:"equipped_pot,omitempty"`
	FeaturedBadge *string               `json:"featured_badge,omitempty"`
	DrawPool      *string               `json:"draw_pool,omitempty"`
	ShowcaseSlots *[]SproutShowcaseSlot `json:"showcase_slots,omitempty"`
}

// SproutDayDraw 记录单日第 1..3 次抽花结果。
type SproutDayDraw struct {
	Day       string    `json:"day"`
	Slot      int       `json:"slot,omitempty"` // 1..3，历史单抽数据默认按 1 处理
	Variety   string    `json:"variety"`
	IsPity    bool      `json:"is_pity,omitempty"`
	DrawnAt   string    `json:"drawn_at,omitempty"`
	UpdatedAt time.Time `json:"updated_at"`
}

// SproutLotteryStatus 描述当前每日抽花状态（最多 3 抽）、主题池与 15 抽典藏保底进度。
type SproutLotteryStatus struct {
	Version             int             `json:"version"`
	SinceDay            string          `json:"since_day,omitempty"`
	ActivePool          string          `json:"active_pool,omitempty"`
	PityCount           int             `json:"pity_count"`
	PityTarget          int             `json:"pity_target"`
	RemainingToPity     int             `json:"remaining_to_pity"`
	MaxDrawsPerDay      int             `json:"max_draws_per_day,omitempty"`
	DrawThresholds      []int64         `json:"draw_thresholds,omitempty"`
	TodayDrawsUnlocked  int             `json:"today_draws_unlocked,omitempty"`
	TodayDrawsUsed      int             `json:"today_draws_used,omitempty"`
	TodayDrawsRemaining int             `json:"today_draws_remaining,omitempty"`
	TicketBalance       int             `json:"ticket_balance"`
	AvailableDraws      int             `json:"available_draws"`
	ClaimableQuestCount int             `json:"claimable_quest_count,omitempty"`
	NextDrawScore       int64           `json:"next_draw_score,omitempty"`
	TodayDraws          []SproutDayDraw `json:"today_draws,omitempty"`
	CanDrawToday        bool            `json:"can_draw_today"`
	DrawnToday          bool            `json:"drawn_today"`
	TodayVariety        string          `json:"today_variety,omitempty"`
	TodayIsPity         bool            `json:"today_is_pity,omitempty"`
}

// SproutDrawRequest 是 POST /api/v1/sprout/draw 的可选请求体（兼容空请求体单抽）。
type SproutDrawRequest struct {
	Count int    `json:"count,omitempty"` // 1（单抽）或 5（五连抽），默认 1
	Pool  string `json:"pool,omitempty"`  // all | classic | cn_traditional，为空沿用当前池
}

// SproutDrawItem 是单次或五连抽中的单株花卉揭晓项。
type SproutDrawItem struct {
	Day             string  `json:"day"`
	DrawSlot        int     `json:"draw_slot"`
	BonusMultiplier float64 `json:"bonus_multiplier,omitempty"`
	Variety         string  `json:"variety"`
	IsNewVariety    bool    `json:"is_new_variety"`
	IsPity          bool    `json:"is_pity"`
}

// SproutDailyQuest 描述轻芽温室每日可领取花种券的任务进度。
type SproutDailyQuest struct {
	ID            string `json:"id"`
	TitleZh       string `json:"title_zh"`
	DescZh        string `json:"desc_zh"`
	RewardTickets int    `json:"reward_tickets"`
	Progress      int64  `json:"progress"`
	Target        int64  `json:"target"`
	Completed     bool   `json:"completed"`
	Claimed       bool   `json:"claimed"`
	ClaimedAt     string `json:"claimed_at,omitempty"`
}

// SproutClaimQuestRequest 是 POST /api/v1/sprout/quests/claim 的请求体。
type SproutClaimQuestRequest struct {
	QuestID string `json:"quest_id"`
}

// SproutClaimQuestResult 是领取每日任务花种券后的响应结构。
type SproutClaimQuestResult struct {
	QuestID       string               `json:"quest_id"`
	RewardTickets int                  `json:"reward_tickets"`
	TicketBalance int                  `json:"ticket_balance"`
	Garden        SproutGardenResponse `json:"garden"`
}

// SproutDrawResult 是 POST /api/v1/sprout/draw 的响应结构（同时兼容单抽与五连抽）。
type SproutDrawResult struct {
	Day                string               `json:"day"`
	Count              int                  `json:"count,omitempty"`
	DrawSlot           int                  `json:"draw_slot,omitempty"`
	BonusMultiplier    float64              `json:"bonus_multiplier,omitempty"`
	DrawsUsedToday     int                  `json:"draws_used_today,omitempty"`
	DrawsUnlockedToday int                  `json:"draws_unlocked_today,omitempty"`
	MaxDrawsPerDay     int                  `json:"max_draws_per_day,omitempty"`
	TicketBalance      int                  `json:"ticket_balance"`
	Variety            string               `json:"variety"`
	IsNewVariety       bool                 `json:"is_new_variety"`
	IsPity             bool                 `json:"is_pity"`
	PityCount          int                  `json:"pity_count"`
	PityTarget         int                  `json:"pity_target"`
	Draws              []SproutDrawItem     `json:"draws,omitempty"`
	Garden             SproutGardenResponse `json:"garden"`
}

// SproutDayNote 表示某一自然日的轻芽开发手记、收录与花架置顶记录。
type SproutDayNote struct {
	Day         string    `json:"day"`
	Note        string    `json:"note"`
	HarvestedAt string    `json:"harvested_at,omitempty"`
	Pinned      bool      `json:"pinned,omitempty"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// SproutDayNoteUpdateRequest 是 PUT /api/v1/sprout/notes/{day} 的请求体。
type SproutDayNoteUpdateRequest struct {
	Note    *string `json:"note,omitempty"`
	Harvest *bool   `json:"harvest,omitempty"`
	Pinned  *bool   `json:"pinned,omitempty"`
}

// SproutDaySpecimen 是单日轻芽成长与抽花标本。
type SproutDaySpecimen struct {
	Day             string   `json:"day"`
	Score           int64    `json:"score"`
	Stage           string   `json:"stage"`             // seed | germinate | sprout | flourish | bloom
	Variety         string          `json:"variety,omitempty"` // 当日主展示品种（多抽时取最高稀有度，同级取最新）
	Draws           []SproutDayDraw `json:"draws,omitempty"`   // 当日全部抽花记录（最多 3 株）
	DrawCount       int             `json:"draw_count,omitempty"`
	DrawsUnlocked   int             `json:"draws_unlocked,omitempty"`
	DrawsRemaining  int             `json:"draws_remaining,omitempty"`
	Traits          []string        `json:"traits,omitempty"` // 当日达标的习惯标签
	DrawPending     bool     `json:"draw_pending,omitempty"`
	IsPity          bool     `json:"is_pity,omitempty"`
	RealUsage       int64    `json:"real_usage"`
	EventCount      int64    `json:"event_count"`
	SessionCount    int      `json:"session_count"`
	CacheHitRate    *float64 `json:"cache_hit_rate,omitempty"`
	ReasoningTokens int64    `json:"reasoning_tokens,omitempty"`
	MachineCount    int      `json:"machine_count"`
	AgentCount      int      `json:"agent_count"`
	TopAgent        string   `json:"top_agent,omitempty"`
	TopProject      string   `json:"top_project,omitempty"`
	IsRecord        bool     `json:"is_record,omitempty"`
	Note            string   `json:"note,omitempty"`
	HarvestedAt     string   `json:"harvested_at,omitempty"`
	Pinned          bool     `json:"pinned,omitempty"`
}

// SproutVarietyProgress 是品种图鉴单条收集进度。
type SproutVarietyProgress struct {
	ID       string `json:"id"`
	Theme    string `json:"theme,omitempty"`
	Unlocked bool   `json:"unlocked"`
	Count    int    `json:"count"`
	FirstDay string `json:"first_day,omitempty"`
	LastDay  string `json:"last_day,omitempty"`
}

// SproutPotStatus 是花盆底座解锁与装备状态（支持按累计开花数或主题图鉴收录数解锁）。
type SproutPotStatus struct {
	ID             string `json:"id"`
	Theme          string `json:"theme,omitempty"`
	UnlockKind     string `json:"unlock_kind,omitempty"`
	RequiredBlooms int    `json:"required_blooms"`
	Progress       int    `json:"progress,omitempty"`
	Target         int    `json:"target,omitempty"`
	Unlocked       bool   `json:"unlocked"`
	Equipped       bool   `json:"equipped"`
}

// SproutBadgeStatus 是里程碑徽章达成与展示状态。
type SproutBadgeStatus struct {
	ID          string `json:"id"`
	Theme       string `json:"theme,omitempty"`
	Unlocked    bool   `json:"unlocked"`
	Progress    int    `json:"progress"`
	Target      int    `json:"target"`
	UnlockedDay string `json:"unlocked_day,omitempty"`
	Featured    bool   `json:"featured"`
}

// SproutTraitProgress 表示今日某项特征或目标进度条目。
type SproutTraitProgress struct {
	Variety     string  `json:"variety"`
	LabelZh     string  `json:"label_zh"`
	CurrentText string  `json:"current_text"`
	Ratio       float64 `json:"ratio"`
	Qualified   bool    `json:"qualified"`
}

// SproutTodayForecast 提示今日距离下一档抽花与典藏保底的进度。
type SproutTodayForecast struct {
	CandidateVariety    string                `json:"candidate_variety,omitempty"`
	QualifyingVarieties []string              `json:"qualifying_varieties,omitempty"`
	HintZh              string                `json:"hint_zh,omitempty"`
	Traits              []SproutTraitProgress `json:"traits,omitempty"`
}

// SproutGardenSummary 是长期沉淀统计与树龄等级汇总。
type SproutGardenSummary struct {
	TotalBlooms     int    `json:"total_blooms"`
	TotalActiveDays int    `json:"total_active_days"`
	TotalScore      int64  `json:"total_score"`
	CurrentStreak   int    `json:"current_streak"`
	LongestStreak   int    `json:"longest_streak"`
	BestDayScore    int64  `json:"best_day_score"`
	BestDay         string `json:"best_day,omitempty"`
	TreeLevel       int    `json:"tree_level"`
	TreeTitle       string `json:"tree_title"`
	NextLevelBlooms int    `json:"next_level_blooms"` // 0 表示已满级
}

// SproutGardenResponse 是 GET /api/v1/sprout/garden 的完整响应。
type SproutGardenResponse struct {
	Today         string                  `json:"today"`
	WindowDays    int                     `json:"window_days"`
	Summary       SproutGardenSummary     `json:"summary"`
	Profile       SproutProfile           `json:"profile"`
	Lottery       SproutLotteryStatus     `json:"lottery"`
	DailyQuests   []SproutDailyQuest      `json:"daily_quests,omitempty"`
	TodayForecast SproutTodayForecast     `json:"today_forecast"`
	Days          []SproutDaySpecimen     `json:"days"`
	Almanac       []SproutVarietyProgress `json:"almanac"`
	Pots          []SproutPotStatus       `json:"pots"`
	Badges        []SproutBadgeStatus     `json:"badges"`
}
