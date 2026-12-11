package monitor

import (
	"database/sql"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/klauspost/compress/zstd"
	_ "modernc.org/sqlite"
)

// openReadOnlySQLite 以严格只读模式打开第三方代理的 SQLite 数据库，绝不写入或更改日志模式。
func openReadOnlySQLite(path string) (*sql.DB, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		abs = path
	}
	slash := filepath.ToSlash(abs)
	if !strings.HasPrefix(slash, "/") {
		slash = "/" + slash
	}
	u := url.URL{
		Scheme:   "file",
		Path:     slash,
		RawQuery: "mode=ro&_pragma=busy_timeout(2000)",
	}
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if err := db.Ping(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return db, nil
}

// statWithWAL 同时读取主文件及伴生 -wal 文件的大小与修改时间，避免漏掉 WAL 实时写入。
func statWithWAL(path string) (size, modNs, walSize, walModNs int64, ok bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return 0, 0, 0, 0, false
	}
	size = info.Size()
	modNs = info.ModTime().UnixNano()
	if wi, err := os.Stat(path + "-wal"); err == nil && !wi.IsDir() {
		walSize = wi.Size()
		walModNs = wi.ModTime().UnixNano()
	}
	return size, modNs, walSize, walModNs, true
}

// sqliteFileFingerprint 用于判断 SQLite 数据库是否发生变化，避免反复打开未改动的本地库。
type sqliteFileFingerprint struct {
	size          int64
	modNs         int64
	walSize       int64
	walModNs      int64
	changeCounter uint32
	schemaCookie  uint32
	hasHeader     bool
}

const sqliteHotCheckWindow = 2 * time.Second

// readSQLiteHeaderCounters 只读 SQLite 文件头前 44 字节，提取写变更计数器（offset 24）与结构版本（offset 40）。
func readSQLiteHeaderCounters(path string) (changeCounter, schemaCookie uint32, ok bool) {
	f, err := os.Open(path)
	if err != nil {
		return 0, 0, false
	}
	defer f.Close()
	var hdr [44]byte
	if _, err := io.ReadFull(f, hdr[:]); err != nil {
		return 0, 0, false
	}
	return binary.BigEndian.Uint32(hdr[24:28]), binary.BigEndian.Uint32(hdr[40:44]), true
}

// probeSQLiteFingerprint 检查数据库指纹是否相对 prev 发生变化：
// - 超过 2 秒未改动的冷库仅靠 Stat（含 -wal）即可零开文件命中缓存；
// - 近 2 秒内改动过的热库补充校验 SQLite 文件头计数器（或活跃 WAL 直接重查），避免同毫秒原地 UPDATE 命中旧缓存。
func probeSQLiteFingerprint(path string, prev *sqliteFileFingerprint) (fp sqliteFileFingerprint, changed bool, exists bool) {
	size, modNs, walSize, walModNs, ok := statWithWAL(path)
	if !ok {
		return sqliteFileFingerprint{}, false, false
	}
	fp = sqliteFileFingerprint{
		size:     size,
		modNs:    modNs,
		walSize:  walSize,
		walModNs: walModNs,
	}
	latestModNs := modNs
	if walModNs > latestModNs {
		latestModNs = walModNs
	}
	isHot := latestModNs > 0 && time.Since(time.Unix(0, latestModNs)) <= sqliteHotCheckWindow

	if prev != nil &&
		prev.size == size &&
		prev.modNs == modNs &&
		prev.walSize == walSize &&
		prev.walModNs == walModNs {
		if !isHot {
			return *prev, false, true
		}
		if walSize > 0 {
			// 热 WAL 文件可能出现同大小帧覆写，直接重查单个活跃库（开销极低）。
			fp.changeCounter, fp.schemaCookie, fp.hasHeader = readSQLiteHeaderCounters(path)
			return fp, true, true
		}
		cc, sc, hdrOK := readSQLiteHeaderCounters(path)
		fp.changeCounter, fp.schemaCookie, fp.hasHeader = cc, sc, hdrOK
		if prev.hasHeader && hdrOK && prev.changeCounter == cc && prev.schemaCookie == sc {
			return fp, false, true
		}
		return fp, true, true
	}

	fp.changeCounter, fp.schemaCookie, fp.hasHeader = readSQLiteHeaderCounters(path)
	return fp, true, true
}

func sqliteTableExists(db *sql.DB, table string) bool {
	ok, err := sqliteTableExistsErr(db, table)
	return err == nil && ok
}

