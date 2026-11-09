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

`BENCH_PROVIDER=chat` sends the plugin's chat request instead. The body is
built the way `complete_openai_base` does it: the system prompt, the few-shot
messages and the chat input rendered by the plugin are sent as `messages` to
SiliconFlow's chat endpoint. The chat input template renders the same
`<editor_context>` block, so it is still the only difference between the two
arms. The request uses `temperature = 0`, `stream = false` and `max_tokens`
from `BENCH_MAX_TOKENS`, and the reply is scored the same way.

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
  - `call_closed` — the output is exact, or it stops after the argument text
    without the closing `)`. A model that leaves the call open therefore scores
    `call_closed` but not `exact`.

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
cd /home/inubashiri/proj/neovim-plugin/minuet-ai.nvim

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

The headless instance exits by itself and prints the table. When the other
context arm for the same experiment, project and case count already has a JSON
file in `bench/results/`, the delta is printed too.

| variable | default | meaning |
| --- | --- | --- |
| `BENCH_EXPERIMENT` | required | `line`, `args` or `block` |
| `BENCH_PROJECT` | required | project root with `Cargo.toml` |
| `BENCH_PROVIDER` | `fim` | `fim` sends the fill-in-the-middle request, `chat` sends the plugin's chat request |
| `BENCH_MODEL` | `Qwen/Qwen3-Coder-30B-A3B-Instruct` | model name |
| `BENCH_CONTEXT` | `on` | `on` or `off` |
| `BENCH_AFTER_FILTER` | 0 | the plugin's `after_cursor_filter_length` applied to the answer before scoring; 0 leaves it unfiltered (the harness did not filter at all before this knob existed) |
| `BENCH_CASES` | 200 / 50 / 60 | number of cases |
| `BENCH_CONCURRENCY` | 2 | parallel requests |
| `BENCH_MAX_TOKENS` | 24 / 40 / 128 | completion budget |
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
| `BENCH_COMFORT_BUDGET_S` | unset | adds the count of cases over that wait |

Progress goes to stderr and is flushed after every line, so a run whose output is
piped still shows the stage it reached and how each request finished. When a
stage exceeds its budget the run exits with status 2 and names that stage. When
requests fail after their retries the run still writes its result file, records
the failure on the case and the `request_failures` count in the JSON, prints the
count, and exits with status 1. Failed cases score as misses and stay out of the
exact and `call_closed` counts.

## Output

The printed table has one row per run: experiment, context arm, cases, exact
matches, exact rate, mean request time, `call_closed` matches, median and p90
request time and wall-clock seconds, followed by a line with both the exact and
the `call_closed` counts and rates. A `block` run prints a line with the number
of block lines that matched. Each run also writes
`bench/results/<experiment>_ctx-<on|off>_n<count>_<timestamp>.json` with the
per-case expected and generated text.

The JSON keeps the fields earlier scripts used: `matched` and `rate` are the
exact counts, and `cases[].match` is the exact outcome. The new fields are:

| field | meaning |
| --- | --- |
| `call_closed` | cases whose call is closed, a missing final `)` tolerated |
| `call_closed_rate` | `call_closed / n_cases` |
| `cases[].call_closed` | the `call_closed` outcome for that case |
| `cases[].got` | the output up to the `)` that closes the call |
| `request_failures` | cases whose request failed after its retries |
| `pair_id` | identifies the cases and the settings that change results |
| `case_manifest_hash` | hash of the cases the run measured |
| `settings_hash` | hash of model, provider, token budget, temperature, filters and plugin version |
| `plugin_version` | the commit the plugin was loaded from |
| `after_filter`, `no_suffix`, `temperature` | the settings the run used |

`pair_id` pairs a run with the run of the other context arm only when the case
manifest and the settings that change results match: model, provider,
`max_tokens`, temperature, `after_filter`, `no_suffix` and the plugin version.
The context arm is left out, because it is the only difference inside a pair.
The delta is printed only when exactly one recorded run of the other context arm
has the same `pair_id`; when none or several do, the harness prints that and
does not compute a delta.

## Notes

- With the context on, the harness starts `rust-analyzer` for the project, waits
  for it to finish priming its caches, and then checks that `workspace/symbol`
  answers before running the cases. With the context off it does not start a
  language server at all.
- The plugin's default `context_providers.lsp` settings are used unchanged,
  including `timeout_ms = 50`.
- Buffer changes are sent to the server without debounce, and the client's
  diagnostics for the buffer are cleared before each case. The harness then
  waits up to `BENCH_LSP_SETTLE_MS` for diagnostics of the current buffer
  version, so a case cannot see another case's diagnostics.
- Only the target text is removed from the buffer; the file on disk is never
  modified.

## Repair benchmark

`bench/repair.lua` measures whether the diagnostics block in the duet repair
prompt helps a model fix broken Rust code. Every case runs twice:

- `repair` sends the prompt `:Bilayer duet repair` builds, which starts with the
  diagnostics block.
- `control` sends the same messages with the diagnostics block removed.

The model, sampling settings and editable region are the same, so the
difference between the two pass rates is the effect of the diagnostics.

Diagnostics come from `cargo check --message-format=json`, not from
rust-analyzer. In headless Neovim 0.12 rust-analyzer does not deliver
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
cd /home/inubashiri/proj/neovim-plugin/minuet-ai.nvim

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

The printed table has one row per arm with cases, passes, pass rate, prompt
tokens and completion tokens. The run also prints the delta in percentage
points, the 60% gate verdict for the repair arm, the mean cost per case, the
request failure count, the `cargo check` exit code of every case and arm, and the
wall-clock time. Each run writes
`bench/results/repair_n<count>_<timestamp>.json` with both arms, every case, the
`verify_exit` of both arms, and the skipped candidates.

## Recorded results

These are the runs on this machine. The completion rows were scored before the
exact and `call_closed` outcomes were recorded, so they are not directly
comparable to new `args` runs: the old `args` rows counted a model that left the
call open as a match. The repair rows were scored before the pass rule required
a zero `cargo check` exit code, although every recorded run checked the exit
code of the baseline check.

The completion runs use
`Qwen/Qwen3-Coder-30B-A3B-Instruct` with `temperature = 0`, except the rows marked
chat, which use `deepseek-ai/DeepSeek-V3.2`. Each number is exact
matches out of the cases of one arm, and the JSON file is in `bench/results/`
with the model it used.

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

None of the comparisons shows a gain, and the deltas are all inside
the sampling noise: a 95% interval for the difference is about 7 points for the
200-case runs, 14 points for the 50-case argument runs and 9 points for the
60-case block run. The definition runs moved the argument rate by +2.0 points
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


