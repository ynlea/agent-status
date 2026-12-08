package store

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSproutGardenNoveltyVarietiesPotsAndBadges(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "sprout.db")
	st, err := NewSQLite(dbPath)
	if err != nil {
		t.Fatalf("NewSQLite: %v", err)
	}
	defer st.Close()

	tz := 480 // UTC+8
	tzOff := time.Duration(tz) * time.Minute
	nowLocal := time.Now().UTC().Add(tzOff)
	today := time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, time.UTC)

	reportAt := func(dayOffset int, localHour int, machineID, agent, sid, cwd string, inTok, outTok, reasonTok, chTok int64, seq int) {
		localTS := today.AddDate(0, 0, dayOffset).Add(time.Duration(localHour)*time.Hour + time.Duration(seq)*time.Second)
		utcTS := localTS.Add(-tzOff)
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   machineID,
			MachineName: machineID,
			Platform:    "linux",
			ReportedAt:  utcTS,
			Events: []apitypes.UsageEvent{{
				DedupeKey:       time.Now().Format("150405") + "_" + machineID + "_" + agent + "_" + sid + "_" + string(rune('a'+seq%26)) + "_" + utcTS.Format(time.RFC3339Nano),
				MachineID:       machineID,
				Agent:           agent,
				Model:           "claude-sonnet-4-6",
				SessionID:       sid,
				Cwd:             cwd,
				OccurredAt:      utcTS,
				InputTokens:     inTok,
				OutputTokens:    outTok,
				ReasoningTokens: reasonTok,
				CacheHitTokens:  chTok,
			}},
		})
	}

	// 第 -6 天：普通白天满级 -> 晴日青芽 (sunny)
	reportAt(-6, 14, "m1", "claude", "s-6", "/work/agent-status", 54_000_000, 1_000_000, 0, 0, 1)

	// 第 -5 天：深夜满级 (01:00) -> 月光夜芽 (moonlight)
	reportAt(-5, 1, "m1", "claude", "s-5", "/work/agent-status", 55_000_000, 1_000_000, 0, 0, 1)

	// 第 -4 天：清晨满级 (07:00) -> 晨露早芽 (dew)
	reportAt(-4, 7, "m1", "claude", "s-4", "/work/agent-status", 55_000_000, 1_000_000, 0, 0, 1)

	// 第 -3 天：双工具满级 (claude + codex) -> 双生连理芽 (twin)
	reportAt(-3, 15, "m1", "claude", "s-3a", "/work/agent-status", 30_000_000, 500_000, 0, 0, 1)
	reportAt(-3, 15, "m1", "codex", "s-3b", "/work/agent-status", 30_000_000, 500_000, 0, 0, 2)

	// 第 -2 天：双设备 + 高缓存命中 -> 霜晶灵芽 (frost) 优先级高于 cloud；但两个特征徽章都会点亮
	reportAt(-2, 16, "m1", "claude", "s-2a", "/work/agent-status", 5_000_000, 500_000, 0, 25_000_000, 1)
	reportAt(-2, 16, "m2", "claude", "s-2b", "/work/agent-status", 5_000_000, 500_000, 0, 25_000_000, 2)

	// 第 -1 天：再次双设备 + 高缓存命中 -> 因为 frost 已点亮，新鲜感优先结出云端双栖芽 (cloud)！
	reportAt(-1, 16, "m1", "claude", "s-1a", "/work/agent-status", 5_000_000, 500_000, 0, 25_000_000, 1)
	reportAt(-1, 16, "m2", "claude", "s-1b", "/work/agent-status", 5_000_000, 500_000, 0, 25_000_000, 2)

	// 第 0 天（今日）：轻度活跃（40 分，未满级） -> 连续活跃达到 7 天，触发 streak_7 徽章！
	reportAt(0, 11, "m1", "claude", "s-0", "/work/agent-status", 6_500_000, 0, 0, 0, 1)

	garden := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if garden.Summary.TotalBlooms != 6 {
		t.Fatalf("expected 6 blooms, got %d", garden.Summary.TotalBlooms)
	}
	if garden.Summary.CurrentStreak != 7 || garden.Summary.LongestStreak != 7 {
		t.Fatalf("expected 7-day streak, got current=%d longest=%d", garden.Summary.CurrentStreak, garden.Summary.LongestStreak)
	}
	if garden.Summary.TreeLevel != 2 || garden.Summary.TreeTitle != "晨露园丁" {
		t.Fatalf("expected Lv.2 晨露园丁, got Lv.%d %s", garden.Summary.TreeLevel, garden.Summary.TreeTitle)
	}

	unlockedVarieties := map[string]bool{}
	for _, a := range garden.Almanac {
		if a.Unlocked {
			unlockedVarieties[a.ID] = true
		}
	}
	for _, want := range []string{"sunny", "moonlight", "dew", "twin", "frost", "cloud"} {
		if !unlockedVarieties[want] {
			t.Errorf("expected variety %q unlocked, got almanac=%+v", want, garden.Almanac)
		}
	}

	// 验证 5 花解锁黑曜石钵，15 花青瓷仍未解锁。
	potObsidian := "obsidian"
	potCeladon := "celadon"
	badgeStreak := "streak_7"
	if _, err := st.UpdateSproutProfile(apitypes.SproutProfileUpdateRequest{EquippedPot: &potCeladon}, tz); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput for locked celadon pot, got %v", err)
	}
	prof, err := st.UpdateSproutProfile(apitypes.SproutProfileUpdateRequest{
		EquippedPot:   &potObsidian,
		FeaturedBadge: &badgeStreak,
	}, tz)
	if err != nil {
		t.Fatalf("UpdateSproutProfile: %v", err)
	}
	if prof.EquippedPot != "obsidian" || prof.FeaturedBadge != "streak_7" {
		t.Fatalf("unexpected saved profile: %+v", prof)
	}

	// 验证每日手记与采撷时间戳持久化。
	noteText := "今天把轻芽温室后端跑通了"
	harvest := true
	savedNote, err := st.UpsertSproutDayNote(garden.Today, apitypes.SproutDayNoteUpdateRequest{
		Note:    &noteText,
		Harvest: &harvest,
	})
	if err != nil {
		t.Fatalf("UpsertSproutDayNote: %v", err)
	}
	if savedNote.Note != noteText || savedNote.HarvestedAt == "" {
		t.Fatalf("unexpected note saved: %+v", savedNote)
	}

	garden2 := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if garden2.Profile.EquippedPot != "obsidian" || garden2.Profile.FeaturedBadge != "streak_7" {
		t.Fatalf("profile not persisted across reads: %+v", garden2.Profile)
	}
	last := garden2.Days[len(garden2.Days)-1]
	if last.Day != garden2.Today || last.Note != noteText || last.HarvestedAt == "" {
		t.Fatalf("today note/harvest missing in garden response: %+v", last)
	}
}