func sqliteTableExistsErr(db *sql.DB, table string) (bool, error) {
	var n int
	err := db.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?`, table).Scan(&n)
	if err != nil {
		return false, err
	}
	return n > 0, nil
}

func sqliteColumnExists(db *sql.DB, table, col string) bool {
	rows, err := db.Query(fmt.Sprintf(`PRAGMA table_info(%s)`, table))
	if err != nil {
		return false
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err == nil {
			if strings.EqualFold(name, col) {
				return true
			}
		}
	}
	return false
}

// isZstdMagic 判断前 4 字节是否为 zstd 帧魔数 (0x28 0xB5 0x2F 0xFD)。
func isZstdMagic(b []byte) bool {
	return len(b) >= 4 && b[0] == 0x28 && b[1] == 0xB5 && b[2] == 0x2F && b[3] == 0xFD
}

type zstdFileReader struct {
	file *os.File
	dec  *zstd.Decoder
}

func (z *zstdFileReader) Read(p []byte) (int, error) { return z.dec.Read(p) }
func (z *zstdFileReader) Close() error {
	z.dec.Close()
	return z.file.Close()
}

const (
	maxZstdStreamMemory = 32 << 20 // 32 MiB
	maxZstdBlockBytes   = 16 << 20 // 16 MiB
)

// openMaybeZstd 按文件头魔数自动选择明文或流式 zstd 解压读取。
func openMaybeZstd(path string) (io.ReadCloser, bool, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, false, err
	}
	var hdr [4]byte
	n, readErr := io.ReadFull(f, hdr[:])
	if readErr != nil && readErr != io.EOF && readErr != io.ErrUnexpectedEOF {
		_ = f.Close()
		return nil, false, readErr
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		_ = f.Close()
		return nil, false, err
	}
	if n == 4 && isZstdMagic(hdr[:]) {
		dec, err := zstd.NewReader(f, zstd.WithDecoderMaxMemory(maxZstdStreamMemory))
		if err != nil {
			_ = f.Close()
			return nil, true, err
		}
		return &zstdFileReader{file: f, dec: dec}, true, nil
	}
	return f, false, nil
}

var (
	zstdBytesMu  sync.Mutex
	zstdBytesDec *zstd.Decoder
)

// decompressZstdBytes 解压单个 zstd 压缩块（用于 OpenClaw 的 event_zstd 列），限制单块最大解压体积。
func decompressZstdBytes(data []byte) ([]byte, error) {
	zstdBytesMu.Lock()
	defer zstdBytesMu.Unlock()
	if zstdBytesDec == nil {
		dec, err := zstd.NewReader(nil, zstd.WithDecoderMaxMemory(maxZstdBlockBytes))
		if err != nil {
			return nil, err
		}
		zstdBytesDec = dec
	}
	return zstdBytesDec.DecodeAll(data, nil)
}

// normalizeDisjointOutput 统一将输出与思考词元拆为非重叠桶，避免计费与前端汇总双算。
func normalizeDisjointOutput(rawOut, rawReasoning int64, reasoningIsSubset bool) (output, reasoning int64) {
	if rawOut < 0 {
		rawOut = 0
	}
	if rawReasoning < 0 {
		rawReasoning = 0
	}
	if reasoningIsSubset && rawReasoning > 0 {
		if rawReasoning > rawOut {
			rawReasoning = rawOut
		}
		return rawOut - rawReasoning, rawReasoning
	}
	return rawOut, rawReasoning
}

// normalizeUncachedInput 将含缓存或不含缓存的输入词元统一换算为非缓存输入桶。
func normalizeUncachedInput(rawIn, cacheRead, cacheWrite int64, inputIncludesCache bool) int64 {
	if rawIn < 0 {
		rawIn = 0
	}
	if !inputIncludesCache {
		return rawIn
	}
	if cacheRead < 0 {
		cacheRead = 0
	}
	if cacheWrite < 0 {
		cacheWrite = 0
	}
	v := rawIn - cacheRead - cacheWrite
	if v < 0 {
		return 0
	}
	return v
}

func firstNonEmptyStr(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

func float64Field(m map[string]interface{}, key string) float64 {
	if m == nil {
		return 0
	}
	switch v := m[key].(type) {
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return 0
		}
		return v
	case int64:
		return float64(v)
	case int:
		return float64(v)
	case json.Number:
		f, err := v.Float64()
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0
		}
		return f
	case string:
		f, err := strconv.ParseFloat(strings.TrimSpace(v), 64)
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0
		}
		return f
	default:
		return 0
	}
}

func firstFloat64Field(m map[string]interface{}, keys ...string) float64 {
	for _, k := range keys {
		if v := float64Field(m, k); v != 0 {
			return v
		}
	}
	return 0
}

func float64PtrIfPositive(v float64) *float64 {
	if v <= 0 || math.IsNaN(v) || math.IsInf(v, 0) {
		return nil
	}
	c := v
	return &c
}
