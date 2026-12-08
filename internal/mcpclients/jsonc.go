package mcpclients

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"unicode/utf8"
)

// MaxConfigFileBytes 限制单个客户端配置文件读取上限（16 MiB），防止异常大文件导致内存溢出。
const MaxConfigFileBytes = 16 * 1024 * 1024

// ErrConfigTooLarge 表示配置文件超出安全大小上限。
var ErrConfigTooLarge = errors.New("config file exceeds 16 MiB limit")

// ReadBoundedFile 以受限大小安全读取常规 UTF-8 配置文件。
// 文件不存在时返回 (nil, false, nil)；非普通文件、超大文件或非法 UTF-8 返回错误。
func ReadBoundedFile(p string) ([]byte, bool, error) {
	f, err := os.Open(p)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, false, nil
		}
		return nil, false, err
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil {
		return nil, false, err
	}
	if !st.Mode().IsRegular() {
		return nil, true, fmt.Errorf("config path %q is not a regular file", p)
	}
	if st.Size() > MaxConfigFileBytes {
		return nil, true, fmt.Errorf("%w: %s (%d bytes)", ErrConfigTooLarge, p, st.Size())
	}

	data, err := io.ReadAll(io.LimitReader(f, MaxConfigFileBytes+1))
	if err != nil {
		return nil, true, err
	}
	if len(data) > MaxConfigFileBytes {
		return nil, true, fmt.Errorf("%w: %s", ErrConfigTooLarge, p)
	}
	if !utf8.Valid(data) {
		return nil, true, fmt.Errorf("config file %q is not valid UTF-8", p)
	}
	return data, true, nil
}

// StripJSONC 剥离 UTF-8 BOM、单行注释（//）、块注释（/* */）与尾逗号，保留字符串字面量与换行。
func StripJSONC(raw string) string {
	s := strings.TrimPrefix(raw, "\uFEFF")

	// 第一遍：字符串感知地移除 // 与 /* */ 注释，保留 \r / \n 以维持行号对应。
	var pass1 strings.Builder
	pass1.Grow(len(s))
	inString := false
	escaped := false
	for i := 0; i < len(s); {
		ch := s[i]
		if inString {
			pass1.WriteByte(ch)
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				inString = false
			}
			i++
			continue
		}
		if ch == '"' {
			inString = true
			pass1.WriteByte(ch)
			i++
			continue
		}
		if ch == '/' && i+1 < len(s) && s[i+1] == '/' {
			i += 2
			for i < len(s) && s[i] != '\n' && s[i] != '\r' {
				i++
			}
			continue
		}
		if ch == '/' && i+1 < len(s) && s[i+1] == '*' {
			i += 2
			for i < len(s) {
				if s[i] == '*' && i+1 < len(s) && s[i+1] == '/' {
					i += 2
					break
				}
				if s[i] == '\r' || s[i] == '\n' {
					pass1.WriteByte(s[i])
				}
				i++
			}
			continue
		}
		pass1.WriteByte(ch)
		i++
	}

	// 第二遍：字符串感知地移除紧邻 } 或 ] 前的尾逗号。
	s1 := pass1.String()
	var pass2 strings.Builder
	pass2.Grow(len(s1))
	inString = false
	escaped = false
	for i := 0; i < len(s1); i++ {
		ch := s1[i]
		if inString {
			pass2.WriteByte(ch)
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				inString = false
			}
			continue
		}
		if ch == '"' {
			inString = true
			pass2.WriteByte(ch)
			continue
		}
		if ch == ',' {
			j := i + 1
			for j < len(s1) && (s1[j] == ' ' || s1[j] == '\t' || s1[j] == '\r' || s1[j] == '\n') {
				j++
			}
			if j < len(s1) && (s1[j] == '}' || s1[j] == ']') {
				continue
			}
		}
		pass2.WriteByte(ch)
	}
	return pass2.String()
}

// OrderedEntry 表示保序 JSON 对象中的单个键值对。
type OrderedEntry struct {
	Key   string
	Value any
}

// OrderedObject 是保持键插入顺序的 JSON 对象表示，确保配置写回时最小化差异且重复写入幂等。
type OrderedObject struct {
	entries []OrderedEntry
}

// NewOrderedObject 创建空的保序 JSON 对象。
func NewOrderedObject() *OrderedObject {
	return &OrderedObject{}
}

// Get 查找指定键的值。
func (o *OrderedObject) Get(key string) (any, bool) {
	if o == nil {
		return nil, false
	}
	for _, e := range o.entries {
		if e.Key == key {
			return e.Value, true
		}
	}
	return nil, false
}

// Set 插入或原地更新键值对。
func (o *OrderedObject) Set(key string, val any) {
	for i := range o.entries {
		if o.entries[i].Key == key {
			o.entries[i].Value = val
			return
		}
	}
	o.entries = append(o.entries, OrderedEntry{Key: key, Value: val})
}

// Delete 删除指定键，返回是否存在并已删除。
func (o *OrderedObject) Delete(key string) bool {
	if o == nil {
		return false
	}
	for i := range o.entries {
		if o.entries[i].Key == key {
			o.entries = append(o.entries[:i], o.entries[i+1:]...)
			return true
		}
	}
	return false
}

// Len 返回对象包含的键数量。
func (o *OrderedObject) Len() int {
	if o == nil {
		return 0
	}
	return len(o.entries)
}

