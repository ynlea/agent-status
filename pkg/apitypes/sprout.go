package apitypes

import "time"

// SproutGardenQuery 是 GET /api/v1/sprout/garden 的查询参数。
type SproutGardenQuery struct {
	Days        int // 回溯自然天数，默认 90，范围 1..365
	TZOffsetMin int // 客户端相对 UTC 的分钟偏移（如东八区 +480）
}

// SproutProfile 保存轻芽温室的双端同步装扮偏好。
type SproutProfile struct {
	EquippedPot   string    `json:"equipped_pot"`
	FeaturedBadge string    `json:"featured_badge,omitempty"`
	UpdatedAt     time.Time `json:"updated_at"`
}

// SproutProfileUpdateRequest 是 PUT /api/v1/sprout/profile 的请求体。
type SproutProfileUpdateRequest struct {
	EquippedPot   *string `json:"equipped_pot,omitempty"`
	FeaturedBadge *string `json:"featured_badge,omitempty"`
}

// SproutDayNote 表示某一自然日的轻芽开发手记与采撷记录。
type SproutDayNote struct {
	Day         string    `json:"day"`
	Note        string    `json:"note"`
	HarvestedAt string    `json:"harvested_at,omitempty"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// SproutDayNoteUpdateRequest 是 PUT /api/v1/sprout/notes/{day} 的请求体。
type SproutDayNoteUpdateRequest struct {
	Note    *string `json:"note,omitempty"`
	Harvest *bool   `json:"harvest,omitempty"`
}

// SproutDaySpecimen 是单日轻芽成长与品种分化标本。
type SproutDaySpecimen struct {
	Day             string   `json:"day"`
	Score           int64    `json:"score"`
	Stage           string   `json:"stage"`             // seed | germinate | sprout | flourish | bloom
	Variety         string   `json:"variety,omitempty"` // 满级后分化品种：sunny | dew | moonlight | twin | cloud | frost | amber | golden
	Traits          []string `json:"traits,omitempty"`  // 当日同时达标的其余特征品种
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
}

// SproutVarietyProgress 是品种图鉴单条收集进度。
type SproutVarietyProgress struct {
	ID       string `json:"id"`
	Unlocked bool   `json:"unlocked"`
	Count    int    `json:"count"`
	FirstDay string `json:"first_day,omitempty"`
	LastDay  string `json:"last_day,omitempty"`
}

// SproutPotStatus 是花盆底座解锁与装备状态。
type SproutPotStatus struct {
	ID             string `json:"id"`
	RequiredBlooms int    `json:"required_blooms"`
	Unlocked       bool   `json:"unlocked"`
	Equipped       bool   `json:"equipped"`
}

// SproutBadgeStatus 是里程碑徽章达成与展示状态。
type SproutBadgeStatus struct {
	ID          string `json:"id"`
	Unlocked    bool   `json:"unlocked"`
	Progress    int    `json:"progress"`
	Target      int    `json:"target"`
	UnlockedDay string `json:"unlocked_day,omitempty"`
	Featured    bool   `json:"featured"`
}

// SproutTodayForecast 预告今日满级后有望结出的稀有品种。
type SproutTodayForecast struct {
	CandidateVariety    string   `json:"candidate_variety,omitempty"`
	QualifyingVarieties []string `json:"qualifying_varieties,omitempty"`
	HintZh              string   `json:"hint_zh,omitempty"`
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
	TodayForecast SproutTodayForecast     `json:"today_forecast"`
	Days          []SproutDaySpecimen     `json:"days"`
	Almanac       []SproutVarietyProgress `json:"almanac"`
	Pots          []SproutPotStatus       `json:"pots"`
	Badges        []SproutBadgeStatus     `json:"badges"`
}
