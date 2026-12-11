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
	p := apitypes.SproutProfile{EquippedPot: "terracotta"}
	var updated, rawSlots string
	err := s.rdb().QueryRow(`
SELECT equipped_pot, featured_badge, showcase_slots, since_day, updated_at
FROM sprout_profile WHERE id = 'default'`).Scan(&p.EquippedPot, &p.FeaturedBadge, &rawSlots, &p.SinceDay, &updated)
	if err != nil {
		return p
	}
	if t, perr := time.Parse(time.RFC3339Nano, updated); perr == nil {
		p.UpdatedAt = t
	}
	if strings.TrimSpace(p.EquippedPot) == "" {
		p.EquippedPot = "terracotta"
	}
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

// SproutGarden 计算轻芽温室全貌（历史花圃、每日抽花与保底状态、品种图鉴、花盆装扮与里程碑徽章）。
func (s *SQLiteStore) SproutGarden(q apitypes.SproutGardenQuery) apitypes.SproutGardenResponse {
	profile := s.loadSproutProfileSQL()
	rawByDay := s.loadSproutDailyRawSQL(q.TZOffsetMin, profile.SinceDay)
	notes := s.loadSproutNotesSQL()
	draws := s.loadSproutDrawsSQL()
	ev := evaluateSproutGarden(time.Now().UTC(), q, rawByDay, profile, notes, draws)
	return ev.Garden
}

// DrawTodaySprout 在当日成长分达到下一档（150 / 500 / 1200，每日最多 3 抽）后执行一次抽花并落库。
func (s *SQLiteStore) DrawTodaySprout(tzOffsetMin int) (apitypes.SproutDrawResult, error) {
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	profile := s.loadSproutProfileSQL()
	rawByDay := s.loadSproutDailyRawSQL(tzOffsetMin, profile.SinceDay)
	notes := s.loadSproutNotesSQL()
	draws := s.loadSproutDrawsSQL()

	ev := evaluateSproutGarden(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		profile,
		notes,
		draws,
	)
	for _, settled := range ev.AutoSettledDraws {
		if err := s.persistSproutDrawSQL(settled); err == nil {
			draws[settled.Day] = append(draws[settled.Day], settled)
		}
	}

	if ev.Garden.Lottery.TodayDrawsRemaining <= 0 {
		if ev.Garden.Lottery.TodayDrawsUsed >= apitypes.SproutMaxDailyDraws {
			return apitypes.SproutDrawResult{}, fmt.Errorf(
				"%w: today's daily draw limit (%d) has been reached",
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

	nextSlot := ev.Garden.Lottery.TodayDrawsUsed + 1
	variety, isPity := drawSproutVariety(
		cryptoRandSeed(),
		ev.PityBeforeNext,
		ev.UnlockedBeforeNext,
		ev.RecentBeforeNext,
		ev.SameDayBeforeNext,
		ev.TodayAffinity,
		nextSlot,
	)
	isNew := !ev.UnlockedBeforeNext[variety]
	newDraw := apitypes.SproutDayDraw{
		Day:       todayStr,
		Slot:      nextSlot,
		Variety:   variety,
		IsPity:    isPity,
		DrawnAt:   now.Format(time.RFC3339),
		UpdatedAt: now,
	}
	if err := s.persistSproutDrawSQL(newDraw); err != nil {
		return apitypes.SproutDrawResult{}, err
	}
	draws[todayStr] = append(draws[todayStr], newDraw)

	finalEv := evaluateSproutGarden(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		profile,
		notes,
		draws,
	)
	return apitypes.SproutDrawResult{
		Day:                todayStr,
		DrawSlot:           nextSlot,
		BonusMultiplier:    sproutDrawBonusMultiplier(nextSlot),
		DrawsUsedToday:     finalEv.Garden.Lottery.TodayDrawsUsed,
		DrawsUnlockedToday: finalEv.Garden.Lottery.TodayDrawsUnlocked,
		MaxDrawsPerDay:     apitypes.SproutMaxDailyDraws,
		Variety:            variety,
		IsNewVariety:       isNew,
		IsPity:             isPity,
		PityCount:          finalEv.Garden.Lottery.PityCount,
		PityTarget:         finalEv.Garden.Lottery.PityTarget,
		Garden:             finalEv.Garden,
	}, nil
}

// ResetSproutGarden 清空轻芽温室历史记录并将起算日设为今日（不影响任何历史用量与会话数据）。
func (s *SQLiteStore) ResetSproutGarden(tzOffsetMin int) (apitypes.SproutGardenResponse, error) {
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	if _, err := s.db.Exec(`DELETE FROM sprout_daily_notes; DELETE FROM sprout_daily_draws;`); err != nil {
		return apitypes.SproutGardenResponse{}, err
	}
	_, err := s.db.Exec(`
INSERT INTO sprout_profile(id, equipped_pot, featured_badge, showcase_slots, since_day, updated_at)
VALUES('default', 'terracotta', '', '[]', ?, ?)
ON CONFLICT(id) DO UPDATE SET
  equipped_pot = 'terracotta',
  featured_badge = '',
  showcase_slots = '[]',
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
INSERT INTO sprout_profile(id, equipped_pot, featured_badge, showcase_slots, since_day, updated_at)
VALUES('default', ?, ?, ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  equipped_pot = excluded.equipped_pot,
  featured_badge = excluded.featured_badge,
  showcase_slots = excluded.showcase_slots,
  since_day = excluded.since_day,
  updated_at = excluded.updated_at`,
		next.EquippedPot, next.FeaturedBadge, rawSlotsJSON, next.SinceDay, now.Format(time.RFC3339Nano),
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
