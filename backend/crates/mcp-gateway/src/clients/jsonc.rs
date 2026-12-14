use std::fs::{self, File};
use std::io::Read;
use std::path::Path;

use crate::McpGatewayError;

pub const MAX_CONFIG_FILE_BYTES: usize = 16 * 1024 * 1024;

/// 以 16 MiB 上限安全读取常规 UTF-8 配置文件；文件不存在返回 `Ok(None)`。
pub fn read_bounded_file(path: &Path) -> Result<Option<Vec<u8>>, McpGatewayError> {
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(McpGatewayError::Io(err)),
    };
    let meta = file.metadata()?;
    if !meta.is_file() {
        return Err(McpGatewayError::ClientConfig(format!(
            "config path {} is not a regular file",
            path.display()
        )));
    }
    if meta.len() > MAX_CONFIG_FILE_BYTES as u64 {
        return Err(McpGatewayError::ClientConfig(format!(
            "config file exceeds 16 MiB limit: {}",
            path.display()
        )));
    }
    let mut data = Vec::with_capacity(usize::try_from(meta.len()).unwrap_or(0).min(65536));
    let limit = u64::try_from(MAX_CONFIG_FILE_BYTES + 1).unwrap_or(u64::MAX);
    file.by_ref().take(limit).read_to_end(&mut data)?;
    if data.len() > MAX_CONFIG_FILE_BYTES {
        return Err(McpGatewayError::ClientConfig(format!(
            "config file exceeds 16 MiB limit: {}",
            path.display()
        )));
    }
    if std::str::from_utf8(&data).is_err() {
        return Err(McpGatewayError::ClientConfig(format!(
            "config file {} is not valid UTF-8",
            path.display()
        )));
    }
    Ok(Some(data))
}

pub fn is_regular_file(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|m| m.is_file())
}

/// 剥离 UTF-8 BOM、单行注释（`//`）、块注释（`/* */`）与尾逗号，严格保留字符串字面量与换行。
pub fn strip_jsonc(raw: &str) -> String {
    let s = raw.strip_prefix('\u{FEFF}').unwrap_or(raw);
    let bytes = s.as_bytes();

    // 第一遍：字符串感知地移除 // 与 /* */ 注释
    let mut pass1 = String::with_capacity(s.len());
    let mut in_string = false;
    let mut escaped = false;
    let mut i = 0_usize;

    while i < bytes.len() {
        let ch = bytes.get(i).copied().unwrap_or(0);
        if in_string {
            if let Some(c) = s.get(i..).and_then(|sub| sub.chars().next()) {
                pass1.push(c);
                if escaped {
                    escaped = false;
                } else if c == '\\' {
                    escaped = true;
                } else if c == '"' {
                    in_string = false;
                }
                i += c.len_utf8();
            } else {
                break;
            }
            continue;
        }
        if ch == b'"' {
            in_string = true;
            pass1.push('"');
            i += 1;
            continue;
        }
        if ch == b'/' && bytes.get(i + 1) == Some(&b'/') {
            i += 2;
            while let Some(&b) = bytes.get(i) {
                if b == b'\n' || b == b'\r' {
                    break;
                }
                i += 1;
            }
            continue;
        }
        if ch == b'/' && bytes.get(i + 1) == Some(&b'*') {
            i += 2;
            while i < bytes.len() {
                let b = bytes.get(i).copied().unwrap_or(0);
                if b == b'*' && bytes.get(i + 1) == Some(&b'/') {
                    i += 2;
                    break;
                }
                if b == b'\r' || b == b'\n' {
                    pass1.push(b as char);
                }
                i += 1;
            }
            continue;
        }
        if let Some(c) = s.get(i..).and_then(|sub| sub.chars().next()) {
            pass1.push(c);
            i += c.len_utf8();
        } else {
            break;
        }
    }

    // 第二遍：字符串感知地移除紧邻 `}` 或 `]` 前的尾逗号
    let p1_bytes = pass1.as_bytes();
    let mut pass2 = String::with_capacity(pass1.len());
    in_string = false;
    escaped = false;
    let mut idx = 0_usize;
    while idx < p1_bytes.len() {
        let ch = p1_bytes.get(idx).copied().unwrap_or(0);
        if in_string {
            if let Some(c) = pass1.get(idx..).and_then(|sub| sub.chars().next()) {
                pass2.push(c);
                if escaped {
                    escaped = false;
                } else if c == '\\' {
                    escaped = true;
                } else if c == '"' {
                    in_string = false;
                }
                idx += c.len_utf8();
            } else {
                break;
            }
            continue;
        }
        if ch == b'"' {
            in_string = true;
            pass2.push('"');
            idx += 1;
            continue;
        }
        if ch == b',' {
            let mut look = idx + 1;
            while matches!(
                p1_bytes.get(look),
                Some(b' ' | b'\t' | b'\r' | b'\n')
            ) {
                look += 1;
            }
            if matches!(p1_bytes.get(look), Some(b'}' | b']')) {
                idx += 1;
                continue;
            }
        }
        if let Some(c) = pass1.get(idx..).and_then(|sub| sub.chars().next()) {
            pass2.push(c);
            idx += c.len_utf8();
        } else {
            break;
        }
    }

    pass2
}

