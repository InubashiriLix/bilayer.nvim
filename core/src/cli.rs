use crate::protocol::CliRunParams;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

pub fn build_command(params: &CliRunParams) -> Result<Vec<String>, String> {
    let mut argv = if let Some(cmd) = &params.cmd {
        if cmd.is_empty() {
            return Err("empty_cli_cmd".into());
        }
        cmd.clone()
    } else {
        let preset = params.preset.as_deref().unwrap_or("gemini");
        let mut base = match preset {
            "gemini" => vec![
                "gemini".into(),
                "-p".into(),
                "".into(),
                "--approval-mode".into(),
                "plan".into(),
            ],
            "opencode" => vec!["opencode".into(), "run".into()],
            "codex" => vec![
                "codex".into(),
                "exec".into(),
                "--skip-git-repo-check".into(),
                "-".into(),
            ],
            other => return Err(format!("unknown_cli_preset: {other}")),
        };
        if let Some(model) = &params.model {
            if !model.is_empty() {
                base.push("-m".into());
                base.push(model.clone());
            }
        }
        base
    };

    for arg in &params.extra_args {
        if !arg.is_empty() {
            argv.push(arg.clone());
        }
    }
    Ok(argv)
}

pub fn strip_code_fence(text: &str) -> String {
    let trimmed = text.trim();
    if let Some(rest) = trimmed.strip_prefix("```") {
        if let Some(nl) = rest.find('\n') {
            let after_lang = &rest[nl + 1..];
            if let Some(body) = after_lang.strip_suffix("```") {
                return body.trim().to_string();
            }
        }
    }
    trimmed.to_string()
}

pub async fn run_cli(params: CliRunParams) -> Result<String, String> {
    let argv = build_command(&params)?;
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if let Some(cwd) = &params.cwd {
        if !cwd.is_empty() {
            cmd.current_dir(cwd);
        }
    }

    let mut child = cmd.spawn().map_err(|e| format!("cli_spawn_failed: {e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(params.prompt.as_bytes()).await;
        let _ = stdin.shutdown().await;
    }

    let output = tokio::time::timeout(
        Duration::from_millis(params.timeout_ms),
        child.wait_with_output(),
    )
    .await
    .map_err(|_| "cli_timeout".to_string())?
    .map_err(|e| format!("cli_wait_error: {e}"))?;

    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(if err.is_empty() {
            format!("cli_exit_{}", output.status.code().unwrap_or(-1))
        } else {
            err
        });
    }

    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    Ok(if params.strip_fence {
        strip_code_fence(&stdout)
    } else {
        stdout.trim().to_string()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_preset_commands_and_strips_fences() {
        let argv = build_command(&CliRunParams {
            prompt: String::new(),
            preset: Some("gemini".into()),
            model: Some("gemini-2.5-pro".into()),
            cmd: None,
            extra_args: vec![],
            cwd: None,
            timeout_ms: 1000,
            strip_fence: true,
        })
        .unwrap();
        assert_eq!(
            argv,
            vec![
                "gemini",
                "-p",
                "",
                "--approval-mode",
                "plan",
                "-m",
                "gemini-2.5-pro"
            ]
        );
        assert_eq!(
            strip_code_fence("```json\n{\"none\":true}\n```"),
            "{\"none\":true}"
        );
    }
}
