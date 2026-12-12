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

	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, q.TZOffsetMin)
	rawByDay := m.loadSproutDailyRawLocked(q.TZOffsetMin, m.sproutProfile.SinceDay)
	notesCopy := make(map[string]apitypes.SproutDayNote, len(m.sproutNotes))
	for k, v := range m.sproutNotes {
		notesCopy[k] = v
	}
	drawsCopy := make(map[string][]apitypes.SproutDayDraw, len(m.sproutDraws))
	for k, v := range m.sproutDraws {
		drawsCopy[k] = append([]apitypes.SproutDayDraw(nil), v...)
	}
	claimedCopy := make(map[string]string)
	if dayMap := m.sproutClaimedQuests[todayStr]; dayMap != nil {
		for k, v := range dayMap {
			claimedCopy[k] = v
		}
	}
	return evaluateSproutGardenWithQuests(now, q, rawByDay, m.sproutProfile, notesCopy, drawsCopy, claimedCopy).Garden
}

// DrawTodaySprout 兼容单抽入口（委托给 DrawSproutBatch）。
func (m *Memory) DrawTodaySprout(tzOffsetMin int) (apitypes.SproutDrawResult, error) {
	return m.DrawSproutBatch(tzOffsetMin, 1, "")
}

// DrawSproutBatch 在内存中支持单抽与五连抽，支持每日成长免费抽次 + 持久花种券。
func (m *Memory) DrawSproutBatch(tzOffsetMin int, count int, pool string) (apitypes.SproutDrawResult, error) {
	if count <= 0 {
		count = 1
	}
	if count > 10 {
		return apitypes.SproutDrawResult{}, fmt.Errorf("%w: draw count %d exceeds max 10", ErrSproutInvalidInput, count)
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	activePool := normalizeSproutDrawPool(m.sproutProfile.DrawPool)
	if strings.TrimSpace(pool) != "" {
		if !isValidSproutDrawPool(pool) {
			return apitypes.SproutDrawResult{}, fmt.Errorf("%w: unknown draw_pool %q", ErrSproutInvalidInput, pool)
		}
		activePool = normalizeSproutDrawPool(pool)
		m.sproutProfile.DrawPool = activePool
	}
	rawByDay := m.loadSproutDailyRawLocked(tzOffsetMin, m.sproutProfile.SinceDay)
	claimedToday := m.sproutClaimedQuests[todayStr]
	ev := evaluateSproutGardenWithQuests(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		m.sproutProfile,
		m.sproutNotes,
		m.sproutDraws,
		claimedToday,
	)
	for _, settled := range ev.AutoSettledDraws {
		m.sproutDraws[settled.Day] = append(m.sproutDraws[settled.Day], settled)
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
	newBalance := m.sproutProfile.TicketBalance - ticketsToSpend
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
	for _, d := range m.sproutDraws[todayStr] {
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

		m.sproutDraws[todayStr] = append(m.sproutDraws[todayStr], apitypes.SproutDayDraw{
			Day:       todayStr,
			Slot:      slot,
			Variety:   variety,
			IsPity:    isPity,
			DrawnAt:   now.Add(time.Duration(i) * time.Millisecond).Format(time.RFC3339),
			UpdatedAt: now,
		})
		batchItems = append(batchItems, apitypes.SproutDrawItem{
			Day:             todayStr,
			DrawSlot:        slot,
			BonusMultiplier: sproutDrawBonusMultiplier(slot),
			Variety:         variety,
			IsNewVariety:    isNew,
			IsPity:          isPity,
		})
	}
	m.sproutProfile.TicketBalance = newBalance
	m.sproutProfile.UpdatedAt = now

	finalEv := evaluateSproutGardenWithQuests(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		m.sproutProfile,
		m.sproutNotes,
		m.sproutDraws,
		claimedToday,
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

// ClaimSproutQuest 在内存中领取每日任务花种券。
func (m *Memory) ClaimSproutQuest(questID string, tzOffsetMin int) (apitypes.SproutClaimQuestResult, error) {
	qid := strings.TrimSpace(questID)
	if qid == "" {
		return apitypes.SproutClaimQuestResult{}, fmt.Errorf("%w: quest_id is required", ErrSproutInvalidInput)
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	rawByDay := m.loadSproutDailyRawLocked(tzOffsetMin, m.sproutProfile.SinceDay)
	if m.sproutClaimedQuests == nil {
		m.sproutClaimedQuests = make(map[string]map[string]string)
	}
	claimedToday := m.sproutClaimedQuests[todayStr]
	ev := evaluateSproutGardenWithQuests(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		m.sproutProfile,
		m.sproutNotes,
		m.sproutDraws,
		claimedToday,
	)
	var target *apitypes.SproutDailyQuest
	for i := range ev.Garden.DailyQuests {
		if ev.Garden.DailyQuests[i].ID == qid {
			target = &ev.Garden.DailyQuests[i]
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
	if m.sproutClaimedQuests[todayStr] == nil {
		m.sproutClaimedQuests[todayStr] = make(map[string]string)
	}
	m.sproutClaimedQuests[todayStr][qid] = now.Format(time.RFC3339)
	m.sproutProfile.TicketBalance += target.RewardTickets
	m.sproutProfile.UpdatedAt = now
	finalEv := evaluateSproutGardenWithQuests(
		now,
		apitypes.SproutGardenQuery{Days: 90, TZOffsetMin: tzOffsetMin},
		rawByDay,
		m.sproutProfile,
		m.sproutNotes,
		m.sproutDraws,
		m.sproutClaimedQuests[todayStr],
	)
	return apitypes.SproutClaimQuestResult{
		QuestID:       qid,
		RewardTickets: target.RewardTickets,
		TicketBalance: m.sproutProfile.TicketBalance,
		Garden:        finalEv.Garden,
	}, nil
}

// ResetSproutGarden 清空内存中的温室记录并将起算日设为今日（保留历史用量事件）。
func (m *Memory) ResetSproutGarden(tzOffsetMin int) (apitypes.SproutGardenResponse, error) {
	m.mu.Lock()
	now := time.Now().UTC()
	todayStr, _ := localTodayStr(now, tzOffsetMin)
	m.sproutNotes = make(map[string]apitypes.SproutDayNote)
	m.sproutDraws = make(map[string][]apitypes.SproutDayDraw)
	m.sproutClaimedQuests = make(map[string]map[string]string)
	m.sproutProfile = apitypes.SproutProfile{
		EquippedPot:   "terracotta",
		DrawPool:      apitypes.SproutPoolAll,
		TicketBalance: 0,
		SinceDay:      todayStr,
		UpdatedAt:     now,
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
