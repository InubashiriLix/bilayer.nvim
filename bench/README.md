# Editor-context benchmark

Measures whether the editor context collected by `lua/bilayer/context/lsp.lua`
makes completions better. Each experiment runs twice, once with
`context_providers.lsp.enable = true` and once with `false`; the difference
between the two exact-match rates is the result.

## Prompt construction

The request is built the way the plugin builds it. For every case the harness
loads the file into a buffer, cuts the text the model has to produce out of the
buffer, puts the cursor at the cut point and calls the plugin's own
`utils.get_context()` and `utils.make_cmp_context()`. The request body is then
made the way `complete_openai_fim_base` does it:

1. `prompt = config.provider_options.openai_fim_compatible.template.prompt(lines_before, lines_after, opts)`
2. when the collected context is non-empty: `prompt = lsp_context .. '\n\n' .. prompt`
3. `suffix = template.suffix(lines_before, lines_after, opts)`
4. body: `{ model, prompt, suffix, max_tokens, temperature = 0, stream = false }`

Every answer is scored after the plugin's `utils.filter_text` has run on it with
`after_cursor_filter_length = BENCH_AFTER_FILTER` and the case's own
`lines_before` / `lines_after`, so the bench scores what the editor would insert.
The default is 0, which leaves the answer unfiltered; the harness did not filter
at all before this knob existed, so the recorded results below are unfiltered.

The `<editor_context>` block is therefore the only difference between the two
arms. The endpoint is SiliconFlow's standard FIM endpoint with
`Qwen/Qwen3-Coder-30B-A3B-Instruct`; `BENCH_MODEL` overrides the model name.

`BENCH_LSP_MAX_DIAGNOSTICS` sets `context_providers.lsp.max_diagnostics` for one
run. Zero removes the diagnostics block from the collected context; the value is
recorded in the run identity.

`BENCH_PROVIDER=chat` sends the plugin's chat request instead. The body is
built the way `complete_openai_base` does it: the system prompt, the few-shot
messages and the chat input rendered by the plugin are sent as `messages` to
SiliconFlow's chat endpoint. The chat input template renders the same
`<editor_context>` block, so it is still the only difference between the two
arms. The request uses `temperature = 0`, `stream = false` and `max_tokens`
from `BENCH_MAX_TOKENS`, and the reply is scored the same way.

## Re-score saved argument completions offline

This command reads saved `args` outputs and uses the current scorer. It does not
contact a provider, regenerate answers, or apply the filter again. The output
must be a new directory; original results are never overwritten.

```sh
BENCH_RESCORE_OUTPUT=/tmp/bilayer-args-rescore-new \
  nvim --headless -u NONE -i NONE -n -l bench/rescore_saved.lua
```

`BENCH_RESCORE_INPUT` defaults to `bench/results`. Each output records its source
content hash and scorer hash. `SUMMARY.md` lists original matches, strict matches
requiring the closing `)`, and argument matches. These are score changes for saved
answers, not new model measurements or paired context comparisons. The recorded
2026-11-09 results are in `bench/rescores/20261109-args/`.

## Measure the collector offline

`make test` checks the fixture's files, hashes, missing-module path and ten argument
cuts without requiring a Rust parser or Rust standard-library source. To also
check both sources with the installed parser and inspect local `#[path]` examples,
run `BENCH_FIXTURE_REFERENCE=1 make test`. Set `BENCH_COLLECT_PARSER` and
`BENCH_COLLECT_TOOLCHAIN` for installations outside the paths below. Explicit
reference mode fails if its parser or source references are unavailable; it never
downloads them. Reference evidence is printed to the test log, not written over
saved results. These checks do not start LSP or prove diagnostic emission.

`bench/collect_offline.lua` measures editor-context collection only. It does not
load a provider, read an API key, or send model requests. It creates one temporary,
locked, dependency-free Cargo fixture with two Rust source files and ten argument
cuts selected by the production case builder. Both context arms run in separate
clean Neovim sessions. The on arm uses one real rust-analyzer server; the off arm
never starts LSP or calls the collector.

Run from a trusted Bash shell at the repository root on Linux. Capture the actual
namespace token before `unshare`; the harness checks it against its own token and
passes it explicitly to both clean child environments. This trusts the outer
wrapper and procfs, not an arbitrary caller-supplied token. The output path must
not exist:

```sh
parent=$(readlink /proc/self/ns/net) || exit 2
[[ $parent =~ ^net:\[[0-9]+\]$ ]] || exit 2
unshare -Urn -- timeout -k 5s 120s env CARGO_NET_OFFLINE=true RUSTUP_AUTO_INSTALL=0 RUSTUP_NO_UPDATE_CHECK=1 "BENCH_COLLECT_PARENT_NETNS=$parent" BENCH_COLLECT_OUTPUT=/tmp/bilayer-collector-run.json nvim --headless -u NONE -i NONE -n -l bench/collect_offline.lua
```

Replace `/tmp/bilayer-collector-run.json` with a path that does not exist yet.
The harness refuses to overwrite an existing output file, so reusing a path from
an earlier run exits with status 2 and measures nothing.

