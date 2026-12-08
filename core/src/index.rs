use crate::protocol::WorkspaceSearchParams;
use ignore::WalkBuilder;
use serde::Serialize;
use std::collections::HashSet;
use std::fs;
use std::path::Path;

#[derive(Debug, Serialize)]
pub struct SearchHit {
    pub path: String,
    pub rel_path: String,
    pub start_row: usize,
    pub end_row: usize,
    pub text: String,
    pub score: usize,
}

fn extract_tokens(query: &str) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut tokens = Vec::new();
    let mut cur = String::new();
    for ch in query.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            cur.push(ch);
        } else if !cur.is_empty() {
            if cur.len() >= 2 && seen.insert(cur.clone()) {
                tokens.push(cur.clone());
            }
            cur.clear();
        }
    }
    if cur.len() >= 2 && seen.insert(cur.clone()) {
        tokens.push(cur);
    }
    tokens
}

fn is_sensitive_path(path: &Path) -> bool {
    for comp in path.components() {
        if let Some(s) = comp.as_os_str().to_str() {
            let lower = s.to_ascii_lowercase();
            if lower == ".env"
                || lower.starts_with(".env.")
                || lower == ".git"
                || lower == "node_modules"
                || lower == "target"
                || lower.ends_with(".pem")
                || lower.ends_with(".key")
            {
                return true;
            }
        }
    }
    false
}

/// Fast multi-gitignore-aware workspace search returning top-K matching snippets.
pub fn workspace_search(params: &WorkspaceSearchParams) -> Vec<SearchHit> {
    let root = Path::new(&params.root);
    if !root.is_dir() {
        return Vec::new();
    }
    let tokens = extract_tokens(&params.query);
    if tokens.is_empty() {
        return Vec::new();
    }

    let exclude = params.exclude_path.as_deref().map(Path::new);
    let mut hits = Vec::new();

    let walker = WalkBuilder::new(root)
        .hidden(true)
        .git_ignore(true)
        .git_global(true)
        .git_exclude(true)
        .max_filesize(Some(256 * 1024))
        .build();

    for entry in walker.flatten() {
        let path = entry.path();
        if !path.is_file() || is_sensitive_path(path) {
            continue;
        }
        if let Some(ex) = exclude {
            if path == ex {
                continue;
            }
        }
        let Ok(content) = fs::read_to_string(path) else {
            continue;
        };
        if content.contains('\0') {
            continue;
        }

        let lines: Vec<&str> = content.lines().collect();
        let mut best_line = 0usize;
        let mut best_score = 0usize;
        let mut total_score = 0usize;

        for (idx, line) in lines.iter().enumerate() {
            let mut line_score = 0usize;
            for tok in &tokens {
                if line.contains(tok.as_str()) {
                    line_score += 1;
                }
            }
            if line_score > 0 {
                total_score += line_score;
                if line_score > best_score {
                    best_score = line_score;
                    best_line = idx;
                }
            }
        }

        if total_score == 0 {
            continue;
        }

        let start_row = best_line.saturating_sub(6);
        let end_row = (best_line + 7).min(lines.len());
        let text = lines[start_row..end_row].join("\n");
        let rel_path = path
            .strip_prefix(root)
            .unwrap_or(path)
            .to_string_lossy()
            .into_owned();

        hits.push(SearchHit {
            path: path.to_string_lossy().into_owned(),
            rel_path,
            start_row,
            end_row,
            text,
            score: total_score,
        });
    }

    hits.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.rel_path.cmp(&b.rel_path)));

    let mut out = Vec::new();
    let mut used_chars = 0usize;
    for hit in hits {
        if out.len() >= params.max_items {
            break;
        }
        if used_chars + hit.text.len() > params.max_chars && !out.is_empty() {
            continue;
        }
        used_chars += hit.text.len();
        out.push(hit);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn respects_gitignore_and_ranks_matches() {
        let dir = std::env::temp_dir().join(format!(
            "bilayer_core_idx_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(dir.join(".git")).unwrap();
        fs::write(dir.join(".gitignore"), "ignored.lua\n").unwrap();
        fs::write(dir.join("ignored.lua"), "local compute_total = 999\n").unwrap();
        fs::write(dir.join("main.lua"), "local x = compute_total(items)\n").unwrap();

        let hits = workspace_search(&WorkspaceSearchParams {
            root: dir.to_string_lossy().into_owned(),
            query: "compute_total items".to_string(),
            max_items: 5,
            max_chars: 4000,
            exclude_path: None,
        });
        let _ = fs::remove_dir_all(&dir);

        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].rel_path, "main.lua");
        assert!(hits[0].text.contains("compute_total"));
    }
}
