package store

import (
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSproutScoringMultiDrawPityAndReset(t *testing.T) {
	// 1. 验证新等效产出计分公式：缓存命中降权（/5M）、输出推理加权（/10k）、新输入与写入（/200k）、调用/2 + 会话*8。
	heavyScore := computeSproutScore(
		40_000_000,    // input
		3_000_000,     // output
		2_000_000,     // reasoning -> (3M+2M)/10k = 500
		100_000_000,   // cacheWrite -> (40M+100M)/200k = 700
		1_500_000_000, // cacheHit -> 1.5B/5M = 300
		1000,          // events -> 500
		25,            // sessions -> 200
	)
	if heavyScore != 2200 {
		t.Fatalf("expected heavy weighted score 2200, got %d", heavyScore)
	}
	if sproutUnlockedDrawsFromScore(149) != 0 ||
		sproutUnlockedDrawsFromScore(150) != 1 ||
		sproutUnlockedDrawsFromScore(500) != 2 ||
		sproutUnlockedDrawsFromScore(1200) != 3 ||
		sproutUnlockedDrawsFromScore(9999) != 3 {
		t.Fatalf("unexpected unlocked draw thresholds mapping")
	}

	// 2. 直接单元测试 15 抽双传说硬保底（优先补齐未解锁传说）、近 2 抽防连重与同日防重。
	unlocked := map[string]bool{}
	variety15, isPity15 := drawSproutVariety(12345, 14, unlocked, []string{"sunny", "dew"}, nil, nil, 1)
	if variety15 != "golden" || !isPity15 {
		t.Fatalf("expected 15th draw hard pity golden when neither legendary unlocked, got variety=%q isPity=%v", variety15, isPity15)
	}
	varietyAurora, isPityAurora := drawSproutVariety(12345, 14, map[string]bool{"golden": true}, []string{"sunny", "dew"}, nil, nil, 2)
	if varietyAurora != "aurora" || !isPityAurora {
		t.Fatalf("expected 15th draw hard pity aurora when golden already unlocked, got variety=%q isPity=%v", varietyAurora, isPityAurora)
	}
	varietyGoldenBack, isPityGoldenBack := drawSproutVariety(12345, 14, map[string]bool{"aurora": true}, []string{"sunny", "dew"}, nil, nil, 3)
	if varietyGoldenBack != "golden" || !isPityGoldenBack {
		t.Fatalf("expected 15th draw hard pity golden when aurora already unlocked, got variety=%q isPity=%v", varietyGoldenBack, isPityGoldenBack)
	}
	for seed := uint64(0); seed < 60; seed++ {
		v, _ := drawSproutVariety(seed*7919, 2, unlocked, []string{"sunny", "dew"}, []string{"sakura"}, nil, 2)
		if v == "sunny" || v == "dew" || v == "sakura" {
			t.Fatalf("expected recent & same-day non-legendary varieties excluded, got %q", v)
		}
	}

	// 3. SQLite 集成校验：过去 6 天（每日 1 抽档）自动结算 + 今日 150 -> 500 -> 1200 分三连抽 + 第 4 抽拦截 + 重置温室。
	dbPath := filepath.Join(t.TempDir(), "sprout_lottery.db")
	st, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatalf("NewSQLite: %v", err)
	}
	defer st.Close()

	tz := 480 // UTC+8
	tzOff := time.Duration(tz) * time.Minute
	nowLocal := time.Now().UTC().Add(tzOff)
	today := time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, time.UTC)

	reportAt := func(dayOffset int, localHour int, machineID, agent, sid string, inTok, outTok, reasonTok, cwTok, chTok int64, seq int) {
		localTS := today.AddDate(0, 0, dayOffset).Add(time.Duration(localHour)*time.Hour + time.Duration(seq)*time.Second)
		utcTS := localTS.Add(-tzOff)
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   machineID,
			MachineName: machineID,
			Platform:    "linux",
			ReportedAt:  utcTS,
			Events: []apitypes.UsageEvent{{
				DedupeKey:        utcTS.Format("20060102150405") + "_" + machineID + "_" + agent + "_" + sid,
				MachineID:        machineID,
				Agent:            agent,
				Model:            "claude-sonnet-4-6",
				SessionID:        sid,
				Cwd:              "/work/agent-status",
				OccurredAt:       utcTS,
				InputTokens:      inTok,
				OutputTokens:     outTok,
				ReasoningTokens:  reasonTok,
				CacheWriteTokens: cwTok,
				CacheHitTokens:   chTok,
			}},
		})
	}

	// 过去 6 天（-6..-1）每日约 208 分（解锁 1 抽）：系统自动结算 6 次抽花；今日（0）仅约 58 分尚未满 150 分。
	for d := -6; d <= -1; d++ {
		reportAt(d, 14, "m1", "claude", "s", 20_000_000, 1_000_000, 0, 0, 0, -d) // 100 + 100 + 8 = 208
	}
	reportAt(0, 10, "m1", "claude", "s-today-1", 6_000_000, 200_000, 0, 0, 0, 1) // 30 + 20 + 8 = 58

	garden := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if garden.Summary.TotalBlooms != 6 {
		t.Fatalf("expected 6 past settled blooms before today reaches 150, got %d", garden.Summary.TotalBlooms)
	}
	if garden.Lottery.Version != 3 || garden.Lottery.PityTarget != 15 || garden.Lottery.MaxDrawsPerDay != 3 {
		t.Fatalf("expected v3 lottery metadata (pity=15, maxDraws=3), got %+v", garden.Lottery)
	}
	if garden.Lottery.CanDrawToday || garden.Lottery.DrawnToday || garden.Lottery.TodayDrawsUnlocked != 0 {
		t.Fatalf("expected today not drawable yet at 58 pts, got lottery=%+v", garden.Lottery)
	}
	if _, err := st.DrawTodaySprout(tz); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput drawing before 150 pts, got %v", err)
	}

	// 今日补足用量到满 1200+ 分（直接解锁 3 抽）。
	reportAt(0, 11, "m1", "claude", "s-today-2", 60_000_000, 6_000_000, 4_000_000, 40_000_000, 200_000_000, 2)
	gardenReady := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if !gardenReady.Lottery.CanDrawToday || gardenReady.Lottery.TodayDrawsUnlocked != 3 || gardenReady.Lottery.TodayDrawsRemaining != 3 {
		t.Fatalf("expected 3 draws unlocked and remaining today, got %+v", gardenReady.Lottery)
	}

	// 连续抽取今日第 1、2、3 朵花：校验档位倍率（1.0 / 1.2 / 1.5）、同日不重复非传说与封顶拦截。
	seenTodayNonLegendary := map[string]bool{}
	expectedMultipliers := []float64{1.0, 1.2, 1.5}
	for slot := 1; slot <= 3; slot++ {
		drawRes, err := st.DrawTodaySprout(tz)
		if err != nil {
			t.Fatalf("DrawTodaySprout slot %d: %v", slot, err)
		}
		if drawRes.DrawSlot != slot || drawRes.BonusMultiplier != expectedMultipliers[slot-1] {
			t.Fatalf("slot %d mismatch: got slot=%d mult=%v", slot, drawRes.DrawSlot, drawRes.BonusMultiplier)
		}
		if !isKnownSproutVariety(drawRes.Variety) || drawRes.DrawsUsedToday != slot {
			t.Fatalf("unexpected draw result at slot %d: %+v", slot, drawRes)
		}
		if !isLegendarySproutVariety(drawRes.Variety) {
			if seenTodayNonLegendary[drawRes.Variety] {
				t.Fatalf("expected same-day non-legendary anti-duplicate, got duplicate %q", drawRes.Variety)
			}
			seenTodayNonLegendary[drawRes.Variety] = true
		}
		if drawRes.Garden.Summary.TotalBlooms != 6+slot {
			t.Fatalf("expected %d blooms after slot %d, got %d", 6+slot, slot, drawRes.Garden.Summary.TotalBlooms)
		}
	}

	// 当日 3 抽用尽后，第 4 次抽取应返回 ErrSproutInvalidInput。
	if _, err := st.DrawTodaySprout(tz); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput on 4th draw in same day, got %v", err)
	}

	// 校验当日标本包含 3 条 draws 记录，且主品种为当日最高稀有度。
	afterThree := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if len(afterThree.Lottery.TodayDraws) != 3 || afterThree.Lottery.TodayDrawsRemaining != 0 || afterThree.Lottery.CanDrawToday {
		t.Fatalf("expected 3 used draws and 0 remaining, got %+v", afterThree.Lottery)
	}
	todaySpec := afterThree.Days[len(afterThree.Days)-1]
	if todaySpec.DrawCount != 3 || len(todaySpec.Draws) != 3 {
		t.Fatalf("expected today specimen to contain 3 draws, got %+v", todaySpec)
	}

	// 校验精选展示架自由排序与单盆独立花器持久化及越界拦截
	slotDay1 := afterThree.Days[len(afterThree.Days)-2].Day
	slotDay2 := afterThree.Days[len(afterThree.Days)-1].Day
	customSlots := []apitypes.SproutShowcaseSlot{
		{Day: slotDay2, DrawSlot: 2, Pot: "obsidian"},
		{Day: slotDay1, DrawSlot: 1, Pot: "wicker"},
	}
	savedProf, err := st.UpdateSproutProfile(apitypes.SproutProfileUpdateRequest{
		ShowcaseSlots: &customSlots,
	}, tz)
	if err != nil {
		t.Fatalf("UpdateSproutProfile showcase_slots: %v", err)
	}
	if len(savedProf.ShowcaseSlots) != 2 || savedProf.ShowcaseSlots[0].Pot != "obsidian" || savedProf.ShowcaseSlots[1].Pot != "wicker" {
		t.Fatalf("unexpected saved showcase slots: %+v", savedProf.ShowcaseSlots)
	}
	withShowcase := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if len(withShowcase.Profile.ShowcaseSlots) != 2 ||
		withShowcase.Profile.ShowcaseSlots[0].Day != slotDay2 ||
		withShowcase.Profile.ShowcaseSlots[0].DrawSlot != 2 ||
		withShowcase.Profile.ShowcaseSlots[0].Pot != "obsidian" {
		t.Fatalf("expected persisted showcase slots in SproutGarden, got %+v", withShowcase.Profile.ShowcaseSlots)
	}
	if len(withShowcase.TodayForecast.Traits) == 0 {
		t.Fatalf("expected non-empty today_forecast.traits on active day")
	}

	// 未解锁花盆与重复槽位均应拦截
	lockedSlots := []apitypes.SproutShowcaseSlot{{Day: slotDay2, Pot: "moss_stone"}}
	if _, err := st.UpdateSproutProfile(apitypes.SproutProfileUpdateRequest{ShowcaseSlots: &lockedSlots}, tz); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput for locked pot in showcase slot, got %v", err)
	}
	dupSlots := []apitypes.SproutShowcaseSlot{{Day: slotDay2, DrawSlot: 1}, {Day: slotDay2, DrawSlot: 1}}
	if _, err := st.UpdateSproutProfile(apitypes.SproutProfileUpdateRequest{ShowcaseSlots: &dupSlots}, tz); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput for duplicate showcase slot, got %v", err)
	}

	// 验证重置温室历史为从今日起算：旧 6 天花朵归零，今日重新变为待抽取状态（3 抽可用），展示架槽位清空。
	resetGarden, err := st.ResetSproutGarden(tz)
	if err != nil {
		t.Fatalf("ResetSproutGarden: %v", err)
	}
	if len(resetGarden.Profile.ShowcaseSlots) != 0 {
		t.Fatalf("expected showcase_slots cleared after reset, got %+v", resetGarden.Profile.ShowcaseSlots)
	}
	if resetGarden.Profile.SinceDay != resetGarden.Today {
		t.Fatalf("expected SinceDay=%s, got %s", resetGarden.Today, resetGarden.Profile.SinceDay)
	}
	if resetGarden.Summary.TotalBlooms != 0 || !resetGarden.Lottery.CanDrawToday || resetGarden.Lottery.TodayDrawsRemaining != 3 {
		t.Fatalf("expected 0 blooms and 3 draws remaining right after reset on active today, got blooms=%d lottery=%+v",
			resetGarden.Summary.TotalBlooms, resetGarden.Lottery)
	}
}

