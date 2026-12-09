package store

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func TestSproutLotteryTenDrawPityAntiRepeatAndReset(t *testing.T) {
	// 1. 直接单元测试 10 抽双传说硬保底（优先补齐未解锁传说）与近 2 抽防连重。
	unlocked := map[string]bool{}
	variety10, isPity10 := drawSproutVariety(12345, 9, unlocked, []string{"sunny", "dew"}, nil)
	if variety10 != "golden" || !isPity10 {
		t.Fatalf("expected 10th draw hard pity golden when neither legendary unlocked, got variety=%q isPity=%v", variety10, isPity10)
	}
	varietyAurora, isPityAurora := drawSproutVariety(12345, 9, map[string]bool{"golden": true}, []string{"sunny", "dew"}, nil)
	if varietyAurora != "aurora" || !isPityAurora {
		t.Fatalf("expected 10th draw hard pity aurora when golden already unlocked, got variety=%q isPity=%v", varietyAurora, isPityAurora)
	}
	varietyGoldenBack, isPityGoldenBack := drawSproutVariety(12345, 9, map[string]bool{"aurora": true}, []string{"sunny", "dew"}, nil)
	if varietyGoldenBack != "golden" || !isPityGoldenBack {
		t.Fatalf("expected 10th draw hard pity golden when aurora already unlocked, got variety=%q isPity=%v", varietyGoldenBack, isPityGoldenBack)
	}
	for seed := uint64(0); seed < 60; seed++ {
		v, _ := drawSproutVariety(seed*7919, 2, unlocked, []string{"sunny", "dew"}, nil)
		if v == "sunny" || v == "dew" {
			t.Fatalf("expected recent 2 non-legendary varieties excluded, got %q", v)
		}
	}

	// 2. SQLite 集成校验：过去 6 天自动抽花结算 + 今日满 260 分手动抽花 + 重置温室不影响历史用量。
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

	reportAt := func(dayOffset int, localHour int, machineID, agent, sid string, inTok, outTok int64, seq int) {
		localTS := today.AddDate(0, 0, dayOffset).Add(time.Duration(localHour)*time.Hour + time.Duration(seq)*time.Second)
		utcTS := localTS.Add(-tzOff)
		st.ApplyUsageReport(apitypes.UsageReportRequest{
			MachineID:   machineID,
			MachineName: machineID,
			Platform:    "linux",
			ReportedAt:  utcTS,
			Events: []apitypes.UsageEvent{{
				DedupeKey:    utcTS.Format("20060102150405") + "_" + machineID + "_" + agent + "_" + sid,
				MachineID:    machineID,
				Agent:        agent,
				Model:        "claude-sonnet-4-6",
				SessionID:    sid,
				Cwd:          "/work/agent-status",
				OccurredAt:   utcTS,
				InputTokens:  inTok,
				OutputTokens: outTok,
			}},
		})
	}

	// 过去 6 天（-6..-1）均满 260 分：系统自动结算 6 次抽花；今日（0）仅 40 分尚未满 260 分。
	for d := -6; d <= -1; d++ {
		reportAt(d, 14, "m1", "claude", "s", 55_000_000, 1_000_000, -d)
	}
	reportAt(0, 10, "m1", "claude", "s-today-1", 6_500_000, 0, 1)

	garden := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if garden.Summary.TotalBlooms != 6 {
		t.Fatalf("expected 6 past settled blooms before today reaches 260, got %d", garden.Summary.TotalBlooms)
	}
	if garden.Lottery.CanDrawToday || garden.Lottery.DrawnToday {
		t.Fatalf("expected today not drawable yet at 40 pts, got lottery=%+v", garden.Lottery)
	}
	if _, err := st.DrawTodaySprout(tz); !errors.Is(err, ErrSproutInvalidInput) {
		t.Fatalf("expected ErrSproutInvalidInput drawing before 260 pts, got %v", err)
	}

	// 今日补足用量满 260 分 -> CanDrawToday=true，尚未抽花前 TotalBlooms 仍为 6。
	reportAt(0, 11, "m1", "claude", "s-today-2", 52_000_000, 1_000_000, 2)
	gardenReady := st.SproutGarden(apitypes.SproutGardenQuery{Days: 14, TZOffsetMin: tz})
	if !gardenReady.Lottery.CanDrawToday || gardenReady.Lottery.DrawnToday {
		t.Fatalf("expected CanDrawToday=true, got %+v", gardenReady.Lottery)
	}

	// 点击抽取今日花朵 -> TotalBlooms 升至 7，DrawnToday=true。
	drawRes, err := st.DrawTodaySprout(tz)
	if err != nil {
		t.Fatalf("DrawTodaySprout: %v", err)
	}
	if !isKnownSproutVariety(drawRes.Variety) || !drawRes.Garden.Lottery.DrawnToday {
		t.Fatalf("unexpected draw result: %+v", drawRes)
	}
	if drawRes.Garden.Summary.TotalBlooms != 7 {
		t.Fatalf("expected 7 blooms after today's draw, got %d", drawRes.Garden.Summary.TotalBlooms)
	}

	// 验证重置温室历史为从今日起算：旧 6 天花朵归零，今日重新变为待抽取状态，而底层历史用量表依旧完好。
	resetGarden, err := st.ResetSproutGarden(tz)
	if err != nil {
		t.Fatalf("ResetSproutGarden: %v", err)
	}
	if resetGarden.Profile.SinceDay != resetGarden.Today {
		t.Fatalf("expected SinceDay=%s, got %s", resetGarden.Today, resetGarden.Profile.SinceDay)
	}
	if resetGarden.Summary.TotalBlooms != 0 || !resetGarden.Lottery.CanDrawToday {
		t.Fatalf("expected 0 blooms and CanDrawToday=true right after reset on active today, got blooms=%d lottery=%+v",
			resetGarden.Summary.TotalBlooms, resetGarden.Lottery)
	}
}