The defaults pin the installed stable toolchain at
`/home/inubashiri/.rustup/toolchains/stable-x86_64-unknown-linux-gnu` and the Rust
parser at `/home/inubashiri/.local/share/nvim/site/parser/rust.so`.
`BENCH_COLLECT_TOOLCHAIN` and `BENCH_COLLECT_PARSER` accept explicit replacement
paths. The harness creates isolated HOME, XDG, Cargo and rustup directories before
spawning tools, and passes only a clean environment to child sessions. It refuses
an unavailable namespace, tool or parser without a fallback. Cargo stays offline;
build scripts, proc macros and cargo checks are disabled. These server settings
are workload-only, not the paid runner's default settings.

The server has 30 seconds to initialize and return nonempty document symbols and
real diagnostics. These are gates, not a description of what the latest attempt
produced. On the pinned rust-analyzer the fixture's explicit missing module
produces a real diagnostic (`E0583`, unresolved module), and a full run completed
ten cold, ten warm and ten off samples with an observed warm cache hit. An earlier
attempt on the same fixture received an empty pull diagnostic list and stopped
before any sample; the harness wrote a `failed/inconclusive` artifact rather than
guessing whether the fixture or the server was responsible.

A push notification keeps the server's `version`, the document version the server
computed, and records `version_source = 'server_publish'` and
`content_tie = 'server_publish_version'` only when that number is present. A
native Neovim pull report has no document version in the protocol. Its evidence
records the report `kind` (`full` or `unchanged`), the server-issued `result_id`,
`items_present` (true when the report carried an items list, false when the list
was missing or unchanged), the item `count` and `items`, and the observed buffer
tick. The number Neovim passes as request context is recorded as `request_tick`:
it says when the request was made, not which buffer content the report describes.
Pull evidence also records `content_tie = 'request_tick_unproven'`.

Each edited buffer must receive diagnostics that meet the settle gate for its
protocol within 120 ms before its cold sample. Push diagnostics settle only when a
numeric server `version` is at or above the edited buffer tick, and their settle
evidence records `expected_tick` and `content_tie = 'server_publish_version'`.
Pull diagnostics settle only when a numeric `request_tick` is at or above that
tick, and record `content_tie = 'request_tick_unproven'`. The protocol cannot tie
a pull report to the edited content, so that gap is recorded rather than
repaired; a pull report may still describe older content. `content_tie` is
present only when `ready` is true. The cold label means a fresh editor/cache key,
not a cold OS or server cache. Every cold sample has one immediate unchanged warm
repeat; ten separate off samples bring the maximum to 30. Collection uses the
default 120 ms cooperative budget. Timeouts and wall-time overruns are recorded,
not retried to find a faster result.

The JSON preserves runtime manifests and arm observations, fixture text and
hashes, case/configuration hashes, readiness and settle evidence, every sample's
production collector stats, and separate preparation, warmup, provenance and
collection timings. Summaries include median, nearest-rank p90, maximum, timeout
proportion, counts over 120 ms, warm cache hits and emitted/dropped characters by
source. A successful workload needs a pinned parser, a real nonempty LSP-derived
context source, settled edited buffers and an observed warm cache hit. Missing
evidence produces a `failed/inconclusive` artifact and exit status 2. A complete
workload exits 0 even if collector timeouts occurred. Output collisions exit 2
without overwriting the file. Temporary fixture and session artifacts remain under
`/tmp` for inspection.

This synthetic workload does not measure model latency, accuracy, paired model
deltas, or production-project latency. The process allowlist covers harness/editor
spawns; rust-analyzer's own subprocesses are constrained by the pinned toolchain,
isolated environment, disabled execution features and network namespace, not an
OS-level process audit.

## Frozen case bank

`bench/bank/stage1` is a fixed set of 106 Rust cut points: 53 development cases
and 53 held-out cases. Each case was checked against its source file, and its
reference answer is accepted by the benchmark's own scorer. That check shows
the cut and the answer agree; it does not show that a model or the plugin
produces the answer. The bank is an input to a run, not a quality result.

Build a bank from a project with:

```sh
BENCH_BANK_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_BANK_OUT=/tmp/stage1-bank \
nvim --headless -u NONE -i NONE -n \
  --cmd "lua package.path = vim.fn.getcwd()..'/bench/?.lua;'..package.path" \
  -c "lua require('bank_build').main()" -c "qa!"
```

Check every case and recorded hash in the bank:

```sh
BENCH_BANK_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_BANK_OUT=/tmp/stage1-bank \
BENCH_BANK_CARGO=1 \
nvim --headless -u NONE -i NONE -n \
  --cmd "lua package.path = vim.fn.getcwd()..'/bench/?.lua;'..package.path" \
  -c "lua require('bank_check').main()" -c "qa!"
```

The check reads files and hashes only and needs no network, model or language
server. Two opt-ins extend it: `BENCH_BANK_CARGO=1` repeats the offline
`cargo check` reference check for repair cases, and `BENCH_BANK_SERVER=1`
re-observes the C4 diagnostics with the pinned rust-analyzer.

A benchmark run reads a bank when `BENCH_BANK` names its directory; without
`BENCH_BANK` the run still builds cases from `BENCH_PROJECT`. A run loads
`manifest.json` only by default. Held-out cases load only when
`BENCH_SPLIT=heldout` is set, and a development run never returns a held-out
id. The run verifies the case, manifest and frozen hashes before measuring, and
stops when any of them differ.

A bank run records `case_id` and `case_hash` on every case. It does not record
the run-level input identity, so the run prints `delta: not computed,
input_manifest_hash: unavailable` even when the other context arm exists. Until
that is wired up, compare two arms by matching `case_id` between their result
files; both runs of a bank pair carry the same ids and hashes.

