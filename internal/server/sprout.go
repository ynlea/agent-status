package server

import (
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/ynlea/agent-status/internal/store"
	"github.com/ynlea/agent-status/pkg/apitypes"
)

func (s *Server) handleSproutGarden(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	qv := r.URL.Query()
	q := apitypes.SproutGardenQuery{Days: 90}
	if raw := strings.TrimSpace(qv.Get("days")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 || n > 365 {
			writeErr(w, http.StatusBadRequest, "invalid_query", "days must be between 1 and 365")
			return
		}
		q.Days = n
	}
	if raw := strings.TrimSpace(qv.Get("tz_offset_min")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid tz_offset_min")
			return
		}
		q.TZOffsetMin = n
	}
	writeJSON(w, http.StatusOK, s.Store.SproutGarden(q))
}

func (s *Server) handleSproutDraw(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	tzOffsetMin := 0
	if raw := strings.TrimSpace(r.URL.Query().Get("tz_offset_min")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid tz_offset_min")
			return
		}
		tzOffsetMin = n
	}
	res, err := s.Store.DrawTodaySprout(tzOffsetMin)
	if err != nil {
		if errors.Is(err, store.ErrSproutInvalidInput) {
			writeErr(w, http.StatusBadRequest, "cannot_draw_sprout", err.Error())
			return
		}
		s.log().Error("抽取今日轻芽花朵失败", "err", err)
		writeErr(w, http.StatusInternalServerError, "store_error", "failed to draw sprout")
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleSproutReset(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	tzOffsetMin := 0
	if raw := strings.TrimSpace(r.URL.Query().Get("tz_offset_min")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid tz_offset_min")
			return
		}
		tzOffsetMin = n
	}
	garden, err := s.Store.ResetSproutGarden(tzOffsetMin)
	if err != nil {
		s.log().Error("重置轻芽温室记录失败", "err", err)
		writeErr(w, http.StatusInternalServerError, "store_error", "failed to reset sprout garden")
		return
	}
	writeJSON(w, http.StatusOK, garden)
}

func (s *Server) handleSproutProfile(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPut && r.Method != http.MethodPatch {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "PUT required")
		return
	}
	tzOffsetMin := 0
	if raw := strings.TrimSpace(r.URL.Query().Get("tz_offset_min")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			writeErr(w, http.StatusBadRequest, "invalid_query", "invalid tz_offset_min")
			return
		}
		tzOffsetMin = n
	}
	var req apitypes.SproutProfileUpdateRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	profile, err := s.Store.UpdateSproutProfile(req, tzOffsetMin)
	if err != nil {
		if errors.Is(err, store.ErrSproutInvalidInput) {
			writeErr(w, http.StatusBadRequest, "invalid_sprout_profile", err.Error())
			return
		}
		s.log().Error("保存轻芽装扮失败", "err", err)
		writeErr(w, http.StatusInternalServerError, "store_error", "failed to save sprout profile")
		return
	}
	writeJSON(w, http.StatusOK, profile)
}

func (s *Server) handleSproutDayNote(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPut && r.Method != http.MethodPatch {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "PUT required")
		return
	}
	day := strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/sprout/notes/"), "/")
	if day == "" || strings.Contains(day, "/") {
		writeErr(w, http.StatusBadRequest, "invalid_day", "day path segment required (YYYY-MM-DD)")
		return
	}
	var req apitypes.SproutDayNoteUpdateRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_json", "invalid JSON body")
		return
	}
	saved, err := s.Store.UpsertSproutDayNote(day, req)
	if err != nil {
		if errors.Is(err, store.ErrSproutInvalidInput) {
			writeErr(w, http.StatusBadRequest, "invalid_day_note", err.Error())
			return
		}
		s.log().Error("保存轻芽手记失败", "day", day, "err", err)
		writeErr(w, http.StatusInternalServerError, "store_error", "failed to save sprout note")
		return
	}
	writeJSON(w, http.StatusOK, saved)
}
