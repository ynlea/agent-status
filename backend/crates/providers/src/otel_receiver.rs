//! 本机 OTLP/HTTP JSON 接收器：把 Codex 等代理推送的遥测批量落盘为 JSONL，
//! 复用 `otel.rs` 的增量解析与 15 秒窗口计时补丁回填通道。

use std::fs::OpenOptions;
use std::io::Write;
use std::path::PathBuf;
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_BODY_BYTES: usize = 8 * 1024 * 1024;
const REQUEST_READ_TIMEOUT: Duration = Duration::from_secs(15);

/// 启动后台 OTLP/HTTP JSON 接收器；`shutdown` 收到 `true` 时优雅退出。
pub async fn run_otel_receiver(
    listen: String,
    out_path: PathBuf,
    mut shutdown: watch::Receiver<bool>,
) -> std::io::Result<()> {
    let listener = TcpListener::bind(&listen).await?;
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    // 预先建出落盘文件，让用量发现阶段能把游标挂上（发现后才会被保留）。
    if !out_path.exists() {
        OpenOptions::new()
            .create(true)
            .append(true)
            .open(&out_path)?;
    }

    loop {
        tokio::select! {
            changed = shutdown.changed() => {
                if changed.is_err() || *shutdown.borrow() {
                    break;
                }
            }
            accepted = listener.accept() => {
                let Ok((stream, _peer)) = accepted else { continue; };
                let target = out_path.clone();
                tokio::spawn(async move {
                    if let Err(err) = handle_connection(stream, target).await {
                        tracing::debug!(error = %err, "OTLP 接收器处理请求失败");
                    }
                });
            }
        }
    }
    Ok(())
}

async fn handle_connection(mut stream: TcpStream, out_path: PathBuf) -> std::io::Result<()> {
    let Some(request) = read_request(&mut stream).await? else {
        return Ok(());
    };
    let mut status = "200 OK";
    let body: &[u8] = b"{}";
    if !request.path.starts_with("/v1/logs") && !request.path.starts_with("/v1/metrics") {
        status = "404 Not Found";
    } else if request.body.is_empty() {
        status = "400 Bad Request";
    } else if append_payload(&out_path, &request.body).is_err() {
        status = "500 Internal Server Error";
    }
    let head = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await?;
    Ok(())
}

struct HttpRequest {
    path: String,
    body: Vec<u8>,
}

/// 读取一次 HTTP/1.1 请求（支持 Content-Length 与 Transfer-Encoding: chunked）。
async fn read_request(stream: &mut TcpStream) -> std::io::Result<Option<HttpRequest>> {
    let mut buf: Vec<u8> = Vec::with_capacity(8 * 1024);
    let header_end = loop {
        if let Some(pos) = find_header_end(&buf) {
            break pos;
        }
        if buf.len() >= MAX_HEADER_BYTES {
            return Ok(None);
        }
        let mut chunk = [0_u8; 4096];
        let read = match tokio::time::timeout(REQUEST_READ_TIMEOUT, stream.read(&mut chunk)).await {
            Ok(Ok(n)) => n,
            Ok(Err(_)) | Err(_) => return Ok(None),
        };
        if read == 0 {
            return Ok(None);
        }
        if let Some(slice) = chunk.get(..read) {
            buf.extend_from_slice(slice);
        }
    };

    let head = String::from_utf8_lossy(buf.get(..header_end).unwrap_or_default()).to_string();
    let mut lines = head.split("\r\n");
    let request_line = lines.next().unwrap_or_default();
    let mut parts = request_line.split_whitespace();
    let _method = parts.next().unwrap_or_default().to_ascii_uppercase();
    let path = parts.next().unwrap_or_default().to_owned();

    let mut content_length: Option<usize> = None;
    let mut chunked = false;
    for line in lines {
        let Some((name, value)) = line.split_once(':') else {
            continue;
        };
        let name = name.trim().to_ascii_lowercase();
        let value = value.trim();
        if name == "content-length" {
            content_length = value.parse::<usize>().ok();
        } else if name == "transfer-encoding" {
            chunked = value.to_ascii_lowercase().contains("chunked");
        }
    }

    let mut rest = buf.get(header_end + 4..).unwrap_or_default().to_vec();

    let body = if chunked {
        read_chunked_body(stream, &mut rest).await?
    } else {
        let len = content_length.unwrap_or(0).min(MAX_BODY_BYTES);
        while rest.len() < len {
            let mut chunk = [0_u8; 8192];
            let read =
                match tokio::time::timeout(REQUEST_READ_TIMEOUT, stream.read(&mut chunk)).await {
                    Ok(Ok(n)) => n,
                    Ok(Err(_)) | Err(_) => break,
                };
            if read == 0 {
                break;
            }
            if let Some(slice) = chunk.get(..read) {
                rest.extend_from_slice(slice);
            }
        }
        rest.truncate(len);
        rest
    };

    Ok(Some(HttpRequest { path, body }))
}