An opt-in pass (`BENCH_BANK_CONTEXT=1`) checks where each case's dependency comes from in the text a model would see. Its first criterion, `token_unique`, asks whether the case's token string occurs exactly once in that text; short identifiers such as `account` or `codex_home` appear many times, so it reports almost everything as not unique. The second criterion, `source_content_unique`, asks whether the declaration's own content — the function name and parameter names, the doc comment, or the declaration line — occurs only at its recorded source. Neither count shows whether a model uses the information: they only describe what is visible around the cut.

The pass collects with the production budget (`timeout_ms`, 400 ms) unless `BENCH_BANK_CONTEXT_TIMEOUT` raises it. The summary counts the cases that ran out of that budget under `deadline_hits`, and each record carries `timed_out`; read those before the counts. A case that ran out of budget has no `call_signature` block and is scored `absent` even though a slower run finds its text: two cases that scored `absent` at 120 ms answered in 36 ms and 4 ms with a 5000 ms budget. Numbers from different budgets are not comparable, and a missing block is not evidence that its text was never visible. Abandoned requests also stay in the server's queue, so a short budget makes later cases in the same run more likely to run out too.

An earlier version of this section said the pass reports a dependency carried by `call_signature` as absent because it only searched the buffer. That was wrong: the pass searches the injected context as well, and those absent counts came from the 120 ms budget.

The recorded 92-case pass at the 400 ms budget hits the deadline on 18 cases, and they are exactly the C2 and C3 groups — the ones that need a definition from another file. That is not the cost of one collection: the same three cases (C2-001, C2-004, C3-001) collected alone at the same 400 ms budget took 84, 11 and 3 ms and returned the signature, and adding one second of waiting between the 92 cases left the hit count at 18. The pass pushes the whole bank through one long-lived server, so its C2 and C3 rows describe that batch, not what the collector needs while someone edits. The reason is not known yet; nothing here supports changing the production budget.

One limit of the pass remains, and it is about the project rather than the pass. Ten of the twelve R4 cases implement a standard-library trait, whose method declaration is not in the project at all, so no offline check can see it; their span sits on the very line the repair edit rewrites, which is why they stay unchecked.

Repair groups are proven offline now. R1, R2 and R4 have 12 cases each; R5 has
10. R5 is one short because a constant use sits behind `#[cfg(test)]`, and
`cargo check` does not compile test code, so that use cannot be proven. R3 is
still unavailable: it is a test failure, and the allowed check is
`cargo check`, not `cargo test`. The project builds offline because one
`cargo fetch --locked` populated the local registry cache; after that, every
proof and re-proof runs `cargo check --offline --locked`.

## Stage 2 case bank

`bench/bank/stage2` is a wider bank built from committed source of two Rust
projects with `python3 bench/build_stage2.py`; the bank itself is generated and
not committed. It holds 448 cases: 308 from `codex-auth-switcher` and 140 from
`babel`. They cover 14 labelled groups — struct fields, match arms, import
lines, error propagation, trait impls, await and channel use, iterator chains,
closures, attributes, test assertions, doc comment first lines, type
annotations, macro arguments and module or visibility lines — with 269 line
cuts, 129 argument cuts and 50 three-line cuts, split 276 development and 172
held-out.

The loader binds a bank to one project root, so each project has its own bank
directory: run `BENCH_BANK=$PWD/bench/bank/stage2` with
`BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher`, and
`BENCH_BANK=$PWD/bench/bank/stage2/babel` with
`BENCH_PROJECT=/home/inubashiri/proj/babel`. A case file names its group in its
id (`field-001`, `async_await-014`), so a bank can label groups however it
likes.

The generator only reads files that are clean in git, so every pristine hash
points at committed text. It skips blank lines, closing braces, repeated lines
and imports of a prelude that is already used, and prints what it skipped per
reason. Every case was checked with `bank_check.check_case`, and three
consecutive builds produced byte-identical trees.

`bench/bank_answerability.lua` counts, for one split, how many cases have an
answer whose identifiers are already visible in the file with the cut removed.
Those cases can be settled by copying, so they cannot show whether editor
context helps. It compares against the whole visible file and does not model
the prompt window:

```sh
BENCH_BANK=$PWD/bench/bank/stage2 \
BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_SPLIT=dev \
nvim --headless -u NONE -i NONE -n \
  --cmd "lua package.path = vim.fn.getcwd()..'/bench/?.lua;'..package.path" \
  -c "lua require('bank_answerability').main()" -c "qa!"
```

## Experiments

- `line` — cut a whole code line out of the file (a line at least 20 lines into
  the file that is not a comment and not only closing punctuation), give the
  model the text before and after it, and ask it to write the line back.
  Exact match is the first non-empty output line, trimmed, against the line.
- `args` — find `name(` calls whose arguments and closing `)` are on the same
  line, remove the argument text and the `)` that closes the call, and ask the
  model to write both. The expected text is the removed argument text followed
  by the closing `)`. Two outcomes are recorded for every case:
  - `exact` — the output, up to the `)` that closes the call (balanced, so
    nested calls survive), equals the expected text including the closing `)`.
  - `arguments_match` — the output is exact, or it stops after the argument text
    without the closing `)`. A model that leaves the call open therefore scores
    `arguments_match` but not `exact`.

  The two counts and rates are reported apart, so the gap between them is how
  often a model wrote the arguments but did not finish the call. Text after the
  closing `)` is not scored.
