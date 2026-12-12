package store

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func (s *SQLiteStore) initSproutSchema() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS sprout_profile (
  id             TEXT PRIMARY KEY,
  equipped_pot   TEXT NOT NULL DEFAULT 'terracotta',
  featured_badge TEXT NOT NULL DEFAULT '',
  draw_pool      TEXT NOT NULL DEFAULT 'all',
  showcase_slots TEXT NOT NULL DEFAULT '[]',
  since_day      TEXT NOT NULL DEFAULT '',
  updated_at     TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS sprout_daily_notes (
  day          TEXT PRIMARY KEY,
  note         TEXT NOT NULL DEFAULT '',
  harvested_at TEXT NOT NULL DEFAULT '',
  pinned       INTEGER NOT NULL DEFAULT 0,
  updated_at   TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS sprout_daily_draws (
  day        TEXT NOT NULL,
  slot       INTEGER NOT NULL DEFAULT 1,
  variety    TEXT NOT NULL,
  is_pity    INTEGER NOT NULL DEFAULT 0,
  drawn_at   TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (day, slot)
);
CREATE TABLE IF NOT EXISTS sprout_daily_quests (
  day            TEXT NOT NULL,
  quest_id       TEXT NOT NULL,
  reward_tickets INTEGER NOT NULL DEFAULT 1,
  claimed_at     TEXT NOT NULL,
  PRIMARY KEY (day, quest_id)
);
`)
	if err != nil {
		return err
	}
	if err := s.migrateSproutDrawsSlotPrimaryKey(); err != nil {
		return err
	}
	if _, err := s.execAddColumn("sprout_profile", "since_day TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if _, err := s.execAddColumn("sprout_profile", "showcase_slots TEXT NOT NULL DEFAULT '[]'"); err != nil {
		return err
	}
	if _, err := s.execAddColumn("sprout_profile", "draw_pool TEXT NOT NULL DEFAULT 'all'"); err != nil {
		return err
	}
	if _, err := s.execAddColumn("sprout_profile", "ticket_balance INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}
	if _, err := s.execAddColumn("sprout_daily_notes", "pinned INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}

	// 升级至每日抽花与保底 v2 时：若检测到已有存量数据库，仅一次性清空旧回溯温室记录并从今日起算（保留所有历史用量统计）。
	migrated, err := s.getSchemaMeta("sprout_lottery_v2_reset")
	if err == nil && migrated != "1" {
		var existingRows int
		_ = s.db.QueryRow(`
SELECT (SELECT COUNT(1) FROM usage_hourly_rollups)
     + (SELECT COUNT(1) FROM sprout_daily_notes)
     + (SELECT COUNT(1) FROM sprout_profile)`).Scan(&existingRows)
		if existingRows > 0 {
			now := time.Now().UTC()
			todayLocal := time.Now().Local().Format("2006-01-02")
			_, _ = s.db.Exec(`DELETE FROM sprout_daily_notes; DELETE FROM sprout_daily_draws;`)
			_, _ = s.db.Exec(`
INSERT INTO sprout_profile(id, equipped_pot, featured_badge, since_day, updated_at)
VALUES('default', 'terracotta', '', ?, ?)
ON CONFLICT(id) DO UPDATE SET
  equipped_pot = 'terracotta',
  featured_badge = '',
  since_day = excluded.since_day,
  updated_at = excluded.updated_at`,
				todayLocal, now.Format(time.RFC3339Nano),
			)
		}
		_ = s.setSchemaMeta("sprout_lottery_v2_reset", "1")
	}
	return nil
}

func (s *SQLiteStore) loadSproutProfileSQL() apitypes.SproutProfile {
	p := apitypes.SproutProfile{
		EquippedPot: "terracotta",
		DrawPool:    apitypes.SproutPoolAll,
	}
	var updated, rawSlots string
	err := s.rdb().QueryRow(`
SELECT equipped_pot, featured_badge, draw_pool, showcase_slots, ticket_balance, since_day, updated_at
FROM sprout_profile WHERE id = 'default'`).Scan(&p.EquippedPot, &p.FeaturedBadge, &p.DrawPool, &rawSlots, &p.TicketBalance, &p.SinceDay, &updated)
	if err != nil {
		return p
	}
	if t, perr := time.Parse(time.RFC3339Nano, updated); perr == nil {
		p.UpdatedAt = t
	}
	if strings.TrimSpace(p.EquippedPot) == "" {
		p.EquippedPot = "terracotta"
	}
	p.DrawPool = normalizeSproutDrawPool(p.DrawPool)
	if strings.TrimSpace(rawSlots) != "" {
		var decoded []apitypes.SproutShowcaseSlot
		if jerr := json.Unmarshal([]byte(rawSlots), &decoded); jerr == nil && len(decoded) > 0 {
			p.ShowcaseSlots = decoded
		}
	}
	p.SinceDay = strings.TrimSpace(p.SinceDay)
	return p
}

func (s *SQLiteStore) loadSproutNotesSQL() map[string]apitypes.SproutDayNote {
	out := make(map[string]apitypes.SproutDayNote)
	rows, err := s.rdb().Query(`SELECT day, note, harvested_at, pinned, updated_at FROM sprout_daily_notes`)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var n apitypes.SproutDayNote
		var pinnedInt int
		var updated string
		if err := rows.Scan(&n.Day, &n.Note, &n.HarvestedAt, &pinnedInt, &updated); err != nil {
			continue
		}
		n.Pinned = pinnedInt != 0
		if t, perr := time.Parse(time.RFC3339Nano, updated); perr == nil {
			n.UpdatedAt = t
		}
		out[n.Day] = n
	}
	return out
}

func (s *SQLiteStore) migrateSproutDrawsSlotPrimaryKey() error {
	rows, err := s.db.Query(`PRAGMA table_info(sprout_daily_draws)`)
	if err != nil {
		return err
	}
	hasSlot := false
	for rows.Next() {
		var (
			cid        int
			name, ctyp string
			notNull    int
			dflt       sql.NullString
			pk         int
		)
		if err := rows.Scan(&cid, &name, &ctyp, &notNull, &dflt, &pk); err == nil && name == "slot" {
			hasSlot = true
		}
	}
	_ = rows.Close()
	if hasSlot {
		return nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	stmts := []string{
		`CREATE TABLE IF NOT EXISTS sprout_daily_draws_v3 (
  day        TEXT NOT NULL,
  slot       INTEGER NOT NULL DEFAULT 1,
  variety    TEXT NOT NULL,
  is_pity    INTEGER NOT NULL DEFAULT 0,
  drawn_at   TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (day, slot)
)`,
		`INSERT OR IGNORE INTO sprout_daily_draws_v3(day, slot, variety, is_pity, drawn_at, updated_at)
SELECT day, 1, variety, is_pity, drawn_at, updated_at FROM sprout_daily_draws`,
		`DROP TABLE sprout_daily_draws`,
		`ALTER TABLE sprout_daily_draws_v3 RENAME TO sprout_daily_draws`,
	}
	for _, stmt := range stmts {
		if _, err := tx.Exec(stmt); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *SQLiteStore) loadSproutDrawsSQL() map[string][]apitypes.SproutDayDraw {
	out := make(map[string][]apitypes.SproutDayDraw)
	rows, err := s.rdb().Query(`SELECT day, slot, variety, is_pity, drawn_at, updated_at FROM sprout_daily_draws ORDER BY day ASC, slot ASC`)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var d apitypes.SproutDayDraw
		var pityInt int
		var updated string
		if err := rows.Scan(&d.Day, &d.Slot, &d.Variety, &pityInt, &d.DrawnAt, &updated); err != nil {
			continue
		}
		if d.Slot <= 0 {
			d.Slot = 1
		}
		d.IsPity = pityInt != 0
		if t, perr := time.Parse(time.RFC3339Nano, updated); perr == nil {
			d.UpdatedAt = t
		}
		out[d.Day] = append(out[d.Day], d)
	}
	return out
}

func (s *SQLiteStore) persistSproutDrawSQL(d apitypes.SproutDayDraw) error {
	if d.Slot <= 0 {
		d.Slot = 1
	}
	nowStr := time.Now().UTC().Format(time.RFC3339Nano)
	_, err := s.db.Exec(`
INSERT INTO sprout_daily_draws(day, slot, variety, is_pity, drawn_at, updated_at)
VALUES(?, ?, ?, ?, ?, ?)
ON CONFLICT(day, slot) DO UPDATE SET
  variety = excluded.variety,
  is_pity = excluded.is_pity,
  drawn_at = excluded.drawn_at,
  updated_at = excluded.updated_at`,
		d.Day, d.Slot, d.Variety, boolToInt(d.IsPity), d.DrawnAt, nowStr,
	)
	return err
}

func (s *SQLiteStore) loadSproutDailyRawSQL(tzOffsetMin int, sinceDay string) map[string]*sproutDayRaw {
	rawByDay := make(map[string]*sproutDayRaw)
	tzOff := time.Duration(clampTZOffsetMin(tzOffsetMin)) * time.Minute
	rdb := s.rdb()

	rows, err := rdb.Query(`
SELECT hour_utc, machine_id, agent,
       COALESCE(SUM(input_tokens), 0),
       COALESCE(SUM(output_tokens), 0),
       COALESCE(SUM(reasoning_tokens), 0),
       COALESCE(SUM(cache_write_tokens), 0),
       COALESCE(SUM(cache_hit_tokens), 0),
       COALESCE(SUM(event_count), 0)
FROM usage_hourly_rollups
GROUP BY hour_utc, machine_id, agent`)
	if err == nil {
		defer rows.Close()
		for rows.Next() {
			var (
				hourUTC, machineID, agent string
				inTok, outTok, reasonTok  int64
				cwTok, chTok, eventCount  int64
			)
			if err := rows.Scan(
				&hourUTC, &machineID, &agent,
				&inTok, &outTok, &reasonTok,
				&cwTok, &chTok, &eventCount,
			); err != nil {
				continue
			}
			t, perr := time.Parse("2006-01-02T15", hourUTC)
			if perr != nil {
				continue
			}
			local := t.UTC().Add(tzOff)
			dayKey := local.Format("2006-01-02")
			if sinceDay != "" && dayKey < sinceDay {
				continue
			}
			d := rawByDay[dayKey]
			if d == nil {
				d = newSproutDayRaw(dayKey)
				rawByDay[dayKey] = d
			}
			d.addHourBucket(local.Hour(), machineID, agent, inTok, outTok, reasonTok, cwTok, chTok, eventCount)
		}
	}

	srows, serr := rdb.Query(`
SELECT last_at, cwd, duration_sec, real_usage
FROM session_rollups
WHERE rollup_kind = 1 AND last_at != ''`)
	if serr == nil {
		defer srows.Close()
		for srows.Next() {
			var (
				lastAt, cwd       string
				durSec, realUsage int64
			)
			if err := srows.Scan(&lastAt, &cwd, &durSec, &realUsage); err != nil {
				continue
			}
			t, perr := time.Parse(time.RFC3339Nano, lastAt)
			if perr != nil {
				t, perr = time.Parse(time.RFC3339, lastAt)
				if perr != nil {
					continue
				}
			}
			dayKey := t.UTC().Add(tzOff).Format("2006-01-02")
			if sinceDay != "" && dayKey < sinceDay {
				continue
			}
			d := rawByDay[dayKey]
			if d == nil {
				d = newSproutDayRaw(dayKey)
				rawByDay[dayKey] = d
			}
			d.SessionCount++
			if durSec > d.LongestSessionSec {
				d.LongestSessionSec = durSec
			}
			if proj := shortPathBase(cwd); proj != "" {
				w := realUsage
				if w <= 0 {
					w = 1
				}
				d.ProjectUsage[proj] += w
			}
		}
	}

	return rawByDay
}

func (s *SQLiteStore) loadSproutClaimedQuestsSQL(day string) map[string]string {
	out := make(map[string]string)
	rows, err := s.rdb().Query(`SELECT quest_id, claimed_at FROM sprout_daily_quests WHERE day = ?`, day)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var qid, ts string
		if err := rows.Scan(&qid, &ts); err == nil {
			out[qid] = ts
		}
	}
	return out
}

func (s *SQLiteStore) persistSproutTicketBalanceSQL(balance int, pool string) error {
	if balance < 0 {
		balance = 0
	}
	nowStr := time.Now().UTC().Format(time.RFC3339Nano)
	cur := s.loadSproutProfileSQL()
	if strings.TrimSpace(pool) != "" && isValidSproutDrawPool(pool) {
		cur.DrawPool = normalizeSproutDrawPool(pool)
	}
	rawSlots := "[]"
	if len(cur.ShowcaseSlots) > 0 {
		if b, err := json.Marshal(cur.ShowcaseSlots); err == nil {
			rawSlots = string(b)
		}
	}
	_, err := s.db.Exec(`
INSERT INTO sprout_profile(id, equipped_pot, featured_badge, draw_pool, showcase_slots, ticket_balance, since_day, updated_at)
VALUES('default', ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  draw_pool = excluded.draw_pool,
  ticket_balance = excluded.ticket_balance,
  updated_at = excluded.updated_at`,
		cur.EquippedPot, cur.FeaturedBadge, normalizeSproutDrawPool(cur.DrawPool), rawSlots, balance, cur.SinceDay, nowStr,
	)
	return err
}

// SproutGarden 计算轻芽温室全貌（历史花圃、每日抽花与保底状态、品种图鉴、花盆装扮与里程碑徽章）。
func (s *SQLiteStore) SproutGarden(q apitypes.SproutGardenQuery) apitypes.SproutGardenResponse {
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, q.TZOffsetMin)
	profile := s.loadSproutProfileSQL()
	rawByDay := s.loadSproutDailyRawSQL(q.TZOffsetMin, profile.SinceDay)
	notes := s.loadSproutNotesSQL()
	draws := s.loadSproutDrawsSQL()
	claimed := s.loadSproutClaimedQuestsSQL(todayStr)
	ev := evaluateSproutGardenWithQuests(now, q, rawByDay, profile, notes, draws, claimed)
	for _, settled := range ev.AutoSettledDraws {
		_ = s.persistSproutDrawSQL(settled)
	}
	return ev.Garden
}

// DrawTodaySprout 兼容单抽入口（委托给 DrawSproutBatch(tz, 1, "")）。
func (s *SQLiteStore) DrawTodaySprout(tzOffsetMin int) (apitypes.SproutDrawResult, error) {
	return s.DrawSproutBatch(tzOffsetMin, 1, "")
}

// DrawSproutBatch 支持单抽（1）与五连抽（5），优先消耗今日免费成长抽次，不足部分消耗已攒花种券。
func (s *SQLiteStore) DrawSproutBatch(tzOffsetMin int, count int, pool string) (apitypes.SproutDrawResult, error) {
	if count <= 0 {
		count = 1
	}
	if count > 10 {
		return apitypes.SproutDrawResult{}, fmt.Errorf("%w: draw count %d exceeds max 10", ErrSproutInvalidInput, count)
	}
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	profile := s.loadSproutProfileSQL()
	activePool := normalizeSproutDrawPool(profile.DrawPool)
	if strings.TrimSpace(pool) != "" {
		if !isValidSproutDrawPool(pool) {
			return apitypes.SproutDrawResult{}, fmt.Errorf("%w: unknown draw_pool %q", ErrSproutInvalidInput, pool)
		}
		activePool = normalizeSproutDrawPool(pool)
		profile.DrawPool = activePool
	}

	rawByDay := s.loadSproutDailyRawSQL(tzOffsetMin, profile.SinceDay)
	notes := s.loadSproutNotesSQL()
	draws := s.loadSproutDrawsSQL()
	claimed := s.loadSproutClaimedQuestsSQL(todayStr)
	ev := evaluateSproutGardenWithQuests(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		profile,
		notes,
		draws,
		claimed,
	)
	for _, settled := range ev.AutoSettledDraws {
		if err := s.persistSproutDrawSQL(settled); err == nil {
			draws[settled.Day] = append(draws[settled.Day], settled)
		}
	}

	avail := ev.Garden.Lottery.AvailableDraws
	if avail < count {
		if count == 1 && ev.Garden.Lottery.TicketBalance == 0 {
			if ev.Garden.Lottery.TodayDrawsUsed >= apitypes.SproutMaxDailyDraws {
				return apitypes.SproutDrawResult{}, fmt.Errorf(
					"%w: today's daily draw limit (%d) has been reached and ticket balance is 0",
					ErrSproutInvalidInput,
					apitypes.SproutMaxDailyDraws,
				)
			}
			nextSlot := ev.Garden.Lottery.TodayDrawsUsed + 1
			needScore := sproutThresholdForSlot(nextSlot)
			return apitypes.SproutDrawResult{}, fmt.Errorf(
				"%w: today's growth score (%d) has not reached %d for draw #%d yet",
				ErrSproutInvalidInput,
				ev.TodayScore,
				needScore,
				nextSlot,
			)
		}
		return apitypes.SproutDrawResult{}, fmt.Errorf(
			"%w: need %d draws but only %d available",
			ErrSproutInvalidInput,
			count,
			avail,
		)
	}

	freeUsed := minInt(count, ev.Garden.Lottery.TodayDrawsRemaining)
	ticketsToSpend := count - freeUsed
	newBalance := profile.TicketBalance - ticketsToSpend
	if newBalance < 0 {
		newBalance = 0
	}

	pityCur := ev.PityBeforeNext
	unlockedCur := make(map[string]bool, len(ev.UnlockedBeforeNext))
	for k, v := range ev.UnlockedBeforeNext {
		unlockedCur[k] = v
	}
	recentCur := append([]string(nil), ev.RecentBeforeNext...)
	sameDayCur := append([]string(nil), ev.SameDayBeforeNext...)
	maxSlotToday := 0
	for _, d := range draws[todayStr] {
		if d.Slot > maxSlotToday {
			maxSlotToday = d.Slot
		}
	}

	batchItems := make([]apitypes.SproutDrawItem, 0, count)
	allCommonSoFar := true
	for i := 0; i < count; i++ {
		slot := maxSlotToday + i + 1
		seed := cryptoRandSeed()
		variety, isPity := drawSproutVarietyInPool(
			seed,
			pityCur,
			unlockedCur,
			recentCur,
			sameDayCur,
			ev.TodayAffinity,
			slot,
			activePool,
		)
		if count >= 5 && i == count-1 && allCommonSoFar && sproutVarietyRarityRank(variety) == 0 {
			variety = upgradeGuaranteedUncommonOrRare(seed, activePool)
		}
		if sproutVarietyRarityRank(variety) > 0 {
			allCommonSoFar = false
		}
		isNew := !unlockedCur[variety]
		unlockedCur[variety] = true
		if isLegendarySproutVariety(variety) {
			pityCur = 0
		} else {
			pityCur++
		}
		recentCur = append(recentCur, variety)
		if len(recentCur) > 2 {
			recentCur = recentCur[len(recentCur)-2:]
		}
		sameDayCur = append(sameDayCur, variety)

		newDraw := apitypes.SproutDayDraw{
			Day:       todayStr,
			Slot:      slot,
			Variety:   variety,
			IsPity:    isPity,
			DrawnAt:   now.Add(time.Duration(i) * time.Millisecond).Format(time.RFC3339),
			UpdatedAt: now,
		}
		if err := s.persistSproutDrawSQL(newDraw); err != nil {
			return apitypes.SproutDrawResult{}, err
		}
		draws[todayStr] = append(draws[todayStr], newDraw)
		batchItems = append(batchItems, apitypes.SproutDrawItem{
			Day:             todayStr,
			DrawSlot:        slot,
			BonusMultiplier: sproutDrawBonusMultiplier(slot),
			Variety:         variety,
			IsNewVariety:    isNew,
			IsPity:          isPity,
		})
	}

	profile.TicketBalance = newBalance
	if err := s.persistSproutTicketBalanceSQL(newBalance, activePool); err != nil {
		return apitypes.SproutDrawResult{}, err
	}

	finalEv := evaluateSproutGardenWithQuests(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		profile,
		notes,
		draws,
		claimed,
	)

	headline := batchItems[0]
	for _, it := range batchItems[1:] {
		if sproutVarietyRarityRank(it.Variety) > sproutVarietyRarityRank(headline.Variety) ||
			(it.IsPity && !headline.IsPity) {
			headline = it
		}
	}

	return apitypes.SproutDrawResult{
		Day:                todayStr,
		Count:              count,
		DrawSlot:           headline.DrawSlot,
		BonusMultiplier:    headline.BonusMultiplier,
		DrawsUsedToday:     finalEv.Garden.Lottery.TodayDrawsUsed,
		DrawsUnlockedToday: finalEv.Garden.Lottery.TodayDrawsUnlocked,
		MaxDrawsPerDay:     apitypes.SproutMaxDailyDraws,
		TicketBalance:      newBalance,
		Variety:            headline.Variety,
		IsNewVariety:       headline.IsNewVariety,
		IsPity:             headline.IsPity,
		PityCount:          finalEv.Garden.Lottery.PityCount,
		PityTarget:         finalEv.Garden.Lottery.PityTarget,
		Draws:              batchItems,
		Garden:             finalEv.Garden,
	}, nil
}

// ClaimSproutQuest 领取已达成的每日任务花种券并累加至持久券包。
func (s *SQLiteStore) ClaimSproutQuest(questID string, tzOffsetMin int) (apitypes.SproutClaimQuestResult, error) {
	qid := strings.TrimSpace(questID)
	if qid == "" {
		return apitypes.SproutClaimQuestResult{}, fmt.Errorf("%w: quest_id is required", ErrSproutInvalidInput)
	}
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	garden := s.SproutGarden(apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin})

	var target *apitypes.SproutDailyQuest
	for i := range garden.DailyQuests {
		if garden.DailyQuests[i].ID == qid {
			target = &garden.DailyQuests[i]
			break
		}
	}
	if target == nil {
		return apitypes.SproutClaimQuestResult{}, fmt.Errorf("%w: unknown quest_id %q", ErrSproutInvalidInput, qid)
	}
	if !target.Completed {
		return apitypes.SproutClaimQuestResult{}, fmt.Errorf("%w: quest %q is not completed yet", ErrSproutInvalidInput, qid)
	}
	if target.Claimed {
		return apitypes.SproutClaimQuestResult{}, fmt.Errorf("%w: quest %q has already been claimed today", ErrSproutInvalidInput, qid)
	}

	claimedAt := now.Format(time.RFC3339)
	if _, err := s.db.Exec(`
INSERT INTO sprout_daily_quests(day, quest_id, reward_tickets, claimed_at)
VALUES(?, ?, ?, ?)`, todayStr, qid, target.RewardTickets, claimedAt); err != nil {
		return apitypes.SproutClaimQuestResult{}, err
	}
	newBalance := garden.Profile.TicketBalance + target.RewardTickets
	if err := s.persistSproutTicketBalanceSQL(newBalance, ""); err != nil {
		return apitypes.SproutClaimQuestResult{}, err
	}
	updatedGarden := s.SproutGarden(apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin})
	return apitypes.SproutClaimQuestResult{
		QuestID:       qid,
		RewardTickets: target.RewardTickets,
		TicketBalance: newBalance,
		Garden:        updatedGarden,
	}, nil
}

// ResetSproutGarden 清空轻芽温室历史记录并将起算日设为今日（不影响任何历史用量与会话数据）。
func (s *SQLiteStore) ResetSproutGarden(tzOffsetMin int) (apitypes.SproutGardenResponse, error) {
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	if _, err := s.db.Exec(`DELETE FROM sprout_daily_notes; DELETE FROM sprout_daily_draws; DELETE FROM sprout_daily_quests;`); err != nil {
		return apitypes.SproutGardenResponse{}, err
	}
	_, err := s.db.Exec(`
INSERT INTO sprout_profile(id, equipped_pot, featured_badge, draw_pool, showcase_slots, ticket_balance, since_day, updated_at)
VALUES('default', 'terracotta', '', 'all', '[]', 0, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  equipped_pot = 'terracotta',
  featured_badge = '',
  draw_pool = 'all',
  showcase_slots = '[]',
  ticket_balance = 0,
  since_day = excluded.since_day,
  updated_at = excluded.updated_at`,
		todayStr, now.Format(time.RFC3339Nano),
	)
	if err != nil {
		return apitypes.SproutGardenResponse{}, err
	}
	return s.SproutGarden(apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin}), nil
}

// UpdateSproutProfile 校验并双端同步已装备花盆与展示徽章。
func (s *SQLiteStore) UpdateSproutProfile(req apitypes.SproutProfileUpdateRequest, tzOffsetMin int) (apitypes.SproutProfile, error) {
	garden := s.SproutGarden(apitypes.SproutGardenQuery{Days: 7, TZOffsetMin: tzOffsetMin})
	next := garden.Profile

	if req.EquippedPot != nil {
		potID := strings.TrimSpace(*req.EquippedPot)
		if !isKnownSproutPot(potID) {
			return apitypes.SproutProfile{}, fmt.Errorf("%w: unknown pot %q", ErrSproutInvalidInput, potID)
		}
		unlocked := false
		for _, p := range garden.Pots {
			if p.ID == potID && p.Unlocked {
				unlocked = true
				break
			}
		}
		if !unlocked {
			return apitypes.SproutProfile{}, fmt.Errorf("%w: pot %q is not unlocked yet", ErrSproutInvalidInput, potID)
		}
		next.EquippedPot = potID
	}

	if req.FeaturedBadge != nil {
		badgeID := strings.TrimSpace(*req.FeaturedBadge)
		if badgeID != "" {
			if !isKnownSproutBadge(badgeID) {
				return apitypes.SproutProfile{}, fmt.Errorf("%w: unknown badge %q", ErrSproutInvalidInput, badgeID)
			}
			unlocked := false
			for _, b := range garden.Badges {
				if b.ID == badgeID && b.Unlocked {
					unlocked = true
					break
				}
			}
			if !unlocked {
				return apitypes.SproutProfile{}, fmt.Errorf("%w: badge %q is not unlocked yet", ErrSproutInvalidInput, badgeID)
			}
		}
		next.FeaturedBadge = badgeID
	}

	if req.DrawPool != nil {
		pool := strings.TrimSpace(strings.ToLower(*req.DrawPool))
		if !isValidSproutDrawPool(pool) {
			return apitypes.SproutProfile{}, fmt.Errorf("%w: unknown draw_pool %q", ErrSproutInvalidInput, *req.DrawPool)
		}
		next.DrawPool = pool
	}
	next.DrawPool = normalizeSproutDrawPool(next.DrawPool)

	if req.ShowcaseSlots != nil {
		validated, err := validateAndNormalizeShowcaseSlots(*req.ShowcaseSlots, garden.Pots, next.SinceDay)
		if err != nil {
			return apitypes.SproutProfile{}, err
		}
		next.ShowcaseSlots = validated
	}

	rawSlotsJSON := "[]"
	if len(next.ShowcaseSlots) > 0 {
		if b, merr := json.Marshal(next.ShowcaseSlots); merr == nil {
			rawSlotsJSON = string(b)
		}
	}

	now := time.Now().UTC()
	next.UpdatedAt = now
	_, err := s.db.Exec(`
INSERT INTO sprout_profile(id, equipped_pot, featured_badge, draw_pool, showcase_slots, ticket_balance, since_day, updated_at)
VALUES('default', ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  equipped_pot = excluded.equipped_pot,
  featured_badge = excluded.featured_badge,
  draw_pool = excluded.draw_pool,
  showcase_slots = excluded.showcase_slots,
  since_day = excluded.since_day,
  updated_at = excluded.updated_at`,
		next.EquippedPot, next.FeaturedBadge, next.DrawPool, rawSlotsJSON, next.TicketBalance, next.SinceDay, now.Format(time.RFC3339Nano),
	)
	if err != nil {
		return apitypes.SproutProfile{}, err
	}
	return next, nil
}

// UpsertSproutDayNote 保存指定日期的开发手记、收录标记或花架置顶状态。
func (s *SQLiteStore) UpsertSproutDayNote(day string, req apitypes.SproutDayNoteUpdateRequest) (apitypes.SproutDayNote, error) {
	normDay, err := normalizeSproutDay(day)
	if err != nil {
		return apitypes.SproutDayNote{}, err
	}

	cur := apitypes.SproutDayNote{Day: normDay}
	var pinnedInt int
	var updated string
	scanErr := s.db.QueryRow(`
SELECT note, harvested_at, pinned, updated_at
FROM sprout_daily_notes WHERE day = ?`, normDay).Scan(&cur.Note, &cur.HarvestedAt, &pinnedInt, &updated)
	if scanErr != nil && scanErr != sql.ErrNoRows {
		return apitypes.SproutDayNote{}, scanErr
	}
	cur.Pinned = pinnedInt != 0

	if req.Note != nil {
		cur.Note = normalizeSproutNote(*req.Note)
	}
	if req.Pinned != nil {
		cur.Pinned = *req.Pinned
	}
	now := time.Now().UTC()
	if req.Harvest != nil && *req.Harvest && cur.HarvestedAt == "" {
		cur.HarvestedAt = now.Format(time.RFC3339)
	}
	cur.UpdatedAt = now

	_, err = s.db.Exec(`
INSERT INTO sprout_daily_notes(day, note, harvested_at, pinned, updated_at)
VALUES(?, ?, ?, ?, ?)
ON CONFLICT(day) DO UPDATE SET
  note = excluded.note,
  harvested_at = excluded.harvested_at,
  pinned = excluded.pinned,
  updated_at = excluded.updated_at`,
		cur.Day, cur.Note, cur.HarvestedAt, boolToInt(cur.Pinned), now.Format(time.RFC3339Nano),
	)
	if err != nil {
		return apitypes.SproutDayNote{}, err
	}
	return cur, nil
}