func TestSproutSQLiteV2ToV3DrawsMigration(t *testing.T) {
	// 构造旧版单主键 sprout_daily_draws(day PRIMARY KEY) 表，验证升级后保留历史数据且支持同日写入 slot=2。
	dbPath := filepath.Join(t.TempDir(), "legacy_sprout_v2.db")
	st, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatalf("NewSQLite init: %v", err)
	}
	_, err = st.db.Exec(`
DROP TABLE sprout_daily_draws;
CREATE TABLE sprout_daily_draws (
  day        TEXT PRIMARY KEY,
  variety    TEXT NOT NULL,
  is_pity    INTEGER NOT NULL DEFAULT 0,
  drawn_at   TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
INSERT INTO sprout_daily_draws(day, variety, is_pity, drawn_at, updated_at)
VALUES('2026-12-01', 'sakura', 0, '2026-12-01T12:00:00Z', '2026-12-01T12:00:00Z');
`)
	if err != nil {
		t.Fatalf("seed legacy table: %v", err)
	}
	_ = st.Close()

	// 重新打开 SQLiteStore 触发 initSproutSchema -> migrateSproutDrawsSlotPrimaryKey。
	st2, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatalf("reopen NewSQLite after migration: %v", err)
	}
	defer st2.Close()

	if err := st2.persistSproutDrawSQL(apitypes.SproutDayDraw{
		Day:     "2026-12-01",
		Slot:    2,
		Variety: "aurora",
		IsPity:  true,
		DrawnAt: "2026-12-01T18:00:00Z",
	}); err != nil {
		t.Fatalf("persist slot 2 after migration: %v", err)
	}
	draws := st2.loadSproutDrawsSQL()["2026-12-01"]
	if len(draws) != 2 || draws[0].Slot != 1 || draws[0].Variety != "sakura" || draws[1].Slot != 2 || draws[1].Variety != "aurora" {
		t.Fatalf("unexpected migrated draws: %+v", draws)
	}
}