/// 保持键插入顺序的 JSON 值表示，确保改写客户端配置时最小化 diff 且重复写入完全幂等。
#[derive(Debug, Clone, PartialEq)]
pub enum OrderedValue {
    Null,
    Bool(bool),
    Number(serde_json::Number),
    String(String),
    Array(Vec<OrderedValue>),
    Object(OrderedObject),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OrderedObject {
    entries: Vec<(String, OrderedValue)>,
}

impl OrderedObject {
    pub fn new() -> Self {
        Self {
            entries: Vec::new(),
        }
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn entries(&self) -> &[(String, OrderedValue)] {
        &self.entries
    }

    pub fn get(&self, key: &str) -> Option<&OrderedValue> {
        self.entries
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v)
    }

    pub fn get_mut(&mut self, key: &str) -> Option<&mut OrderedValue> {
        self.entries
            .iter_mut()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v)
    }

    pub fn set(&mut self, key: impl Into<String>, value: OrderedValue) {
        let k = key.into();
        for (existing_k, existing_v) in &mut self.entries {
            if *existing_k == k {
                *existing_v = value;
                return;
            }
        }
        self.entries.push((k, value));
    }

    pub fn delete(&mut self, key: &str) -> bool {
        if let Some(pos) = self.entries.iter().position(|(k, _)| k == key) {
            self.entries.remove(pos);
            true
        } else {
            false
        }
    }
}

impl OrderedValue {
    pub fn as_object(&self) -> Option<&OrderedObject> {
        match self {
            Self::Object(o) => Some(o),
            _ => None,
        }
    }

