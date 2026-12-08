package monitor

import (
	"math"
	"os"
	"path/filepath"
	"strings"
)

// agStepTiming 保存从 Antigravity 本地 conversations/<id>.db 解码出的单步计时与上游返回模型。
type agStepTiming struct {
	TTFTMs        int64
	StreamingMs   int64
	DurationMs    int64
	ResponseModel string
}

type pbFieldVal struct {
	wire   byte
	varint uint64
	bytes  []byte
}

// decodePBFields 轻量解码二进制 Protobuf 字段映射（忽略未知字段与类型安全截断）。
func decodePBFields(data []byte) map[int][]pbFieldVal {
	if len(data) == 0 {
		return nil
	}
	res := map[int][]pbFieldVal{}
	offset := 0
	readVarint := func() (uint64, bool) {
		var val uint64
		var shift uint
		for shift < 70 && offset < len(data) {
			b := data[offset]
			offset++
			val |= uint64(b&0x7f) << shift
			if b&0x80 == 0 {
				return val, true
			}
			shift += 7
		}
		return 0, false
	}

	for offset < len(data) {
		key, ok := readVarint()
		if !ok {
			return res
		}
		num := int(key >> 3)
		wire := byte(key & 7)
		if num <= 0 {
			return res
		}
		switch wire {
		case 0:
			v, ok := readVarint()
			if !ok {
				return res
			}
			res[num] = append(res[num], pbFieldVal{wire: 0, varint: v})
		case 1:
			if offset+8 > len(data) {
				return res
			}
			res[num] = append(res[num], pbFieldVal{wire: 1, bytes: data[offset : offset+8]})
			offset += 8
		case 2:
			ln, ok := readVarint()
			if !ok || ln > uint64(len(data)-offset) {
				return res
			}
			n := int(ln)
			res[num] = append(res[num], pbFieldVal{wire: 2, bytes: data[offset : offset+n]})
			offset += n
		case 5:
			if offset+4 > len(data) {
				return res
			}
			res[num] = append(res[num], pbFieldVal{wire: 5, bytes: data[offset : offset+4]})
			offset += 4
		default:
			return res
		}
	}
	return res
}

func pbFirstBytes(m map[int][]pbFieldVal, field int) []byte {
	for _, v := range m[field] {
		if v.wire == 2 {
			return v.bytes
		}
	}
	return nil
}

func pbFirstString(m map[int][]pbFieldVal, field int) string {
	raw := pbFirstBytes(m, field)
	if len(raw) == 0 {
		return ""
	}
	return strings.TrimSpace(string(raw))
}

func pbFirstInt64(m map[int][]pbFieldVal, field int) (int64, bool) {
	for _, v := range m[field] {
		if v.wire == 0 {
			return int64(v.varint), true
		}
	}
	return 0, false
}

// pbDurationOrTimestampMs 解码 google.protobuf.Duration / Timestamp（field 1=secs, field 2=nanos）为毫秒。
func pbDurationOrTimestampMs(raw []byte) (int64, bool) {
	if len(raw) == 0 {
		return 0, false
	}
	m := decodePBFields(raw)
	if len(m) == 0 {
		return 0, false
	}
	secs, hasSecs := pbFirstInt64(m, 1)
	nanos, hasNanos := pbFirstInt64(m, 2)
	if !hasSecs && !hasNanos {
		return 0, false
	}
	ms := float64(secs)*1000.0 + float64(nanos)/1e6
	if math.IsNaN(ms) || math.IsInf(ms, 0) || ms < 0 {
		return 0, false
	}
	return int64(math.Round(ms)), true
}

func pbRepeatedInt64(m map[int][]pbFieldVal, field int) []int64 {
	var out []int64
	for _, v := range m[field] {
		if v.wire == 0 {
			out = append(out, int64(v.varint))
		} else if v.wire == 2 && len(v.bytes) > 0 {
			var cur uint64
			var shift uint
			for _, b := range v.bytes {
				cur |= uint64(b&0x7f) << shift
				if b&0x80 != 0 {
					shift += 7
					continue
				}
				out = append(out, int64(cur))
				cur = 0
				shift = 0
			}
		}
	}
	return out
}

// antigravityConvDBPath 从 .../brain/<convID>/.system_generated/logs/transcript.jsonl 推导同级 conversations/<convID>.db。
func antigravityConvDBPath(transcriptPath string) string {
	// .../brain/<convID>/.system_generated/logs/transcript.jsonl
	logsDir := filepath.Dir(transcriptPath)
	sysDir := filepath.Dir(logsDir)
	convDir := filepath.Dir(sysDir)
	convID := filepath.Base(convDir)
	brainDir := filepath.Dir(convDir)
	if convID == "" || convID == "." || !strings.EqualFold(filepath.Base(brainDir), "brain") {
		return ""
	}
	appDir := filepath.Dir(brainDir)
	return filepath.Join(appDir, "conversations", convID+".db")
}

