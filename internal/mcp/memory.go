package mcp

import (
	"sync"
	"time"
)

const (
	defaultMemorySampleTTL     = 3 * time.Second
	defaultMemoryStaleEvictAge = 30 * time.Second
)

type cachedPIDMemory struct {
	bytes     int64
	sampledAt time.Time
}

// ProcessMemoryCache 提供 3 秒 TTL 缓存与单次进程表快照的跨平台进程树 RSS 采样器。
type ProcessMemoryCache struct {
	mu       sync.Mutex
	ttl      time.Duration
	evictAge time.Duration
	entries  map[int]cachedPIDMemory
}

// NewProcessMemoryCache 创建进程内存采样缓存。
func NewProcessMemoryCache() *ProcessMemoryCache {
	return &ProcessMemoryCache{
		ttl:      defaultMemorySampleTTL,
		evictAge: defaultMemoryStaleEvictAge,
		entries:  make(map[int]cachedPIDMemory),
	}
}

// SampleTreeBytes 采样单个或多个根 PID 对应去重进程树的 RSS 字节总和。
func (c *ProcessMemoryCache) SampleTreeBytes(rootPIDs []int) int64 {
	if len(rootPIDs) == 0 {
		return 0
	}
	res := c.SampleGroups(map[string][]int{"_": rootPIDs})
	return res["_"]
}

// SampleGroups 在单次系统进程表快照中批量采样多组根 PID 的去重进程树内存，避免重复计费。
func (c *ProcessMemoryCache) SampleGroups(groups map[string][]int) map[string]int64 {
	out := make(map[string]int64, len(groups))
	if len(groups) == 0 {
		return out
	}

	now := time.Now()
	snap := captureProcessTreeSnapshot()

	// 先汇总每个组去重后的完整子进程树 PID 集合
	groupTrees := make(map[string]map[int]struct{}, len(groups))
	allNeeded := make(map[int]struct{})
	for key, roots := range groups {
		tree := make(map[int]struct{})
		for _, root := range roots {
			if root <= 0 {
				continue
			}
			collectTreePIDs(snap, root, tree)
		}
		groupTrees[key] = tree
		for pid := range tree {
			allNeeded[pid] = struct{}{}
		}
	}

	c.mu.Lock()
	// 清理超过 30 秒未使用的过期缓存项
	for pid, ent := range c.entries {
		if now.Sub(ent.sampledAt) > c.evictAge {
			delete(c.entries, pid)
		}
	}

	pidBytes := make(map[int]int64, len(allNeeded))
	var toSample []int
	for pid := range allNeeded {
		if ent, ok := c.entries[pid]; ok && now.Sub(ent.sampledAt) < c.ttl {
			pidBytes[pid] = ent.bytes
			continue
		}
		toSample = append(toSample, pid)
	}
	c.mu.Unlock()

	if len(toSample) > 0 {
		fresh := make(map[int]int64, len(toSample))
		for _, pid := range toSample {
			if mem, ok := readProcessMemoryBytes(snap, pid); ok {
				fresh[pid] = mem
			}
		}
		c.mu.Lock()
		for pid, mem := range fresh {
			c.entries[pid] = cachedPIDMemory{bytes: mem, sampledAt: now}
			pidBytes[pid] = mem
		}
		c.mu.Unlock()
	}

	for key, tree := range groupTrees {
		var total int64
		for pid := range tree {
			total += pidBytes[pid]
		}
		out[key] = total
	}
	return out
}

type processTreeSnapshot struct {
	alive    map[int]struct{}
	children map[int][]int
	rssBytes map[int]int64 // 部分平台（如 macOS ps）可在一次快照中直接带回 RSS
}

func collectTreePIDs(snap *processTreeSnapshot, root int, out map[int]struct{}) {
	if root <= 0 || snap == nil {
		return
	}
	if _, alive := snap.alive[root]; !alive {
		return
	}
	queue := []int{root}
	out[root] = struct{}{}
	for len(queue) > 0 {
		cur := queue[0]
		queue = queue[1:]
		for _, child := range snap.children[cur] {
			if _, seen := out[child]; seen {
				continue
			}
			out[child] = struct{}{}
			queue = append(queue, child)
		}
	}
}