// Entries 返回保序条目列表。
func (o *OrderedObject) Entries() []OrderedEntry {
	if o == nil {
		return nil
	}
	return o.entries
}

// ParseOrderedJSONC 剥离 JSONC 注释与尾逗号后，按原始键顺序解析 JSON 文档。
func ParseOrderedJSONC(raw []byte) (any, error) {
	cleaned := strings.TrimSpace(StripJSONC(string(raw)))
	if cleaned == "" {
		return NewOrderedObject(), nil
	}
	dec := json.NewDecoder(strings.NewReader(cleaned))
	dec.UseNumber()
	val, err := decodeOrderedValue(dec)
	if err != nil {
		return nil, err
	}
	// 确认文档尾部没有多余非空白数据
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, fmt.Errorf("unexpected trailing content in JSON")
	}
	return val, nil
}

func decodeOrderedValue(dec *json.Decoder) (any, error) {
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	return decodeOrderedFromToken(dec, tok)
}

func decodeOrderedFromToken(dec *json.Decoder, tok json.Token) (any, error) {
	delim, ok := tok.(json.Delim)
	if !ok {
		return tok, nil
	}
	switch delim {
	case '{':
		obj := NewOrderedObject()
		for dec.More() {
			keyTok, err := dec.Token()
			if err != nil {
				return nil, err
			}
			key, ok := keyTok.(string)
			if !ok {
				return nil, fmt.Errorf("expected string key in JSON object")
			}
			val, err := decodeOrderedValue(dec)
			if err != nil {
				return nil, err
			}
			obj.Set(key, val)
		}
		endTok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		if d, ok := endTok.(json.Delim); !ok || d != '}' {
			return nil, fmt.Errorf("expected closing '}' in JSON object")
		}
		return obj, nil
	case '[':
		arr := make([]any, 0)
		for dec.More() {
			val, err := decodeOrderedValue(dec)
			if err != nil {
				return nil, err
			}
			arr = append(arr, val)
		}
		endTok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		if d, ok := endTok.(json.Delim); !ok || d != ']' {
			return nil, fmt.Errorf("expected closing ']' in JSON array")
		}
		return arr, nil
	default:
		return nil, fmt.Errorf("unexpected JSON delimiter %q", delim)
	}
}

// MarshalOrderedJSONIndent 将保序 JSON 值序列化为 2 空格缩进、不转义 HTML 字符且带尾部换行的 JSON。
func MarshalOrderedJSONIndent(v any) ([]byte, error) {
	var buf bytes.Buffer
	if err := writeOrderedJSON(&buf, v, 0); err != nil {
		return nil, err
	}
	buf.WriteByte('\n')
	return buf.Bytes(), nil
}

func writeOrderedJSON(buf *bytes.Buffer, v any, depth int) error {
	switch x := v.(type) {
	case *OrderedObject:
		if x == nil || len(x.entries) == 0 {
			buf.WriteString("{}")
			return nil
		}
		buf.WriteString("{\n")
		for i, entry := range x.entries {
			writeIndent(buf, depth+1)
			if err := writeJSONString(buf, entry.Key); err != nil {
				return err
			}
			buf.WriteString(": ")
			if err := writeOrderedJSON(buf, entry.Value, depth+1); err != nil {
				return err
			}
			if i+1 < len(x.entries) {
				buf.WriteByte(',')
			}
			buf.WriteByte('\n')
		}
		writeIndent(buf, depth)
		buf.WriteByte('}')
		return nil
	case []any:
		if len(x) == 0 {
			buf.WriteString("[]")
			return nil
		}
		buf.WriteString("[\n")
		for i, item := range x {
			writeIndent(buf, depth+1)
			if err := writeOrderedJSON(buf, item, depth+1); err != nil {
				return err
			}
			if i+1 < len(x) {
				buf.WriteByte(',')
			}
			buf.WriteByte('\n')
		}
		writeIndent(buf, depth)
		buf.WriteByte(']')
		return nil
	case string:
		return writeJSONString(buf, x)
	case json.Number:
		buf.WriteString(x.String())
		return nil
	case nil:
		buf.WriteString("null")
		return nil
	default:
		var tmp bytes.Buffer
		enc := json.NewEncoder(&tmp)
		enc.SetEscapeHTML(false)
		if err := enc.Encode(x); err != nil {
			return err
		}
		buf.Write(bytes.TrimSuffix(tmp.Bytes(), []byte("\n")))
		return nil
	}
}

func writeJSONString(buf *bytes.Buffer, s string) error {
	var tmp bytes.Buffer
	enc := json.NewEncoder(&tmp)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(s); err != nil {
		return err
	}
	buf.Write(bytes.TrimSuffix(tmp.Bytes(), []byte("\n")))
	return nil
}

func writeIndent(buf *bytes.Buffer, depth int) {
	for i := 0; i < depth; i++ {
		buf.WriteString("  ")
	}
}

// orderedToPlain 将保序 JSON DOM 转为标准 map[string]any / []any，便于扫描提取。
func orderedToPlain(v any) any {
	switch x := v.(type) {
	case *OrderedObject:
		if x == nil {
			return nil
		}
		m := make(map[string]any, len(x.entries))
		for _, e := range x.entries {
			m[e.Key] = orderedToPlain(e.Value)
		}
		return m
	case []any:
		out := make([]any, len(x))
		for i, item := range x {
			out[i] = orderedToPlain(item)
		}
		return out
	default:
		return v
	}
}