- `block` — remove a run of consecutive indented lines (`BENCH_BLOCK_LINES`,
  default 3) that starts a statement and ends on a statement boundary, and ask
  the model to write the run back. Exact match is every line of the run,
  compared with the indentation and the blank edges removed, so a completion
  that re-indents the code still counts. The run also reports how many single
  lines matched, which separates "wrote the code with one wrong identifier" from
  "wrote something unrelated".

Cases are sampled deterministically (evenly across the candidate list, files
sorted) so both arms and both re-runs use the same cases. The `args` experiment
skips lines containing quotes, because a `)` inside a string literal would
otherwise end the argument span. The `block` experiment needs the line above the
run to end a statement, skips runs with comments, attributes or several lines
that are only closing punctuation, and keeps runs of 40 to 400 characters.

## Running

Needs Neovim 0.12, `rust-analyzer` on `PATH`, and the key at
`~/.config/sm-ds/siliconflow.key`.

```sh
cd /home/inubashiri/proj/neovim-plugin/bilayer.nvim

# experiment 1, 200 cases
BENCH_EXPERIMENT=line BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_CASES=200 BENCH_CONTEXT=on \
nvim --headless --clean -u NONE -c "luafile bench/run.lua" -c "qa!"

BENCH_EXPERIMENT=line BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_CASES=200 BENCH_CONTEXT=off \
nvim --headless --clean -u NONE -c "luafile bench/run.lua" -c "qa!"

# experiment 2, 50 cases
BENCH_EXPERIMENT=args BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_CASES=50 BENCH_CONTEXT=on \
nvim --headless --clean -u NONE -c "luafile bench/run.lua" -c "qa!"

BENCH_EXPERIMENT=args BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_CASES=50 BENCH_CONTEXT=off \
nvim --headless --clean -u NONE -c "luafile bench/run.lua" -c "qa!"

# experiment 3, 60 cases
BENCH_EXPERIMENT=block BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_CASES=60 BENCH_CONTEXT=on \
nvim --headless --clean -u NONE -c "luafile bench/run.lua" -c "qa!"

BENCH_EXPERIMENT=block BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_CASES=60 BENCH_CONTEXT=off \
nvim --headless --clean -u NONE -c "luafile bench/run.lua" -c "qa!"
```

The headless instance exits by itself and prints the table. A delta is printed
only when complete content identities match exactly one recorded run of the
other context arm.

| variable | default | meaning |
| --- | --- | --- |
| `BENCH_EXPERIMENT` | required | `line`, `args` or `block` |
| `BENCH_PROJECT` | required | project root with `Cargo.toml` |
| `BENCH_PROVIDER` | `fim` | `fim` sends the fill-in-the-middle request, `chat` sends the plugin's chat request |
| `BENCH_MODEL` | `Qwen/Qwen3-Coder-30B-A3B-Instruct` | model name |
| `BENCH_CONTEXT` | `on` | `on` or `off` |
| `BENCH_LSP_PLACEMENT` | `top` | where the collected editor context goes in the FIM prompt: `top`, `top_comment`, `before_cursor` or `before_cursor_comment`; the comment placements prefix every context line with the buffer's comment leader |
| `BENCH_AFTER_FILTER` | 0 | the plugin's `after_cursor_filter_length` applied to the answer before scoring; 0 leaves it unfiltered (the harness did not filter at all before this knob existed) |
| `BENCH_CASES` | 200 / 50 / 60 | number of cases |
| `BENCH_BANK` | unset | case bank directory; without it the run builds cases from `BENCH_PROJECT` |
| `BENCH_SPLIT` | `dev` | `dev` or `heldout`; held-out cases load only when this is set explicitly |
| `BENCH_BANK_CARGO` | 0 | 1 also repeats the offline `cargo check` proof of every repair case |
| `BENCH_BANK_SERVER` | 0 | 1 also re-proves every recorded diagnostic with a live language server |
| `BENCH_BANK_CONTEXT` | 0 | 1 runs the dependency-visibility pass described above |
| `BENCH_BANK_CONTEXT_ONLY` | unset | comma-separated case ids the visibility pass is limited to |
| `BENCH_BANK_CONTEXT_TIMEOUT` | 400 | collector budget the visibility pass uses |
| `BENCH_CONCURRENCY` | 2 | parallel requests |
| `BENCH_MAX_TOKENS` | 96 / 40 / 128 | completion budget |
| `BENCH_BLOCK_LINES` | 3 | lines removed by one `block` case |
| `BENCH_TPM` | 200000 | starting tokens-per-minute budget |
| `BENCH_LSP_SETTLE_MS` | 120 | wait for fresh diagnostics per case |
| `BENCH_RESULTS` | `bench/results` | where JSON files go |
| `BENCH_DEBUG` | 0 | print the first N case bodies and five misses |
| `BENCH_INIT_TIMEOUT_S` | 60 | budget for the language server to start |
| `BENCH_INDEX_TIMEOUT_S` | 300 | budget for rust-analyzer to prime its caches |
| `BENCH_REQUEST_BUDGET_S` | 180 | budget for one case, retries included |
| `BENCH_DEADLINE_S` | 1800 | budget for the whole run |
| `BENCH_NO_SUFFIX` | 0 | 1 leaves the suffix out of the FIM body |
| `BENCH_CONTEXT_EDITS` | 0 | 1 seeds one synthetic recent edit per case before collecting context, to compare the arms with edit history on and off; the seeded record is a neighbouring line and never the answer, and a seeded edit is simulated, not a real user edit |
| `BENCH_SEED_EDITS` | unset | JSON `{"path","line","text"}` seeded as the recent edit instead of the synthesized neighbouring line; this overrides the default record with an explicit one |
| `BENCH_CASE_IDS` | unset | comma-separated case ids to run, so one case or a few decisive cases can be repeated without the rest of the split |
| `BENCH_CONTEXT_MAX_CHARS` | the plugin's value | character budget of the collected context, for asking whether a smaller context keeps its information while adding less noise to the prompt |
| `BENCH_COMFORT_BUDGET_S` | unset | adds the count of cases over that wait |

