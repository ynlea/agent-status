package server

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ynlea/agent-status/pkg/apitypes"
)

const (
	skillDiscoveryTimeout         = 8 * time.Second
	skillDiscoveryMaxResponseSize = 2 << 20 // 2 MiB
	skillDiscoveryDefaultLimit    = 20
	skillDiscoveryMaxLimit        = 50
)

var (
	skillsShSearchBaseURL = "https://skills.sh/api/search"
	clawHubSearchBaseURL  = "https://clawhub.ai/api/v1/search"
	skillDiscoveryClient  = &http.Client{Timeout: skillDiscoveryTimeout}
)

func resolveSkillsShSearchURL() string {
	if v := strings.TrimSpace(os.Getenv("AGENT_STATUS_SKILLS_SH_SEARCH_URL")); v != "" {
		return v
	}
	return skillsShSearchBaseURL
}

func resolveClawHubSearchURL() string {
	if v := strings.TrimSpace(os.Getenv("AGENT_STATUS_CLAWHUB_SEARCH_URL")); v != "" {
		return v
	}
	return clawHubSearchBaseURL
}

func (s *Server) handleSkillDiscover(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeErr(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}

	settings, err := s.Store.GetSkillSettings()
	if err != nil {
		s.writeSkillError(w, err, "读取技能市场配置失败")
		return
	}

	qv := r.URL.Query()
	query := strings.TrimSpace(qv.Get("q"))
	source := strings.ToLower(strings.TrimSpace(qv.Get("source")))

	if !settings.EnablePublicMarkets {
		writeJSON(w, http.StatusForbidden, map[string]interface{}{
			"error": apitypes.ErrorDetail{
				Code:    "discovery_disabled",
				Message: "online skill discovery is disabled in settings",
			},
			"query":   query,
			"enabled": false,
			"items":   []apitypes.SkillSearchResult{},
		})
		return
	}

	limit := skillDiscoveryDefaultLimit
	if rawLim := strings.TrimSpace(qv.Get("limit")); rawLim != "" {
		n, err := strconv.Atoi(rawLim)
		if err != nil || n <= 0 {
			writeErr(w, http.StatusBadRequest, "invalid_query", "limit must be a positive integer")
			return
		}
		if n > skillDiscoveryMaxLimit {
			n = skillDiscoveryMaxLimit
		}
		limit = n
	}

	wantSkillsSh := false
	wantClawHub := false
	switch source {
	case "", "all":
		wantSkillsSh = true
		wantClawHub = true
	case "skills.sh", "skills_sh", "skillssh":
		wantSkillsSh = true
	case "clawhub":
		wantClawHub = true
	default:
		writeErr(w, http.StatusBadRequest, "invalid_query", "source must be all, skills.sh, skills_sh, or clawhub")
		return
	}

	resp := apitypes.SkillSearchResponse{
		Query:   query,
		Enabled: true,
		Items:   []apitypes.SkillSearchResult{},
	}

	var warnings []string
	if wantSkillsSh && !settings.EnableSkillsSh {
		wantSkillsSh = false
		warnings = append(warnings, "skills.sh discovery is disabled in settings")
	}
	if wantClawHub && !settings.EnableClawHub {
		wantClawHub = false
		warnings = append(warnings, "clawhub discovery is disabled in settings")
	}

	if !wantSkillsSh && !wantClawHub {
		resp.Warnings = warnings
		writeJSON(w, http.StatusOK, resp)
		return
	}

	var (
		mu      sync.Mutex
		wg      sync.WaitGroup
		allHits []apitypes.SkillSearchResult
	)

	if wantSkillsSh {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(r.Context(), skillDiscoveryTimeout)
			defer cancel()
			items, serr := querySkillsShMarket(ctx, query, limit)
			mu.Lock()
			defer mu.Unlock()
			if serr != nil {
				warnings = append(warnings, fmt.Sprintf("skills.sh search failed: %v", serr))
				return
			}
			allHits = append(allHits, items...)
		}()
	}

	if wantClawHub {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(r.Context(), skillDiscoveryTimeout)
			defer cancel()
			items, cerr := queryClawHubMarket(ctx, query, limit)
			mu.Lock()
			defer mu.Unlock()
			if cerr != nil {
				warnings = append(warnings, fmt.Sprintf("clawhub search failed: %v", cerr))
				return
			}
			allHits = append(allHits, items...)
		}()
	}

	wg.Wait()

	// 去重并按热度（安装量 / 星标）降序裁剪至 limit。
	seen := make(map[string]struct{}, len(allHits))
	deduped := make([]apitypes.SkillSearchResult, 0, len(allHits))
	for _, item := range allHits {
		key := item.Market + "|" + strings.ToLower(item.InstallSpec) + "|" + strings.ToLower(item.Slug)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		deduped = append(deduped, item)
	}
	sort.SliceStable(deduped, func(i, j int) bool {
		scoreI := deduped[i].Installs + deduped[i].Stars*5
		scoreJ := deduped[j].Installs + deduped[j].Stars*5
		if scoreI != scoreJ {
			return scoreI > scoreJ
		}
		return deduped[i].Name < deduped[j].Name
	})
	if len(deduped) > limit {
		deduped = deduped[:limit]
	}

	resp.Items = deduped
	if len(warnings) > 0 {
		sort.Strings(warnings)
		resp.Warnings = warnings
	}
	writeJSON(w, http.StatusOK, resp)
}

