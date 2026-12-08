mod cli;
mod diff;
mod http;
mod index;
mod protocol;

use protocol::{
    CancelParams, CliRunParams, FimCompleteParams, InlineDiffParams, RpcRequest, RpcResponse,
    WorkspaceSearchParams,
};
use serde_json::json;
use std::collections::HashMap;
use std::sync::Arc;
use tokio::io::{self, AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{mpsc, Mutex};
use tokio::task::JoinHandle;

#[tokio::main]
async fn main() {
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();

    let writer = tokio::spawn(async move {
        let mut stdout = io::stdout();
        while let Some(line) = rx.recv().await {
            if stdout.write_all(line.as_bytes()).await.is_err() {
                break;
            }
            if stdout.write_all(b"\n").await.is_err() {
                break;
            }
            let _ = stdout.flush().await;
        }
    });

    let client = Arc::new(http::build_http_client());
    let inflight: Arc<Mutex<HashMap<u64, JoinHandle<()>>>> = Arc::new(Mutex::new(HashMap::new()));

    let mut lines = BufReader::new(io::stdin()).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        if line.trim().is_empty() {
            continue;
        }
        let req: RpcRequest = match serde_json::from_str(&line) {
            Ok(r) => r,
            Err(e) => {
                let err_resp = RpcResponse::err(0, -32700, format!("parse_error: {e}"));
                if let Ok(s) = serde_json::to_string(&err_resp) {
                    let _ = tx.send(s);
                }
                continue;
            }
        };

        if req.method == "cancel" {
            if let Ok(p) = serde_json::from_value::<CancelParams>(req.params.clone()) {
                if let Some(handle) = inflight.lock().await.remove(&p.id) {
                    handle.abort();
                }
            }
            if let Ok(s) = serde_json::to_string(&RpcResponse::ok(req.id, json!({ "cancelled": true }))) {
                let _ = tx.send(s);
            }
            continue;
        }

        let tx_task = tx.clone();
        let client_task = Arc::clone(&client);
        let inflight_task = Arc::clone(&inflight);
        let req_id = req.id;

        let handle = tokio::spawn(async move {
            let resp = dispatch(req_id, &req.method, req.params, client_task, tx_task.clone()).await;
            inflight_task.lock().await.remove(&req_id);
            if let Ok(s) = serde_json::to_string(&resp) {
                let _ = tx_task.send(s);
            }
        });

        inflight.lock().await.insert(req_id, handle);
    }

    drop(tx);
    let _ = writer.await;
}

async fn dispatch(
    id: u64,
    method: &str,
    params: serde_json::Value,
    client: Arc<reqwest::Client>,
    tx: mpsc::UnboundedSender<String>,
) -> RpcResponse {
    match method {
        "health" => RpcResponse::ok(
            id,
            json!({
                "ok": true,
                "version": env!("CARGO_PKG_VERSION"),
            }),
        ),
        "diff/inline" => match serde_json::from_value::<InlineDiffParams>(params) {
            Ok(p) => {
                let res = diff::inline_diff(&p.old_line, &p.new_line);
                RpcResponse::ok(id, serde_json::to_value(res).unwrap_or(json!({})))
            }
            Err(e) => RpcResponse::err(id, -32602, format!("invalid_params: {e}")),
        },
        "workspace/search" => match serde_json::from_value::<WorkspaceSearchParams>(params) {
            Ok(p) => {
                let hits = tokio::task::spawn_blocking(move || index::workspace_search(&p))
                    .await
                    .unwrap_or_default();
                RpcResponse::ok(id, json!({ "hits": hits }))
            }
            Err(e) => RpcResponse::err(id, -32602, format!("invalid_params: {e}")),
        },
        "fim/complete" => match serde_json::from_value::<FimCompleteParams>(params) {
            Ok(p) => match http::complete_fim(&client, id, p, tx).await {
                Ok(res) => RpcResponse::ok(id, serde_json::to_value(res).unwrap_or(json!({}))),
                Err(e) => RpcResponse::err(id, -32000, e),
            },
            Err(e) => RpcResponse::err(id, -32602, format!("invalid_params: {e}")),
        },
        "cli/run" => match serde_json::from_value::<CliRunParams>(params) {
            Ok(p) => match cli::run_cli(p).await {
                Ok(text) => RpcResponse::ok(id, json!({ "text": text })),
                Err(e) => RpcResponse::err(id, -32000, e),
            },
            Err(e) => RpcResponse::err(id, -32602, format!("invalid_params: {e}")),
        },
        _ => RpcResponse::err(id, -32601, format!("method_not_found: {method}")),
    }
}