Progress goes to stderr and is flushed after every line, so a run whose output is
piped still shows the stage it reached and how each request finished. When a
stage exceeds its budget the run exits with status 2 and names that stage. When
requests fail after their retries the run still writes its result file, records
the failure on the case and the `request_failures` count in the JSON, prints the
count, and exits with status 1. Failed cases score as misses and stay out of the
exact and `arguments_match` counts.

## Output

Automatic deltas require complete input, configuration, implementation and runtime
identities, valid observations for both context arms, and exactly one matching
recorded run. The runner captures identities before and after requests. Missing
evidence or a change during the run disables the delta; the report records
`identity_errors`. Older saved reports remain readable but cannot pair without
runtime evidence. Saved results are never backfilled.

Input capture uses `cargo metadata --offline --locked` and hashes the project,
workspace and resolved package source trees. It does not download dependencies.
Generated `target` files, Git metadata and the configured results directory are
excluded. Symbolic links, sensitive file names, unreadable files and exceeded
snapshot budgets make input evidence unavailable rather than silently omitting
files. Keep fixture trees small and dependencies available offline.

The configuration identity includes collector settings, request templates and
Lua callback code and captures, but excludes the API-key source and the context
arm toggle. The implementation identity hashes current plugin and harness source,
including uncommitted changes. A matching commit alone is not sufficient. These
checks do not make model output deterministic or capture arbitrary external state
read by custom callbacks; freeze that state before making a comparison.

Runtime capture supports local Linux ELF tools. Both arms hash the real Neovim
executable and its Lua runtime, installed Rust tools, compiler driver and installed
standard-library sources, and the selected runtimepath Rust parser. Rustup shims
are resolved offline in the project directory; the server and parser are pinned
to the resolved paths. The off arm probes versions and parses scratch Rust text
but never starts or attaches a language server or invokes the collector.
`runtime_observation` records arm-specific LSP and parser state separately from
the common `runtime_manifest_hash`.

Runtime capture fails closed above 16 probes, 2 seconds per probe, 16 KiB of probe
output, 16000 enumerated entries, 256 MiB per file, or 512 MiB of unique file bytes.
Each snapshot also checks a cooperative 30-second budget; synchronous file reads
have no hard wall-clock guarantee. Runtime artifact symlinks have a 16-hop limit;
source-tree symlinks and executable wrapper scripts are unsupported. Missing
parsers or standard sources are recorded explicitly. This scope does not attest
all OS libraries, target rlibs, filesystem caches or CPU scheduling, and does not
claim reproducibility across operating systems.

The printed table has one row per run: experiment, context arm, cases, exact
matches, exact rate, mean request time, `arguments_match` matches, median and p90
request time and wall-clock seconds, followed by a line with both the exact and
the `arguments_match` counts and rates. A `block` run prints a line with the number
of block lines that matched. Each run also writes
`bench/results/<experiment>_ctx-<on|off>_n<count>_<timestamp>.json` with the
per-case expected and generated text.

The JSON keeps the fields earlier scripts used: `matched` and `rate` are the
exact counts, and `cases[].match` is the exact outcome. The new fields are:

| field | meaning |
| --- | --- |
| `arguments_match` | cases whose arguments match, a missing final `)` tolerated |
| `arguments_match_rate` | `arguments_match / n_cases` |
| `cases[].arguments_match` | the `arguments_match` outcome for that case |
| `cases[].got` | the output up to the `)` that closes the call |
| `cases[].collection_stats` | collector elapsed milliseconds, cache/timeout flags and per-source emitted/dropped characters; absent when not measured |
| `request_failures` | cases whose request failed after its retries |
| `pair_id` | identifies the cases and the settings that change results |
| `case_manifest_hash` | hash of the cases the run measured |
| `settings_hash` | hash of model, provider, token budget, temperature, filters and plugin version |
| `plugin_version` | the commit the plugin was loaded from |
| `input_manifest_hash` | project, workspace, resolved Cargo packages and dependency metadata |
| `context_config_hash` | effective collector and request settings, excluding the context arm |
| `implementation_hash` | current plugin and harness source, including dirty files |
| `runtime_manifest`, `runtime_manifest_hash` | schema1 local runtime inventory and its content hash; the fourth required pairing identity |
| `runtime_observation` | separate arm-specific LSP readiness, command, server information and parser probe |
| `case_manifest` | complete case inputs used to recompute candidate pair IDs |
| `identity_errors` | missing or changed evidence that prevents automatic comparison |
| `after_filter`, `no_suffix`, `temperature` | the settings the run used |