func fetchDiscoveryJSON(ctx context.Context, rawURL string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "agent-status-server/1.0")
	resp, err := skillDiscoveryClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("upstream HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, skillDiscoveryMaxResponseSize))
	if err != nil {
		return nil, err
	}
	return body, nil
}

func buildDiscoveryURL(base, query string, limit int) (string, error) {
	u, err := url.Parse(base)
	if err != nil {
		return "", err
	}
	q := u.Query()
	if query != "" {
		q.Set("q", query)
	}
	if limit > 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	u.RawQuery = q.Encode()
	return u.String(), nil
}

func extractDiscoveryObjects(raw []byte) ([]map[string]any, error) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return nil, nil
	}
	if strings.HasPrefix(trimmed, "[") {
		var list []map[string]any
		if err := json.Unmarshal([]byte(trimmed), &list); err != nil {
			return nil, err
		}
		return list, nil
	}
	var env map[string]any
	if err := json.Unmarshal([]byte(trimmed), &env); err != nil {
		return nil, err
	}
	for _, key := range []string{"skills", "results", "items", "data"} {
		v, ok := env[key]
		if !ok {
			continue
		}
		if arr, ok := v.([]any); ok {
			out := make([]map[string]any, 0, len(arr))
			for _, elem := range arr {
				if obj, ok := elem.(map[string]any); ok {
					out = append(out, obj)
				}
			}
			return out, nil
		}
	}
	return nil, nil
}

func querySkillsShMarket(ctx context.Context, query string, limit int) ([]apitypes.SkillSearchResult, error) {
	u, err := buildDiscoveryURL(resolveSkillsShSearchURL(), query, limit)
	if err != nil {
		return nil, err
	}
	raw, err := fetchDiscoveryJSON(ctx, u)
	if err != nil {
		return nil, err
	}
	objs, err := extractDiscoveryObjects(raw)
	if err != nil {
		return nil, err
	}
	out := make([]apitypes.SkillSearchResult, 0, len(objs))
	for _, obj := range objs {
		name := firstMapString(obj, "name", "title", "skillId", "slug")
		skillID := firstMapString(obj, "skillId", "slug", "name")
		source := firstMapString(obj, "source", "repo", "repository", "topSource")
		if source == "" {
			if owner := firstMapString(obj, "owner", "author"); owner != "" {
				if repoName := firstMapString(obj, "repoName"); repoName != "" {
					source = owner + "/" + repoName
				}
			}
		}
		id := firstMapString(obj, "id")
		if id == "" {
			if source != "" && skillID != "" {
				id = source + "/" + skillID
			} else {
				id = firstNonEmptyServerStr(skillID, name)
			}
		}
		slug := slugifySkillName(firstNonEmptyServerStr(skillID, name))
		author := firstMapString(obj, "author", "owner")
		if author == "" && strings.Contains(source, "/") {
			author = strings.SplitN(source, "/", 2)[0]
		}
		subpath := firstMapString(obj, "subpath", "path")
		installSpec := firstMapString(obj, "install_spec", "installSpec")
		if installSpec == "" {
			if source != "" && slug != "" {
				installSpec = source + "@" + slug
			} else if source != "" {
				installSpec = source
			} else {
				installSpec = id
			}
		}
		if name == "" && installSpec == "" {
			continue
		}
		if name == "" {
			name = slug
		}
		homepage := firstMapString(obj, "homepage_url", "homepageUrl", "url")
		if homepage == "" && source != "" && skillID != "" {
			homepage = fmt.Sprintf("https://skills.sh/%s/%s", strings.Trim(source, "/"), strings.Trim(skillID, "/"))
		}
		out = append(out, apitypes.SkillSearchResult{
			ID:          id,
			Name:        name,
			Slug:        slug,
			Description: firstMapString(obj, "description", "summary"),
			Market:      apitypes.SkillMarketSkillsSh,
			Author:      author,
			Repo:        source,
			Subpath:     subpath,
			InstallSpec: installSpec,
			HomepageURL: homepage,
			Stars:       firstMapInt(obj, "stars", "stargazers_count"),
			Installs:    firstMapInt(obj, "installs", "downloads", "installCount"),
			Tags:        firstMapStringSlice(obj, "tags", "keywords"),
			UpdatedAt:   firstMapTime(obj, "updated_at", "updatedAt"),
		})
	}
	return out, nil
}

