package store

import (
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func (m *Memory) loadSproutDailyRawLocked(tzOffsetMin int) map[string]*sproutDayRaw {
	rawByDay := make(map[string]*sproutDayRaw)
	tzOff := time.Duration(clampTZOffsetMin(tzOffsetMin)) * time.Minute

	type sessKeyDay struct {
		day       string
		machineID string
		agent     string
		rootSID   string
	}
	type sessSpan struct {
		firstAt time.Time
		lastAt  time.Time
		cwd     string
		usage   int64
	}
	sessSpans := make(map[sessKeyDay]*sessSpan)

	for _, e := range m.usage {
		local := e.OccurredAt.UTC().Add(tzOff)
		dayKey := local.Format("2006-01-02")
		d := rawByDay[dayKey]
		if d == nil {
			d = newSproutDayRaw(dayKey)
			rawByDay[dayKey] = d
		}
		d.addHourBucket(
			local.Hour(),
			e.MachineID,
			e.Agent,
			e.InputTokens,
			e.OutputTokens,
			e.ReasoningTokens,
			e.CacheWriteTokens,
			e.CacheHitTokens,
			1,
		)

		rootSID := e.ParentSessionID
		if rootSID == "" {
			rootSID = e.SessionID
		}
		if rootSID != "" {
			sk := sessKeyDay{day: dayKey, machineID: e.MachineID, agent: e.Agent, rootSID: rootSID}
			sp := sessSpans[sk]
			if sp == nil {
				sp = &sessSpan{firstAt: e.OccurredAt, lastAt: e.OccurredAt}
				sessSpans[sk] = sp
			}
			if e.OccurredAt.Before(sp.firstAt) {
				sp.firstAt = e.OccurredAt
			}
			if e.OccurredAt.After(sp.lastAt) {
				sp.lastAt = e.OccurredAt
			}
			if sp.cwd == "" && e.Cwd != "" {
				sp.cwd = e.Cwd
			}
			evM := metricsFromParts(e.InputTokens, e.OutputTokens, e.ReasoningTokens, e.CacheWriteTokens, e.CacheHitTokens, 1)
			sp.usage += evM.RealUsage
		}
	}

	for sk, sp := range sessSpans {
		d := rawByDay[sk.day]
		if d == nil {
			continue
		}
		d.SessionCount++
		dur := int64(sp.lastAt.Sub(sp.firstAt).Seconds())
		if dur > d.LongestSessionSec {
			d.LongestSessionSec = dur
		}
		if proj := shortPathBase(sp.cwd); proj != "" {
			w := sp.usage
			if w <= 0 {
				w = 1
			}
			d.ProjectUsage[proj] += w
		}
	}
	return rawByDay
}

// SproutGarden 计算内存存储模式下的轻芽温室快照。
func (m *Memory) SproutGarden(q apitypes.SproutGardenQuery) apitypes.SproutGardenResponse {
	m.mu.RLock()
	defer m.mu.RUnlock()

	rawByDay := m.loadSproutDailyRawLocked(q.TZOffsetMin)
	notesCopy := make(map[string]apitypes.SproutDayNote, len(m.sproutNotes))
	for k, v := range m.sproutNotes {
		notesCopy[k] = v
	}
	return buildSproutGarden(time.Now().UTC(), q, rawByDay, m.sproutProfile, notesCopy)
}

// UpdateSproutProfile 校验并更新内存中的轻芽装扮配置。
func (m *Memory) UpdateSproutProfile(req apitypes.SproutProfileUpdateRequest, tzOffsetMin int) (apitypes.SproutProfile, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	rawByDay := m.loadSproutDailyRawLocked(tzOffsetMin)
	garden := buildSproutGarden(time.Now().UTC(), apitypes.SproutGardenQuery{Days: 7, TZOffsetMin: tzOffsetMin}, rawByDay, m.sproutProfile, m.sproutNotes)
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

	next.UpdatedAt = time.Now().UTC()
	m.sproutProfile = next
	return next, nil
}

// UpsertSproutDayNote 保存指定日期的轻芽开发手记与采撷时间。
func (m *Memory) UpsertSproutDayNote(day string, req apitypes.SproutDayNoteUpdateRequest) (apitypes.SproutDayNote, error) {
	normDay, err := normalizeSproutDay(day)
	if err != nil {
		return apitypes.SproutDayNote{}, err
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	cur := m.sproutNotes[normDay]
	cur.Day = normDay
	if req.Note != nil {
		cur.Note = normalizeSproutNote(*req.Note)
	}
	now := time.Now().UTC()
	if req.Harvest != nil && *req.Harvest && cur.HarvestedAt == "" {
		cur.HarvestedAt = now.Format(time.RFC3339)
	}
	cur.UpdatedAt = now
	m.sproutNotes[normDay] = cur
	return cur, nil
}