// loadAntigravityConvTiming 只读扫描 Antigravity 本地会话数据库，返回 step_index -> 精确首字与流式耗时映射。
func loadAntigravityConvTiming(transcriptPath string) map[int64]agStepTiming {
	dbPath := antigravityConvDBPath(transcriptPath)
	if dbPath == "" {
		return nil
	}
	if st, err := os.Stat(dbPath); err != nil || st.IsDir() {
		return nil
	}
	db, err := openReadOnlySQLite(dbPath)
	if err != nil {
		return nil
	}
	defer db.Close()

	type stepStamp struct {
		createdMs   int64
		viewableMs  int64
		finishedMs  int64
		completedMs int64
		startedMs   int64
	}
	stepTimes := map[int64]stepStamp{}
	if sqliteTableExists(db, "steps") {
		if rows, qErr := db.Query(`SELECT idx, metadata FROM steps ORDER BY idx`); qErr == nil {
			for rows.Next() {
				var idx int64
				var meta []byte
				if rows.Scan(&idx, &meta) != nil || len(meta) == 0 {
					continue
				}
				f := decodePBFields(meta)
				var st stepStamp
				if v, ok := pbDurationOrTimestampMs(pbFirstBytes(f, 1)); ok {
					st.createdMs = v
				}
				if v, ok := pbDurationOrTimestampMs(pbFirstBytes(f, 6)); ok {
					st.viewableMs = v
				}
				if v, ok := pbDurationOrTimestampMs(pbFirstBytes(f, 7)); ok {
					st.finishedMs = v
				}
				if v, ok := pbDurationOrTimestampMs(pbFirstBytes(f, 8)); ok {
					st.completedMs = v
				}
				if v, ok := pbDurationOrTimestampMs(pbFirstBytes(f, 32)); ok {
					st.startedMs = v
				}
				stepTimes[idx] = st
			}
			_ = rows.Close()
		}
	}

	deriveFromStep := func(st stepStamp) agStepTiming {
		start := st.createdMs
		if start == 0 {
			start = st.startedMs
		}
		end := st.finishedMs
		if end == 0 {
			end = st.completedMs
		}
		var out agStepTiming
		if start > 0 && st.viewableMs > start && st.viewableMs-start <= 3600*1000 {
			out.TTFTMs = st.viewableMs - start
		}
		if st.viewableMs > 0 && end > st.viewableMs && end-st.viewableMs <= 3600*1000 {
			out.StreamingMs = end - st.viewableMs
		}
		if start > 0 && end > start && end-start <= 3600*1000 {
			out.DurationMs = end - start
		}
		return out
	}

	out := map[int64]agStepTiming{}
	if sqliteTableExists(db, "gen_metadata") {
		if rows, qErr := db.Query(`SELECT data FROM gen_metadata ORDER BY idx`); qErr == nil {
			for rows.Next() {
				var blob []byte
				if rows.Scan(&blob) != nil || len(blob) == 0 {
					continue
				}
				gen := decodePBFields(blob)
				stepIndices := pbRepeatedInt64(gen, 2)
				if len(stepIndices) == 0 {
					continue
				}
				chat := decodePBFields(pbFirstBytes(gen, 1))
				var t agStepTiming
				// ChatModelMetadata field 19 为服务端实际返回模型标识（response_model，如 neon-s / gemini-4-neon）。
				t.ResponseModel = pbFirstString(chat, 19)
				if v, ok := pbDurationOrTimestampMs(pbFirstBytes(chat, 11)); ok && v > 0 && v <= 3600*1000 {
					t.TTFTMs = v
				}
				if v, ok := pbDurationOrTimestampMs(pbFirstBytes(chat, 12)); ok && v > 0 && v <= 3600*1000 {
					t.StreamingMs = v
				}
				// 单步骤记录缺少 chat 计时字段时，按 steps.metadata 时间戳相减兜底。
				if len(stepIndices) == 1 && (t.TTFTMs == 0 || t.StreamingMs == 0) {
					if st, ok := stepTimes[stepIndices[0]]; ok {
						fb := deriveFromStep(st)
						if t.TTFTMs == 0 {
							t.TTFTMs = fb.TTFTMs
						}
						if t.StreamingMs == 0 {
							t.StreamingMs = fb.StreamingMs
						}
						if t.DurationMs == 0 {
							t.DurationMs = fb.DurationMs
						}
					}
				}
				if t.DurationMs == 0 && t.TTFTMs > 0 && t.StreamingMs > 0 {
					t.DurationMs = t.TTFTMs + t.StreamingMs
				}
				if t.TTFTMs > 0 || t.StreamingMs > 0 || t.DurationMs > 0 || t.ResponseModel != "" {
					for _, si := range stepIndices {
						if prev, exists := out[si]; !exists {
							out[si] = t
						} else if prev.ResponseModel == "" && t.ResponseModel != "" {
							prev.ResponseModel = t.ResponseModel
							out[si] = prev
						}
					}
				}
			}
			_ = rows.Close()
		}
	}

	// 对 gen_metadata 未覆盖的独立步骤（例如压缩检查点）补充 steps.metadata 计时。
	for idx, st := range stepTimes {
		if _, exists := out[idx]; exists {
			continue
		}
		fb := deriveFromStep(st)
		if fb.TTFTMs > 0 || fb.StreamingMs > 0 || fb.DurationMs > 0 {
			out[idx] = fb
		}
	}
	return out
}