    pub fn as_object_mut(&mut self) -> Option<&mut OrderedObject> {
        match self {
            Self::Object(o) => Some(o),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Self::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn to_serde_value(&self) -> serde_json::Value {
        match self {
            Self::Null => serde_json::Value::Null,
            Self::Bool(b) => serde_json::Value::Bool(*b),
            Self::Number(n) => serde_json::Value::Number(n.clone()),
            Self::String(s) => serde_json::Value::String(s.clone()),
            Self::Array(items) => {
                serde_json::Value::Array(items.iter().map(Self::to_serde_value).collect())
            }
            Self::Object(obj) => {
                let mut map = serde_json::Map::with_capacity(obj.len());
                for (k, v) in obj.entries() {
                    map.insert(k.clone(), v.to_serde_value());
                }
                serde_json::Value::Object(map)
            }
        }
    }
}

/// 递归下降保序 JSONC 解析器（剥离注释与尾逗号后完整保留对象键顺序）。
pub fn parse_ordered_jsonc(raw: &[u8]) -> Result<OrderedValue, McpGatewayError> {
    let text = std::str::from_utf8(raw)
        .map_err(|err| McpGatewayError::ClientConfig(format!("invalid UTF-8 JSONC: {err}")))?;
    let stripped = strip_jsonc(text);
    if stripped.trim().is_empty() {
        return Ok(OrderedValue::Object(OrderedObject::new()));
    }
    let mut parser = JsonParser::new(&stripped);
    let val = parser.parse_value()?;
    parser.skip_ws();
    if parser.pos < parser.bytes.len() {
        return Err(McpGatewayError::ClientConfig(String::from(
            "unexpected trailing characters in JSONC",
        )));
    }
    Ok(val)
}

struct JsonParser<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
    depth: usize,
}

impl<'a> JsonParser<'a> {
    fn new(src: &'a str) -> Self {
        Self {
            src,
            bytes: src.as_bytes(),
            pos: 0,
            depth: 0,
        }
    }

    fn skip_ws(&mut self) {
        while matches!(
            self.bytes.get(self.pos),
            Some(b' ' | b'\t' | b'\r' | b'\n')
        ) {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(&mut self) -> Result<OrderedValue, McpGatewayError> {
        self.skip_ws();
        self.depth += 1;
        if self.depth > 128 {
            return Err(McpGatewayError::ClientConfig(String::from(
                "JSON nesting depth exceeds 128",
            )));
        }
        let res = match self.peek() {
            Some(b'{') => self.parse_object().map(OrderedValue::Object),
            Some(b'[') => self.parse_array().map(OrderedValue::Array),
            Some(b'"') => self.parse_string().map(OrderedValue::String),
            Some(b't') => self.expect_literal("true").map(|()| OrderedValue::Bool(true)),
            Some(b'f') => self
                .expect_literal("false")
                .map(|()| OrderedValue::Bool(false)),
            Some(b'n') => self.expect_literal("null").map(|()| OrderedValue::Null),
            Some(b'-' | b'0'..=b'9') => self.parse_number().map(OrderedValue::Number),
            other => Err(McpGatewayError::ClientConfig(format!(
                "unexpected JSON token {other:?} at byte {}",
                self.pos
            ))),
        };
        self.depth -= 1;
        res
    }

    fn expect_literal(&mut self, lit: &str) -> Result<(), McpGatewayError> {
        let rest = self.src.get(self.pos..).unwrap_or("");
        if rest.starts_with(lit) {
            self.pos += lit.len();
            Ok(())
        } else {
            Err(McpGatewayError::ClientConfig(format!(
                "expected {lit:?} at byte {}",
                self.pos
            )))
        }
    }

    fn parse_object(&mut self) -> Result<OrderedObject, McpGatewayError> {
        self.pos += 1; // '{'
        self.skip_ws();
        let mut obj = OrderedObject::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(obj);
        }
        loop {
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err(McpGatewayError::ClientConfig(format!(
                    "expected object string key at byte {}",
                    self.pos
                )));
            }
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(McpGatewayError::ClientConfig(format!(
                    "expected ':' after key {key:?} at byte {}",
                    self.pos
                )));
            }
            self.pos += 1;
            let val = self.parse_value()?;
            obj.set(key, val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b'}') => {
                    self.pos += 1;
                    break;
                }
                _ => {
                    return Err(McpGatewayError::ClientConfig(format!(
                        "expected ',' or '}}' at byte {}",
                        self.pos
                    )));
                }
            }
        }
        Ok(obj)
    }

    fn parse_array(&mut self) -> Result<Vec<OrderedValue>, McpGatewayError> {
        self.pos += 1; // '['
        self.skip_ws();
        let mut items = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(items);
        }
        loop {
            let val = self.parse_value()?;
            items.push(val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b']') => {
                    self.pos += 1;
                    break;
                }
                _ => {
                    return Err(McpGatewayError::ClientConfig(format!(
                        "expected ',' or ']' at byte {}",
                        self.pos
                    )));
                }
            }
        }
        Ok(items)
    }

    fn parse_string(&mut self) -> Result<String, McpGatewayError> {
        let start = self.pos;
        self.pos += 1; // opening '"'
        let mut escaped = false;
        while let Some(&b) = self.bytes.get(self.pos) {
            if escaped {
                escaped = false;
                self.pos += 1;
                continue;
            }
            if b == b'\\' {
                escaped = true;
                self.pos += 1;
                continue;
            }
            if b == b'"' {
                self.pos += 1;
                let slice = self.src.get(start..self.pos).unwrap_or("\"\"");
                return serde_json::from_str::<String>(slice).map_err(|err| {
                    McpGatewayError::ClientConfig(format!("invalid JSON string escape: {err}"))
                });
            }
            self.pos += 1;
        }
        Err(McpGatewayError::ClientConfig(String::from(
            "unterminated JSON string",
        )))
    }

    fn parse_number(&mut self) -> Result<serde_json::Number, McpGatewayError> {
        let start = self.pos;
        while let Some(&b) = self.bytes.get(self.pos) {
            if b.is_ascii_digit() || matches!(b, b'-' | b'+' | b'.' | b'e' | b'E') {
                self.pos += 1;
            } else {
                break;
            }
        }
        let slice = self.src.get(start..self.pos).unwrap_or("");
        serde_json::from_str::<serde_json::Number>(slice).map_err(|err| {
            McpGatewayError::ClientConfig(format!("invalid JSON number {slice:?}: {err}"))
        })
    }
}