`pair_id` pairs a run with the run of the other context arm only when the case
manifest and the settings that change results match: model, provider,
`max_tokens`, temperature, `after_filter`, `no_suffix` and the plugin version.
The context arm is left out, because it is the only difference inside a pair.
The delta is printed only when exactly one recorded run of the other context arm
has complete, consistent runtime evidence and a matching recomputed `pair_id`.
The fourth runtime hash and the other content identities are part of these settings.
When none or several runs qualify, the harness does not compute a delta.

## Notes

- With the context on, the harness starts `rust-analyzer` for the project, waits
  for it to finish priming its caches, and then checks that `workspace/symbol`
  answers before running the cases. With the context off it does not start a
  language server at all.
- The plugin's default `context_providers.lsp` settings are used unchanged,
  including one shared `timeout_ms = 120` budget for collection. Requests receive
  only the remaining time. Synchronous parsing and file loading cannot be
  preempted, so this is not proof of a 120 ms wall-clock maximum.
- Buffer changes are sent to the server without debounce, and the client's
  diagnostics for the buffer are cleared before each case. The harness then
  waits up to `BENCH_LSP_SETTLE_MS` for diagnostics of the current buffer
  version, so a case cannot see another case's diagnostics.
- Only the target text is removed from the buffer; the file on disk is never
  modified.

## Repair benchmark

`bench/repair.lua` measures whether the diagnostics block in the interweave repair
prompt helps a model fix broken Rust code. Every case runs twice:

- `repair` sends the prompt `:Bilayer interweave repair` builds, which starts with the
  diagnostics block.
- `control` sends the same messages with the diagnostics block removed.

The model, sampling settings and editable region are the same, so the
difference between the two pass rates is the effect of the diagnostics.

Diagnostics come from `cargo check --offline --locked --message-format=json`,
not from rust-analyzer. In headless Neovim 0.12 rust-analyzer does not deliver
diagnostics to `vim.diagnostic`; it only answers pull requests, and an explicit
pull returned an empty list. The harness reads the compiler errors from cargo
and puts them into the buffer's diagnostics, which is what the plugin reads
when it builds the repair prompt.

Each case makes one deterministic edit in a real Rust file. The break kinds
are:

| kind | edit |
| --- | --- |
| `field` | rename a field at its use |
| `method` | rename a method call |
| `arity` | remove the last argument of a call |
| `await` | delete the `.await` before a `?` |
| `path` | rename a call to a function defined in the same file |
| `str` | pass a string literal where a `String` is expected |

A candidate is used only when `cargo check` reports the expected kind of error
on the edited line. Candidates that produce no error, an error on another line
or a different error are skipped and listed in the result file.

The harness copies the project to `BENCH_SCRATCH/project` and uses
`BENCH_SCRATCH/target` as `CARGO_TARGET_DIR`, so the original project is never
built or modified. For each case it applies the break, builds the context with
the diagnostic, sends both prompts, applies each answer at the context range
and runs `cargo check` again. An arm passes only when `cargo check` exits with
code 0 after its answer, so a check that reports errors without a zero exit code
cannot pass. The exit code is stored as `verify_exit` for every case and arm in
both the JSON and the printed summary.

### Running

Needs Neovim 0.12, `cargo`, `curl`, an API key, and a project whose `target`
directory is already built. The key is read from
`~/.config/sm-ds/siliconflow.key` unless `BENCH_KEY_PATH` names another file.

```sh
cd /home/inubashiri/proj/neovim-plugin/bilayer.nvim

BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_SCRATCH=/tmp/repair-bench \
BENCH_CASES=24 \
nvim --headless --clean -u NONE -c "luafile bench/repair.lua" -c "qa!"
```

| variable | default | meaning |
| --- | --- | --- |
| `BENCH_PROJECT` | required | project root with `Cargo.toml` |
| `BENCH_SCRATCH` | `/tmp/bilayer-repair-bench` | scratch root, outside the project |
| `BENCH_CASES` | 24 | number of cases |
| `BENCH_MODEL` | `Qwen/Qwen3-Coder-30B-A3B-Instruct` | model name |
| `BENCH_MAX_TOKENS` | 4096 | completion budget |
| `BENCH_TEMPERATURE` | 0 | sampling temperature |
| `BENCH_TPM` | 200000 | starting tokens-per-minute budget |
| `BENCH_END_POINT` | `https://api.siliconflow.cn/v1/chat/completions` | chat completions endpoint |
| `BENCH_KEY_PATH` | `~/.config/sm-ds/siliconflow.key` | file with the bearer token |
| `BENCH_RESULTS` | `bench/results` | where JSON files go |
| `BENCH_DEBUG` | 0 | write the first case prompts to the results directory |
| `BENCH_DEADLINE_S` | 3600 | budget for the whole run |
| `BENCH_REQUEST_BUDGET_S` | 240 | time allowed for one request |
| `BENCH_COMFORT_BUDGET_S` | 6 | per-case wait that still feels fine, for the summary |
| `BENCH_COLD_TARGET` | 0 | 1 skips copying the project `target` directory |

Requests are sent one at a time. A request that keeps failing after its retries
marks that arm's case as failed and is counted in `request_failures`; the run
still writes its result file, prints the failures and exits with status 1.

### Output

Automatic deltas require complete input, configuration, implementation and runtime
identities, valid observations for both context arms, and exactly one matching
recorded run. The runner captures identities before and after requests. Missing
evidence or a change during the run disables the delta; the report records
`identity_errors`. Older saved reports remain readable but cannot pair without
runtime evidence. Saved results are never backfilled.

