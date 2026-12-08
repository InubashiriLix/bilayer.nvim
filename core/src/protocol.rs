use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Deserialize)]
pub struct RpcRequest {
    pub id: u64,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Serialize)]
pub struct RpcError {
    pub code: i32,
    pub message: String,
}

#[derive(Debug, Serialize)]
pub struct RpcResponse {
    pub id: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<RpcError>,
}

#[derive(Debug, Serialize)]
pub struct RpcNotification {
    pub method: &'static str,
    pub params: Value,
}

impl RpcResponse {
    pub fn ok(id: u64, result: Value) -> Self {
        Self {
            id,
            result: Some(result),
            error: None,
        }
    }

    pub fn err(id: u64, code: i32, message: impl Into<String>) -> Self {
        Self {
            id,
            result: None,
            error: Some(RpcError {
                code,
                message: message.into(),
            }),
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct CancelParams {
    pub id: u64,
}

#[derive(Debug, Deserialize)]
pub struct InlineDiffParams {
    pub old_line: String,
    pub new_line: String,
}

#[derive(Debug, Deserialize)]
pub struct WorkspaceSearchParams {
    pub root: String,
    pub query: String,
    #[serde(default = "default_max_items")]
    pub max_items: usize,
    #[serde(default = "default_max_chars")]
    pub max_chars: usize,
    #[serde(default)]
    pub exclude_path: Option<String>,
}

fn default_max_items() -> usize {
    6
}

fn default_max_chars() -> usize {
    6000
}

#[derive(Debug, Deserialize)]
pub struct FimCompleteParams {
    pub end_point: String,
    #[serde(default)]
    pub api_key: String,
    #[serde(default)]
    pub headers: Option<serde_json::Map<String, Value>>,
    pub body: Value,
    #[serde(default = "default_timeout_ms")]
    pub timeout_ms: u64,
}

fn default_timeout_ms() -> u64 {
    8000
}

#[derive(Debug, Deserialize)]
pub struct CliRunParams {
    pub prompt: String,
    #[serde(default)]
    pub preset: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub cmd: Option<Vec<String>>,
    #[serde(default)]
    pub extra_args: Vec<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default = "default_cli_timeout_ms")]
    pub timeout_ms: u64,
    #[serde(default = "default_true")]
    pub strip_fence: bool,
}

fn default_cli_timeout_ms() -> u64 {
    20000
}

fn default_true() -> bool {
    true
}
