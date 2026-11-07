# Codex chat-completions shim

`bench/codex_openai_shim.py` is a small local HTTP server that answers
OpenAI-style chat-completion requests by running the Codex CLI. It lets a
benchmark that only knows how to POST to `/v1/chat/completions` use this
machine's ChatGPT/Codex login instead of an API key.

It needs Python 3 and a logged-in `codex` CLI. It uses only the standard
library, so there is nothing to install.

## What it does

- It listens on `127.0.0.1:8766` and serves `POST /v1/chat/completions`.
- It flattens the request's `messages` into one prompt, in order. System
  messages keep a `system:` label, assistant messages keep an `assistant:`
  label, and user text is passed through unchanged.
- It runs `codex exec --ephemeral -s read-only --skip-git-repo-check -C <fresh
  temp dir> -o <temp file> -m <request model> -` with the prompt on stdin.
  The temp dir is new for every request, so the agent cannot touch this
  repository.
- It reads the agent's last message from the temp file, deletes the temp dir,
  and returns it as `choices[0].message.content` (the only choice) in a normal
  chat-completion response. `usage` is filled with zeros.
- It ignores the incoming `Authorization` header. The Codex login in
  `~/.codex` is the credential, and the shim never reads an API key.
- On a failure it answers with a JSON `error` object and a non-200 status
  (400 for a bad request, 502 when `codex` fails, 504 on timeout). A failed
  request is reported by the harness instead of being scored as a wrong
  answer.
- It has a 215 s request timeout. On timeout it kills the whole `codex`
  process group. The HTTP server uses one worker at a time, so two requests
  never run two agents at once.
- It writes one line per request to stderr with the status, latency, prompt
  size and output size. It never writes prompt or answer text.

## How to start it

```sh
cd /home/inubashiri/proj/neovim-plugin/minuet-ai.nvim
python3 bench/codex_openai_shim.py
```

It then listens on `http://127.0.0.1:8766`. Options and environment variables:

| Setting | Default | Meaning |
| --- | --- | --- |
| `--host` | `127.0.0.1` | Bind address. |
| `--port` | `8766` | Port. Do not use 8765. |
| `CODEX_SHIM_CODEX` | `codex` | Path of the Codex CLI. |
| `CODEX_SHIM_DEFAULT_MODEL` | `gpt-6.1-sol` | Model used when the request has none. |
| `CODEX_SHIM_TIMEOUT_S` | `215` | Seconds before a request is killed. |

Stop it with Ctrl-C or `SIGTERM`. It closes the socket and exits cleanly.
Check that it is up with `curl http://127.0.0.1:8766/healthz`.

## How to point the benchmark at it

```sh
cd /home/inubashiri/proj/neovim-plugin/minuet-ai.nvim
printf 'dummy-token' > /tmp/codex-shim.key

BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_SCRATCH=/tmp/repair-codex \
BENCH_CASES=30 \
BENCH_MODEL=gpt-6.1-sol \
BENCH_END_POINT=http://127.0.0.1:8766/v1/chat/completions \
BENCH_KEY_PATH=/tmp/codex-shim.key \
BENCH_TPM=1000000 \
BENCH_DEADLINE_S=7200 \
nvim --headless --clean -u NONE -c "luafile bench/repair.lua" -c "qa!"
```

The key file must exist because the harness reads it, but its contents do not
matter. `BENCH_TPM` and `BENCH_DEADLINE_S` only control the harness's own
budgets; the shim does not report token counts.

## Which model name to use

Use `gpt-6.1-sol`. That is the `model` set in `~/.codex/config.toml`, and the
request's `model` is passed to `codex exec -m`. A name the login has no
entitlement for makes `codex exec` fail, so the shim answers 502 and the
harness retries and then stops with a request error.

## Measured latency

Measured on this machine with the 30-case repair benchmark and model
`gpt-6.1-sol`:

| Measure | Value |
| --- | --- |
| One trivial smoke request | 8.9 s |
| Mean one request (both arms) | 11.7 s |
| Mean one repair-arm request | 11.1 s |
| Mean one control-arm request | 12.3 s |
| Fastest / slowest request | 8.5 s / 18.3 s |
| One case (two requests and two `cargo check` runs) | about 25.6 s |
| Whole 30-case run | 769 s (12.8 min) |
| Prompt / answer size | about 32.7 K chars / 564–1095 chars |
| Failed requests / parse errors | 0 / 0 |

The 30-case run finished with repair 30/30 and control 30/30, a delta of
0.0 pp, and the 60% gate passed. The result file is
`bench/results/repair_n30_20261107T124943.json`.

## Caveat: `codex exec` is an agent, not a completion call

Each request starts a fresh Codex agent. It has its own system prompt, tools,
skills and reasoning settings, and it can read files or run shell commands
before it answers. The last message of that agent turn is what the shim
returns. This has practical consequences:

- The answer is agent prose. Here the model returned the expected
  `<editable_region>...</editable_region>` block and nothing else for all 60
  requests, but nothing enforces that. If an answer contains the markers twice,
  or no markers, the harness's parser rejects it and the case counts as a miss
  (a `parse_error`, not a crash). Text outside the markers is ignored, so a
  short explanation around one correct block is still accepted.
- Latency is seconds per request, not milliseconds, because every request pays
  for a process start and a full agent turn. It also spends the ChatGPT plan's
  usage limits rather than API tokens.
- `temperature`, `max_tokens` and `stream` from the request are ignored, and
  `usage` is always zeros. The harness tolerates all of this.
- Nothing is remembered between requests: `--ephemeral` means every request
  starts from scratch, with no session files left behind.
- The agent works in a fresh temp dir under `/tmp` with a read-only sandbox, so
  it cannot modify this repository. Its temp dir is removed after every
  request, including after a timeout.