Input capture uses `cargo metadata --offline --locked` and hashes the project,
workspace and resolved package source trees. It does not download dependencies.
Generated `target` files, Git metadata and the configured results directory are
excluded. Symbolic links, sensitive file names, unreadable files and exceeded
snapshot budgets make input evidence unavailable rather than silently omitting
files. Keep fixture trees small and dependencies available offline.

The configuration identity includes collector settings, request templates and
Lua callback code and captures, but excludes the API-key source and the context
arm toggle. The implementation identity hashes current plugin and harness source,
including uncommitted changes. A matching commit alone is not sufficient. These
checks do not make model output deterministic or capture arbitrary external state
read by custom callbacks; freeze that state before making a comparison.

The printed table has one row per arm with cases, passes, pass rate, prompt
tokens and completion tokens. The run also prints the delta in percentage
points, the 60% gate verdict for the repair arm, the mean cost per case, the
request failure count, the `cargo check` exit code of every case and arm, and the
wall-clock time. Each run writes
`bench/results/repair_n<count>_<timestamp>.json` with both arms, every case, the
`verify_exit` of both arms, and the skipped candidates.

## Recorded results

These are the runs on this machine. These runs carry no `pair_id` and none of the
four content identities, so `bench/report.lua` refuses to pair them and the deltas
below are descriptive arithmetic, not a paired comparison. Re-score them with
`bench/rescores/20261109-args/` before quoting an `args` number; the new numbers
differ for four runs (`053023` 28→26, `053247` 26→24, `054842` 27→25, `055102`
26→23). The completion rows were also scored before the
exact and `arguments_match` outcomes were recorded, so they are not directly
comparable to new `args` runs: the old `args` rows counted a model that left the
call open as a match. The repair rows were scored before the pass rule required
a zero `cargo check` exit code, although every recorded run checked the exit
code of the baseline check.

The completion runs use
`Qwen/Qwen3-Coder-30B-A3B-Instruct` with `temperature = 0`, except the rows marked
chat, which use `deepseek-ai/DeepSeek-V3.2`. The table keeps the original numbers
as recorded; each is matches out of the cases of one arm, and the JSON file is in
`bench/results/` with the model it used.

### Completion

| experiment | project | cases | context off | context on | delta |
| --- | --- | --- | --- | --- | --- |
| `line` | codex-auth-switcher | 200 | 118 (59.0%) | 117 (58.5%) | −0.5 pp |
| `line` | babel | 200 | 133 (66.5%) | 130 (65.0%) | −1.5 pp |
| `args` | codex-auth-switcher | 50 | 25 (50.0%) | 24 (48.0%) | −2.0 pp |
| `args` (chat) | codex-auth-switcher | 50 | 28 (56.0%) | 26 (52.0%) | −4.0 pp |
| `args` (definition) | codex-auth-switcher | 50 | 24 (48.0%) | 25 (50.0%) | +2.0 pp |
| `args` (definition, chat) | codex-auth-switcher | 50 | 27 (54.0%) | 26 (52.0%) | −2.0 pp |
| `block` | codex-auth-switcher | 60 | 9 (15.0%) | 8 (13.3%) | −1.7 pp |

The rows marked definition were recorded after the call signature started to
come from the definition site instead of the hover text. The context arm is not
idle in these runs. The collected block averages 730 characters per case in the
`line` run, 286 in the `args` hover run, 308 and 319 in the `args` definition
runs and 222 in the `block` run, and the call signature of the called name
reached the prompt in 34 of the 50 argument cases in the hover run.

None of these descriptive deltas shows a gain, and they are small next to the
per-arm sampling uncertainty (about 7 points for the 200-case runs, 14 for the
50-case argument runs and 9 for the 60-case block run). Those are rough single-arm
intervals, not paired intervals for the difference; a paired interval needs the
per-case outcomes and the identity evidence these runs lack. The definition runs
moved the argument rate by +2.0 points
with fill-in-the-middle and −2.0 points with the chat request, so the signature
source did not change the outcome. The conclusion these runs support is that
the editor context does not change completion quality on this model, not that
it makes completions worse. The `block` line accuracy moved from 61/180 to
67/180, which is +3.3 points on 180 lines and also inside the noise.

The likely reason is that the completion prompt is a fill-in-the-middle request
over the file itself, so the model already sees the code around the cursor; a
short summary of the same file adds little. The context costs latency and tokens
without paying for itself on this task.

The text after the cursor is a different matter. On forty `line` cases of
codex-auth-switcher, a request that carried the suffix matched 29 and then 30
cases (72.5% and 75.0%); the same request with `BENCH_NO_SUFFIX=1` matched 20
three times (50.0%). The suffix is 15450 characters and about 4400 of the 4687
tokens the request is estimated at, so it is most of the request body, and the
endpoint does read it. Two hand-written probes that changed only the suffix came
back with byte-identical text, but both prompts ended where one continuation is
overwhelmingly likely, so they could not tell the two apart. Forty cases is
still a 14-point interval at 95%, so treat the size of the gain loosely and the
direction as settled.

The recorded `line` runs take a median of 1046 and 1253 ms per request and a p90
of 1533 and 2011 ms. Those are whole completions, because the benchmark does not
stream; with streaming on, what the editor waits for is the first token.

### Where fill-in-the-middle is available

A completion model needs an endpoint that accepts `prompt` and `suffix`. Both
keys on this machine were asked which of their models do that, by posting one
small request per model and reading the answer.