/// 将保序 JSON 文档格式化为 2 空格缩进、末尾带换行的清洁 JSON。
pub fn marshal_ordered_json_indent(val: &OrderedValue) -> Result<Vec<u8>, McpGatewayError> {
    let mut out = String::with_capacity(256);
    write_ordered_indented(&mut out, val, 0)?;
    out.push('\n');
    Ok(out.into_bytes())
}

fn write_ordered_indented(
    out: &mut String,
    val: &OrderedValue,
    indent: usize,
) -> Result<(), McpGatewayError> {
    match val {
        OrderedValue::Null => out.push_str("null"),
        OrderedValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        OrderedValue::Number(n) => out.push_str(&n.to_string()),
        OrderedValue::String(s) => {
            let encoded = serde_json::to_string(s)
                .map_err(|err| McpGatewayError::ClientConfig(format!("encode json string: {err}")))?;
            out.push_str(&encoded);
        }
        OrderedValue::Array(items) => {
            if items.is_empty() {
                out.push_str("[]");
                return Ok(());
            }
            out.push_str("[\n");
            for (idx, item) in items.iter().enumerate() {
                push_indent(out, indent + 1);
                write_ordered_indented(out, item, indent + 1)?;
                if idx + 1 < items.len() {
                    out.push(',');
                }
                out.push('\n');
            }
            push_indent(out, indent);
            out.push(']');
        }
        OrderedValue::Object(obj) => {
            if obj.is_empty() {
                out.push_str("{}");
                return Ok(());
            }
            out.push_str("{\n");
            let entries = obj.entries();
            for (idx, (k, v)) in entries.iter().enumerate() {
                push_indent(out, indent + 1);
                let encoded_k = serde_json::to_string(k).map_err(|err| {
                    McpGatewayError::ClientConfig(format!("encode json key: {err}"))
                })?;
                out.push_str(&encoded_k);
                out.push_str(": ");
                write_ordered_indented(out, v, indent + 1)?;
                if idx + 1 < entries.len() {
                    out.push(',');
                }
                out.push('\n');
            }
            push_indent(out, indent);
            out.push('}');
        }
    }
    Ok(())
}

fn push_indent(out: &mut String, level: usize) {
    for _ in 0..level {
        out.push_str("  ");
    }
}
