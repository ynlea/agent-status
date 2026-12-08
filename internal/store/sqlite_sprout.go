package store

import (
	"database/sql"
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
  updated_at     TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS sprout_daily_notes (
  day          TEXT PRIMARY KEY,
  note         TEXT NOT NULL DEFAULT '',
  harvested_at TEXT NOT NULL DEFAULT '',
  updated_at   TEXT NOT NULL
);
`)
	return err
}

func (s *SQLiteStore) loadSproutProfileSQL() apitypes.SproutProfile {
	p := apitypes.SproutProfile{EquippedPot: "terracotta"}
	var updated string
	err := s.rdb().QueryRow(`
SELECT equipped_pot, featured_badge, updated_at
FROM sprout_profile WHERE id = 'default'`).Scan(&p.EquippedPot, &p.FeaturedBadge, &updated)
	if err != nil {
		return p
	}
	if t, perr := time.Parse(time.RFC3339Nano, updated); perr == nil {
		p.UpdatedAt = t
	}
	if strings.TrimSpace(p.EquippedPot) == "" {
		p.EquippedPot = "terracotta"
	}
	return p
}

func (s *SQLiteStore) loadSproutNotesSQL() map[string]apitypes.SproutDayNote {
	out := make(map[string]apitypes.SproutDayNote)
	rows, err := s.rdb().Query(`SELECT day, note, harvested_at, updated_at FROM sprout_daily_notes`)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var n apitypes.SproutDayNote
		var updated string
		if err := rows.Scan(&n.Day, &n.Note, &n.HarvestedAt, &updated); err != nil {
			continue
		}
		if t, perr := time.Parse(time.RFC3339Nano, updated); perr == nil {
			n.UpdatedAt = t
		}
		out[n.Day] = n
	}
	return out
}

func (s *SQLiteStore) loadSproutDailyRawSQL(tzOffsetMin int) map[string]*sproutDayRaw {
	rawByDay := make(map[string]*sproutDayRaw)
	tzOff := time.Duration(clampTZOffsetMin(tzOffsetMin)) * time.Minute
	rdb := s.rdb()

	// 1. 按小时预聚合表读取全部历史用量，按客户端本地时区归并到自然日与时段。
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
				hourUTC, machineID, agent         string
				inTok, outTok, reasonTok          int64
				cwTok, chTok, eventCount          int64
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
			d := rawByDay[dayKey]
			if d == nil {
				d = newSproutDayRaw(dayKey)
				rawByDay[dayKey] = d
			}
			d.addHourBucket(local.Hour(), machineID, agent, inTok, outTok, reasonTok, cwTok, chTok, eventCount)
		}
	}

	// 2. 从主会话物化汇总表（rollup_kind=1）补充当日根会话数、最长会话时长与主力项目名。
	srows, serr := rdb.Query(`
SELECT last_at, cwd, duration_sec, real_usage
FROM session_rollups
WHERE rollup_kind = 1 AND last_at != ''`)
	if serr == nil {
		defer srows.Close()
		for srows.Next() {
			var (
				lastAt, cwd        string
				durSec, realUsage  int64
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

// SproutGarden 计算轻芽温室全貌（历史花圃、品种图鉴、花盆装扮与里程碑徽章）。
func (s *SQLiteStore) SproutGarden(q apitypes.SproutGardenQuery) apitypes.SproutGardenResponse {
	rawByDay := s.loadSproutDailyRawSQL(q.TZOffsetMin)
	profile := s.loadSproutProfileSQL()
	notes := s.loadSproutNotesSQL()
	return buildSproutGarden(time.Now().UTC(), q, rawByDay, profile, notes)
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

	now := time.Now().UTC()
	next.UpdatedAt = now
	_, err := s.db.Exec(`
INSERT INTO sprout_profile(id, equipped_pot, featured_badge, updated_at)
VALUES('default', ?, ?, ?)
ON CONFLICT(id) DO UPDATE SET
  equipped_pot = excluded.equipped_pot,
  featured_badge = excluded.featured_badge,
  updated_at = excluded.updated_at`,
		next.EquippedPot, next.FeaturedBadge, now.Format(time.RFC3339Nano),
	)
	if err != nil {
		return apitypes.SproutProfile{}, err
	}
	return next, nil
}

// UpsertSproutDayNote 保存指定日期的开发手记或采撷标记。
func (s *SQLiteStore) UpsertSproutDayNote(day string, req apitypes.SproutDayNoteUpdateRequest) (apitypes.SproutDayNote, error) {
	normDay, err := normalizeSproutDay(day)
	if err != nil {
		return apitypes.SproutDayNote{}, err
	}

	cur := apitypes.SproutDayNote{Day: normDay}
	var updated string
	scanErr := s.db.QueryRow(`
SELECT note, harvested_at, updated_at
FROM sprout_daily_notes WHERE day = ?`, normDay).Scan(&cur.Note, &cur.HarvestedAt, &updated)
	if scanErr != nil && scanErr != sql.ErrNoRows {
		return apitypes.SproutDayNote{}, scanErr
	}

	if req.Note != nil {
		cur.Note = normalizeSproutNote(*req.Note)
	}
	now := time.Now().UTC()
	if req.Harvest != nil && *req.Harvest && cur.HarvestedAt == "" {
		cur.HarvestedAt = now.Format(time.RFC3339)
	}
	cur.UpdatedAt = now

	_, err = s.db.Exec(`
INSERT INTO sprout_daily_notes(day, note, harvested_at, updated_at)
VALUES(?, ?, ?, ?)
ON CONFLICT(day) DO UPDATE SET
  note = excluded.note,
  harvested_at = excluded.harvested_at,
  updated_at = excluded.updated_at`,
		cur.Day, cur.Note, cur.HarvestedAt, now.Format(time.RFC3339Nano),
	)
	if err != nil {
		return apitypes.SproutDayNote{}, err
	}
	return cur, nil
}
