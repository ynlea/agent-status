package mcp

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const catalogCacheSchemaVersion = 1

type catalogCacheFile struct {
	Version   int                         `json:"version"`
	UpdatedAt time.Time                   `json:"updated_at"`
	Catalogs  map[string]*UpstreamCatalog `json:"catalogs"`
}

// loadCatalogCache 从本地磁盘读取上次探测缓存的工具目录；文件不存在时返回空表。
func loadCatalogCache(path string) (map[string]*UpstreamCatalog, error) {
	path = strings.TrimSpace(path)
	if path == "" {
		return nil, nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	var doc catalogCacheFile
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, err
	}
	if len(doc.Catalogs) == 0 {
		return nil, nil
	}
	out := make(map[string]*UpstreamCatalog, len(doc.Catalogs))
	for sid, cat := range doc.Catalogs {
		if cat == nil || strings.TrimSpace(sid) == "" {
			continue
		}
		if cat.ServiceID == "" {
			cat.ServiceID = sid
		}
		cat.LastError = ""
		out[sid] = cat
	}
	return out, nil
}

// saveCatalogCache 将有效工具目录缓存原子写入磁盘（0600 权限），供监测端重启后秒级恢复。
func saveCatalogCache(path string, catalogs map[string]*UpstreamCatalog) error {
	path = strings.TrimSpace(path)
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}

	keys := make([]string, 0, len(catalogs))
	for sid, cat := range catalogs {
		if cat == nil || cat.LastError != "" || strings.TrimSpace(sid) == "" {
			continue
		}
		keys = append(keys, sid)
	}
	sort.Strings(keys)

	clean := make(map[string]*UpstreamCatalog, len(keys))
	for _, sid := range keys {
		src := catalogs[sid]
		cp := *src
		cp.LastError = ""
		if len(src.Tools) > 0 {
			cp.Tools = make([]CatalogTool, len(src.Tools))
			copy(cp.Tools, src.Tools)
		}
		clean[sid] = &cp
	}

	doc := catalogCacheFile{
		Version:   catalogCacheSchemaVersion,
		UpdatedAt: time.Now().UTC(),
		Catalogs:  clean,
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	if err := os.Chmod(tmp, 0o600); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, path)
}
