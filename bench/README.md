# Editor-context benchmark

Measures whether the editor context collected by `lua/minuet/context/lsp.lua`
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

The `<editor_context>` block is therefore the only difference between the two
arms. The endpoint is SiliconFlow's standard FIM endpoint with
`Qwen/Qwen3-Coder-30B-A3B-Instruct`.

## Experiments

- `line` — cut a whole code line out of the file (a line at least 20 lines into
  the file that is not a comment and not only closing punctuation), give the
  model the text before and after it, and ask it to write the line back.
  Exact match is the first non-empty output line, trimmed, against the line.
- `args` — find `name(` calls whose arguments and closing `)` are on the same
  line, remove the argument text between the parens and keep the `)` in the
  suffix, and ask the model to write the arguments. Exact match is the output up
  to the `)` that closes the call (balanced, so nested calls survive) against
  the removed text.

Cases are sampled deterministically (evenly across the candidate list, files
sorted) so both arms and both re-runs use the same cases. The `args` experiment
skips lines containing quotes, because a `)` inside a string literal would
otherwise end the argument span.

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
```

The headless instance exits by itself and prints the table. When the other
context arm for the same experiment, project and case count already has a JSON
file in `bench/results/`, the delta is printed too.

| variable | default | meaning |
| --- | --- | --- |
| `BENCH_EXPERIMENT` | required | `line` or `args` |
| `BENCH_PROJECT` | required | project root with `Cargo.toml` |
| `BENCH_CONTEXT` | `on` | `on` or `off` |
| `BENCH_CASES` | 200 / 50 | number of cases |
| `BENCH_CONCURRENCY` | 6 | parallel requests |
| `BENCH_MAX_TOKENS` | 24 / 40 | completion budget |
| `BENCH_TPM` | 200000 | starting tokens-per-minute budget |
| `BENCH_LSP_SETTLE_MS` | 120 | wait for fresh diagnostics per case |
| `BENCH_RESULTS` | `bench/results` | where JSON files go |
| `BENCH_DEBUG` | 0 | print the first N case bodies and five misses |
| `BENCH_INIT_TIMEOUT_S` | 60 | budget for the language server to start |
| `BENCH_INDEX_TIMEOUT_S` | 300 | budget for rust-analyzer to prime its caches |
| `BENCH_REQUEST_BUDGET_S` | 180 | budget for one case, retries included |
| `BENCH_DEADLINE_S` | 1800 | budget for the whole run |

Progress goes to stderr and is flushed after every line, so a run whose output is
piped still shows the stage it reached and how each request finished. When a
stage exceeds its budget the run exits with status 2 and names that stage. When
any request still fails after its retries the run writes no result file and
exits with status 2, because a failed request scored as a miss would make the
rate wrong.

## Output

The printed table has one row per run: experiment, context arm, cases, exact
matches, rate, mean request time and wall-clock seconds. Each run also writes
`bench/results/<experiment>_ctx-<on|off>_n<count>_<timestamp>.json` with the
per-case expected and generated text.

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