func TestSproutCNTraditionalPoolPotsAndBadges(t *testing.T) {
	// 1. 验证按主题池抽花：classic 仅出经典 12 种，cn_traditional 仅出传统花 20 种，保底按当前池传说顺序补齐。
	unlocked := map[string]bool{}
	for seed := uint64(1); seed <= 80; seed++ {
		vClassic, _ := drawSproutVarietyInPool(seed*313, 3, unlocked, nil, nil, nil, 1, apitypes.SproutPoolClassic)
		if sp, ok := sproutVarietyByID[vClassic]; !ok || sp.Theme != apitypes.SproutThemeClassic {
			t.Fatalf("classic pool returned non-classic variety %q", vClassic)
		}
		vCN, _ := drawSproutVarietyInPool(seed*313, 3, unlocked, nil, nil, nil, 1, apitypes.SproutPoolCNTraditional)
		if sp, ok := sproutVarietyByID[vCN]; !ok || sp.Theme != apitypes.SproutThemeCNTraditional {
			t.Fatalf("cn_traditional pool returned non-cn variety %q", vCN)
		}
	}

	p1, isPity1 := drawSproutVarietyInPool(7, 14, map[string]bool{}, nil, nil, nil, 1, apitypes.SproutPoolCNTraditional)
	if p1 != "cn_plum" || !isPity1 {
		t.Fatalf("expected cn_plum on cn_traditional pity #1, got %q (isPity=%v)", p1, isPity1)
	}
	p2, _ := drawSproutVarietyInPool(7, 14, map[string]bool{"cn_plum": true}, nil, nil, nil, 1, apitypes.SproutPoolCNTraditional)
	if p2 != "cn_peony" {
		t.Fatalf("expected cn_peony on cn_traditional pity #2, got %q", p2)
	}
	p3, _ := drawSproutVarietyInPool(7, 14, map[string]bool{"cn_plum": true, "cn_peony": true}, nil, nil, nil, 1, apitypes.SproutPoolCNTraditional)
	if p3 != "cn_qionghua" {
		t.Fatalf("expected cn_qionghua on cn_traditional pity #3, got %q", p3)
	}

	// 2. 验证 5 款传统花盆按本主题图鉴收录数（2/6/10/15/20）解锁，以及 5 枚雅集徽章达成与解锁日期。
	now := time.Date(2026, 12, 20, 8, 0, 0, 0, time.UTC)
	buildDraws := func(ids []string) map[string][]apitypes.SproutDayDraw {
		m := make(map[string][]apitypes.SproutDayDraw)
		for i, id := range ids {
			day := time.Date(2026, 12, 1+i, 0, 0, 0, 0, time.UTC).Format("2006-01-02")
			m[day] = []apitypes.SproutDayDraw{{
				Day:     day,
				Slot:    1,
				Variety: id,
				DrawnAt: day + "T10:00:00Z",
			}}
		}
		return m
	}

	// 仅收录 2 种经典花不应解锁宜兴紫砂盆；收录 2 种传统花即解锁宜兴紫砂盆，6 种解锁哥窑。
	evClassicOnly := evaluateSproutGarden(
		now,
		apitypes.SproutGardenQuery{Days: 30, TZOffsetMin: 480},
		map[string]*sproutDayRaw{},
		apitypes.SproutProfile{EquippedPot: "terracotta", DrawPool: apitypes.SproutPoolCNTraditional},
		map[string]apitypes.SproutDayNote{},
		buildDraws([]string{"sunny", "sakura", "frost", "golden"}),
	)
	potMap := func(pots []apitypes.SproutPotStatus) map[string]apitypes.SproutPotStatus {
		out := make(map[string]apitypes.SproutPotStatus, len(pots))
		for _, p := range pots {
			out[p.ID] = p
		}
		return out
	}
	badgeMap := func(badges []apitypes.SproutBadgeStatus) map[string]apitypes.SproutBadgeStatus {
		out := make(map[string]apitypes.SproutBadgeStatus, len(badges))
		for _, b := range badges {
			out[b.ID] = b
		}
		return out
	}

	if len(evClassicOnly.Garden.Almanac) != 32 || len(evClassicOnly.Garden.Pots) != 13 || len(evClassicOnly.Garden.Badges) != 13 {
		t.Fatalf("expected 32 varieties, 13 pots, 13 badges; got %d/%d/%d",
			len(evClassicOnly.Garden.Almanac), len(evClassicOnly.Garden.Pots), len(evClassicOnly.Garden.Badges))
	}
	if potMap(evClassicOnly.Garden.Pots)["cn_zisha"].Unlocked {
		t.Fatalf("expected cn_zisha locked when 0 cn_traditional varieties unlocked")
	}

	// 收录 6 种传统花（含岁寒四清友全部 4 种 + 迎春 + 海棠）：解锁 cn_zisha(2)、cn_geyao(6) 和 cn_gentlemen(4/4)。
	sixCN := []string{"cn_plum", "cn_orchid", "cn_chrysanthemum", "cn_wintersweet", "cn_yingchun", "cn_begonia"}
	evSix := evaluateSproutGarden(
		now,
		apitypes.SproutGardenQuery{Days: 30, TZOffsetMin: 480},
		map[string]*sproutDayRaw{},
		apitypes.SproutProfile{EquippedPot: "terracotta", DrawPool: apitypes.SproutPoolCNTraditional},
		map[string]apitypes.SproutDayNote{},
		buildDraws(sixCN),
	)
	pmSix := potMap(evSix.Garden.Pots)
	if !pmSix["cn_zisha"].Unlocked || !pmSix["cn_geyao"].Unlocked || pmSix["cn_junyao"].Unlocked {
		t.Fatalf("unexpected pot unlocks at 6 CN varieties: zisha=%+v geyao=%+v junyao=%+v",
			pmSix["cn_zisha"], pmSix["cn_geyao"], pmSix["cn_junyao"])
	}
	bmSix := badgeMap(evSix.Garden.Badges)
	if !bmSix["cn_gentlemen"].Unlocked || bmSix["cn_gentlemen"].UnlockedDay != "2026-12-04" {
		t.Fatalf("expected cn_gentlemen unlocked on 2026-12-04, got %+v", bmSix["cn_gentlemen"])
	}
	if bmSix["cn_yutang"].Unlocked || bmSix["cn_yutang"].Progress != 2 || bmSix["cn_yutang"].Target != 5 {
		t.Fatalf("expected cn_yutang progress 2/5, got %+v", bmSix["cn_yutang"])
	}

	// 集齐全部 20 种传统花：5 款传统花盆与 5 枚传统雅集徽章应全部解锁。
	evAll20 := evaluateSproutGarden(
		now,
		apitypes.SproutGardenQuery{Days: 30, TZOffsetMin: 480},
		map[string]*sproutDayRaw{},
		apitypes.SproutProfile{EquippedPot: "cn_cloisonne", DrawPool: apitypes.SproutPoolCNTraditional},
		map[string]apitypes.SproutDayNote{},
		buildDraws(cnTraditionalAllVarieties),
	)
	pm20 := potMap(evAll20.Garden.Pots)
	for _, pid := range []string{"cn_zisha", "cn_geyao", "cn_junyao", "cn_tihong", "cn_cloisonne"} {
		if !pm20[pid].Unlocked {
			t.Fatalf("expected pot %q unlocked with all 20 CN varieties", pid)
		}
	}
	if !pm20["cn_cloisonne"].Equipped {
		t.Fatalf("expected cn_cloisonne equipped when unlocked")
	}
	bm20 := badgeMap(evAll20.Garden.Badges)
	for _, bid := range []string{"cn_gentlemen", "cn_yutang", "cn_top_ten", "cn_twelve_gods", "cn_full_almanac"} {
		if !bm20[bid].Unlocked || bm20[bid].Progress != bm20[bid].Target {
			t.Fatalf("expected badge %q unlocked with all 20 CN varieties, got %+v", bid, bm20[bid])
		}
	}
}

