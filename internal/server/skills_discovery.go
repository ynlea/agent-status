package server

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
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
	skillMetaEnrichTimeout        = 3 * time.Second
	skillMetaMaxReadBytes         = 24 << 10 // 24 KiB，仅读取 HTML <head> 元信息
	skillMetaMaxConcurrency       = 8
	skillDescCacheTTL             = 6 * time.Hour
	skillDescEmptyCacheTTL        = 20 * time.Minute
	skillDescCacheMaxEntries      = 2048
)

type skillDescCacheEntry struct {
	description string
	expiresAt   time.Time
}

var (
	skillsShSearchBaseURL = "https://skills.sh/api/search"
	clawHubSearchBaseURL  = "https://clawhub.ai/api/v1/search"
	skillDiscoveryClient  = &http.Client{Timeout: skillDiscoveryTimeout}

	skillDescCacheMu sync.RWMutex
	skillDescCache   = map[string]skillDescCacheEntry{}

	htmlMetaTagRe  = regexp.MustCompile(`(?is)<meta\b[^>]*>`)
	htmlMetaAttrRe = regexp.MustCompile(`(?is)([a-zA-Z0-9_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')`)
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

	// 去重并合并跨市场重复条目（如 ClawHub 联合索引的 skills.sh 技能），按热度降序裁剪至 limit。
	seenIdx := make(map[string]int, len(allHits))
	deduped := make([]apitypes.SkillSearchResult, 0, len(allHits))
	for _, item := range allHits {
		specKey := strings.ToLower(strings.TrimSpace(item.InstallSpec))
		key := item.Market + "|" + specKey + "|" + strings.ToLower(item.Slug)
		if specKey != "" {
			key = specKey + "|" + strings.ToLower(item.Slug)
		}
		if idx, dup := seenIdx[key]; dup {
			cur := &deduped[idx]
			if cur.Description == "" && item.Description != "" {
				cur.Description = item.Description
			}
			if cur.Author == "" && item.Author != "" {
				cur.Author = item.Author
			}
			if cur.Repo == "" && item.Repo != "" {
				cur.Repo = item.Repo
			}
			if cur.HomepageURL == "" && item.HomepageURL != "" {
				cur.HomepageURL = item.HomepageURL
			}
			if item.Installs > cur.Installs {
				cur.Installs = item.Installs
			}
			if item.Stars > cur.Stars {
				cur.Stars = item.Stars
			}
			if cur.UpdatedAt == nil && item.UpdatedAt != nil {
				cur.UpdatedAt = item.UpdatedAt
			}
			continue
		}
		seenIdx[key] = len(deduped)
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

	// skills.sh 搜索接口本身不返回简介，并发读取详情页 <head> 元信息并走内存缓存补齐。
	enrichSkillsShDescriptions(r.Context(), deduped)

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
		installObj, _ := obj["install"].(map[string]any)
		linksObj, _ := obj["links"].(map[string]any)
		sidObj, _ := obj["sourceIdentity"].(map[string]any)
		metricsObj, _ := obj["metrics"].(map[string]any)
		nativeObj, _ := obj["native"].(map[string]any)

		installKind := strings.ToLower(firstMapString(installObj, "kind"))
		installSourceURL := firstMapString(installObj, "sourceUrl", "source_url")
		canonicalPath := firstNonEmptyServerStr(
			firstMapString(linksObj, "canonical"),
			firstMapString(obj, "canonicalUrl", "canonical_url"),
		)
		sourceLink := firstMapString(linksObj, "source")
		sidOwner := firstMapString(sidObj, "owner")
		sidRepo := firstMapString(sidObj, "repo")
		sourceTag := strings.ToLower(firstMapString(obj, "source"))

		author := firstMapString(obj, "owner", "author", "handle", "ownerHandle")
		if author == "" {
			if ownerObj, ok := obj["owner"].(map[string]any); ok {
				author = firstMapString(ownerObj, "handle", "username", "name")
			}
		}
		if author == "" && nativeObj != nil {
			author = firstMapString(nativeObj, "ownerHandle")
			if author == "" {
				if nativeOwnerObj, ok := nativeObj["owner"].(map[string]any); ok {
					author = firstMapString(nativeOwnerObj, "handle", "username", "name")
				}
			}
		}
		author = firstNonEmptyServerStr(author, sidOwner)

		repo := firstMapString(obj, "repo", "repository", "repo_url", "repoUrl", "github")
		if repo == "" && sidOwner != "" && sidRepo != "" {
			repo = sidOwner + "/" + sidRepo
		}
		subpath := firstMapString(obj, "subpath", "path")
		homepage := firstMapString(obj, "homepage_url", "homepageUrl", "url")
		if homepage == "" {
			homepage = firstNonEmptyServerStr(sourceLink, installSourceURL)
		}
		if homepage == "" && canonicalPath != "" {
			if strings.HasPrefix(canonicalPath, "/") {
				homepage = "https://clawhub.ai" + canonicalPath
			} else {
				homepage = canonicalPath
			}
		}
		if homepage == "" && rawSlug != "" {
			if author != "" {
				homepage = fmt.Sprintf("https://clawhub.ai/%s/skills/%s", url.PathEscape(author), url.PathEscape(rawSlug))
			} else {
				homepage = fmt.Sprintf("https://clawhub.ai/skills/%s", url.PathEscape(rawSlug))
			}
		}
		slug := slugifySkillName(firstNonEmptyServerStr(rawSlug, name))
		installSpec := firstMapString(obj, "install_spec", "installSpec")
		if installSpec == "" {
			isSkillsShFederated := installKind == "skills-sh" || sourceTag == "skills-sh"
			if isSkillsShFederated && repo != "" && rawSlug != "" {
				installSpec = repo + "@" + rawSlug
			} else if isSkillsShFederated && installSourceURL != "" {
				installSpec = installSourceURL
			} else if repo != "" {
				installSpec = repo
				if subpath != "" && !strings.Contains(repo, "@") && !strings.HasPrefix(repo, "http") {
					installSpec = repo + "/" + strings.TrimLeft(subpath, "/")
				}
			} else if installSourceURL != "" {
				installSpec = installSourceURL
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
		if nativeObj != nil {
			if nativeSkill, ok := nativeObj["skill"].(map[string]any); ok {
				if nativeStats, ok := nativeSkill["stats"].(map[string]any); ok {
					if stars == 0 {
						stars = firstMapInt(nativeStats, "stars")
					}
					if installs == 0 {
						installs = firstMapInt(nativeStats, "installsAllTime", "installs", "downloads")
					}
				}
			}
		}
		if installs == 0 && sidObj != nil {
			installs = firstMapInt(sidObj, "lifetimeInstalls")
		}
		updatedAt := firstMapTime(obj, "updatedAt", "updated_at")
		if updatedAt == nil && metricsObj != nil {
			updatedAt = firstMapTime(metricsObj, "updatedAt", "updated_at")
		}
		tags := firstMapStringSlice(obj, "tags", "keywords", "categories")
		if len(tags) == 0 && nativeObj != nil {
			if nativeSkill, ok := nativeObj["skill"].(map[string]any); ok {
				tags = firstMapStringSlice(nativeSkill, "topics", "categories")
			}
		}
		tags = normalizeDiscoveryTags(tags, 4)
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
			Tags:        tags,
			UpdatedAt:   updatedAt,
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

func normalizeDiscoveryTags(raw []string, maxCount int) []string {
	if len(raw) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, t := range raw {
		clean := strings.TrimSpace(t)
		if clean == "" {
			continue
		}
		key := strings.ToLower(clean)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, clean)
		if maxCount > 0 && len(out) >= maxCount {
			break
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// resolveSkillsShDetailURL 仅允许向 skills.sh 或测试覆写的同源地址拉取详情页元信息，避免 SSRF 与单测触网。
func resolveSkillsShDetailURL(item apitypes.SkillSearchResult) string {
	searchU, err := url.Parse(resolveSkillsShSearchURL())
	if err != nil || searchU.Scheme == "" || searchU.Host == "" {
		return ""
	}
	searchHost := strings.ToLower(searchU.Hostname())
	isOfficialSkillsSh := searchHost == "skills.sh" || searchHost == "www.skills.sh"

	if raw := strings.TrimSpace(item.HomepageURL); raw != "" {
		u, uerr := url.Parse(raw)
		if uerr == nil && u.Path != "" && u.Path != "/" {
			uHost := strings.ToLower(u.Hostname())
			if isOfficialSkillsSh {
				if uHost == "skills.sh" || uHost == "www.skills.sh" {
					return u.String()
				}
			} else {
				// 测试或私有代理覆写了 skills.sh 搜索地址时，强制将详情页也收口到同一 origin。
				cloned := *u
				cloned.Scheme = searchU.Scheme
				cloned.Host = searchU.Host
				return cloned.String()
			}
		}
	}
	repo := strings.Trim(strings.TrimSpace(item.Repo), "/")
	slug := strings.Trim(strings.TrimSpace(item.Slug), "/")
	if repo != "" && slug != "" {
		return fmt.Sprintf("%s://%s/%s/%s", searchU.Scheme, searchU.Host, repo, slug)
	}
	return ""
}

func getCachedSkillDescription(key string) (string, bool) {
	now := time.Now()
	skillDescCacheMu.RLock()
	entry, ok := skillDescCache[key]
	skillDescCacheMu.RUnlock()
	if !ok || now.After(entry.expiresAt) {
		return "", false
	}
	return entry.description, true
}

func putCachedSkillDescription(key, desc string) {
	ttl := skillDescCacheTTL
	if desc == "" {
		ttl = skillDescEmptyCacheTTL
	}
	now := time.Now()
	skillDescCacheMu.Lock()
	defer skillDescCacheMu.Unlock()
	if len(skillDescCache) >= skillDescCacheMaxEntries {
		for k, v := range skillDescCache {
			if now.After(v.expiresAt) {
				delete(skillDescCache, k)
			}
		}
		if len(skillDescCache) >= skillDescCacheMaxEntries {
			// 兜底腾出空间，避免极端场景内存无限增长
			removed := 0
			for k := range skillDescCache {
				delete(skillDescCache, k)
				removed++
				if removed >= skillDescCacheMaxEntries/4 {
					break
				}
			}
		}
	}
	skillDescCache[key] = skillDescCacheEntry{
		description: desc,
		expiresAt:   now.Add(ttl),
	}
}

func enrichSkillsShDescriptions(parentCtx context.Context, items []apitypes.SkillSearchResult) {
	type pendingJob struct {
		idx int
		url string
	}
	var jobs []pendingJob
	for i := range items {
		if items[i].Market != apitypes.SkillMarketSkillsSh || strings.TrimSpace(items[i].Description) != "" {
			continue
		}
		detailURL := resolveSkillsShDetailURL(items[i])
		if detailURL == "" {
			continue
		}
		if cached, hit := getCachedSkillDescription(detailURL); hit {
			items[i].Description = cached
			continue
		}
		jobs = append(jobs, pendingJob{idx: i, url: detailURL})
	}
	if len(jobs) == 0 {
		return
	}

	ctx, cancel := context.WithTimeout(parentCtx, skillMetaEnrichTimeout)
	defer cancel()

	sem := make(chan struct{}, skillMetaMaxConcurrency)
	var (
		mu sync.Mutex
		wg sync.WaitGroup
	)
	for _, job := range jobs {
		wg.Add(1)
		go func(j pendingJob) {
			defer wg.Done()
			select {
			case sem <- struct{}{}:
				defer func() { <-sem }()
			case <-ctx.Done():
				return
			}
			desc, ok := fetchSkillsShMetaDescription(ctx, j.url)
			if !ok {
				return
			}
			putCachedSkillDescription(j.url, desc)
			if desc != "" {
				mu.Lock()
				items[j.idx].Description = desc
				mu.Unlock()
			}
		}(job)
	}
	wg.Wait()
}

func fetchSkillsShMetaDescription(ctx context.Context, detailURL string) (string, bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, detailURL, nil)
	if err != nil {
		return "", false
	}
	req.Header.Set("Accept", "text/html,application/xhtml+xml")
	req.Header.Set("User-Agent", "agent-status-server/1.0")
	resp, err := skillDiscoveryClient.Do(req)
	if err != nil {
		return "", false
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", resp.StatusCode == http.StatusNotFound
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, skillMetaMaxReadBytes))
	if err != nil {
		return "", false
	}
	return extractHTMLMetaDescription(body), true
}

func extractHTMLMetaDescription(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	var fallbackOG string
	for _, tag := range htmlMetaTagRe.FindAllString(string(raw), -1) {
		attrs := htmlMetaAttrRe.FindAllStringSubmatch(tag, -1)
		var nameVal, propVal, contentVal string
		for _, a := range attrs {
			if len(a) < 4 {
				continue
			}
			k := strings.ToLower(strings.TrimSpace(a[1]))
			v := a[2]
			if v == "" {
				v = a[3]
			}
			switch k {
			case "name":
				nameVal = strings.ToLower(strings.TrimSpace(v))
			case "property":
				propVal = strings.ToLower(strings.TrimSpace(v))
			case "content":
				contentVal = v
			}
		}
		if contentVal == "" {
			continue
		}
		cleaned := cleanSkillMetaDescription(contentVal)
		if cleaned == "" {
			continue
		}
		if nameVal == "description" {
			return cleaned
		}
		if propVal == "og:description" && fallbackOG == "" {
			fallbackOG = cleaned
		}
	}
	return fallbackOG
}

func cleanSkillMetaDescription(raw string) string {
	s := strings.Join(strings.Fields(html.UnescapeString(raw)), " ")
	if s == "" {
		return ""
	}
	lower := strings.ToLower(s)
	if strings.HasPrefix(lower, "the agent skills directory") ||
		strings.HasPrefix(lower, "discover and install skills") ||
		strings.HasPrefix(lower, "browse skills") {
		return ""
	}
	return s
}
