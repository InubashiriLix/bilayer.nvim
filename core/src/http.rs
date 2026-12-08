use crate::protocol::{FimCompleteParams, RpcNotification};
use futures_util::StreamExt;
use reqwest::header::{HeaderMap, HeaderName, HeaderValue, AUTHORIZATION, CONTENT_TYPE};
use reqwest::Client;
use serde::Serialize;
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::UnboundedSender;

#[derive(Debug, Serialize)]
pub struct FimCompleteResult {
    pub text: String,
    pub ttft_ms: Option<u64>,
    pub elapsed_ms: u64,
    pub finish_reason: Option<String>,
    pub usage: Option<Value>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum SseEvent {
    Delta(String, Option<String>, Option<Value>),
    Done,
}

/// Extract text delta from a single OpenAI-compatible SSE `data:` line.
pub fn parse_sse_data_line(line: &str) -> Option<SseEvent> {
    let trimmed = line.trim();
    let payload = trimmed.strip_prefix("data:")?.trim();
    if payload == "[DONE]" {
        return Some(SseEvent::Done);
    }
    let val: Value = serde_json::from_str(payload).ok()?;
    let usage = val.get("usage").cloned();
    let choice = val.get("choices")?.get(0)?;
    let finish = choice
        .get("finish_reason")
        .and_then(|v| v.as_str())
        .map(ToString::to_string);
    let text = choice
        .get("text")
        .and_then(|v| v.as_str())
        .or_else(|| {
            choice
                .get("delta")
                .and_then(|d| d.get("content"))
                .and_then(|v| v.as_str())
        })
        .unwrap_or("")
        .to_string();
    Some(SseEvent::Delta(text, finish, usage))
}

pub fn build_http_client() -> Client {
    Client::builder()
        .pool_max_idle_per_host(8)
        .tcp_keepalive(Duration::from_secs(30))
        .build()
        .expect("reqwest client")
}

pub async fn complete_fim(
    client: &Client,
    req_id: u64,
    params: FimCompleteParams,
    tx: UnboundedSender<String>,
) -> Result<FimCompleteResult, String> {
    let started = Instant::now();
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    if !params.api_key.is_empty() {
        let bearer = format!("Bearer {}", params.api_key);
        if let Ok(val) = HeaderValue::from_str(&bearer) {
            headers.insert(AUTHORIZATION, val);
        }
    }
    if let Some(extra) = params.headers {
        for (k, v) in extra {
            if let (Ok(name), Some(s)) = (HeaderName::from_bytes(k.as_bytes()), v.as_str()) {
                if let Ok(val) = HeaderValue::from_str(s) {
                    headers.insert(name, val);
                }
            }
        }
    }

    let resp = client
        .post(&params.end_point)
        .headers(headers)
        .timeout(Duration::from_millis(params.timeout_ms))
        .json(&params.body)
        .send()
        .await
        .map_err(|e| format!("http_send_error: {e}"))?;

    if !resp.status().is_success() {
        let status = resp.status();
        let body_text = resp.text().await.unwrap_or_default();
        return Err(format!("http_status_{}: {}", status.as_u16(), body_text));
    }

    let stream_mode = params
        .body
        .get("stream")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    if !stream_mode {
        let val: Value = resp
            .json()
            .await
            .map_err(|e| format!("http_json_error: {e}"))?;
        let choice = val
            .get("choices")
            .and_then(|c| c.get(0))
            .ok_or_else(|| "missing_choices".to_string())?;
        let text = choice
            .get("text")
            .and_then(|v| v.as_str())
            .or_else(|| {
                choice
                    .get("message")
                    .and_then(|m| m.get("content"))
                    .and_then(|v| v.as_str())
            })
            .unwrap_or("")
            .to_string();
        let finish_reason = choice
            .get("finish_reason")
            .and_then(|v| v.as_str())
            .map(ToString::to_string);
        let usage = val.get("usage").cloned();
        let elapsed_ms = started.elapsed().as_millis() as u64;
        return Ok(FimCompleteResult {
            text,
            ttft_ms: Some(elapsed_ms),
            elapsed_ms,
            finish_reason,
            usage,
        });
    }

    let mut stream = resp.bytes_stream();
    let mut buf = String::new();
    let mut full_text = String::new();
    let mut ttft_ms = None;
    let mut finish_reason = None;
    let mut usage = None;

    while let Some(chunk_res) = stream.next().await {
        let chunk = chunk_res.map_err(|e| format!("http_stream_error: {e}"))?;
        buf.push_str(&String::from_utf8_lossy(&chunk));

        while let Some(pos) = buf.find('\n') {
            let line = buf[..pos].to_string();
            buf.drain(..=pos);
            if let Some(ev) = parse_sse_data_line(&line) {
                match ev {
                    SseEvent::Done => break,
                    SseEvent::Delta(delta, finish, u) => {
                        if let Some(f) = finish {
                            finish_reason = Some(f);
                        }
                        if u.is_some() {
                            usage = u;
                        }
                        if !delta.is_empty() {
                            if ttft_ms.is_none() {
                                ttft_ms = Some(started.elapsed().as_millis() as u64);
                            }
                            full_text.push_str(&delta);
                            let notif = RpcNotification {
                                method: "fim/delta",
                                params: json!({ "id": req_id, "delta": delta }),
                            };
                            if let Ok(serialized) = serde_json::to_string(&notif) {
                                let _ = tx.send(serialized);
                            }
                        }
                    }
                }
            }
        }
    }

    Ok(FimCompleteResult {
        text: full_text,
        ttft_ms,
        elapsed_ms: started.elapsed().as_millis() as u64,
        finish_reason,
        usage,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_fim_and_chat_sse_lines() {
        assert_eq!(parse_sse_data_line("data: [DONE]"), Some(SseEvent::Done));
        let fim = parse_sse_data_line(r#"data: {"choices":[{"text":"foo()","finish_reason":null}]}"#);
        assert_eq!(fim, Some(SseEvent::Delta("foo()".into(), None, None)));
        let chat = parse_sse_data_line(
            r#"data: {"choices":[{"delta":{"content":"bar"},"finish_reason":"stop"}]}"#,
        );
        assert_eq!(
            chat,
            Some(SseEvent::Delta("bar".into(), Some("stop".into()), None))
        );
    }
}