func queryClawHubMarket(ctx context.Context, query string, limit int) ([]apitypes.SkillSearchResult, error) {
	u, err := buildDiscoveryURL(resolveClawHubSearchURL(), query, limit)
	if err != nil {
		return nil, err
	}
	raw, err := fetchDiscoveryJSON(ctx, u)
	if err != nil {
		return nil, err
	}
	objs, err := extractDiscoveryObjects(raw)
	if err != nil {
		return nil, err
	}
	out := make([]apitypes.SkillSearchResult, 0, len(objs))
	for _, obj := range objs {
		rawSlug := firstMapString(obj, "slug", "id", "name")
		name := firstMapString(obj, "displayName", "display_name", "name", "title", "slug")
		author := firstMapString(obj, "owner", "author", "handle", "ownerHandle")
		if author == "" {
			if ownerObj, ok := obj["owner"].(map[string]any); ok {
				author = firstMapString(ownerObj, "handle", "username", "name")
			}
		}
		repo := firstMapString(obj, "repo", "repository", "repo_url", "repoUrl", "github")
		subpath := firstMapString(obj, "subpath", "path")
		homepage := firstMapString(obj, "homepage_url", "homepageUrl", "url")
		if homepage == "" && rawSlug != "" {
			if author != "" {
				homepage = fmt.Sprintf("https://clawhub.ai/%s/%s", url.PathEscape(author), url.PathEscape(rawSlug))
			} else {
				homepage = fmt.Sprintf("https://clawhub.ai/skills/%s", url.PathEscape(rawSlug))
			}
		}
		slug := slugifySkillName(firstNonEmptyServerStr(rawSlug, name))
		installSpec := firstMapString(obj, "install_spec", "installSpec")
		if installSpec == "" {
			if repo != "" {
				installSpec = repo
				if subpath != "" && !strings.Contains(repo, "@") && !strings.HasPrefix(repo, "http") {
					installSpec = repo + "/" + strings.TrimLeft(subpath, "/")
				}
			} else if homepage != "" {
				installSpec = homepage
			} else {
				installSpec = rawSlug
			}
		}
		if name == "" && installSpec == "" {
			continue
		}
		if name == "" {
			name = slug
		}
		stars := firstMapInt(obj, "stars", "starCount")
		installs := firstMapInt(obj, "installs", "downloads", "downloadCount")
		if statsObj, ok := obj["stats"].(map[string]any); ok {
			if stars == 0 {
				stars = firstMapInt(statsObj, "stars")
			}
			if installs == 0 {
				installs = firstMapInt(statsObj, "installsAllTime", "installs", "downloads")
			}
		}
		out = append(out, apitypes.SkillSearchResult{
			ID:          firstNonEmptyServerStr(firstMapString(obj, "id"), rawSlug, name),
			Name:        name,
			Slug:        slug,
			Description: firstMapString(obj, "summary", "description"),
			Market:      apitypes.SkillMarketClawHub,
			Author:      author,
			Repo:        repo,
			Subpath:     subpath,
			InstallSpec: installSpec,
			HomepageURL: homepage,
			Stars:       stars,
			Installs:    installs,
			Tags:        firstMapStringSlice(obj, "tags", "keywords"),
			UpdatedAt:   firstMapTime(obj, "updatedAt", "updated_at"),
		})
	}
	return out, nil
}

func firstNonEmptyServerStr(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

func firstMapString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k]; ok {
			if s, ok := v.(string); ok {
				if trimmed := strings.TrimSpace(s); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}

func firstMapInt(m map[string]any, keys ...string) int {
	for _, k := range keys {
		v, ok := m[k]
		if !ok || v == nil {
			continue
		}
		switch n := v.(type) {
		case float64:
			return int(n)
		case int:
			return n
		case int64:
			return int(n)
		case string:
			if parsed, err := strconv.Atoi(strings.TrimSpace(n)); err == nil {
				return parsed
			}
		}
	}
	return 0
}

func firstMapStringSlice(m map[string]any, keys ...string) []string {
	for _, k := range keys {
		v, ok := m[k]
		if !ok || v == nil {
			continue
		}
		arr, ok := v.([]any)
		if !ok {
			continue
		}
		out := make([]string, 0, len(arr))
		for _, elem := range arr {
			if s, ok := elem.(string); ok {
				if trimmed := strings.TrimSpace(s); trimmed != "" {
					out = append(out, trimmed)
				}
			}
		}
		if len(out) > 0 {
			return out
		}
	}
	return nil
}

func firstMapTime(m map[string]any, keys ...string) *time.Time {
	for _, k := range keys {
		v, ok := m[k]
		if !ok || v == nil {
			continue
		}
		switch raw := v.(type) {
		case string:
			s := strings.TrimSpace(raw)
			if s == "" {
				continue
			}
			if t, err := time.Parse(time.RFC3339Nano, s); err == nil {
				u := t.UTC()
				return &u
			}
			if t, err := time.Parse(time.RFC3339, s); err == nil {
				u := t.UTC()
				return &u
			}
		case float64:
			if raw > 1_000_000_000_000 {
				u := time.UnixMilli(int64(raw)).UTC()
				return &u
			}
			if raw > 1_000_000_000 {
				u := time.Unix(int64(raw), 0).UTC()
				return &u
			}
		}
	}
	return nil
}
