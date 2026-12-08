use serde::Serialize;
use similar::TextDiff;

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct InlineSpan {
    pub del_start: usize,
    pub del_end: usize,
    pub ins_text: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct InlineDiffResult {
    pub del_start: usize,
    pub del_end: usize,
    pub ins_text: String,
    pub common_bytes: usize,
    pub spans: Vec<InlineSpan>,
}

fn floor_char_boundary(s: &str, mut idx: usize) -> usize {
    if idx >= s.len() {
        return s.len();
    }
    while idx > 0 && !s.is_char_boundary(idx) {
        idx -= 1;
    }
    idx
}

/// Compute UTF-8 safe inline diff span for single-line preview rendering.
pub fn inline_diff(old_line: &str, new_line: &str) -> InlineDiffResult {
    let old_bytes = old_line.as_bytes();
    let new_bytes = new_line.as_bytes();
    let min_len = old_bytes.len().min(new_bytes.len());

    let mut prefix = 0usize;
    while prefix < min_len && old_bytes[prefix] == new_bytes[prefix] {
        prefix += 1;
    }
    prefix = floor_char_boundary(old_line, prefix);

    let max_suffix = min_len.saturating_sub(prefix);
    let mut suffix = 0usize;
    while suffix < max_suffix
        && old_bytes[old_bytes.len() - 1 - suffix] == new_bytes[new_bytes.len() - 1 - suffix]
    {
        suffix += 1;
    }
    let del_end_raw = old_bytes.len().saturating_sub(suffix);
    let mut del_end = del_end_raw;
    while del_end < old_line.len() && !old_line.is_char_boundary(del_end) {
        del_end += 1;
    }
    let adjusted_suffix = old_line.len().saturating_sub(del_end);
    let ins_end = new_line.len().saturating_sub(adjusted_suffix);
    let ins_text = if ins_end >= prefix && new_line.is_char_boundary(ins_end) {
        new_line[prefix..ins_end].to_string()
    } else {
        let safe_ins_end = floor_char_boundary(new_line, ins_end.max(prefix));
        new_line[prefix..safe_ins_end].to_string()
    };

    let mut spans = Vec::new();
    let mut word_diff_old = prefix;
    for op in TextDiff::from_words(&old_line[prefix..del_end], &ins_text).ops() {
        let old_range = op.old_range();
        let new_range = op.new_range();
        let ds = prefix + old_range.start;
        let de = prefix + old_range.end;
        let ins_slice = &ins_text[new_range.start..new_range.end];
        if ds != de || !ins_slice.is_empty() {
            spans.push(InlineSpan {
                del_start: ds,
                del_end: de,
                ins_text: ins_slice.to_string(),
            });
        }
        word_diff_old = word_diff_old.max(de);
    }
    if spans.is_empty() && (prefix != del_end || !ins_text.is_empty()) {
        spans.push(InlineSpan {
            del_start: prefix,
            del_end,
            ins_text: ins_text.clone(),
        });
    }

    InlineDiffResult {
        del_start: prefix,
        del_end,
        ins_text,
        common_bytes: prefix + adjusted_suffix,
        spans,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn single_word_rename() {
        let res = inline_diff("local user_id = 1", "local account_id = 1");
        assert_eq!(res.del_start, 6);
        assert_eq!(res.del_end, 10);
        assert_eq!(res.ins_text, "account");
        assert!(res.common_bytes > 0);
    }

    #[test]
    fn utf8_boundaries_are_never_split() {
        let res = inline_diff("let 名字 = foo()", "let 名字 = bar()");
        assert_eq!(&"let 名字 = foo()"[res.del_start..res.del_end], "foo");
        assert_eq!(res.ins_text, "bar");
    }
}
