#!/usr/bin/env python3
"""Build the stage2 offline completion case bank from committed Rust source.

The bank is deterministic: candidates are sorted by a content hash, split by
that hash into dev and heldout, and every JSON file is written canonically.
Each generated case is checked against its source file before anything is
written; the script exits non-zero when a case does not rebuild its file.

Run from the repository root:

    python3 bench/build_stage2.py

Layout (the stock loader accepts one project per bank, so each project gets
its own manifest pair and its cases live in its own directory):

    bench/bank/stage2                       codex-auth-switcher bank
    bench/bank/stage2/babel                 babel bank
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BANK = REPO / "bench" / "bank" / "stage2"

SCHEMA_CASE = "bilayer.case/2"
SCHEMA_MANIFEST = "bilayer.manifest/1"
SCHEMA_FROZEN = "bilayer.frozen/2"

GROUPS = [
    "field",
    "match_arm",
    "import",
    "error_prop",
    "trait_impl",
    "async_await",
    "iterator",
    "closure",
    "serde_attr",
    "test_assert",
    "doc_comment",
    "type_annotation",
    "macro_site",
    "mod_vis",
]

# Each project is a separate bank because the loader ties every case to the
# one BENCH_PROJECT root it is opened with. STAGE2_CODEX_ROOT and
# STAGE2_BABEL_ROOT point at the source checkouts.
PROJECTS = [
    {
        "name": "codex-auth-switcher",
        "root": Path(os.environ.get("STAGE2_CODEX_ROOT", "/home/inubashiri/proj/codex-auth-switcher")),
        "bank": BANK,
        "target": 308,
        "cap": 24,
        "min": 12,
    },
    {
        "name": "babel",
        "root": Path(os.environ.get("STAGE2_BABEL_ROOT", "/home/inubashiri/proj/babel")),
        "bank": BANK / "babel",
        "target": 140,
        "cap": 12,
        "min": 8,
    },
]

LINE_WINDOW = 80


def canonical(value) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def sha256(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def case_hash(case: dict) -> str:
    copy = {key: value for key, value in case.items() if key != "case_hash"}
    return sha256(canonical(copy))


def rows_hash(rows: list[dict]) -> str:
    lines = sorted(f"{row['id']}\t{row['case_hash']}" for row in rows)
    return sha256("\n".join(lines))


def word_count(text: str, word: str) -> int:
    return len(re.findall(rf"(?<![A-Za-z0-9_]){re.escape(word)}(?![A-Za-z0-9_])", text))


# --------------------------------------------------------------------- source

def git(root: Path, *args: str) -> str:
    result = subprocess.run(["git", "-C", str(root), *args], text=True, capture_output=True)
    if result.returncode != 0:
        raise SystemExit(f"git {' '.join(args)} failed in {root}: {result.stderr.strip()}")
    return result.stdout


def committed_rust_files(root: Path) -> tuple[list[str], list[str]]:
    tracked = [path for path in git(root, "ls-files", "-z", "*.rs").split("\0") if path]
    clean, dirty = [], []
    for path in tracked:
        status = git(root, "status", "--porcelain", "--", path).strip()
        (clean if not status else dirty).append(path)
    return clean, dirty


def commit_iso(root: Path) -> str:
    raw = git(root, "log", "-1", "--format=%cI").strip()
    moment = datetime.fromisoformat(raw.replace("Z", "+00:00")).astimezone(timezone.utc)
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def tool_version(command: list[str]) -> str:
    result = subprocess.run(command, text=True, capture_output=True)
    return (result.stdout or result.stderr).strip().split("\n")[0]


# ----------------------------------------------------------------- classifier

RE_DOC = re.compile(r"^\s*//[/!]")
RE_ATTR = re.compile(r"^\s*#\[")
RE_MOD = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+")
RE_IMPORT = re.compile(r"^\s*(?:pub\s+)?use\s+")
RE_IMPL = re.compile(r"^\s*(?:unsafe\s+)?impl\b")
RE_FN = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+\w+")
RE_TEST = re.compile(r"\b(?:assert|assert_eq|assert_ne|debug_assert|debug_assert_eq|assert_matches)\s*!|\bpanic\s*!")
RE_ASYNC = re.compile(r"\.await\b|\bselect\s*!|\.(?:send|recv|try_send|try_recv)\s*\(")
RE_ERROR = re.compile(r"\?|\.map_err\s*\(|\.unwrap_or_else\s*\(|\.ok_or(?:_else)?\s*\(|\.unwrap_or\s*\(")
RE_ITER = re.compile(r"\.(?:iter|iter_mut|into_iter|map|filter|filter_map|collect|fold|enumerate|for_each|chain|flat_map|scan|take_while|skip_while)\s*\(")
RE_CLOSURE = re.compile(r"(?:\bmove\s*)?\|[^|\n]{1,80}\|")
RE_MATCH = re.compile(r"=>")
RE_MACRO = re.compile(r"\b[A-Za-z_]\w*!\s*[\(\{\[]")
RE_LET_TYPE = re.compile(r"^\s*let\s+(?:mut\s+)?[A-Za-z_]\w*\s*:")
RE_CONST_TYPE = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const|static)\s+[A-Za-z_]\w*\s*:")
RE_FIELD = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?[A-Za-z_]\w*\s*:\s*[^=]")
RE_CLOSING = re.compile(r"^\s*[}\])]+\s*[;,)]*\s*(?://.*)?$")


def classify(line: str, in_impl: bool) -> str | None:
    stripped = line.strip()
    if not stripped:
        return None
    if stripped.startswith("///") or stripped.startswith("//!"):
        return "doc_comment"
    if stripped.startswith("//") or stripped.startswith("/*") or stripped.startswith("*"):
        return None
    if RE_ATTR.match(line):
        return "serde_attr"
    if RE_MOD.match(line):
        return "mod_vis"
    if RE_IMPORT.match(line):
        return "import"
    if RE_IMPL.match(line):
        return "trait_impl"
    if in_impl and RE_FN.match(line):
        return "trait_impl"
    if RE_TEST.search(line):
        return "test_assert"
    if RE_ASYNC.search(line):
        return "async_await"
    if RE_ERROR.search(line):
        return "error_prop"
    if RE_ITER.search(line):
        return "iterator"
    if RE_CLOSURE.search(line):
        return "closure"
    if RE_MATCH.search(line):
        return "match_arm"
    if RE_MACRO.search(line):
        return "macro_site"
    if RE_LET_TYPE.match(line) or RE_CONST_TYPE.match(line):
        return "type_annotation"
    if RE_FN.match(line) and "(" in line:
        return "type_annotation"
    if RE_FIELD.match(line):
        return "field"
    return None


# --------------------------------------------------------------- paren scans

RESERVED_CALLEES = {
    "if", "while", "for", "match", "return", "let", "fn", "impl", "struct",
    "enum", "trait", "mod", "use", "where", "pub", "async", "unsafe", "move",
}


def scan_paren(line: str) -> tuple[int, int] | None:
    """First plausible call argument list on a line: (open, close) indexes."""
    quote = None
    escaped = False
    open_at = None
    depth = 0
    pairs = []
    for index, char in enumerate(line):
        if quote:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == quote:
                quote = None
            continue
        if char in "\"'":
            quote = char
            continue
        if char == "/" and index + 1 < len(line) and line[index + 1] == "/":
            break
        if char == "(":
            if depth == 0:
                open_at = index
            depth += 1
        elif char == ")" and depth:
            depth -= 1
            if depth == 0 and open_at is not None:
                pairs.append((open_at, index))
                open_at = None
    for open_index, close_index in pairs:
        before = line[:open_index].rstrip()
        if not before:
            continue
        match = re.search(r"([A-Za-z_]\w*)(!?)$", before)
        if not match:
            continue
        callee = match.group(1)
        prefix = before[: match.start(1)].rstrip()
        if callee in RESERVED_CALLEES:
            continue
        if prefix.endswith("fn"):
            continue
        if prefix.endswith("fn ") or prefix.endswith("fn\t"):
            continue
        args = line[open_index + 1 : close_index]
        if args.strip() == "":
            continue
        return open_index, close_index
    return None


# -------------------------------------------------------------- dependencies

def collect_definitions(project_root: Path, paths: list[str]) -> tuple[dict, dict]:
    """Map function name -> declaration, and name -> doc lines above it."""
    definitions: dict[str, list[dict]] = defaultdict(list)
    docs: dict[str, list[dict]] = defaultdict(list)
    declaration = re.compile(
        r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+([A-Za-z_]\w*)\s*(?:<[^>]*>)?\s*\(([^)]*)\)"
    )
    for relative in paths:
        text = (project_root / relative).read_text(encoding="utf-8")
        lines = text.split("\n")
        doc_run: list[str] = []
        for index, line in enumerate(lines):
            if line.strip().startswith("///"):
                doc_run.append(line)
                continue
            match = declaration.match(line)
            if match:
                name = match.group(1)
                params = []
                for raw in match.group(2).split(","):
                    raw = raw.strip()
                    if not raw:
                        continue
                    raw = re.sub(r"^(?:mut\s+|ref\s+|&\s*)+", "", raw)
                    raw = raw.lstrip("&")
                    if ":" in raw:
                        param = raw.split(":", 1)[0].strip()
                        param = param.strip("()").split()[-1] if param else ""
                        if re.fullmatch(r"[A-Za-z_]\w*", param):
                            params.append(param)
                definitions[name].append(
                    {"path": relative, "line": index, "text": line, "params": params, "doc": list(doc_run)}
                )
                if doc_run:
                    docs[name].append(
                        {"path": relative, "first": index - len(doc_run), "last": index - 1, "lines": list(doc_run)}
                    )
            doc_run = []
    return definitions, docs


def doc_probe(lines: list[str]) -> str:
    for line in lines:
        stripped = re.sub(r"^\s*//[/!]\s?", "", line).strip()
        if stripped:
            return stripped
    return ""


def parameter_dependency(project_root: Path, case: dict, definitions: dict) -> dict | None:
    """A callee param name that the answer has to copy from another file."""
    if case["experiment"] == "args":
        line = case["_line"]
        before = line[: case["_open"]].rstrip()
        match = re.search(r"([A-Za-z_]\w*)(!?)$", before)
        if not match:
            return None
        callee = match.group(1)
    else:
        callee = None
        for name in definitions:
            if word_count(case["expected"], name) and len(name) >= 4:
                callee = name
                break
        if callee is None:
            return None
    tokens = [token for token in re.findall(r"[A-Za-z_]\w*", case["expected"]) if len(token) >= 3]
    for item in definitions.get(callee, []):
        if item["path"] == case["path"]:
            continue
        for param in item["params"]:
            if param in tokens:
                return {
                    "kind": "definition",
                    "block": "call_signature",
                    "file": item["path"],
                    "span": [item["line"] + 1, 0, item["line"] + 1, len(item["text"].encode("utf-8"))],
                    "token": param,
                    "probe": item["text"],
                    "note": "the answer copies a parameter name from the declaration of "
                    + callee
                    + " in another file",
                }
    return None


def doc_dependency(case: dict, docs: dict) -> dict | None:
    tokens = {token for token in re.findall(r"[A-Za-z_]\w*", case["expected"]) if len(token) >= 4}
    if not tokens:
        return None
    for name, items in docs.items():
        for item in items:
            if item["path"] == case["path"]:
                continue
            doc_text = "\n".join(item["lines"])
            shared = sorted(token for token in tokens if word_count(doc_text, token))
            if shared:
                return {
                    "kind": "doc",
                    "block": "call_signature",
                    "file": item["path"],
                    "span": [item["first"] + 1, 0, item["last"] + 1, len(item["lines"][-1].encode("utf-8"))],
                    "token": shared[0],
                    "probe": doc_probe(item["lines"]),
                    "note": "the doc comment above " + name + " in another file names " + shared[0],
                }
    return None


# ------------------------------------------------------------------ candidates

def build_candidates(project: dict) -> tuple[list[dict], dict]:
    root: Path = project["root"]
    paths, dirty = committed_rust_files(root)
    definitions, docs = collect_definitions(root, paths)
    skipped = Counter()
    skipped["files_modified"] = len(dirty)
    candidates: list[dict] = []

    for relative in paths:
        data = (root / relative).read_text(encoding="utf-8")
        raw = data.encode("utf-8")
        lines = data.split("\n")
        pristine = sha256_bytes(raw)
        depth = 0
        impl_depths: list[int] = []
        for index, line in enumerate(lines):
            in_impl = bool(impl_depths)
            stripped = line.strip()
            if not stripped:
                skipped["blank"] += 1
                _advance(line, depth, impl_depths)
                depth += line.count("{") - line.count("}")
                _advance(line, depth, impl_depths)
                continue
            if RE_CLOSING.match(line):
                skipped["closing_brace"] += 1
                depth += line.count("{") - line.count("}")
                _advance(line, depth, impl_depths)
                continue
            if RE_IMPORT.match(line) and "std::" in line:
                tail = line.strip().rstrip(";")
                tail = tail.rsplit("::", 1)[-1].strip("{} ")
                earlier = "\n".join(lines[max(0, index - 200) : index])
                if tail and word_count(earlier, tail):
                    skipped["std_prelude_repeat"] += 1
                    depth += line.count("{") - line.count("}")
                    _advance(line, depth, impl_depths)
                    continue
            window = lines[max(0, index - LINE_WINDOW) : index]
            if line in window:
                skipped["duplicate_line"] += 1
                depth += line.count("{") - line.count("}")
                _advance(line, depth, impl_depths)
                continue
            group = classify(line, in_impl)
            if group is None:
                skipped["not_in_group"] += 1
                depth += line.count("{") - line.count("}")
                _advance(line, depth, impl_depths)
                continue
            if not re.search(r"[A-Za-z]", line):
                skipped["no_identifier"] += 1
                depth += line.count("{") - line.count("}")
                _advance(line, depth, impl_depths)
                continue

            # Whole-line cut.
            candidates.append(
                {
                    "group": group,
                    "experiment": "line",
                    "path": relative,
                    "row": index,
                    "col": 0,
                    "expected": line,
                    "reference_suffix": line + "\n",
                    "nrows": 1,
                    "pristine_sha256": pristine,
                    "_line": line,
                    "_rows": [index],
                }
            )

            pair = scan_paren(line)
            if pair:
                open_index, close_index = pair
                col = len(line[: open_index + 1].encode("utf-8"))
                close_col = len(line[: close_index + 1].encode("utf-8"))
                expected = line[open_index + 1 : close_index]
                if 2 <= len(expected) <= 120 and "\n" not in expected and re.search(r"[A-Za-z]", expected):
                    candidates.append(
                        {
                            "group": group,
                            "experiment": "args",
                            "path": relative,
                            "row": index,
                            "col": col,
                            "close_col": close_col,
                            "expected": expected,
                            "reference_suffix": expected + ")",
                            "pristine_sha256": pristine,
                            "_line": line,
                            "_open": open_index,
                            "_rows": [index],
                        }
                    )

            depth += line.count("{") - line.count("}")
            _advance(line, depth, impl_depths)
            if RE_IMPL.match(line) and "{" in line:
                impl_depths.append(depth)
            while impl_depths and depth < impl_depths[-1]:
                impl_depths.pop()

        # 3-line block cuts, one per start row.
        for index in range(len(lines) - 2):
            block = lines[index : index + 3]
            if any(not part.strip() for part in block):
                skipped["block_blank"] += 1
                continue
            if any(RE_CLOSING.match(part) for part in block):
                skipped["block_closing_brace"] += 1
                continue
            window = lines[max(0, index - LINE_WINDOW) : index]
            if any(part in window for part in block):
                skipped["block_duplicate_line"] += 1
                continue
            group = classify(block[0], False)
            if group is None:
                continue
            expected = "\n".join(part.strip() for part in block)
            if not re.search(r"[A-Za-z]", expected):
                skipped["block_no_identifier"] += 1
                continue
            ref = "\n".join(block) + "\n"
            candidates.append(
                {
                    "group": group,
                    "experiment": "block",
                    "path": relative,
                    "row": index,
                    "col": 0,
                    "expected": expected,
                    "reference_suffix": ref,
                    "nrows": 3,
                    "pristine_sha256": pristine,
                    "_line": block[0],
                    "_rows": [index, index + 1, index + 2],
                }
            )

    for candidate in candidates:
        candidate["_pre_hash"] = sha256(
            canonical(
                {
                    key: value
                    for key, value in candidate.items()
                    if not key.startswith("_") and key != "pristine_sha256"
                }
            )
        )
    return candidates, skipped


def _advance(line: str, depth: int, impl_depths: list[int]) -> None:
    if RE_IMPL.match(line) and "{" in line and not impl_depths:
        impl_depths.append(depth)
    while impl_depths and depth < impl_depths[-1]:
        impl_depths.pop()


# ------------------------------------------------------------------ selection

def select_cases(candidates: list[dict], target: int, group_min: int, group_cap: int) -> list[dict]:
    by_group: dict[str, list[dict]] = defaultdict(list)
    for candidate in candidates:
        by_group[candidate["group"]].append(candidate)
    for group in by_group:
        by_group[group].sort(key=lambda item: item["_pre_hash"])

    selected: list[dict] = []
    used: set[tuple[str, int]] = set()

    def free(candidate: dict) -> bool:
        return all((candidate["path"], row) not in used for row in candidate["_rows"])

    def take(candidate: dict) -> None:
        selected.append(candidate)
        for row in candidate["_rows"]:
            used.add((candidate["path"], row))

    exp_target = {"line": round(target * 0.6), "args": round(target * 0.3)}
    exp_target["block"] = target - exp_target["line"] - exp_target["args"]

    # Guarantee every semantic group its minimum, preferring the overall mix.
    for group in GROUPS:
        pool = by_group.get(group, [])
        want = {"block": max(1, round(group_min * 0.1)), "args": round(group_min * 0.3)}
        want["line"] = group_min - want["args"] - want["block"]
        counts = Counter()
        for experiment in ("block", "args", "line"):
            need = want[experiment]
            for candidate in pool:
                if counts[experiment] >= need:
                    break
                if candidate["experiment"] != experiment or not free(candidate):
                    continue
                take(candidate)
                counts[experiment] += 1
        for candidate in pool:
            if sum(counts.values()) >= group_min:
                break
            if free(candidate):
                take(candidate)
                counts[candidate["experiment"]] += 1

    # Fill toward the target, following the hash order and the experiment mix.
    exp_counts = Counter(candidate["experiment"] for candidate in selected)
    group_counts = Counter(candidate["group"] for candidate in selected)
    remaining = [candidate for candidate in candidates if candidate not in selected]
    remaining.sort(key=lambda item: item["_pre_hash"])
    for candidate in remaining:
        if len(selected) >= target:
            break
        group = candidate["group"]
        experiment = candidate["experiment"]
        if group_counts[group] >= group_cap:
            continue
        if exp_counts[experiment] >= exp_target[experiment]:
            continue
        if not free(candidate):
            continue
        take(candidate)
        exp_counts[experiment] += 1
        group_counts[group] += 1

    # Fill any remaining target from every free candidate.
    if len(selected) < target:
        for candidate in remaining:
            if len(selected) >= target:
                break
            if candidate in selected or not free(candidate):
                continue
            take(candidate)
            group_counts[candidate["group"]] += 1

    return selected


# ------------------------------------------------------------------ case data

def attach_dependencies(project: dict, selected: list[dict], definitions: dict, docs: dict) -> None:
    for candidate in selected:
        case = dict(candidate)
        dependency = None
        if case["group"] != "doc_comment":
            dependency = parameter_dependency(project["root"], case, definitions)
            if dependency is None:
                dependency = doc_dependency(case, docs)
        if dependency:
            case["dependency"] = dependency
            case["ablation"] = {
                "removed_span": f"{dependency['file']}:{dependency['span'][0]}",
                "after_removal": "unverified",
            }
        else:
            case["dependency"] = {"kind": "none", "note": "the answer only needs this file"}
            case["ablation"] = {"removed_span": "", "after_removal": "none"}
        candidate["case_dependency"] = case["dependency"]
        candidate["case_ablation"] = case["ablation"]


def finalize(project: dict, selected: list[dict]) -> list[dict]:
    """Assign the hash split per (group, experiment), then number the ids."""
    strata: dict[tuple[str, str], list[dict]] = defaultdict(list)
    for candidate in selected:
        strata[(candidate["group"], candidate["experiment"])].append(candidate)
    for items in strata.values():
        items.sort(key=lambda item: item["_pre_hash"])
        if len(items) == 1:
            items[0]["_split"] = "dev"
            continue
        dev_count = max(1, min(len(items) - 1, round(len(items) * 0.6)))
        for index, candidate in enumerate(items):
            candidate["_split"] = "dev" if index < dev_count else "heldout"

    cases: list[dict] = []
    for group in GROUPS:
        items = [candidate for candidate in selected if candidate["group"] == group]
        # Dev ids come first, and each split keeps the hash order.
        items.sort(key=lambda item: (item["_split"] != "dev", item["_pre_hash"]))
        for number, candidate in enumerate(items, 1):
            case = {
                "schema": SCHEMA_CASE,
                "id": f"{group}-{number:03d}",
                "group": group,
                "split": candidate["_split"],
                "experiment": candidate["experiment"],
                "project": project["name"],
                "path": candidate["path"],
                "row": candidate["row"],
                "col": candidate["col"],
                "pristine_sha256": candidate["pristine_sha256"],
                "expected": candidate["expected"],
                "reference_suffix": candidate["reference_suffix"],
                "dependency": candidate["case_dependency"],
                "ablation": candidate["case_ablation"],
            }
            if candidate["experiment"] == "line":
                case["nrows"] = 1
            elif candidate["experiment"] == "block":
                case["nrows"] = 3
            else:
                case["close_col"] = candidate["close_col"]
            case["case_hash"] = case_hash(case)
            cases.append(case)
    cases.sort(key=lambda item: item["id"])
    return cases


# --------------------------------------------------------------------- checks

def check_case(project: dict, case: dict) -> None:
    root: Path = project["root"]
    path = root / case["path"]
    data = path.read_text(encoding="utf-8")
    raw = data.encode("utf-8")
    assert sha256_bytes(raw) == case["pristine_sha256"], f"pristine hash: {case['id']}"
    lines = data.split("\n")
    row = case["row"]
    if case["experiment"] == "line":
        assert case["col"] == 0 and case["nrows"] == 1
        assert lines[row] == case["expected"], f"line text: {case['id']}"
        rebuilt = "\n".join(lines[:row] + [case["expected"]] + lines[row + 1 :])
        assert rebuilt == data, f"line rebuild: {case['id']}"
        assert case["reference_suffix"] == case["expected"] + "\n"
    elif case["experiment"] == "block":
        assert case["col"] == 0 and case["nrows"] == 3
        block = lines[row : row + 3]
        assert case["expected"] == "\n".join(part.strip() for part in block), f"block text: {case['id']}"
        assert case["reference_suffix"] == "\n".join(block) + "\n", f"block suffix: {case['id']}"
        rebuilt = "\n".join(lines[:row] + block + lines[row + 3 :])
        assert rebuilt == data, f"block rebuild: {case['id']}"
    else:
        line = lines[row]
        line_bytes = line.encode("utf-8")
        col = case["col"]
        close_col = case["close_col"]
        assert line_bytes[col - 1 : col] == b"(", f"args opens at col: {case['id']}"
        assert line_bytes[close_col - 1 : close_col] == b")", f"args closes at close_col: {case['id']}"
        removed = line_bytes[col:close_col]
        assert removed.decode("utf-8") == case["expected"] + ")", f"args suffix: {case['id']}"
        rebuilt_line = (line_bytes[:col] + case["reference_suffix"].encode("utf-8") + line_bytes[close_col:]).decode("utf-8")
        rebuilt = "\n".join(lines[:row] + [rebuilt_line] + lines[row + 1 :])
        assert rebuilt == data, f"args rebuild: {case['id']}"
        assert case["reference_suffix"] == case["expected"] + ")"
    assert case["case_hash"] == case_hash(case), f"case hash: {case['id']}"
    label = re.fullmatch(r"([a-z][a-z0-9_]*)-\d{3}", case["id"])
    assert label and label.group(1) == case["group"], f"id: {case['id']}"
    if case["dependency"]["kind"] in ("definition", "doc"):
        dependency = case["dependency"]
        assert case["reference_suffix"].find(dependency["token"]) >= 0, f"token not in answer: {case['id']}"
        span_text = dependency_span_text(root, dependency)
        assert dependency["token"] in span_text, f"token not in span: {case['id']}"
        assert dependency["probe"] in span_text, f"probe not in span: {case['id']}"
        assert case["ablation"]["after_removal"] == "unverified"


def dependency_span_text(root: Path, dependency: dict) -> str:
    lines = (root / dependency["file"]).read_text(encoding="utf-8").split("\n")
    start_line, start_col, end_line, end_col = dependency["span"]
    if start_line == end_line:
        return lines[start_line - 1][start_col:end_col]
    parts = [lines[start_line - 1][start_col:]]
    parts.extend(lines[start_line:end_line - 1])
    parts.append(lines[end_line - 1][:end_col])
    return "\n".join(parts)


# ---------------------------------------------------------------------- write

def reset_bank(bank: Path) -> None:
    if (bank / "cases").exists():
        shutil.rmtree(bank / "cases")
    for name in ("manifest.json", "heldout.manifest.json", "FROZEN.json"):
        path = bank / name
        if path.exists():
            path.unlink()


def write_bank(project: dict, cases: list[dict]) -> dict:
    bank: Path = project["bank"]
    bank.mkdir(parents=True, exist_ok=True)
    reset_bank(bank)
    (bank / "cases").mkdir(exist_ok=True)
    for case in cases:
        (bank / "cases" / f"{case['id']}.json").write_text(canonical(case) + "\n", encoding="utf-8")

    dev_rows = [
        {"id": case["id"], "group": case["group"], "case_hash": case["case_hash"]}
        for case in cases
        if case["split"] == "dev"
    ]
    held_rows = [
        {"id": case["id"], "group": case["group"], "case_hash": case["case_hash"]}
        for case in cases
        if case["split"] == "heldout"
    ]
    dev_rows.sort(key=lambda row: row["id"])
    held_rows.sort(key=lambda row: row["id"])
    dev_manifest = {"schema": SCHEMA_MANIFEST, "split": "dev", "cases": dev_rows}
    held_manifest = {"schema": SCHEMA_MANIFEST, "split": "heldout", "cases": held_rows}
    dev_raw = canonical(dev_manifest) + "\n"
    held_raw = canonical(held_manifest) + "\n"
    (bank / "manifest.json").write_text(dev_raw, encoding="utf-8")
    (bank / "heldout.manifest.json").write_text(held_raw, encoding="utf-8")

    frozen = {
        "schema": SCHEMA_FROZEN,
        "bank_hash": rows_hash(dev_rows + held_rows),
        "dev_manifest_hash": rows_hash(dev_rows),
        "heldout_manifest_hash": rows_hash(held_rows),
        "manifest_sha256": sha256(dev_raw),
        "case_count": {"dev": len(dev_rows), "heldout": len(held_rows), "total": len(cases)},
        "git_commit": git(project["root"], "rev-parse", "HEAD").strip(),
        "toolchain": {"nvim": tool_version(["nvim", "--version"]), "rustc": tool_version(["rustc", "--version"])},
        "created_at": commit_iso(project["root"]),
    }
    (bank / "FROZEN.json").write_text(canonical(frozen) + "\n", encoding="utf-8")
    return {
        "project": project["name"],
        "root": project["root"],
        "bank": bank,
        "dev": len(dev_rows),
        "heldout": len(held_rows),
        "total": len(cases),
        "groups": Counter(case["group"] for case in cases),
        "experiments": Counter(case["experiment"] for case in cases),
    }


def write_readme(summaries: list[dict], skips: dict[str, dict]) -> None:
    lines = [
        "# Stage 2 completion bank",
        "",
        "Cases are cut from committed Rust source. Each project has its own bank",
        "directory because the stock loader ties every case to one `BENCH_PROJECT`",
        "root. The codex-auth-switcher bank is this directory; the babel bank is in",
        "`babel/`.",
        "",
        "| project | total | dev | heldout |",
        "| --- | --- | --- | --- |",
    ]
    for summary in summaries:
        lines.append(
            f"| {summary['project']} | {summary['total']} | {summary['dev']} | {summary['heldout']} |"
        )
    total = sum(summary["total"] for summary in summaries)
    dev = sum(summary["dev"] for summary in summaries)
    held = sum(summary["heldout"] for summary in summaries)
    lines.append(f"| **all** | **{total}** | **{dev}** | **{held}** |")
    lines += ["", "## Cases per group", "", "| group | " + " | ".join(s["project"] for s in summaries) + " | total |"]
    lines.append("| --- | " + " | ".join("---" for _ in summaries) + " | --- |")
    for group in GROUPS:
        counts = [summary["groups"].get(group, 0) for summary in summaries]
        lines.append(f"| {group} | " + " | ".join(str(count) for count in counts) + f" | {sum(counts)} |")
    lines += ["", "## Cut styles", "", "| experiment | count |", "| --- | --- |"]
    experiments = Counter()
    for summary in summaries:
        experiments.update(summary["experiments"])
    for name in ("line", "args", "block"):
        lines.append(f"| {name} | {experiments.get(name, 0)} |")
    lines += [
        "",
        "## Skipped candidates",
        "",
        "Counts are per source file line, before selection. A line is counted once,",
        "under the first reason that applies.",
        "",
        "| project | blank | closing_brace | std_prelude_repeat | duplicate_line | no_identifier | not_in_group | modified_files | block_blank | block_closing_brace | block_duplicate_line | block_no_identifier |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for summary in summaries:
        counts = skips[summary["project"]]
        fields = [
            "blank",
            "closing_brace",
            "std_prelude_repeat",
            "duplicate_line",
            "no_identifier",
            "not_in_group",
            "files_modified",
            "block_blank",
            "block_closing_brace",
            "block_duplicate_line",
            "block_no_identifier",
        ]
        lines.append(f"| {summary['project']} | " + " | ".join(str(counts.get(field, 0)) for field in fields) + " |")
    lines += [
        "",
        "## Regenerate",
        "",
        "```",
        "python3 bench/build_stage2.py",
        "```",
        "",
        "The script sorts candidates by a content hash, splits the smallest 60% of",
        "hashes into dev and the rest into heldout, verifies every case rebuilds its",
        "source file, and writes canonical one-line JSON.",
        "",
    ]
    (BANK / "README.md").write_text("\n".join(lines), encoding="utf-8")


# ----------------------------------------------------------------------- main

def main() -> int:
    summaries, skips = [], {}
    for project in PROJECTS:
        root: Path = project["root"]
        if not (root / "Cargo.toml").is_file():
            raise SystemExit(f"missing project: {root}")
        candidates, skipped = build_candidates(project)
        selected = select_cases(candidates, project["target"], project["min"], project["cap"])
        definitions, docs = collect_definitions(root, committed_rust_files(root)[0])
        attach_dependencies(project, selected, definitions, docs)
        cases = finalize(project, selected)
        assert len(cases) >= 300 if project["name"] == "codex-auth-switcher" else len(cases) > 0
        for case in cases:
            check_case(project, case)
        summaries.append(write_bank(project, cases))
        skips[project["name"]] = skipped
        print(
            f"{project['name']}: {len(cases)} cases "
            f"({summaries[-1]['dev']} dev, {summaries[-1]['heldout']} heldout) "
            f"{dict(sorted(summaries[-1]['experiments'].items()))}"
        )

    write_readme(summaries, skips)
    print(f"wrote {BANK}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