SiliconFlow serves it for one model only. Every other model tried answered
`{"code":20031,"message":"FIM is not supported for this model."}`:
Kimi-K2.7-Code, GLM-4.5-Air, GLM-5.3-Flash, Step-3.5-Flash, Ling-flash-2.0,
Ling-mini-2.0, Seed-OSS-36B-Instruct, Hunyuan-A13B-Instruct, Qwen3.5-35B-A3B,
Qwen3.6-35B-A3B and DeepSeek-V4-Flash. `Qwen/Qwen3-Coder-30B-A3B-Instruct`
answers, so the model these benchmarks use is the only one of the ninety-nine
listed that can.

aihubmix serves none. `/v1/fim/completions` answers 404, and `/v1/completions`
refused every code model its model list advertises: `codestral-latest` and
`aihubmix-Codestral-2501` answer `no_available_channel`, the Qwen2.5 coder
entries answer `Model not exist` or 403, `qwen3-coder-flash` rejects the request
shape, and `gpt-5.1-codex-mini` answers "The requested operation is unsupported".
The model list is a catalogue, not stock.

So another completion model needs a new key or a local server, not a different
name on the same key. Codestral and the DeepSeek beta endpoint both take
`prompt` and `suffix` directly, and a local llama.cpp or Ollama server does too.

### Repair

| run | model | cases | repair | control | delta | gate 60% |
| --- | --- | --- | --- | --- | --- | --- |
| `repair_n24` | Qwen3-Coder-30B | 24 | 11 (45.8%) | 1 (4.2%) | +41.7 pp | fail |
| `repair_n30` | Qwen3-Coder-30B | 30 | 13 (43.3%) | 2 (6.7%) | +36.7 pp | fail |
| `repair_n30` | DeepSeek-V3.2 | 30 | 26 (86.7%) | 17 (56.7%) | +30.0 pp | pass |
| `repair_n30` | gpt-5.6-sol | 30 | 30 (100%) | 30 (100%) | +0.0 pp | pass |
| `repair_n30` | gpt-6.1-sol (local login) | 30 | 30 (100%) | 30 (100%) | +0.0 pp | pass |

The file name only carries the case count, so the last two rows share their name
with the second one, and the model column is what tells them apart.

The control arm sends the same prompt with the diagnostics block removed, so the
delta is the effect of the diagnostics alone. On the small model, removing the
block means the file is almost never fixed (4.2% and 6.7%), and keeping it fixes
about two in five, which is short of the 60% gate. DeepSeek-V3.2 clears the gate
at 86.7%, but its control arm rises to 56.7% at the same time, so the
diagnostics are worth +30.0 points to it instead of +37 to +42. With
`gpt-5.6-sol` both arms fix all thirty cases, so the block is worth nothing on
this model and the gate stops meaning anything: the task is too easy for it.

The control arm is what makes this result worth reporting: the diagnostics are
the part that makes repair work at all, and the repair prompt would be useless
without them. The stronger the model, the less the block adds, and a strong
enough model makes it redundant. None of the rows says the block makes a strong
model worse.

`deepseek-ai/DeepSeek-V4-Pro` on SiliconFlow has no row because the run did not
finish. Its answers took 30 to 231 seconds each and two requests in a row hit the
240 second request timeout, so the harness stopped at case 5 of 30 and wrote no
result file, which is what it does when a request fails. A model that slow cannot
be measured with these prompt sizes until the request budget is raised.

Both 100% rows are saturated: every case passes in both arms, so the block only
moves where the model puts the cursor placeholder and the repaired code comes out
the same length either way. A run can only separate the arms while the model
still struggles with the task.

The `gpt-6.1-sol` row did not use an API key at all. It went through
`bench/codex_openai_shim.py`, a small local server that answers
`/v1/chat/completions` by running the machine's own `codex exec`, so the run
spend came out of the ChatGPT subscription rather than an API balance. See
`bench/CODEX_SHIM.md` for how to start it and what it costs per case.

The `gpt-5.6-sol` run used `BENCH_END_POINT=https://aihubmix.com/v1/chat/completions`
with the key at `~/.config/sm-ds/aihubmix.key`. The model accepts the body the
harness sends, so no request shape change was needed. `gpt-5.3-codex` cannot be
used here: the same endpoint serves it only on `/v1/responses` and answers
`http 400 The requested operation is unsupported` on `/v1/chat/completions`.

### How long a repair takes

A pass rate says nothing about whether the repair arrives while you are still
looking at the error, so the runs were also read against a six second wait. The
time of one case is the request plus the `cargo check` that follows it, about
0.6 s of the total.

| model | cases | repaired | repaired within 6 s | median case |
| --- | --- | --- | --- | --- |
| Qwen3-Coder-30B | 30 | 13 (43.3%) | 2 of 13 | 7.5 s |
| DeepSeek-V3.2 | 30 | 26 (86.7%) | 0 of 26 | 13.5 s |
| gpt-5.6-sol | 30 | 30 (100%) | 30 of 30 | 3.4 s |
| gpt-6.1-sol (local login) | 30 | 30 (100%) | 0 of 30 | 11.5 s |

The table above ranks models by pass rate, and that ranking rewards slow models.
`gpt-5.6-sol` is the only one that both passes and arrives in time. The local
login reaches the same 100% but takes three times as long, which makes it the
same model in name only for this purpose.