func TestSproutDailyQuestsTicketSavingAndFivePull(t *testing.T) {
	st, err := NewSQLite(t.TempDir() + "/sprout_quests.db")
	if err != nil {
		t.Fatalf("NewSQLite: %v", err)
	}
	defer st.Close()

	tz := 480
	now := time.Now().UTC()
	// 写入当日满额用量（成长分 > 1200 + 25 次调用）解锁全部 5 项每日任务
	events := make([]apitypes.UsageEvent, 0, 25)
	for i := 0; i < 25; i++ {
		events = append(events, apitypes.UsageEvent{
			DedupeKey:    fmt.Sprintf("ev-q-%d", i),
			MachineID:    "m1",
			Agent:        "claude",
			Model:        "claude-sonnet-4-6",
			SessionID:    "s1",
			InputTokens:  8_000_000,
			OutputTokens: 2_500_000,
			OccurredAt:   now.Add(time.Duration(i) * time.Second),
		})
	}
	st.ApplyUsageReport(apitypes.UsageReportRequest{
		MachineID:   "m1",
		MachineName: "m1",
		Platform:    "linux",
		ReportedAt:  now,
		Events:      events,
	})

	g0 := st.SproutGarden(apitypes.SproutGardenQuery{Days: 7, TZOffsetMin: tz})
	if len(g0.DailyQuests) != 5 {
		t.Fatalf("expected 5 daily quests, got %d", len(g0.DailyQuests))
	}
	if g0.Lottery.ClaimableQuestCount != 5 {
		t.Fatalf("expected 5 claimable quests, got %d", g0.Lottery.ClaimableQuestCount)
	}

	// 依次领取全部 5 项任务共获 6 张花种券（1+1+1+2+1）
	expectedTotal := 0
	for _, q := range g0.DailyQuests {
		res, err := st.ClaimSproutQuest(q.ID, tz)
		if err != nil {
			t.Fatalf("ClaimSproutQuest(%s): %v", q.ID, err)
		}
		expectedTotal += q.RewardTickets
		if res.TicketBalance != expectedTotal {
			t.Fatalf("after %s want ticket_balance=%d, got %d", q.ID, expectedTotal, res.TicketBalance)
		}
	}
	if expectedTotal != 6 {
		t.Fatalf("expected 6 total daily quest tickets, got %d", expectedTotal)
	}
	// 重复领取应报错
	if _, err := st.ClaimSproutQuest("daily_checkin", tz); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput on duplicate quest claim, got %v", err)
	}

	// 当前今日免费 3 抽 + 6 张券 = 9 次可用，直接在「中国传统花」池执行五连抽
	res5, err := st.DrawSproutBatch(tz, 5, apitypes.SproutPoolCNTraditional)
	if err != nil {
		t.Fatalf("DrawSproutBatch(5, cn_traditional): %v", err)
	}
	if res5.Count != 5 || len(res5.Draws) != 5 {
		t.Fatalf("expected 5 draws in batch, got count=%d len=%d", res5.Count, len(res5.Draws))
	}
	hasNonCommon := false
	for _, item := range res5.Draws {
		sp, ok := sproutVarietyByID[item.Variety]
		if !ok || sp.Theme != apitypes.SproutThemeCNTraditional {
			t.Fatalf("expected CN traditional variety in 5-pull, got %q", item.Variety)
		}
		if sp.Rarity >= 1 {
			hasNonCommon = true
		}
	}
	if !hasNonCommon {
		t.Fatalf("expected at least one uncommon/rare/legendary bloom in 5-pull")
	}
	// 9 - 5 = 4 次剩余（消耗 3 次免费 + 2 张券，剩余 4 张券）
	if res5.TicketBalance != 4 || res5.Garden.Lottery.AvailableDraws != 4 {
		t.Fatalf("expected ticket_balance=4 available=4 after 5-pull, got ticket=%d avail=%d",
			res5.TicketBalance, res5.Garden.Lottery.AvailableDraws)
	}
	// 单抽一次经典池，剩余 3 张券
	res1, err := st.DrawSproutBatch(tz, 1, apitypes.SproutPoolClassic)
	if err != nil {
		t.Fatalf("DrawSproutBatch(1, classic): %v", err)
	}
	if res1.TicketBalance != 3 || res1.Garden.Lottery.AvailableDraws != 3 {
		t.Fatalf("expected ticket_balance=3 available=3 after 1-pull, got ticket=%d avail=%d",
			res1.TicketBalance, res1.Garden.Lottery.AvailableDraws)
	}
	// 余额仅 3 时请求五连抽应拒绝
	if _, err := st.DrawSproutBatch(tz, 5, apitypes.SproutPoolAll); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput when balance < 5, got %v", err)
	}
}
