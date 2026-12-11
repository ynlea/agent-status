package store

import (
	"fmt"
	"strings"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

func (m *Memory) loadSproutDailyRawLocked(tzOffsetMin int, sinceDay string) map[string]*sproutDayRaw {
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
		if sinceDay != "" && dayKey < sinceDay {
			continue
		}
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

	rawByDay := m.loadSproutDailyRawLocked(q.TZOffsetMin, m.sproutProfile.SinceDay)
	notesCopy := make(map[string]apitypes.SproutDayNote, len(m.sproutNotes))
	for k, v := range m.sproutNotes {
		notesCopy[k] = v
	}
	drawsCopy := make(map[string][]apitypes.SproutDayDraw, len(m.sproutDraws))
	for k, v := range m.sproutDraws {
		drawsCopy[k] = append([]apitypes.SproutDayDraw(nil), v...)
	}
	return evaluateSproutGarden(time.Now().UTC(), q, rawByDay, m.sproutProfile, notesCopy, drawsCopy).Garden
}

// DrawTodaySprout 在内存中执行当日抽花（每日最多 3 抽与 15 抽保底）。
func (m *Memory) DrawTodaySprout(tzOffsetMin int) (apitypes.SproutDrawResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	rawByDay := m.loadSproutDailyRawLocked(tzOffsetMin, m.sproutProfile.SinceDay)
	ev := evaluateSproutGarden(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		m.sproutProfile,
		m.sproutNotes,
		m.sproutDraws,
	)
	for _, settled := range ev.AutoSettledDraws {
		m.sproutDraws[settled.Day] = append(m.sproutDraws[settled.Day], settled)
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
	m.sproutDraws[todayStr] = append(m.sproutDraws[todayStr], apitypes.SproutDayDraw{
		Day:       todayStr,
		Slot:      nextSlot,
		Variety:   variety,
		IsPity:    isPity,
		DrawnAt:   now.Format(time.RFC3339),
		UpdatedAt: now,
	})
	finalEv := evaluateSproutGarden(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		m.sproutProfile,
		m.sproutNotes,
		m.sproutDraws,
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

// ResetSproutGarden 清空内存中的温室记录并将起算日设为今日（保留历史用量事件）。
func (m *Memory) ResetSproutGarden(tzOffsetMin int) (apitypes.SproutGardenResponse, error) {
	m.mu.Lock()
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	m.sproutNotes = make(map[string]apitypes.SproutDayNote)
	m.sproutDraws = make(map[string][]apitypes.SproutDayDraw)
	m.sproutProfile = apitypes.SproutProfile{
		EquippedPot: "terracotta",
		SinceDay:    todayStr,
		UpdatedAt:   now,
	}
	m.mu.Unlock()
	return m.SproutGarden(apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin}), nil
}

// UpdateSproutProfile 校验并更新内存中的轻芽装扮配置。
func (m *Memory) UpdateSproutProfile(req apitypes.SproutProfileUpdateRequest, tzOffsetMin int) (apitypes.SproutProfile, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	rawByDay := m.loadSproutDailyRawLocked(tzOffsetMin, m.sproutProfile.SinceDay)
	garden := evaluateSproutGarden(
		time.Now().UTC(),
		apitypes.SproutGardenQuery{Days: 7, TZOffsetMin: tzOffsetMin},
		rawByDay,
		m.sproutProfile,
		m.sproutNotes,
		m.sproutDraws,
	).Garden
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

	next.UpdatedAt = time.Now().UTC()
	m.sproutProfile = next
	return next, nil
}

// UpsertSproutDayNote 保存指定日期的轻芽开发手记、收录时间与花架置顶状态。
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
	if req.Pinned != nil {
		cur.Pinned = *req.Pinned
	}
	now := time.Now().UTC()
	if req.Harvest != nil && *req.Harvest && cur.HarvestedAt == "" {
		cur.HarvestedAt = now.Format(time.RFC3339)
	}
	cur.UpdatedAt = now
	m.sproutNotes[normDay] = cur
	return cur, nil
}