async fn read_chunked_body(stream: &mut TcpStream, rest: &mut Vec<u8>) -> std::io::Result<Vec<u8>> {
    let mut out: Vec<u8> = Vec::new();
    loop {
        let line_end = loop {
            if let Some(pos) = find_crlf(rest) {
                break pos;
            }
            if rest.len() > MAX_HEADER_BYTES {
                return Ok(out);
            }
            let mut chunk = [0_u8; 4096];
            let read =
                match tokio::time::timeout(REQUEST_READ_TIMEOUT, stream.read(&mut chunk)).await {
                    Ok(Ok(n)) => n,
                    Ok(Err(_)) | Err(_) => return Ok(out),
                };
            if read == 0 {
                return Ok(out);
            }
            if let Some(slice) = chunk.get(..read) {
                rest.extend_from_slice(slice);
            }
        };
        let size_text = String::from_utf8_lossy(rest.get(..line_end).unwrap_or_default());
        let size_hex = size_text
            .split(';')
            .next()
            .unwrap_or_default()
            .trim()
            .to_owned();
        let size = usize::from_str_radix(&size_hex, 16).unwrap_or(0);
        let body_start = line_end + 2;
        if size == 0 {
            return Ok(out);
        }
        if out.len().saturating_add(size) > MAX_BODY_BYTES {
            return Ok(out);
        }
        while rest.len() < body_start + size + 2 {
            let mut chunk = [0_u8; 8192];
            let read =
                match tokio::time::timeout(REQUEST_READ_TIMEOUT, stream.read(&mut chunk)).await {
                    Ok(Ok(n)) => n,
                    Ok(Err(_)) | Err(_) => return Ok(out),
                };
            if read == 0 {
                return Ok(out);
            }
            if let Some(slice) = chunk.get(..read) {
                rest.extend_from_slice(slice);
            }
        }
        if let Some(data) = rest.get(body_start..body_start + size) {
            out.extend_from_slice(data);
        }
        rest.drain(..body_start + size + 2);
    }
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn find_crlf(buf: &[u8]) -> Option<usize> {
    buf.windows(2).position(|w| w == b"\r\n")
}

#[cfg(test)]
mod tests {
    use super::compact_payload_line;

    #[test]
    fn compact_payload_line_flattens_pretty_json() -> Result<(), Box<dyn std::error::Error>> {
        let body = b"{\n  \"resourceLogs\": [\n    {\"scopeLogs\": []}\n  ]\n}\n";
        let line = compact_payload_line(body);
        let text = String::from_utf8_lossy(&line).to_string();
        assert_eq!(text.matches('\n').count(), 1);
        assert!(text.ends_with('\n'));
        let parsed: serde_json::Value = serde_json::from_str(text.trim())?;
        assert!(parsed.get("resourceLogs").is_some());
        Ok(())
    }
}

fn append_payload(path: &PathBuf, body: &[u8]) -> std::io::Result<()> {
    let mut file = OpenOptions::new().create(true).append(true).open(path)?;
    file.write_all(&compact_payload_line(body))?;
    file.flush()
}

/// 将 OTLP JSON（可能是多行缩进格式）压缩成一行，保证增量解析能按行消费。
pub fn compact_payload_line(body: &[u8]) -> Vec<u8> {
    let mut out = match serde_json::from_slice::<serde_json::Value>(body) {
        Ok(value) => serde_json::to_vec(&value).unwrap_or_else(|_| body.to_vec()),
        Err(_) => body.to_vec(),
    };
    out.retain(|b| !matches!(b, b'\n' | b'\r'));
    let trimmed_len = out
        .iter()
        .rposition(|b| !b.is_ascii_whitespace())
        .map_or(0, |idx| idx + 1);
    out.truncate(trimmed_len);
    out.push(b'\n');
    out
}
