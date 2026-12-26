- [Bilayer](#bilayer)
- [Why Bilayer](#why-bilayer)
- [Benchmark](#benchmark)
- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick Start](#quick-start)
  - [Virtual Text Setup](#virtual-text-setup)
  - [Nvim-cmp setup](#nvim-cmp-setup)
  - [Blink-cmp Setup](#blink-cmp-setup)
  - [In-Process LSP for Built-in Completion and Inline Completion](#in-process-lsp-for-built-in-completion-and-inline-completion)
    - [Completion](#completion)
    - [Inline completion](#inline-completion)
  - [LLM Provider Examples](#llm-provider-examples)
    - [Openrouter deepseek-v4-flash](#openrouter-deepseek-v4-flash)
    - [Opencode Go deepseek-v4-flash](#opencode-go-deepseek-v4-flash)
    - [Deepseek deepseek-v4-flash](#deepseek-deepseek-v4-flash)
    - [Ollama Qwen-2.5-coder:7b](#ollama-qwen-25-coder7b)
    - [Llama.cpp Qwen-2.5-coder:1.5b](#llamacpp-qwen-25-coder15b)
- [Selecting a Provider or Model](#selecting-a-provider-or-model)
  - [Understanding Model Speed](#understanding-model-speed)
- [Configuration](#configuration)
  - [Editor Context from the Language Server](#editor-context-from-the-language-server)
- [API Keys](#api-keys)
- [Prompt](#prompt)
  - [Prefix-First vs. Suffix-First](#prefix-first-vs-suffix-first)
- [Providers](#providers)
  - [OpenAI](#openai)
  - [Claude](#claude)
  - [Codestral](#codestral)
  - [Mercury Coder](#mercury-coder)
  - [Gemini](#gemini)
  - [OpenAI-compatible](#openai-compatible)
  - [OpenAI-FIM-compatible](#openai-fim-compatible)
    - [Non-OpenAI-FIM-Compatible APIs](#non-openai-fim-compatible-apis)
  - [Other FIM Providers](#other-fim-providers)
- [Commands](#commands)
  - [`Bilayer change_provider`, `Bilayer change_model`](#bilayer-change_provider-bilayer-change_model)
  - [`Bilayer change_preset`](#bilayer-change_preset)
  - [`Bilayer blink`, `Bilayer cmp`](#bilayer-blink-bilayer-cmp)
  - [`Bilayer virtualtext`](#bilayer-virtualtext)
  - [`Bilayer interweave`](#bilayer-interweave)
  - [`Bilayer next_edit`](#bilayer-next_edit)
  - [`Bilayer lsp`](#bilayer-lsp)
  - [`Bilayer stats`](#bilayer-stats)
- [Next Edit (Opt-in)](#next-edit-opt-in)
- [Interweave (Next Edit Prediction)](#interweave-next-edit-prediction)
  - [Auto Trigger](#auto-trigger)
  - [Recent Edits](#recent-edits)
  - [Repairing Diagnostics](#repairing-diagnostics)
  - [TODO](#todo)
  - [Default Config](#default-config)
- [API](#api)
  - [Virtual Text](#virtual-text)
  - [Interweave](#interweave)
  - [Next Edit](#next-edit)
  - [Lualine](#lualine)
  - [Bilayer Event](#bilayer-event)
    - [Standard Completion Events](#standard-completion-events)
    - [Interweave Events](#interweave-events)
    - [Event Data](#event-data)
- [FAQ](#faq)
  - [Customize `cmp` ui for source icon and kind icon](#customize-cmp-ui-for-source-icon-and-kind-icon)
  - [Customize `blink` ui for source icon and kind icon](#customize-blink-ui-for-source-icon-and-kind-icon)
  - [Significant Input Delay When Moving to a New Line with `nvim-cmp`](#significant-input-delay-when-moving-to-a-new-line-with-nvim-cmp)
  - [Integration with `lazyvim`](#integration-with-lazyvim)
- [Enhancement](#enhancement)
  - [RAG (Experimental)](#rag-experimental)
- [Troubleshooting](#troubleshooting)
- [Contributing](#contributing)
- [Acknowledgement](#acknowledgement)

# Bilayer

## Document Explainer

With an LSP hover available, press `K` to open the original documentation. Press
`K` again in the float to switch to a Chinese Markdown explanation. The first
`K` prepares the explanation in the background by default; set
`document_explainer.first_k = 'original_only'` to wait until the second `K`.

The explanation float supports `i` for a follow-up question, `r` to include the
current code as a reference and retry, `d` to request a diagnostic-focused repair
explanation when diagnostics are present, `c` to clear follow-up history, `Esc`
to cancel an active request or return to the code window, and `q` to close the
float. These keys can be changed with `document_explainer.input_key`,
`reference_key`, `diagnostic_key`, and `clear_history_key`.

Document Explainer uses its own workload route. A route can select a different
provider profile, model, and reasoning effort without changing completion. The
same route table can also select the model used by completion, Interweave, or
Next Edit. Existing provider settings remain the fallback when a workload has
no explicit route.

```lua
require('bilayer').setup {
  document_explainer = {
    first_k = 'prepare',
  },
  ai_routes = {
    profiles = {
      relay = {
        transport = 'openai_compatible',
        endpoint = 'https://relay.example.com/v1/chat/completions',
        api_key = 'MY_RELAY_API_KEY',
        model = 'deepseek-reasoner',
        stream = true,
        capabilities = {
          chat = true,
          streaming = true,
          effort = { 'low', 'medium', 'high' },
        },
      },
    },
    workloads = {
      document_explainer = {
        provider = 'relay',
        model = 'deepseek-reasoner',
        effort = 'high',
      },
      completion = {
        provider = 'relay',
        model = 'deepseek-chat',
      },
      interweave = {
        inherit = 'completion',
      },
      next_edit = {
        inherit = 'completion',
      },
    },
  },
}
```

API keys are read from the named environment variable. Document Explainer supports
OpenAI-compatible chat routes, FIM-compatible completion routes, and the
configured Codex CLI route for Document Explainer and Interweave. Add fallback
entries explicitly under `ai_routes.fallback`; a failed Document Explainer
request never changes providers silently. Workload routes are passed to the
existing backend implementations, so the old provider-specific settings still
work when no route is configured.

**AI code completion for Neovim that reads your project before it writes.**

Bilayer sends the model more than the lines around your cursor. It also looks
at the files near the one you are editing, the definitions your code uses, and
what your language server knows about types and members. The answer shows up as
ghost text that stays out of the way of your completion menu and lands in the
buffer exactly where the preview showed it.

It runs on `curl` and the model of your choice. There is no background binary
and no account to sign in to.

Bilayer started from [minuet-ai.nvim](https://github.com/milanglacier/minuet-ai.nvim)
by [milanglacier](https://github.com/milanglacier) and has been modified since
2026. It is distributed under the GNU General Public License v3.0, like the
original; see [LICENSE](LICENSE).

# Why Bilayer

**It knows your project.**

- **Repository context for any language Neovim knows.** Bilayer finds the
  files that matter for the cursor (imports, siblings, files with similar
  code) and pulls the relevant definitions out of them with Tree-sitter. It
  falls back to plain text matching when a language has no parser. File types
  come from `vim.filetype.match`, so it is not limited to a fixed list.
- **Language server context.** Definitions, hover types, and the members that
  are valid after `.` or `::` are added to the prompt as short comments.
  Library stubs (`node_modules`, `.d.ts`, typeshed) are skipped so they do not
  crowd out your own code.
- **Fast.** The project index is built in the background when you open a
  buffer. Looking up context for a request takes about 8 to 40 ms once the
  index is warm.

**The ghost text behaves.**

- When a suggestion closes a bracket or quote that is already to the right of
  the cursor (for example an auto-paired `)`), that character is replaced
  instead of being pushed to the end of the line. A suggestion that only
  contains a balanced call such as `bar(1, 2)` leaves your `)` alone.
- Lines after the first one are drawn where they will land after you accept.
- Accept everything, one line, or one word at a time.
- The preview moves out of the way of `blink.cmp`, `nvim-cmp`, and the
  built-in popup menu. Long suggestions fold to one line plus `(+N lines)`
  while a menu is open below the cursor.
- Other answers the model gave are listed in a small window you can step
  through, and the accept keys can be shown next to the suggestion.

**The status line tells you what it costs.**

- An animated [Lualine component](#lualine) shows whether a request is
  waiting or streaming, how long it took, how much of the prompt hit the
  provider's cache, and what the session has cost so far.
- Costs are shown in your currency. For `CNY`, DeepSeek and Qwen use their
  published RMB prices instead of a converted USD price.
- Colors follow your color scheme, and the component keeps a fixed width so
  the rest of the status line does not jump around.
- `:Bilayer stats` prints the full breakdown for the session.

# Benchmark

The benchmark asks the model to complete code at real positions in real
projects and counts how often the first suggestion matches what was actually
written there. It covers 6 languages, 3 kinds of positions (rest of a line,
function arguments, and the member after `.`), and 30 positions of each kind,
for 540 cases in total. Every arm uses the same model, DeepSeek `deepseek-chat`
through its fill-in-the-middle endpoint. Only the context sent with the prompt
changes.

- **No context**: the text before and after the cursor only.
- **Copilot-style context**: a re-implementation of GitHub Copilot's prompt
  library, which adds similar snippets from other files.
- **Bilayer**: repository context plus language server context.

| Language   | Project type      | No context | Copilot-style | Bilayer         |
| ---------- | ----------------- | ---------- | ------------- | --------------- |
| C++        | embedded firmware | 69 / 90    | 72 / 90       | **75 / 90**     |
| TypeScript | admin web app     | 61 / 90    | 65 / 90       | **67 / 90**     |
| Lua        | this plugin       | 55 / 90    | 67 / 90       | **68 / 90**     |
| Rust       | CLI tool          | 54 / 90    | 59 / 90       | **60 / 90**     |
| Kotlin     | backend service   | 56 / 90    | 61 / 90       | **63 / 90** \*  |
| Python     | ComfyUI           | 59 / 90    | **64 / 90**   | 61 / 90         |
| **Total**  |                   | 354 (65.6%) | 388 (71.9%)  | **394 (73.0%)** |

What this shows, and what it does not:

- Project context helps a lot. Bilayer completes about 7 more cases out of
  every 100 than the same model with no context.
- Against the Copilot-style prompt, Bilayer is ahead in 5 of 6 languages, but
  the overall gap (6 cases out of 540) is within the noise of a benchmark this
  size. Read it as "on par, slightly ahead", not as a clear win. Python is
  still behind.
- The Copilot-style arm is a re-implementation of the prompt only. It does not
  call GitHub Copilot's service or model.
- \* Kotlin uses repository context only; the language server arm was not run
  for Kotlin. The Python row comes from the latest retrieval settings, the
  other rows from the run before it.

The harness, the case bank, and every raw result file are in
[`bench/`](bench/README.md), so the numbers can be checked and rerun.

# Features

- AI-powered code completion with dual modes:
  - Specialized prompts and various enhancements for chat-based LLMs on code completion tasks.
  - Fill-in-the-middle (FIM) completion for compatible models (DeepSeek,
    Codestral, Qwen, and others).
- Support for multiple AI providers (OpenAI, Claude, Gemini, Codestral, Ollama,
  Llama-cpp, and OpenAI-compatible services).
- Customizable configuration options.
- Streaming support to enable completion delivery even with slower LLMs.
- No proprietary binary running in the background. Just curl and your preferred LLM provider.
- Support `virtual-text`, `nvim-cmp`, `blink-cmp`, `built-in`,
  `mini.completion` frontend.
- Act as an **in-process LSP** server to provide completions (opt-in feature).
- Accept multi-line suggestions line-by-line, so longer suggestions can be
  pulled in incrementally in your own pace.
- Keep the other answers the model can give and list them at the cursor, so you
  can switch to one that fits better without sending another request.
- When your typed text matches the start of a suggestion, Bilayer keeps the
  completion in sync of your typed text rather than discarding it, to reduce
  unnecessary LLM requests and conserving resources.
- Support experimental next-edit prediction through `Bilayer interweave`, plus an
  opt-in `Bilayer next_edit` mode with bounded current-file edits and the same
  preview and accept keys. Existing FIM completion remains available.

**With nvim-cmp / blink-cmp frontend**:

![example-cmp](./assets/example-cmp.png)

**With builtin completion frontend** (requires nvim 0.11+):

![example-builtin-completion](./assets/example-builtin-completion.jpg)

**With virtual text frontend**:

![example-virtual-text](./assets/example-virtual-text.png)

https://github.com/user-attachments/assets/e0c4f2bd-0361-45b4-8eb4-0f49356bd7d9

**With interweave (next-edit prediction)**:

https://github.com/user-attachments/assets/b98699d5-b81d-4061-a1b3-d6f581c6b9b0

<!-- The link above is a showcase video for the virtual text feature, hosted -->
<!-- externally on GitHub. -->

# Requirements

- Neovim 0.10+.
- optional: [nvim-cmp](https://github.com/hrsh7th/nvim-cmp)
- optional: [blink.cmp](https://github.com/Saghen/blink.cmp)
- An API key for at least one of the supported AI providers
- ~~[plenary.nvim](https://github.com/nvim-lua/plenary.nvim)~~ Bilayer now uses
  the builtin `vim.system` and no longer requires plenary.

# Installation

**Lazy.nvim**:

```lua
specs = {
    {
        'InubashiriLix/bilayer.nvim',
        config = function()
            require('bilayer').setup {
                -- Your configuration options here
            }
        end,
    },
    -- optional, if you are using virtual-text frontend, nvim-cmp is not
    -- required.
    { 'hrsh7th/nvim-cmp' },
    -- optional, if you are using virtual-text frontend, blink is not required.
    { 'Saghen/blink.cmp' },
}
```

**Other plugin managers**:

Install it from this repository like any other Neovim plugin. It is not
published on luarocks.org.

# Quick Start

## Virtual Text Setup

```lua
require('bilayer').setup {
    context_providers = {
        repo = { enable = true },
        lsp = {
            enable = true,
            format = 'comment',
            member_completion = true,
        },
    },
    virtualtext = {
        auto_trigger_ft = { '*' },
        show_on_completion_menu = true,
        accept_hint = { enable = true, style = 'inline' },
        candidates = { enable = true, border = 'rounded', blend = 0 },
        keymap = {
            -- accept whole completion
            accept = '<A-A>',
            -- accept one word
            accept_word = '<A-w>',
            -- accept one line
            accept_line = '<A-a>',
            -- accept n lines (prompts for number)
            -- e.g. "A-z 2 CR" will accept 2 lines
            accept_n_lines = '<A-z>',
            -- Switch to the next answer at the cursor
            next = '<C-]>',
            -- Switch to the previous answer at the cursor
            prev = nil,
            dismiss = '<A-e>',
        },
    },
}
```

## Nvim-cmp setup

<details>

```lua
require('cmp').setup {
    sources = {
        {
             -- Include bilayer as a source to enable autocompletion
            { name = 'bilayer' },
            -- and your other sources
        }
    },
    performance = {
        -- It is recommended to increase the timeout duration due to
        -- the typically slower response speed of LLMs compared to
        -- other completion sources. This is not needed when you only
        -- need manual completion.
        fetching_timeout = 2000,
    },
}


-- If you wish to invoke completion manually,
-- The following configuration binds `A-y` key
-- to invoke the configuration manually.
require('cmp').setup {
    mapping = {
        ["<A-y>"] = require('bilayer').make_cmp_map()
        -- and your other keymappings
    },
}
```

</details>

## Blink-cmp Setup

<details>

```lua
require('blink-cmp').setup {
    keymap = {
        -- Manually invoke bilayer completion.
        ['<A-y>'] = require('bilayer').make_blink_map(),
    },
    sources = {
         -- Enable bilayer for autocomplete
        default = { 'lsp', 'path', 'buffer', 'snippets', 'bilayer' },
        -- For manual completion only, remove 'bilayer' from default
        providers = {
            bilayer = {
                name = 'bilayer',
                module = 'bilayer.blink',
                async = true,
                -- Should match bilayer.config.request_timeout * 1000,
                -- since bilayer.config.request_timeout is in seconds
                timeout_ms = 3000,
                score_offset = 50, -- Gives bilayer higher priority among suggestions
            },
        },
    },
    -- Recommended to avoid unnecessary request
    completion = { trigger = { prefetch_on_insert = false } },
}
```

</details>

## In-Process LSP for Built-in Completion and Inline Completion

<details>

**Requirements:**

- Neovim version 0.11 or higher is necessary for built-in completion.
- Neovim version 0.12 or higher is necessary for `vim.lsp.inline_completion`.

**Note:**

`config.lsp.completion.enable` and `config.lsp.inline_completion.enable` are
setup-time options. Bilayer decides which LSP capabilities to expose when
`require('bilayer').setup()` runs, so changing either option later will not
enable the feature for an already-running Bilayer LSP server.

If you might want to use one of these features later in the same session,
enable it during setup first, then control only its per-buffer auto-trigger
behavior at runtime.

### Completion

```lua
require('bilayer').setup {
    lsp = {
        enabled_ft = { 'toml', 'lua', 'cpp' },
        completion = {
            -- Enables automatic completion triggering using `vim.lsp.completion.enable`
            enabled_auto_trigger_ft = { 'cpp', 'lua' },
        },
    }
}
```

The `completion.enabled_auto_trigger_ft` setting is relevant only for built-in
completion (`vim.lsp.completion`). `Mini.Completion` users can ignore this
option, as Mini.Completion uses **all** available LSPs for **auto-triggered**
completion.

For manually triggered completion, ensure `vim.bo.omnifunc` is set to
`v:lua.vim.lsp.omnifunc` and use `<C-x><C-o>` in Insert mode.

**Recommendation:**

For users of `blink-cmp` and `nvim-cmp`, it is recommended to use the native
source rather than through LSP for two main reasons:

1. `blink-cmp` and `nvim-cmp` offer better sorting and async management when
   Bilayer is utilized as a separate source rather than alongside a regular LSP
   such as `clangd`.
2. With `blink-cmp` and `nvim-cmp` native sources, it's possible to configure
   Bilayer for manual completion only, disabling automatic completion. However,
   when Bilayer operates as an LSP server, it is impossible to determine whether
   completion is triggered automatically or manually.

   The LSP protocol specification defines three `triggerKind` values:
   `Invoked`, `TriggerCharacter`, and `TriggerForIncompleteCompletions`.
   However, none of these specifically differentiates between manual and
   automatic completion requests.

**Note**:

- An upstream issue ([tracked
  here](https://github.com/neovim/neovim/issues/32972)) may cause unexpected
  indentation behavior when accepting multi-line completions.

  Currently, Bilayer offers the config option `config.lsp.completion.adjust_indentation`
  (enabled by default) as a temporary workaround. However, the author
  acknowledges that this solution is incomplete and may introduce additional edge
  cases when enabled.

  Therefore, consider the following practices when using built-in completion:
  - Ensure `config.add_single_line_entry = true` and only accept single-line completions.
  - Avoid using Bilayer and built-in completion with languages where indentation
    affects semantics, such as Python.

- Users might call `vim.lsp.completion.enable {autotrigger = true}` during
  the `LspAttach` event when the client supports completion. However, this is
  not the desired behavior for Bilayer. As an LLM completion source, Bilayer can
  face significant rate limits during automatic triggering.

  Therefore, it's recommended to enable Bilayer for automatic triggering using
  the `config.lsp.completion.enabled_auto_trigger_ft` setting.

  For users who uses `LspAttach` event, it is recommeded to verify that the
  server is not the Bilayer server before enabling autotrigger. An example
  configuration is shown below:

```lua
vim.api.nvim_create_autocmd('LspAttach', {
    callback = function(args)
        local client_id = args.data.client_id
        local bufnr = args.buf
        local client = vim.lsp.get_client_by_id(client_id)
        if not client then
            return
        end

        if client.server_capabilities.completionProvider and client.name ~= 'bilayer' then
            vim.lsp.completion.enable(true, client_id, bufnr, { autotrigger = true })
        end
    end,
    desc = 'Enable built-in auto completion',
})
```

### Inline completion

Bilayer can also expose suggestions through Neovim's built-in
`vim.lsp.inline_completion` interface:

```lua
require('bilayer').setup {
    lsp = {
        enabled_ft = { 'toml', 'lua', 'cpp' },
        -- It is recommended to disable completion when use inline_completion
        completion = { enable = false },
        inline_completion = {
            enable = true,
            enabled_auto_trigger_ft = { 'cpp', 'lua' },
        },
    },
}

vim.keymap.set('i', '<A-x>', function()
    vim.lsp.inline_completion.get()
end, { desc = 'accept' })
vim.keymap.set('i', '<A-c>', function()
    vim.lsp.inline_completion.select { count = 1 }
end, { desc = 'cycle to next' })
vim.keymap.set('i', '<A-v>', function()
    vim.lsp.inline_completion.select { count = -1 }
end, { desc = 'cycle to prev' })
```

If you prefer not to use inline completion at startup but still want the option
to enable it for specific buffers later, set
`config.lsp.inline_completion.enable = true` during setup and leave
`config.lsp.inline_completion.enabled_auto_trigger_ft` empty. You can then
enable it at runtime for the current buffer with: `:Bilayer lsp
inline_completion enable_auto_trigger`.

**Recommendation:**

If you want inline suggestions, Bilayer's own `virtualtext` frontend is still
the **recommended** choice. Neovim's built-in `inline_completion` support is a
useful baseline, but in practice it only covers automatic triggering. Bilayer's
`virtualtext` frontend supports a much more comprehensive workflow: it supports
both manual invocation and automatic triggering, keeps suggestions in sync as
you continue typing, and lets you accept longer suggestions incrementally,
including accepting only part of a completion instead of the entire
suggestion at once.

When using LSP inline completion, avoid enabling Bilayer `virtualtext` at the
same time.

</details>

## LLM Provider Examples

### Openrouter deepseek-v4-flash

<details>

```lua
require('bilayer').setup {
    provider = 'openai_compatible',
    request_timeout = 2.5,
    throttle = 1500, -- Increase to reduce costs and avoid rate limits
    debounce = 600, -- Increase to reduce costs and avoid rate limits
    provider_options = {
        openai_compatible = {
            api_key = 'OPENROUTER_API_KEY',
            end_point = 'https://openrouter.ai/api/v1/chat/completions',
            model = 'deepseek/deepseek-v4-flash',
            name = 'Openrouter',
            optional = {
                max_tokens = 56,
                top_p = 0.9,
                provider = {
                     -- Prioritize throughput for faster completion
                    sort = 'throughput',
                },
                -- disable thinking to avoid first token latency
                reasoning_effort = 'none'
            },
        },
    },
}
```

</details>

### Opencode Go deepseek-v4-flash

<details>

```lua
require('bilayer').setup {
    provider = 'openai_compatible',
    request_timeout = 2.5,
    throttle = 1500, -- Increase to reduce costs and avoid rate limits
    debounce = 600, -- Increase to reduce costs and avoid rate limits
    provider_options = {
        openai_compatible = {
            api_key = 'OPENCODE_GO_API_KEY',
            end_point = 'https://opencode.ai/zen/go/v1/chat/completions',
            model = 'deepseek-v4-flash',
            name = 'Opencode',
            optional = {
                max_tokens = 56,
                top_p = 0.9,
                -- disable thinking to avoid first token latency
                thinking = { type = 'disabled' },
            },
        },
    },
}
```

</details>

### Deepseek deepseek-v4-flash

<details>

```lua
require('bilayer').setup {
    provider = 'openai_fim_compatible',
    provider_options = {
        openai_fim_compatible = {
            api_key = 'DEEPSEEK_API_KEY',
            name = 'deepseek',
            optional = {
                max_tokens = 256,
                top_p = 0.9,
            },
        },
    },
}
```

</details>

### Ollama Qwen-2.5-coder:7b

<details>

```lua
require('bilayer').setup {
    provider = 'openai_fim_compatible',
    n_completions = 1, -- recommend for local model for resource saving
    -- I recommend beginning with a small context window size and incrementally
    -- expanding it, depending on your local computing power. A context window
    -- of 512, serves as an good starting point to estimate your computing
    -- power. Once you have a reliable estimate of your local computing power,
    -- you should adjust the context window to a larger value.
    context_window = 512,
    provider_options = {
        openai_fim_compatible = {
            -- For Windows users, TERM may not be present in environment variables.
            -- Consider using APPDATA instead.
            api_key = 'TERM',
            name = 'Ollama',
            end_point = 'http://localhost:11434/v1/completions',
            model = 'qwen2.5-coder:7b',
            optional = {
                max_tokens = 56,
                top_p = 0.9,
            },
        },
    },
}
```

</details>

### Llama.cpp Qwen-2.5-coder:1.5b

<details>

First, launch the `llama-server` with your chosen model.

Here's an example of a bash script to start the server if your system has less
than 8GB of VRAM:

```bash
llama-server \
    -hf ggml-org/Qwen2.5-Coder-1.5B-Q8_0-GGUF \
    --port 8012 -ngl 99 -fa -ub 1024 -b 1024 \
    --ctx-size 0 --cache-reuse 256
```

```lua
require('bilayer').setup {
    provider = 'openai_fim_compatible',
    n_completions = 1, -- recommend for local model for resource saving
    -- I recommend beginning with a small context window size and incrementally
    -- expanding it, depending on your local computing power. A context window
    -- of 512, serves as an good starting point to estimate your computing
    -- power. Once you have a reliable estimate of your local computing power,
    -- you should adjust the context window to a larger value.
    context_window = 512,
    provider_options = {
        openai_fim_compatible = {
            -- For Windows users, TERM may not be present in environment variables.
            -- Consider using APPDATA instead.
            api_key = 'TERM',
            name = 'Llama.cpp',
            end_point = 'http://localhost:8012/v1/completions',
            -- The model is set by the llama-cpp server and cannot be altered
            -- post-launch.
            model = 'PLACEHOLDER',
            optional = {
                max_tokens = 56,
                top_p = 0.9,
            },
            -- Llama.cpp does not support the `suffix` option in FIM completion.
            -- Therefore, we must disable it and manually populate the special
            -- tokens required for FIM completion.
            template = {
                prompt = function(context_before_cursor, context_after_cursor, _)
                    return '<|fim_prefix|>'
                        .. context_before_cursor
                        .. '<|fim_suffix|>'
                        .. context_after_cursor
                        .. '<|fim_middle|>'
                end,
                suffix = false,
            },
        },
    },
}
```

**NOTE**: Special tokens such as `<|fim_prefix|>` vary across different models.
The example code provided uses the tokens specific to `Qwen-2.5-coder`. If you
intend to use a different model, ensure the `llama-cpp` template is updated to
reflect the corresponding special tokens for your chosen model.

For additional example bash scripts to run llama.cpp based on your local
computing power, please refer to [recipes.md](./recipes.md).

</details>

# Selecting a Provider or Model

The `gemini-2.0-flash` and `codestral` models offer high-quality output with
free and fast processing. The `deepseek-v4-flash` model, used with the
`openai_fim_compatible` provider, is an alternative for low-cost APIs and fast
inference. For local LLM inference, you can deploy either `qwen-2.5-coder` or
`deepseek-coder-v2` through Ollama using the `openai-fim-compatible` provider.

We **do not** recommend using thinking models, as this mode significantly
increases latency—even with the fastest models. However, if you choose to use
thinking models, please ensure that their thinking capabilities are disabled.
Refer to the following examples for guidance on how to disable the thinking
feature.

## Understanding Model Speed

For cloud-based providers,
[Openrouter](https://openrouter.ai/google/gemini-2.0-flash-001/providers)
offers a valuable resource for comparing the speed of both closed-source and
open-source models hosted by various cloud inference providers.

When assessing model speed, two key metrics are latency (time to first token)
and throughput (tokens per second). Latency is often a more critical factor
than throughput.

Ideally, one would aim for a latency of less than 1 second and a throughput
exceeding 100 tokens per second.

For local LLM,
[llama.cpp#4167](https://github.com/ggml-org/llama.cpp/discussions/4167)
provides valuable data on model speed for 7B models running on Apple M-series
chips. The two crucial metrics are `Q4_0 PP [t/s]`, which measures latency
(tokens per second to process the KV cache, equivalent to the time to generate
the first token), and `Q4_0 TG [t/s]`, which indicates the tokens per second
generation speed.

# Configuration

Bilayer AI comes with the following defaults:

```lua
default_config = {
    -- Enable or disable auto-completion. Note that you still need to add
    -- Bilayer to your cmp/blink sources. This option controls whether cmp/blink
    -- will attempt to invoke bilayer when bilayer is included in cmp/blink
    -- sources. This setting has no effect on manual completion; Bilayer will
    -- always be enabled when invoked manually. You can use the command
    -- `Bilayer cmp/blink toggle` to toggle this option.
    cmp = {
        enable_auto_complete = true,
    },
    blink = {
        enable_auto_complete = true,
    },
    -- LSP is recommended only for built-in completion. If you are using
    -- `cmp` or `blink`, utilizing LSP for code completion from Bilayer is *not*
    -- recommended.
    lsp = {
        enabled_ft = {},
        -- Filetypes excluded from LSP activation. Useful when `enabled_ft` = { '*' }
        disabled_ft = {},
        completion = {
            enable = true,
            -- if true, warn the user that they should use the native source
            -- instead when the user is using blink or nvim-cmp.
            warn_on_blink_or_cmp = true,
            -- See README In-Process LSP section for more details on this option.
            adjust_indentation = true,
            -- Enables automatic completion triggering using `vim.lsp.completion.enable`
            enabled_auto_trigger_ft = {},
            -- Filetypes excluded from autotriggering. Useful when `enabled_auto_trigger_ft` = { '*' }
            disabled_auto_trigger_ft = {},
        },
        -- Bilayer's own virtualtext frontend is recommended **over** lsp.inline_completion
        inline_completion = {
            enable = false,
            -- if true, warn when LSP inline completion is enabled while
            -- Bilayer virtual text is also configured for use.
            warn_on_virtualtext = true,
            -- if true, warn when both LSP completion and inline completion
            -- are enabled. Enabling only one of them is recommended.
            warn_on_lsp_completion = true,
            -- Enables automatic inline completion using `vim.lsp.inline_completion.enable`
            -- for these filetypes.
            enabled_auto_trigger_ft = {},
            -- Filetypes excluded from inline completion autotriggering.
            disabled_auto_trigger_ft = {},
        },
    },
    virtualtext = {
        -- Specify the filetypes to enable automatic virtual text completion,
        -- e.g., { 'python', 'lua' }. Note that you can still invoke manual
        -- completion even if the filetype is not on your auto_trigger_ft list.
        auto_trigger_ft = {},
        -- specify file types where automatic virtual text completion should be
        -- disabled. This option is useful when auto-completion is enabled for
        -- all file types i.e., when auto_trigger_ft = { '*' }
        auto_trigger_ignore_ft = {},
        keymap = {
            accept = nil,
            accept_line = nil,
            -- accept the next word
            accept_word = nil,
            -- accept n lines (prompts for number)
            accept_n_lines = nil,
            -- Switch to the next answer at the cursor, asking for more answers
            -- once the known ones have been seen.
            next = '<C-]>',
            -- Switch to the previous answer at the cursor.
            prev = nil,
            dismiss = nil,
        },
        -- Whether to show virtual text suggestions while a completion menu
        -- (blink.cmp, nvim-cmp, or builtin pum) is visible. When false, Bilayer
        -- hides immediately on menu open and restores the cached suggestion when
        -- the menu closes. When true, multi-line suggestions collapse to a
        -- single inline line and floating boxes move around the menu.
        show_on_completion_menu = false,
        -- Refuse accept / accept_word / accept_line when no preview is visible.
        accept_only_when_visible = true,
        -- When true, insert-mode virtualtext keys pass through to Neovim's native
        -- binding (e.g. <C-u> deleting to line start) if no preview is visible.
        keymap_fallback = false,
        -- Fallback preview shown when blink.cmp ghost_text occupies the inline
        -- slot or a below-cursor menu would hide a leading-newline suggestion.
        fallback_preview = {
            -- 'after_blink' (inline right after blink.cmp ghost text),
            -- 'takeover' (clear blink.cmp ghost text and keep its menu open),
            -- 'float' (card placed opposite the menu, degrades to 'eol' if tight),
            -- 'eol' (compact end-of-line pill), or 'none' (hide while blocked).
            style = 'after_blink',
            -- Separator inserted before Bilayer text in 'after_blink' mode when
            -- Bilayer diverges from blink.cmp ghost text or starts with a newline.
            separator = '  │ ✦ ',
            -- 'auto' | 'menu' | 'ghost'
            trigger = 'auto',
            max_lines = 6,
            max_width = 72,
            -- 'none', 'padded', 'rounded', 'single', 'double', 'solid', 'shadow', or 'bold'
            border = 'rounded',
            blend = 0,
        },
        trigger = {
            -- How long typing has to pause, in milliseconds, before a request
            -- is sent.
            debounce_ms = 120,
            -- Longest completion shown as virtual text, in lines. Longer
            -- completions are cut to this many lines so that the text shown is
            -- the text that gets inserted.
            max_lines = 10,
            -- Skip the request while the cursor sits inside a word.
            skip_in_identifier = true,
        },
        -- A small hint showing the keys that accept or dismiss a suggestion.
        accept_hint = {
            -- Show the key hint while a suggestion is visible.
            enable = true,
            -- 'float' draws a compact box outside any open completion menu;
            -- 'inline' appends the hint at the end of the line instead.
            style = 'float',
            -- Border style for the floating hint box ('none', 'rounded', 'single', 'solid').
            border = 'none',
            -- Transparency of the floating hint box, from 0 (opaque) to 100.
            blend = 0,
        },
        -- A list of the other answers the model can give at the cursor.
        candidates = {
            -- Draw the list when there is more than one answer, and ask for
            -- more answers when the keys that switch answers run out.
            enable = true,
            -- How many answers to ask for in one request.
            count = 3,
            -- How many answers to keep at most.
            max = 4,
            -- Longest the list may get, in cells.
            max_width = 80,
            -- Border style for the candidates floating window.
            border = 'rounded',
            -- How much of what is under the list shows through, from 0 to 100.
            blend = 0,
            -- Show the keys that switch and take an answer at the bottom of
            -- the list.
            keys = true,
        },
    },
    provider = 'codestral',
    -- the maximum total characters of the context before and after the cursor
    -- 16000 characters typically equate to approximately 4,000 tokens for
    -- LLMs.
    context_window = 16000,
    -- when the total characters exceed the context window, the ratio of
    -- context before cursor and after cursor, the larger the ratio the more
    -- context before cursor will be used. This option should be between 0 and
    -- 1, context_ratio = 0.75 means the ratio will be 3:1.
    context_ratio = 0.75,
    throttle = 1000, -- only send the request every x milliseconds, use 0 to disable throttle.
    -- debounce the request in x milliseconds, set to 0 to disable debounce
    debounce = 400,
    -- Control notification display for request status
    -- Notification options:
    -- false: Disable all notifications (use boolean false, not string "false")
    -- "debug": Display all notifications (comprehensive debugging)
    -- "verbose": Display most notifications
    -- "warn": Display warnings and errors only
    -- "error": Display errors only
    notify = 'warn',
    -- The request timeout, measured in seconds. When streaming is enabled
    -- (stream = true), setting a shorter request_timeout allows for faster
    -- retrieval of completion items, albeit potentially incomplete.
    -- Conversely, with streaming disabled (stream = false), a timeout
    -- occurring before the LLM returns results will yield no completion items.
    request_timeout = 3,
    -- How long to wait for an answer before giving up on a request, in
    -- milliseconds. The built-in backends let curl stop a request on its own
    -- (see request_timeout); this covers a backend that never answers at all.
    unanswered_timeout_ms = 20000,
    -- Command used to make HTTP requests.
    curl_cmd = 'curl',
    -- Extra arguments passed to curl (list of strings, or a function returning a list of strings).
    curl_extra_args = {},
    -- If completion item has multiple lines, create another completion item
    -- only containing its first line. This option only has impact for cmp and
    -- blink. For virtualtext, no single line entry will be added.
    add_single_line_entry = true,
    -- The number of completion items encoded as part of the prompt for the
    -- chat LLM. For FIM model, this is the number of requests to send. It's
    -- important to note that when 'add_single_line_entry' is set to true, the
    -- actual number of returned items may exceed this value. Additionally, the
    -- LLM cannot guarantee the exact number of completion items specified, as
    -- this parameter serves only as a prompt guideline.
    n_completions = 3,
    --  Length of context after cursor used to filter completion text.
    --
    -- This setting helps prevent the language model from generating redundant
    -- text.  When filtering completions, the system compares the suffix of a
    -- completion candidate with the text immediately following the cursor.
    --
    -- If the length of the longest common substring between the end of the
    -- candidate and the beginning of the post-cursor context exceeds this
    -- value, that common portion is trimmed from the candidate.
    --
    -- For example, if the value is 15, and a completion candidate ends with a
    -- 20-character string that exactly matches the 20 characters following the
    -- cursor, the candidate will be truncated by those 20 characters before
    -- being delivered.

    -- The default is 0 for FIM model, and 15 for chat model
    after_cursor_filter_length = function() end,
    -- Similar to after_cursor_filter_length but trim the completion item from
    -- prefix instead of suffix.
    --
    -- Note: FIM completions do not strip surrounding whitespace by default.
    -- Their default filter lengths are 0 because FIM models emit intentional
    -- leading/trailing whitespace. Setting positive filter lengths keeps
    -- duplicate context filtering enabled for FIM completions.
    --
    -- The default is 0 for FIM model, and 2 for chat model
    before_cursor_filter_length = function() end,
    -- proxy port to use
    proxy = nil,
    -- **List** of functions to execute. If any function returns `false`, Bilayer
    -- will not trigger auto-completion. Manual completion can still be invoked,
    -- even if these functions evaluate to `false`, when using `nvim-cmp`,
    -- `blink-cmp`, or virtual text (excluding LSP).
    -- When this list is empty (the default), it always evaluates to `true`.
    -- Note that this is called each time Bilayer attempts to trigger
    -- auto-completion, so ensure the functions in this list are highly efficient.
    enable_predicates = {},
    provider_options = {
        -- see the documentation in each provider in the following part.
    },
    -- see the documentation in the `Prompt` section
    default_system = {
        template = '...',
        prompt = '...',
        guidelines = '...',
        n_completion_template = '...',
    },
    default_system_prefix_first = {
        template = '...',
        prompt = '...',
        guidelines = '...',
        n_completion_template = '...',
    },
    default_fim_template = {
        prompt = '...',
        suffix = '...',
    },
    default_few_shots = { '...' },
    default_chat_input = { '...' },
    default_few_shots_prefix_first = { '...' },
    default_chat_input_prefix_first = { '...' },
    -- Config options for `Bilayer change_preset` command
    presets = {}
}
```

## Editor Context from the Language Server

Bilayer can attach two kinds of extra context to each completion request:

- `repo`: reads definitions, imports, project dependencies, and similar snippets
  from other files in the workspace without waiting for a language server.
- `lsp`: asks attached language servers for call signatures, member completions,
  hover types, and diagnostics around the cursor.

Both are off by default. For the best accuracy across languages, enable `repo`
together with concise comment-formatted `lsp`:

```lua
require('bilayer').setup {
    context_providers = {
        repo = {
            enable = true,
        },
        lsp = {
            enable = true,
            format = 'comment',
            max_chars = 360,
            definition_body_lines = 4,
            dedupe_visible = true,
            skip_cursor_line_diagnostics = true,
            max_diagnostics = 0,
        },
    },
}
```

The available options and their defaults are:

```lua
context_providers = {
    lsp = {
        enable = false, -- Collect editor context from attached language servers.
        max_chars = 1200, -- Maximum number of characters in the collected text.
        symbols = false, -- Include the symbols defined in the current file.
        hover = true, -- Include the hover text of the symbol under the cursor.
        call_signature = true, -- Include the signature of the function called at the cursor.
        definition_body_lines = 12, -- Body lines shown below that signature. 0 keeps only the signature.
        async_workspace = true, -- Search workspace symbols when the hover gives no signature.
        timeout_ms = 400, -- Timeout in milliseconds for language server requests.
        max_diagnostics = 5, -- Maximum number of error and warning diagnostics to include.
        skip_cursor_line_diagnostics = false, -- Skip diagnostics on the line currently being edited.
        dedupe_visible = false, -- Skip entries already visible in the prompt window.
        multiline_call = true, -- Scan preceding lines when inside a multiline function call.
        member_completion = true, -- Query member completions after ., ->, ::, and :.
        format = 'xml', -- Output style: 'xml' or 'comment'.
        recent_edits = true, -- Include edits recently made in other buffers.
        recent_edits_max = 3, -- Maximum number of recent edits to include.
        recent_edits_chars = 300, -- Maximum characters kept for one recent edit.
    },
    repo = {
        enable = false, -- Collect definitions and similar snippets from workspace files.
        max_chars = 2400, -- Maximum total characters of workspace context.
        max_files = 512, -- Maximum workspace files indexed per language.
        max_file_bytes = 131072, -- Skip files larger than this size in bytes.
        max_chunks = 4, -- Maximum similar snippets included.
        chunk_lines = 48, -- Lines per snippet window.
        chunk_stride = 24, -- Line step between snippet windows.
        max_definitions = 3, -- Maximum referenced symbol definitions included.
        include_manifest = true, -- Include project dependencies near imports.
        include_definitions = true, -- Include definitions of referenced symbols.
        include_similar = true, -- Include similar snippets from sibling files.
        format = 'comment', -- Format snippets as comments ('comment') or code ('raw').
        min_score = 0.06, -- Minimum similarity score required to include a snippet.
    },
},
```

The collected text includes the first line of the enclosing function or type,
lists the symbols defined in the file with their signatures when `symbols` is
on, includes the hover text of the symbol under the cursor, adds the signature
of the function called at the cursor, and ends with the error and warning
diagnostics in the buffer. The text is limited to `max_chars` characters. The
called function's signature comes from a hover of its name; when that gives
nothing, `async_workspace` searches the workspace symbols instead.

The same context is added to requests from chat-based providers and from
fill-in-the-middle (FIM) providers.

# API Keys

Bilayer AI requires API keys to function. Set the following environment variables:

- `OPENAI_API_KEY` for OpenAI
- `GEMINI_API_KEY` for Gemini
- `ANTHROPIC_API_KEY` for Claude
- `CODESTRAL_API_KEY` for Codestral
- Custom environment variable for OpenAI-compatible services (as specified in your configuration)

**Note:** Provide the name of the environment variable to Bilayer, not the
actual value. For instance, pass `OPENAI_API_KEY` to Bilayer, not the value
itself (e.g., `sk-xxxx`).

If using Ollama, you need to assign an arbitrary, non-null environment variable
as a placeholder for it to function.

Alternatively, you can provide a function that returns the API key. This
function should return the result instantly as it will be called for each
completion request.

```lua
require('bilayer').setup {
    provider_options = {
        openai_compatible = {
            -- good
            api_key = 'FIREWORKS_API_KEY', -- will read the environment variable FIREWORKS_API_KEY
            -- good
            api_key = function() return 'sk-xxxx' end,
            -- bad
            api_key = 'sk-xxxx',
        }
    }
}
```

# Prompt

See [prompt](./prompt.md) for the default prompt used by `bilayer` and
instructions on customization.

Note that `bilayer` employs two distinct prompt systems:

1. A system designed for chat-based LLMs (OpenAI, OpenAI-Compatible, Claude,
   and Gemini)
2. A separate system designed for Codestral and OpenAI-FIM-compatible models

## Prefix-First vs. Suffix-First

When use chat-based LLMs, there are two ways for constructing the prompt:
placing the prefix (context before the cursor) before the suffix (context after
the cursor), or placing the suffix before the prefix.

By default, `bilayer` uses the **prefix-first** style for the OpenAI, Gemini,
and OpenAI-Compatible (with `deepseek-v4-flash` as the default model)
providers, and the **suffix-first** style for Claude providers. It is
recommended that you experiment with both strategies to determine which yields
the best results, particularly if you are using an OpenAI-compatible provider
with various models.

Below is an example code snippet demonstrating how to switch between these two
prompt construction methods:

<details>

```lua
local mc = require 'bilayer.config'

-- Prefix-first style
require('bilayer').setup {
    provider_options = {
        openai_compatible = {
            system = mc.default_system_prefix_first,
            chat_input = mc.default_chat_input_prefix_first,
            few_shots = mc.default_few_shots_prefix_first,
        },
    },
}

-- Suffix-first style
require('bilayer').setup {
    provider_options = {
        openai_compatible = {
            system = mc.default_system,
            few_shots = mc.default_few_shots,
            chat_input = mc.default_chat_input,
        },
    },
}
```

</details>

# Providers

You need to set the field `provider` in the config, the default provider is
`codestral`. For example:

```lua
require('bilayer').setup {
    provider = 'gemini',
    interweave = {
        provider = 'openai',
    },
}
```

These settings are for inline completion. Interweave (next-edit prediction) has its
own `interweave.provider` and `interweave.provider_options`, and you need to configure them
separately. The options and the way to configure them are the same, so the
provider sections below apply to both.

## OpenAI

<details>

the following is the default configuration for OpenAI:

```lua
provider_options = {
    openai = {
        model = 'gpt-5.6-luna',
        end_point = 'https://api.openai.com/v1/chat/completions',
        system = "see [Prompt] section for the default value",
        few_shots = "see [Prompt] section for the default value",
        chat_input = "See [Prompt Section for default value]",
        stream = true,
        api_key = 'OPENAI_API_KEY',
        optional = {
            -- pass any additional parameters you want to send to OpenAI request,
            -- e.g.
            -- stop = { 'end' },
            -- max_completion_tokens = 256,
            -- top_p = 0.9,
            -- reasoning_effort = 'none'
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    },
}
```

The following configuration is not the default, but recommended to prevent
request timeout from outputing too many tokens.

```lua
provider_options = {
	openai = {
		optional = {
			max_completion_tokens = 128,
			-- for thinking models
			reasoning_effort = 'none'
			-- reasoning_effort = "minimal",
			-- Set to "minimal" if your chosen model doesn't support "none"
		},
	},
}
```

Note: If you intend to use GPT-5 series models (e.g., `gpt-5-mini` or
`gpt-5.6-luna`), keep the following points in mind:

1. Use `max_completion_tokens` instead of `max_tokens`.
2. These models do not support `top_p` or `temperature` adjustments.
3. Disable thinking by setting `reasoning_effort` to `none`, or use `minimal`
   if your chosen model does not support `none`.

</details>

## Claude

<details>

the following is the default configuration for Claude:

```lua
provider_options = {
    claude = {
        max_tokens = 256,
        model = 'claude-haiku-5-5',
        system = "see [Prompt] section for the default value",
        few_shots = "see [Prompt] section for the default value",
        chat_input = "See [Prompt Section for default value]",
        stream = true,
        api_key = 'ANTHROPIC_API_KEY',
        end_point = 'https://api.anthropic.com/v1/messages',
        optional = {
            -- pass any additional parameters you want to send to claude request,
            -- e.g.
            -- stop_sequences = nil,
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    },
}
```

The following configuration is not the default, but recommended to avoid the
latency added by thinking.

```lua
provider_options = {
    claude = {
        optional = {
            -- disable thinking to avoid first token latency
            thinking = { type = 'disabled' },
        },
    },
}
```

</details>

## Codestral

<details>

Codestral is a text completion model, not a chat model, so the system prompt
and few shot examples does not apply. Note that you should use the
`CODESTRAL_API_KEY`, not the `MISTRAL_API_KEY`, as they are using different
endpoint. To use the Mistral endpoint, simply modify the `end_point` and
`api_key` parameters in the configuration.

the following is the default configuration for Codestral:

```lua
provider_options = {
    codestral = {
        model = 'codestral-latest',
        end_point = 'https://codestral.mistral.ai/v1/fim/completions',
        api_key = 'CODESTRAL_API_KEY',
        stream = true,
        template = {
            prompt = "See [Prompt Section for default value]",
            suffix = "See [Prompt Section for default value]",
        },
        optional = {
            stop = nil, -- the identifier to stop the completion generation
            max_tokens = nil,
        },
    },
}
```

The following configuration is not the default, but recommended to prevent
request timeout from outputing too many tokens.

```lua
provider_options = {
    codestral = {
        optional = {
            max_tokens = 256,
            stop = { '\n\n' },
        },
    },
}
```

</details>

## Mercury Coder

Developed by Inception, Mercury Coder is described as a diffusion-based large
language model that accelerates code generation through iterative refinement
rather than autoregressive token prediction. According to the claim, this
approach is intended to deliver faster and more efficient code completions. To
begin, obtain an API key from the Inception Platform and configure it as the
`INCEPTION_API_KEY` environment variable.

<details>

You can access Mercury Coder via the OpenAI compatible FIM endpoint using the
following configuration:

```lua
provider_options = {
    openai_fim_compatible = {
        model = "mercury-coder",
        end_point = "https://api.inceptionlabs.ai/v1/fim/completions",
        api_key = "INCEPTION_API_KEY", -- environment variable name
        stream = true,
    },
}
```

</details>

## Gemini

You should register the account and use the service from Google AI Studio
instead of Google Cloud. You can get an API key via their
[Google API page](https://makersuite.google.com/app/apikey).

<details>

The following config is the default.

```lua
provider_options = {
    gemini = {
        model = 'gemini-2.0-flash',
        system = "see [Prompt] section for the default value",
        few_shots = "see [Prompt] section for the default value",
        chat_input = "See [Prompt Section for default value]",
        stream = true,
        api_key = 'GEMINI_API_KEY',
        end_point = 'https://generativelanguage.googleapis.com/v1beta/models',
        optional = {},
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    },
}
```

The following configuration is not the default, but recommended to prevent
request timeout from outputing too many tokens. You can also adjust the safety
settings following the example:

```lua
provider_options = {
    gemini = {
        optional = {
            generationConfig = {
                maxOutputTokens = 256,
                thinkingConfig = {
                    -- Disable thinking for gemini 2.5 models
                    thinkingBudget = 0,
                    -- Disable thinking for gemini 3.x models
                    thinkingLevel = 'minimal',
                    -- Setting only one of the above options is sufficient.
                },
            },
            safetySettings = {
                {
                    -- HARM_CATEGORY_HATE_SPEECH,
                    -- HARM_CATEGORY_HARASSMENT
                    -- HARM_CATEGORY_SEXUALLY_EXPLICIT
                    category = 'HARM_CATEGORY_DANGEROUS_CONTENT',
                    -- BLOCK_NONE
                    threshold = 'BLOCK_ONLY_HIGH',
                },
            },
        },
    },
}
```

We recommend using `gemini-2.0-flash` over `gemini-2.5-flash`, as the 2.0
version offers significantly lower costs with comparable performance. The
primary improvement in version 2.5 lies in its extended thinking mode, which
provides minimal value for code completion scenarios. Furthermore, the thinking
mode substantially increases latency, so we recommend disabling it entirely.

</details>

## OpenAI-compatible

Use any providers compatible with OpenAI's chat completion API.

For example, you can set the `end_point` to
`http://localhost:11434/v1/chat/completions` to use `ollama`.

<details>

Note that not all openAI compatible services has streaming support, you should
change `stream=false` to disable streaming in case your services do not support
it.

The following config is the default.

```lua
provider_options = {
    openai_compatible = {
        model = 'deepseek/deepseek-v4-flash',
        system = "see [Prompt] section for the default value",
        few_shots = "see [Prompt] section for the default value",
        chat_input = "See [Prompt Section for default value]",
        stream = true,
        end_point = 'https://openrouter.ai/api/v1/chat/completions',
        api_key = 'OPENROUTER_API_KEY',
        name = 'Openrouter',
        optional = {
            stop = nil,
            max_tokens = nil,
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    }
}
```

**Disabling thinking for reasoning models:**

| Provider             | Configuration                                                              |
| -------------------- | -------------------------------------------------------------------------- |
| **OpenRouter**       | `reasoning = { effort = 'none' }` (or `'minimal'`, depending on the model) |
| **DeepSeek API**     | `thinking = { type = 'disabled' }`                                         |
| **Various Provider** | `reasoning_effort = 'none'`                                                |

```lua
provider_options = {
    openai_compatible = {
        optional = {
            -- Disable thinking for reasoning models
            reasoning = { effort = 'none' }, -- or "minimal", depending on the model (OpenRouter)
            -- reasoning_effort = 'none', -- or "minimal", depending on the model (various providers)
            -- thinking = { type = 'disabled' } -- DeepSeek API
        },
    },
}
```

</details>

## OpenAI-FIM-compatible

Use any provider compatible with OpenAI's completion API. This request uses the
text `/completions` endpoint, **not** `/chat/completions` endpoint, so system
prompts and few-shot examples are not applicable.

For example, you can set the `end_point` to
`http://localhost:11434/v1/completions` to use `ollama`,
`http://localhost:8012/v1/completions` to use `llama.cpp`.

Cmdline completion is available for models supported by these providers:
`deepseek`, `ollama`, and `siliconflow`.

<details>

Refer to the [Completions
Legacy](https://platform.openai.com/docs/api-reference/completions) section of
the OpenAI documentation for details.

Please note that not all OpenAI-compatible services support streaming. If your
service does not support streaming, you should set `stream=false` to disable
it.

Additionally, for Ollama users, it is essential to verify whether the model's
template supports FIM completion. For example, qwen2.5-coder offers FIM
support, as suggested in its
[template](https://ollama.com/library/qwen2.5-coder/blobs/e94a8ecb9327).
However it may come as a surprise to some users that, `deepseek-coder` does not
support the FIM template, and you should use `deepseek-coder-v2` instead.

For example bash scripts to run llama.cpp based on your local
computing power, please refer to [recipes.md](./recipes.md). Note
that the model for `llama.cpp` must be determined when you launch the
`llama.cpp` server and cannot be changed thereafter.

```lua
provider_options = {
    openai_fim_compatible = {
        model = 'deepseek-v4-flash',
        end_point = 'https://api.deepseek.com/beta/completions',
        api_key = 'DEEPSEEK_API_KEY',
        name = 'Deepseek',
        stream = true,
        template = {
            prompt = "See [Prompt Section for default value]",
            suffix = "See [Prompt Section for default value]",
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
        -- Custom function to extract LLM-generated text from JSON output
        get_text_fn = {}
        optional = {
            stop = nil,
            max_tokens = nil,
        },
    }
}
```

The following configuration is not the default, but recommended to prevent
request timeout from outputing too many tokens.

```lua
provider_options = {
    openai_fim_compatible = {
        optional = {
            max_tokens = 256,
            stop = { '\n\n' },
        },
    },
}
```

</details>

### Non-OpenAI-FIM-Compatible APIs

For providers like **DeepInfra FIM**
(`https://api.deepinfra.com/v1/inference/`), refer to
[recipes.md](./recipes.md) for advanced configuration instructions.

## Other FIM Providers

These services work through the existing generic provider, so you do not need
a dedicated Bilayer provider for them. In both examples, `api_key` names the
environment variable that holds your key.

SiliconFlow standard FIM:

```lua
require('bilayer').setup {
    provider = 'openai_fim_compatible',
    provider_options = {
        openai_fim_compatible = {
            model = 'Qwen/Qwen3-Coder-30B-A3B-Instruct',
            end_point = 'https://api.siliconflow.cn/v1/completions',
            api_key = 'SILICONFLOW_API_KEY',
            name = 'SiliconFlow',
        },
    },
}
```

DeepSeek native FIM:

```lua
require('bilayer').setup {
    provider = 'openai_fim_compatible',
    provider_options = {
        openai_fim_compatible = {
            model = 'deepseek-v4-flash',
            end_point = 'https://api.deepseek.com/beta/completions',
            api_key = 'DEEPSEEK_API_KEY',
            name = 'DeepSeek',
        },
    },
}
```

# Commands

## `Bilayer change_provider`, `Bilayer change_model`

The `change_provider` command allows you to change the provider after `Bilayer`
has been setup.

Example usage: `Bilayer change_provider claude`

The `change_model` command allows you to change both the provider and model in
one command. When called without arguments, it will open an interactive
selection menu using `vim.ui.select` to choose from available models. When
called with an argument, the format is `provider:model`.

Example usage:

- `Bilayer change_model` - Opens interactive model selection
- `Bilayer change_model gemini:gemini-1.5-pro-latest` - Directly sets the model

Note: For `openai_compatible` and `openai_fim_compatible` providers, the model
completions in cmdline are determined by the `name` field in your
configuration. For example, if you configured:

```lua
provider_options.openai_compatible.name = 'Fireworks'
```

When entering `Bilayer change_model openai_compatible:` in the cmdline,
you'll see model completions specific to the Fireworks provider.

## `Bilayer change_preset`

The `change_preset` command allows you to switch between config presets that
were defined during initial setup. Presets provide a convenient way to toggle
between different config sets. This is particularly useful when you need to:

- Switch between different cloud providers (such as Fireworks or Groq) for the
  `openai_compatible` provider
- Apply different throttle and debounce settings for different providers

When called, the command merges the selected preset with the current config
table to create an updated configuration.

Usage syntax: `Bilayer change_preset preset_1`

Presets can be configured during the initial setup process.

<details>

```lua
require('bilayer').setup {
    presets = {
        preset_1 = {
            -- Configuration for cloud-based requests with large context window
            context_window = 20000,
            request_timeout = 4,
            throttle = 3000,
            debounce = 1000,
            provider = 'openai_compatible',
            provider_options = {
                openai_compatible = {
                    model = 'llama-3.3-70b-versatile',
                    api_key = 'GROQ_API_KEY',
                    name = 'Groq'
                }
            }
        },
        preset_2 = {
            -- Configuration for local model with smaller context window
            provider = 'openai_fim_compatible',
            context_window = 2000,
            throttle = 400,
            debounce = 100,
            provider_options = {
                openai_fim_compatible = {
                    api_key = 'TERM',
                    name = 'Ollama',
                    end_point = 'http://localhost:11434/v1/completions',
                    model = 'qwen2.5-coder:7b',
                    optional = {
                        max_tokens = 256,
                        top_p = 0.9
                    }
                }
            }
        }
    }
}
```

</details>

## `Bilayer blink`, `Bilayer cmp`

Enable or disable autocompletion for `nvim-cmp` or `blink.cmp`. While Bilayer
must be added to your cmp/blink sources, this command only controls whether
Bilayer is triggered during autocompletion. The command does not affect manual
completion behavior - Bilayer remains active and available when manually
invoked.

Example usage: `Bilayer blink toggle`, `Bilayer blink enable`, `Bilayer blink disable`

## `Bilayer virtualtext`

Enable or disable the automatic display of `virtual-text` completion in the
**current buffer**.

Example usage: `Bilayer virtualtext toggle`, `Bilayer virtualtext enable`,
`Bilayer virtualtext disable`.

## `Bilayer interweave`

The Bilayer interweave command provides next-edit prediction controls:

- `:Bilayer interweave predict`: Request an NES prediction for the current editable
  region and show it as a preview.
- `:Bilayer interweave repair`: Request a prediction that fixes the error or warning
  diagnostic on the cursor line, or the nearest one in the buffer.
- `:Bilayer interweave apply`: Apply the current interweave prediction.
- `:Bilayer interweave dismiss`: Dismiss the current interweave prediction preview.
- `:Bilayer interweave enable`: Enable automatic interweave prediction in the **current buffer**.
- `:Bilayer interweave disable`: Disable automatic interweave prediction in the **current buffer**.
- `:Bilayer interweave toggle`: Toggle automatic interweave prediction in the **current buffer**.

## `Bilayer next_edit`

These commands require `require('bilayer').setup()` and a configured
`next_edit.provider`. Next-edit is disabled by default.

- `:Bilayer next_edit enable`: Enable next-edit for the session and start fresh history.
- `:Bilayer next_edit predict`: Request a preview for the current file, if enabled.
- `:Bilayer next_edit jump`: Jump to a remote same-file hunk or open the predicted cross-file target and preview it.
- `:Bilayer next_edit accept_or_jump`: Two-step action: jump when far away or cross-file, apply when at the target.
- `:Bilayer next_edit apply`: Accept the shared interweave preview after validation.
- `:Bilayer next_edit dismiss`: Cancel pending next-edit work and dismiss the shared preview or cross-file box.
- `:Bilayer next_edit disable`: Cancel next-edit, dismiss the preview, and reset its history.

### Situation gates

Next Edit stays quiet while you are busy elsewhere. `next_edit.situation`
controls when it may request or show a suggestion:

| Key | Default | Meaning |
|---|---:|---|
| `enable` | `true` | Turn the gates off entirely. |
| `min_idle_ms` | `40` | Wait this long after a key press. |
| `scroll_settle_ms` | `250` | Wait this long after a scroll or an insert-mode motion. |
| `undo_settle_ms` | `300` | Wait this long after an undo. |
| `paste_settle_ms` | `400` | Wait this long after a yank or a paste. |
| `max_per_minute` | `8` | Most suggestions shown per minute. |
| `backoff` | `{ base_ms = 2000, max_ms = 30000 }` | Delay after a dismissed suggestion; it doubles each time. |

It also holds while a macro is being recorded, the completion menu is open,
the command-line window is open, the buffer cannot be edited, the buffer is
special, or the window is in diff mode. `:Bilayer status` counts how often each
reason fired, and the benchmark records a hold as `gate_situation_<reason>`.

`next_edit.ui.sign.reserve_column` (default `true`) reserves one sign column
before the first Next Edit preview, so the text does not shift sideways when
the gutter marker appears. Set it to `false` to leave `signcolumn` alone.

Apply and dismiss share the interweave actions and keys. They act on the current
shared preview, not a separate next-edit window. Unlike `Bilayer interweave enable`,
`Bilayer next_edit enable` enables the feature, not per-buffer auto-triggering.
See [Next Edit](#next-edit-opt-in) for setup and limits.

## `Bilayer lsp`

The Bilayer LSP command provides commands for managing the in-process LSP server:

- `:Bilayer lsp attach`: Attach the Bilayer LSP server to the **current buffer**.
- `:Bilayer lsp detach`: Detach the Bilayer LSP server from the **current buffer**.
- `:Bilayer lsp completion enable_auto_trigger`: Enable auto-triggered `vim.lsp.completion` for the **current buffer**.
- `:Bilayer lsp completion disable_auto_trigger`: Disable auto-triggered `vim.lsp.completion` for the **current buffer**.
- `:Bilayer lsp inline_completion enable_auto_trigger`: Enable `vim.lsp.inline_completion` auto-triggering for the **current buffer**.
- `:Bilayer lsp inline_completion disable_auto_trigger`: Disable `vim.lsp.inline_completion` auto-triggering for the **current buffer**.

## `Bilayer stats`

Inspect or reset session telemetry and estimated spending:

- `:Bilayer stats`: Print a summary of completed requests, errors, accept rate,
  latency (last, time to first token, and moving average), token counts, prompt
  cache hit ratio, and session cost in the active currency.
- `:Bilayer stats reset`: Zero all counters for the current session.

# Next Edit (Opt-in)

Next-edit predicts a small follow-up edit from the current file, actual recent
before/after changes, and bounded supporting context. It is disabled by default
(`next_edit.enable = false`), with ordinary automatic triggering off
(`next_edit.auto_trigger = false`). It uses the existing interweave preview and
requires explicit acceptance. It does not replace FIM completion.

Prerequisites: Bilayer installed, Neovim with `vim.system` and `vim.fs.root`,
`curl` available, and an API key for a hosted OpenAI-compatible **chat
completions** endpoint. The current validation target is Linux with Neovim
0.12.6; other versions and platforms have not been validated for this feature.
In Git workspaces, `git` must also be available for ignore checks. Set
`OPENAI_API_KEY` in the environment before starting Neovim; do not put the key
itself in your config.

Merge this into your existing setup, keeping your FIM provider settings:

```lua
require('bilayer').setup {
    next_edit = {
        enable = true,
        auto_trigger = false,
        cross_file = { enable = true },
        triggers = {
            on_edit = true,
            on_insert_leave = true,
            after_fim_accept = true,
            on_diagnostic = false,
            diagnostic_cooldown_ms = 2500,
        },
        keymap = {
            accept_or_jump = '<A-a>',
            jump = false,
            apply = false,
            dismiss = '<A-x>',
            predict = false,
            share_virtualtext_accept = false,
        },
        ui = {
            sign = { enable = true, text = '✦', hl_group = 'BilayerNextEditSign', priority = 20 },
            jump_cue = { enable = true, min_distance = 5, icon = '⇥' },
            cross_file_box = {
                position = 'top_right', -- 'top_right' | 'cursor'
                border = 'rounded',     -- 'none' | 'padded' | 'rounded' | ...
                max_lines = 8,
                max_width = 64,
                blend = 0,
                title = '✦ Next Edit',
            },
        },
        provider = {
            end_point = 'https://api.openai.com/v1/chat/completions',
            model = 'gpt-4.1',
            api_key = 'OPENAI_API_KEY', -- Environment variable name, not the key.
            optional = { temperature = 0, max_tokens = 2048 },
            -- Or route to a local CLI agent: transport = 'cli', preset = 'gemini' | 'opencode' | 'codex'
        },
    },
    interweave = {
        preview = {
            keymap = { apply = '<A-a>', dismiss = '<A-x>' },
        },
        repair = {
            -- Optional provider override just for :Bilayer interweave repair (e.g. 'cli')
            provider = nil,
        },
        provider_options = {
            cli = { preset = 'gemini', timeout_ms = 25000 },
        },
    },
}

vim.keymap.set('n', '<leader>np', '<cmd>Bilayer next_edit predict<cr>',
    { desc = 'Bilayer next-edit preview' })
```

`next_edit.provider` is a separate table, not a provider name. It does not use
`provider_options`, `interweave.provider`, or your FIM `/completions` endpoint. The
example selects an API model; it is not a measured quality recommendation.

Open a named, modifiable project file, make an edit, then run
`:Bilayer next_edit predict`. Review the interweave preview and use `<A-a>` or
`:Bilayer next_edit apply` to accept it, or `<A-x>` or
`:Bilayer next_edit dismiss` to reject it. Existing interweave accept mappings work
unchanged. If `interweave.preview.keymap` is unset, it uses
`virtualtext.keymap.accept` and `virtualtext.keymap.dismiss` when configured.

Accepting a next-edit preview queues another prediction after the debounce
interval, even with `auto_trigger = false`. This may offer the next related
edit, but never applies it. To also request predictions after ordinary text
changes, opt into `next_edit.auto_trigger = true`; `next_edit.debounce` defaults
to 600 milliseconds. Each text change cancels older work.

Optional switches change how a prediction is prepared:

```lua
next_edit = {
    -- Stream the reply. The edit itself still arrives as one JSON object, so
    -- this shows nothing earlier; it lets a malformed reply fail at once
    -- instead of waiting for the whole timeout.
    stream = false,
    -- Limit the answer text and the raw non-streaming JSON separately.
    max_response_chars = 64000,
    max_response_bytes = 1048576,
    -- Limit raw streaming data, including SSE framing and reasoning text.
    max_stream_bytes = 1048576,
    -- Also predict when the cursor rests, not only after a text change.
    -- Useful before you start typing in a new place. Off by default because
    -- each request costs a provider call.
    prefetch_on_cursor_hold = false,
    -- Minimum milliseconds between two cursor-rest predictions.
    prefetch_cooldown_ms = 3000,
    -- Send recent cursor positions and visited buffers as extra context.
    -- Measured to add nothing on the current benchmark; off by default.
    attention = { enable = false, max_buffers = 8, max_positions = 16 },
    -- Rank recent edited files and suggest current-file candidate sites.
    -- Idle preparation reads only local, allowed files; it never calls the model.
    working_set = {
        enable = false,
        idle_prepare = true,
        max_files = 6,
        max_candidates = 3,
        max_chars = 3000,
    },
},
```

The working set is off by default. When enabled, its local `CursorHold`
preparation is separate from the paid `prefetch_on_cursor_hold` option. A
prediction can add at most two candidate-site evidence items within the
default six-item retrieval budget. These are suggestions, not automatic edits;
their effect on model accuracy has not been measured on real user traces.

Safety and scope:

- At most 3 edits and 80 changed lines per prediction. Added and removed lines
  count; unchanged matching context does not. A one-line replacement counts
  as one removed line plus one added line. These limits can be lowered, not raised.
- Edits only affect the current buffer after explicit acceptance. Next-edit
  never saves the file, executes model-proposed commands, edits other files, or
  requests a cursor jump. Neovim may adjust the cursor when edited text changes.
- The workspace is `next_edit.root`, the nearest `.git` root, or the working
  directory, in that order. Paths must remain inside the real root. Private
  paths (including dotenv), ignored files, symlink escapes, unnamed buffers,
  and special or non-modifiable buffers are excluded.
- The hosted request contains source text, actual edit history, and optional
  retrieved text from allowed files. Path checks are not secret-content
  redaction. Review what your provider may receive before enabling this feature.
- Source and retrieved evidence are checked before sending, before previewing,
  and before accepting. Stale or invalid results are rejected, not rebased.
  A valid `{"none":true}` response simply means no follow-up preview.

Use `:Bilayer next_edit disable` to cancel work and clear next-edit history.
Set `next_edit.enable = false` in your saved config to keep it off after restart.
Your existing FIM completion remains the fallback when no next-edit preview is
available; a rejected prediction is not converted into a FIM request.

For configuration, privacy details, rollback, and offline validation limits,
see the [next-edit user guide](docs/plan/next-edit-user-guide.md). Setup, command
wiring, and full-bank offline oracle replay checks pass. These checks do not
measure prediction quality or improvement over FIM. Paid benchmark process
starts remain **0/20** at this checkpoint.

# Interweave (Next Edit Prediction)

`Bilayer interweave` is Bilayer's highly experimental next-edit prediction (NES)
feature.

Basic usage is manual. Bind the interweave commands to your preferred keymaps, then:

1. Trigger `:Bilayer interweave predict` to request a prediction for the current edit.
2. Review the preview rendered in the buffer.
3. Apply it with `:Bilayer interweave apply` or discard it with
   `:Bilayer interweave dismiss`.

Example keymaps:

```lua
vim.keymap.set('n', '<leader>mp', '<cmd>Bilayer interweave predict<cr>', { desc = 'Bilayer interweave predict' })
vim.keymap.set('n', '<leader>ma', '<cmd>Bilayer interweave apply<cr>', { desc = 'Bilayer interweave apply' })
vim.keymap.set('n', '<leader>md', '<cmd>Bilayer interweave dismiss<cr>', { desc = 'Bilayer interweave dismiss' })
vim.keymap.set('i', '<A-z>', '<cmd>Bilayer interweave predict<cr>', { desc = 'Bilayer interweave predict' })
vim.keymap.set('i', '<A-a>', '<cmd>Bilayer interweave apply<cr>', { desc = 'Bilayer interweave apply' })
vim.keymap.set('i', '<A-x>', '<cmd>Bilayer interweave dismiss<cr>', { desc = 'Bilayer interweave dismiss' })
```

The recommended model at the moment is `gemini-3-flash-preview`.

The interweave provider and its options are separate from the top-level `provider`
and `provider_options` used by inline completion. You need to configure them
separately. The options and the way to configure them are the same; see the
[Providers](#providers) section for details.

```lua
require('bilayer').setup {
    interweave = {
        provider = 'gemini',
        provider_options = {
            gemini = {
                model = 'gemini-3-flash-preview',
                optional = {
                    generationConfig = {
                        thinkingConfig = {
                            -- Disable thinking is recommended
                            thinkingLevel = 'minimal',
                        },
                    },
                },
            },
            openai_compatible = {
                model = 'google/gemini-3.1-flash-lite',
                optional = {
                    -- Disable thinking is recommended.
                    reasoning_effort = 'none',
                    -- prioritize throughput for faster completion
                    provider = {
                        sort = 'throughput',
                    },
                },
            },
        },
    },
}
```

This feature is highly experimental:

- It only targets general-purpose LLMs rather than NES-specialized models, as I
  lack local GPU resources for testing.
- Comparable small models from competitors of Google—`claude-haiku-4.5` and
  `gpt-5.4-mini`—perform poorly.

It is recommended to configure the thinking levels of the models; refer to the
[provider sections](#providers) for guidance on managing thinking settings for
each provider.

Avoid setting a small `max_tokens` or `max_completion_tokens` limit for interweave
requests. Interweave expects the model to return the complete rewritten editable
region, including the cursor marker; if the response is truncated, the parser
will reject it. Leave the limit unset when the provider allows that, or set it
large enough to cover the full rewritten region.

## Auto Trigger

```lua
require('bilayer').setup {
    interweave = {
        auto_trigger = {
            auto_trigger_ft = { 'lua', 'python' },
        },
    },
}
```

To keep automatic predictions out of specific buffers, set
`auto_trigger.enable_predicates` to a list of functions. A prediction is
triggered only while every predicate returns true. Since these predicates
execute before each request, ensure they are cheap.

```lua
auto_trigger = {
    enable_predicates = {
        function()
            local name = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
            return vim.fn.fnamemodify(name, ':t') ~= '.env'
        end,
    },
},
```

**Example: inline completion in insert mode, interweave prediction in normal mode**

```lua
require('bilayer').setup {
    interweave = {
        auto_trigger = {
            auto_trigger_ft = { 'lua', 'python' },
            enable_predicates = {
                function()
                    -- Fire interweave prediction only in normal mode; inline
                    -- completion happens in insert mode.
                    return vim.fn.mode() == 'n'
                end,
            },
        },
    },
}
```

## Recent Edits

Interweave silently records your recent edits in the background and includes them in
the prompt, providing the model with the signal needed to predict the next
edit: what you just changed. `recent_edits.enabled` controls when the recorder
runs:

- `'lazy'` (default): recording starts at your first interweave prediction, so users
who only use inline completion runs no background overhead. Edits made before
the first prediction are not recorded, so the first prediction of a session has
an empty edit history.
- `true`: recording starts at plugin setup, so even the first prediction
carries the session's edit history.
- `false`: the recorder is disabled entirely.

To prevent sensitive buffers from being tracked in the edit history, configure
`recent_edits.enable_predicates` with a list of functions, each receiving a
buffer number. A buffer is only tracked while all predicates return true. If a
buffer is rejected, it is never snapshotted to disk. By default, the list
rejects dotenv files (`.env`, `.env.*`). Because predicates run on every
trackability check, ensure they are highly efficient.

Example:

```lua
recent_edits = {
    enable_predicates = {
        function(bufnr)
            local name = vim.api.nvim_buf_get_name(bufnr)
            return vim.fn.fnamemodify(name, ':t') ~= '.env'
        end,
    },
},
```

## Repairing Diagnostics

`:Bilayer interweave repair` asks the interweave provider to fix a diagnostic. It picks the
error or warning diagnostic on the cursor line, or the nearest one in the
buffer when the cursor line has none. The editable region then covers the
diagnostic plus `repair.context_lines` lines above and below it, and the prompt
lists up to `repair.max_diagnostics` problems and asks the model to fix them.

Repair makes a normal interweave prediction, so the result appears in the same
preview. Apply it with `:Bilayer interweave apply` or discard it with
`:Bilayer interweave dismiss`.

The `repair` options and their defaults are:

- `enable` (`true`): Turn `:Bilayer interweave repair` on or off.
- `context_lines` (`10`): Number of lines above and below the diagnostic
  included in the editable region.
- `max_diagnostics` (`5`): Maximum number of problems named in the prompt.
- `hint` (`true`): Let `require('bilayer.interweave').hint()` report the number of
  error and warning diagnostics in the buffer.
- `key_hint` (`true`): Name the repair key at the end of a suggestion that is
  shown on a line with an error or warning.
- `keymap` (`false`): A key that runs the repair, or `false` to bind no key.

To bind a key, set `repair.keymap` before setup. The key works in insert mode
too, where a problem is usually noticed, so repairing does not need leaving
insert mode first. A key that starts with a character you type, such as
`<leader>mr` or `<Space>mr`, is bound in normal mode only: in insert mode the
editor would hold that character back until it knows whether the rest of the
mapping follows.

```lua
require('bilayer').setup {
    interweave = {
        repair = {
            keymap = '<A-r>',
        },
    },
}
```

With a key bound, a suggestion shown on a line that has an error or a warning
names the repair key at its end, in the same faint colour as the first-run
accept hint. A key that is bound in normal mode only is named after `Esc `,
which is what presses it from insert mode. `repair.key_hint = false` leaves the
hint out.

For a statusline, call `require('bilayer.interweave').hint()` after setup. It returns
an empty string when repair is disabled, `repair.hint` is `false`, or the
buffer has no error or warning diagnostics. Otherwise it returns a count such
as `2 errors`. To show it in the statusline:

```lua
vim.o.statusline = "%{%v:lua.require'bilayer.interweave'.hint()%}"
```

## TODO

- [x] Implement a proper diff mechanism to include recent edit changes in prompts.
- [ ] Add support for specialized NES models (Zeta, Sweep).
- [ ] Integrate with Inception's hosted API.
- [x] Implement automatically triggered interweave prediction.

## Default Config

```lua
require('bilayer').setup {
    interweave = {
        provider = 'gemini', -- Provider used by `:Bilayer interweave predict`; separate from the top-level `provider`.
        request_timeout = 15, -- Timeout in seconds for a single interweave request.
        auto_trigger = {
            debounce = 600, -- Milliseconds of idle after a text change before an automatic prediction fires.
            flush_timeout = 50, -- Max milliseconds an automatic prediction waits for in-flight recent-edit diffs; smaller than recent_edits.flush_timeout (used by manual prediction) so automatic triggering never stalls the editor for long.
            auto_trigger_ft = {}, -- Filetypes where automatic interweave prediction is enabled; an empty list disables automatic prediction.
            auto_trigger_ignore_ft = {}, -- Filetypes excluded from automatic prediction, useful when auto_trigger_ft = { '*' }.
            enable_predicates = {}, -- Predicates run before an automatic prediction fires; a prediction is made only while all of them return true.
        },
        editable_region = {
            lines_before = 8, -- Number of editable lines included before the cursor.
            lines_after = 15, -- Number of editable lines included after the cursor.
            before_region_filter_length = 30, -- Trim duplicated text from the start of the model output when it repeats non-editable text before the region.
            after_region_filter_length = 30, -- Trim duplicated text from the end of the model output when it repeats non-editable text after the region.
        },
        non_editable_region = {
            context_window = 40000, -- Maximum characters of non-editable context included around the editable region.
            context_ratio = 0.75, -- Ratio of non-editable context before vs. after the editable region when truncation is needed.
        },
        recent_edits = {
            enabled = 'lazy', -- 'lazy' starts the recorder on the first interweave prediction, true starts it at plugin setup, false disables it entirely
            debounce = 1500, -- Milliseconds of typing pause before an edit burst is recorded as one event.
            max_events = 15, -- Maximum number of edit events kept across all buffers.
            max_total_chars = 8000, -- Total character budget of the formatted edit history sent in prompts.
            diff_context_lines = 3, -- Context lines around each hunk in the unified diff.
            max_buffer_size = 1000000, -- Buffers larger than this (bytes) are not tracked.
            max_event_chars = 2000, -- A single edit burst whose diff exceeds this is truncated to the leading whole hunks that fit (dropped if not even the first hunk fits).
            diff_program = 'diff', -- External diff program used to compute edit diffs, as a command name or a command list. Defaults to 'diff', or 'git' diff on Windows when `diff` is not available.
            flush_timeout = 200, -- Max milliseconds a prediction waits for in-flight diffs before proceeding with slightly stale history.
            enable_predicates = { ... }, -- Per-buffer predicates called with a buffer number; a buffer is tracked only while all return true. Defaults to rejecting dotenv files (.env, .env.*); overriding replaces that default.
        },
        repair = {
            enable = true, -- Enable `:Bilayer interweave repair`.
            context_lines = 10, -- Lines above and below the diagnostic included in the editable region.
            max_diagnostics = 5, -- Maximum number of problems named in the repair prompt.
            hint = true, -- Report error and warning counts from `require('bilayer.interweave').hint()`.
            key_hint = true, -- Name the repair key at the end of a suggestion on a line with a problem.
            keymap = false, -- Key bound to the repair when set to a string; keys that start with a typed character are bound in normal mode only.
        },
        markers = {
            editable_region_start = '<editable_region>', -- Marker that wraps the start of the editable region in prompts and responses.
            editable_region_end = '</editable_region>', -- Marker that wraps the end of the editable region in prompts and responses.
            cursor_position = '<cursor_position/>', -- Marker the model must preserve exactly once to indicate the final cursor position.
        },
        preview = {
            cursor = '', -- Virtual marker shown at the predicted cursor location in the preview.
        },
        provider_options = {
            openai = {
                model = 'gpt-5.6-luna', -- Default OpenAI model for interweave requests.
                api_key = 'OPENAI_API_KEY', -- Environment variable name, or a function that returns the API key.
                end_point = 'https://api.openai.com/v1/chat/completions', -- OpenAI chat completions endpoint.
                system = { ... }, -- Interweave system prompt config; keep the default unless you need a custom rewrite prompt.
                few_shots = { ... }, -- Example user/assistant turns used to steer the rewrite.
                chat_input = { ... }, -- Template that serializes editable and non-editable buffer regions.
                optional = {}, -- Extra request body fields passed through to the OpenAI API.
                transform = {}, -- Optional endpoint/header/body transforms applied before sending the request.
            },
            claude = {
                model = 'claude-haiku-5-5',
                api_key = 'ANTHROPIC_API_KEY',
                end_point = 'https://api.anthropic.com/v1/messages',
                system = { ... },
                few_shots = { ... },
                chat_input = { ... },
                max_tokens = 8192,
                optional = {},
                transform = {},
            },
            gemini = {
                model = 'gemini-3-flash-preview', -- Recommended interweave model at the moment.
                api_key = 'GEMINI_API_KEY',
                end_point = 'https://generativelanguage.googleapis.com/v1beta/models',
                system = { ... },
                few_shots = { ... },
                chat_input = { ... },
                optional = {},
                transform = {},
            },
            openai_compatible = {
                model = 'google/gemini-3.1-flash-lite',
                api_key = 'OPENROUTER_API_KEY',
                end_point = 'https://openrouter.ai/api/v1/chat/completions',
                name = 'Openrouter',
                system = { ... },
                few_shots = { ... },
                chat_input = { ... },
                optional = {},
                transform = {},
            },
        },
    },
}
```

# API

## Virtual Text

`Bilayer` offers the following functions to customize your key mappings:

```lua
{
    -- accept whole completion
    require('bilayer.virtualtext').action.accept,
    -- accept by line
    require('bilayer.virtualtext').action.accept_line,
    -- accept the next word
    require('bilayer.virtualtext').action.accept_word,
    -- accept n lines (prompts for number)
    require('bilayer.virtualtext').action.accept_n_lines,
    -- switch to the next answer, asking for more when the known ones run out
    require('bilayer.virtualtext').action.next,
    -- switch to the previous answer
    require('bilayer.virtualtext').action.prev,
    require('bilayer.virtualtext').action.dismiss,
    -- whether the virtual text is visible in current buffer
    require('bilayer.virtualtext').action.is_visible,
}
```

A suggestion that says nothing new is not shown: a blank one, one that repeats the
text already after the cursor, and one that repeats what you just typed. Completions
longer than `virtualtext.trigger.max_lines` are cut to that many lines, so the text
shown is the text `action.accept` inserts.

A completion is written for the cursor position the request started from. If you keep
typing while it is on the way and the typed text is exactly what the completion starts
with, only the rest is shown. If the cursor moved anywhere else, the completion is
dropped instead of being shown at the wrong place.

The completion is also compared against the buffer at the moment it is shown. Text it
repeats from around the cursor is removed then, so a completion that would close a
quote that is already there arrives as the text in between. This uses the same
`before_cursor_filter_length` and `after_cursor_filter_length` settings, and costs
nothing when both are `0`.

Rejecting a suggestion with `action.dismiss` keeps that same suggestion hidden at that
spot until the buffer or the cursor changes.

`action.accept_word` inserts the suggestion up to the end of its first word. Leading
whitespace and punctuation stay with the word, so accepting one word of `"hello world"`
inserts `"hello`.

When the provider can give more than one answer, the ones that are not shown are kept
and listed at the cursor, one line each, with the answer currently shown marked. The
list has no border and lets a little of the code under it show through. `action.next`
and `action.prev` move through the answers. Moving past the last one asks the provider
for another batch and replaces the list with it, so an answer that does not fit can be
left behind instead of coming round again; answers that were already seen are not
offered twice. It costs one extra request per batch, and at most
`virtualtext.candidates.max` answers are kept at a time.

While the list is open, `<C-n>` and `<C-p>` switch answers as well. These two mappings
exist only while the list is on screen, so a completion plugin that uses the same keys
keeps them the rest of the time. Set `virtualtext.candidates.enable` to `false` to turn
the list off.

An answer is listed by its first line. Taking one with `action.accept` replaces what is
shown and keeps the other answers in the list.

## Interweave

The interweave module provides functions to programmatically control interweave prediction:

```lua
{
    require('bilayer.interweave').action.predict,
    require('bilayer.interweave').action.apply,
    require('bilayer.interweave').action.dismiss,
    -- Repair the error or warning diagnostic on the cursor line, or the nearest one
    require('bilayer.interweave').action.repair,
    -- Check if a interweave preview is currently visible in the current buffer
    require('bilayer.interweave').action.is_visible,
    -- Control automatic interweave prediction in the current buffer
    require('bilayer.interweave').action.enable_auto_trigger,
    require('bilayer.interweave').action.disable_auto_trigger,
    require('bilayer.interweave').action.toggle_auto_trigger,
    -- Statusline hint: the number of error and warning diagnostics, or an empty string
    require('bilayer.interweave').hint,
}
```

## Next Edit

After setup, the command actions are also available from Lua:

```lua
local actions = require('bilayer.next_edit').action
actions.enable()
actions.predict() -- Request a preview, not an edit.
-- Call one of these only after reviewing the preview:
-- actions.apply()
-- actions.dismiss()
-- actions.disable()
```

`apply` and `dismiss` use the shared interweave actions. `enable` starts fresh history;
`disable` cancels pending work and clears next-edit history. Ordinary automatic
triggering is controlled by `next_edit.auto_trigger`, not by `actions.enable()`.

## Lualine

Bilayer provides a Lualine component that displays live status, performance, and
spending for your completion session:

- Animated status indicator (rotating spinner while waiting, wave while tokens
  stream in, checkmark flash when you accept, and zero timer overhead when idle)
- Configurable segments (`status`, `name`, `latency`, `tokens`, `cache`,
  `cost`, `accepts`) with automatic compact mode on narrow windows
- Multi-currency session cost, using published RMB prices for DeepSeek and Qwen
  when `cost.currency = 'CNY'`
- Colors that follow your active Neovim colorscheme (and refresh on
  `:colorscheme`), plus per-state overrides
- Fixed-width numeric formatting (`stable_width = true`) so the rest of the
  status line does not jump around

To use the Bilayer Lualine component, add it to your Lualine configuration:

<details>

```lua
require('lualine').setup {
    sections = {
        lualine_x = {
            {
                require 'bilayer.lualine',
                -- Choose which segments to show and in what order:
                -- 'status', 'name', 'latency', 'tokens', 'cost', 'cache', 'accepts'
                show = { 'status', 'name', 'latency', 'cost' },
                -- Collapse to fewer segments when the window is narrower than compact_width.
                compact_show = { 'status', 'latency' },
                compact_width = 100,
                -- Pad numeric segments and keep component width monotonic to prevent statusline jitter.
                stable_width = true,
                -- Optional fixed minimum width (e.g. 34) to prevent even the first-request expansion.
                min_width = 0,
                -- 'provider', 'model', 'both', or 'none'
                display_name = 'provider',
                provider_model_separator = ':',
                -- Keep showing the calm idle summary between requests.
                display_on_idle = true,
                -- Timer-driven spinner and streaming wave animation (stops completely when idle).
                animation = {
                    enable = true,
                    style = 'braille', -- 'braille', 'dots', 'orbit', 'spark', or 'wave'
                    interval_ms = 80,
                    accept_flash_ms = 600,
                    error_flash_ms = 3000,
                },
                -- 'last', 'ttft', 'ema', or 'both' (ttft/last)
                latency = { mode = 'last' },
                -- Set detail = true to show input/output tokens separately.
                tokens = { detail = false },
                -- Billing currency: 'USD', 'CNY' (native RMB rates for DeepSeek/Qwen),
                -- 'EUR', 'GBP', 'JPY', 'HKD', 'TWD', 'KRW', or custom `rate` / `symbol`.
                cost = { currency = 'USD' },
                -- Per-state colors default to 'auto' (adapts to your active colorscheme
                -- and updates on :colorscheme). You can also set a highlight group name
                -- ('DiagnosticWarn'), hex string ('#e0af68'), or table ({ fg, bg, gui }).
                -- colors = { idle = 'auto', fetching = 'DiagnosticWarn', error = '#f7768e' },
                -- Override model prices (per 1M tokens in your billing currency, or set `currency`).
                -- pricing = { input = 2.0, cache_hit = 0.2, output = 3.0 },
            },
            'encoding',
            'fileformat',
            'filetype',
        },
    },
}
```

Click the component (or run `:Bilayer stats`) to view the full session breakdown
(requests, accept rate, latency, tokens, cache hit ratio, and estimated cost).
Run `:Bilayer stats reset` to zero the counters.

</details>

## Bilayer Event

### Standard Completion Events

- **BilayerRequestStartedPre**: Triggered before a completion request is
  initiated. This allows for pre-request operations, such as logging or updating
  the user interface.
- **BilayerRequestStarted**: Triggered immediately after the completion request
  is dispatched, signaling that the request is in progress.
- **BilayerRequestFirstToken**: Triggered when the first non-empty text chunk
  arrives for a streaming request.
- **BilayerRequestFinished**: Triggered upon completion of the request.
- **BilayerSuggestionAccepted**: Triggered when a virtual-text suggestion is
  accepted (full, line, or word).
- **BilayerPreviewChanged**: Triggered when the virtual-text preview transitions
  between hidden and visible.

### Interweave Events

- **BilayerInterweaveRequestStartedPre**: Triggered before a interweave request is initiated.
- **BilayerInterweaveRequestStarted**: Triggered immediately after the interweave request
  is dispatched.
- **BilayerInterweaveRequestFinished**: Triggered upon completion of the interweave request.

### Event Data

Each event includes a `data` field containing the following properties:

- `provider`: A string indicating the provider type (e.g.,
  'openai_compatible').
- `name`: A string specifying the provider's name (e.g., 'OpenAI', 'Groq',
  'Ollama').
- `model`: A string containing the model name (e.g., 'gemini-2.0-flash').
- `n_requests`: The number of requests encompassed in this completion cycle.
- `request_idx` (optional): The index of the current request, applicable when
  providers make multiple requests.
- `timestamp`: A Unix timestamp representing the start of the request cycle
  (corresponding to the `BilayerRequestStartedPre` event).
- `latency_ms` (optional, on `BilayerRequestFinished`): Total request duration
  in milliseconds.
- `ttft_ms` (optional, on `BilayerRequestFirstToken` and
  `BilayerRequestFinished`): Time to first streamed token in milliseconds.
- `usage` (optional, on `BilayerRequestFinished`): Token counts reported by the
  provider (`prompt_tokens`, `completion_tokens`, `cache_hit_tokens`,
  `estimated`).
- `aborted` (optional, on `BilayerRequestFinished`): `true` when the request was
  cancelled because typing continued.
- `error` (optional, on `BilayerRequestFinished`): Error kind when the request
  failed (`'timeout'`, `'http'`, or `'spawn'`).

# FAQ

## Customize `cmp` ui for source icon and kind icon

You can configure the icons of completion items returned by `bilayer` by using
the following snippet (referenced from [cmp's
wiki](https://github.com/hrsh7th/nvim-cmp/wiki/Menu-Appearance#basic-customisations)):

<details>

```lua
local kind_icons = {
    Number = '󰎠',
    Array = '',
    Variable = '',
    -- and other icons
    -- LLM Provider icons
    claude = '󰋦',
    openai = '󱢆',
    codestral = '󱎥',
    gemini = '',
    Groq = '',
    Openrouter = '󱂇',
    Ollama = '󰳆',
    ['Llama.cpp'] = '󰳆',
    Deepseek = ''
    -- FALLBACK
    fallback = '',
}

local source_icons = {
    bilayer = '󱗻',
    nvim_lsp = '',
    lsp = '',
    buffer = '',
    luasnip = '',
    snippets = '',
    path = '',
    git = '',
    tags = '',
    -- FALLBACK
    fallback = '󰜚',
}

local cmp = require 'cmp'
cmp.setup {
    formatting = {
        format = function(entry, vim_item)
            -- Kind icons
            -- This concatenates the icons with the name of the item kind
            vim_item.kind = string.format('%s %s', kind_icons[vim_item.kind] or kind_icons.fallback, vim_item.kind)
            -- Source
            vim_item.menu = source_icons[entry.source.name] or source_icons.fallback
            return vim_item
        end,
    },
}
```

</details>

## Customize `blink` ui for source icon and kind icon

You can configure the icons of completion items returned by `bilayer` by the following snippet:

<details>

To customize the kind icons:

```lua
local kind_icons = {
    -- LLM Provider icons
    claude = '󰋦',
    openai = '󱢆',
    codestral = '󱎥',
    gemini = '',
    Groq = '',
    Openrouter = '󱂇',
    Ollama = '󰳆',
    ['Llama.cpp'] = '󰳆',
    Deepseek = ''
}

require('blink-cmp').setup {
    appearance = {
        use_nvim_cmp_as_default = true,
        nerd_font_variant = 'normal',
        kind_icons = kind_icons
    },
}

```

To customize the source icons:

```lua
local source_icons = {
    bilayer = '󱗻',
    orgmode = '',
    otter = '󰼁',
    nvim_lsp = '',
    lsp = '',
    buffer = '',
    luasnip = '',
    snippets = '',
    path = '',
    git = '',
    tags = '',
    cmdline = '󰘳',
    latex_symbols = '',
    cmp_nvim_r = '󰟔',
    codeium = '󰩂',
    -- FALLBACK
    fallback = '󰜚',
}

require('blink-cmp').setup {
    appearance = {
        use_nvim_cmp_as_default = true,
        nerd_font_variant = 'normal',
        kind_icons = kind_icons
    },
    completion = {
        menu = {
            draw = {
                columns = {
                    { 'label', 'label_description', gap = 1 },
                    { 'kind_icon', 'kind' },
                    { 'source_icon' },
                },
                components = {
                    source_icon = {
                        -- don't truncate source_icon
                        ellipsis = false,
                        text = function(ctx)
                            return source_icons[ctx.source_name:lower()] or source_icons.fallback
                        end,
                        highlight = 'BlinkCmpSource',
                    },
                },
            },
        },
    }
}
```

</details>

## Significant Input Delay When Moving to a New Line with `nvim-cmp`

When using Bilayer with auto-complete enabled, you may occasionally experience a
noticeable delay when pressing `<CR>` to move to the next line. This occurs
because Bilayer triggers autocompletion at the start of a new line, while cmp
blocks the `<CR>` key, awaiting Bilayer's response.

To address this issue, consider the following solutions:

1. Unbind the `<CR>` key from your cmp keymap.
2. Utilize cmp's internal API to avoid blocking calls, though be aware that
   this API may change without prior notice.

Here's an example of the second approach using Lua:

```lua
local cmp = require 'cmp'
opts.mapping = {
    ['<CR>'] = cmp.mapping(function(fallback)
        -- use the internal non-blocking call to check if cmp is visible
        if cmp.core.view:visible() then
            cmp.confirm { select = true }
        else
            fallback()
        end
    end),
}
```

## Integration with `lazyvim`

<details>

**With nvim-cmp**:

```lua
{
    'InubashiriLix/bilayer.nvim',
    config = function()
        require('bilayer').setup {
            -- Your configuration options here
        }
    end
},
{
    'nvim-cmp',
    optional = true,
    opts = function(_, opts)
        -- if you wish to use autocomplete
        table.insert(opts.sources, 1, {
            name = 'bilayer',
            group_index = 1,
            priority = 100,
        })

        opts.performance = {
            -- It is recommended to increase the timeout duration due to
            -- the typically slower response speed of LLMs compared to
            -- other completion sources. This is not needed when you only
            -- need manual completion.
            fetching_timeout = 2000,
        }

        opts.mapping = vim.tbl_deep_extend('force', opts.mapping or {}, {
            -- if you wish to use manual complete
            ['<A-y>'] = require('bilayer').make_cmp_map(),
        })
    end,
}
```

**With blink-cmp**:

```lua
-- set the following line in your config/options.lua
vim.g.lazyvim_blink_main = true

{
    'InubashiriLix/bilayer.nvim',
    config = function()
        require('bilayer').setup {
            -- Your configuration options here
        }
    end,
},
{
    'saghen/blink.cmp',
    optional = true,
    opts = {
        keymap = {
            ['<A-y>'] = {
                function(cmp)
                    cmp.show { providers = { 'bilayer' } }
                end,
            },
        },
        sources = {
            -- if you want to use auto-complete
            default =  { 'bilayer' },
            providers = {
                bilayer = {
                    name = 'bilayer',
                    module = 'bilayer.blink',
                    score_offset = 100,
                },
            },
        },
    },
}
```

</details>

# Enhancement

## RAG (Experimental)

You can enhance the content sent to the LLM for code completion by leveraging
RAG support through the [VectorCode](https://github.com/Davidyz/VectorCode)
package.

VectorCode contains two main components. The first is a standalone CLI program
written in Python, available for installation via PyPI. This program is
responsible for creating the vector database and processing RAG queries. The
second component is a Neovim plugin that provides utility functions to send
queries and manage buffer-related RAG information within Neovim.

We offer two example recipes demonstrating VectorCode integration: one for
chat-based LLMs (Gemini) and another for the FIM model (Qwen-2.5-Coder),
available in [recipes.md](./recipes.md).

For detailed instructions on setting up and using VectorCode, please refer to the
[official VectorCode
documentation](https://github.com/Davidyz/VectorCode/tree/main/docs/neovim).

# Troubleshooting

If your setup failed, there are two most likely reasons:

1. You may set the API key incorrectly. Checkout the [API Key](#api-keys)
   section to see how to correctly specify the API key.
2. You are using a model or a context window that is too large, causing
   completion items to timeout before returning any tokens. This is
   particularly common with local LLM. It is recommended to start with the
   following settings to have a better understanding of your provider's inference
   speed.
   - Begin by testing with manual completions.
   - Use a smaller context window (e.g., `config.context_window = 768`)
   - Use a smaller model
   - Set a longer request timeout (e.g., `config.request_timeout = 5`)

To diagnose issues, set `config.notify = debug` and examine the output.

# Contributing

Contributions are welcome! Please feel free to submit a Pull Request.

# Acknowledgement

- [minuet-ai.nvim](https://github.com/milanglacier/minuet-ai.nvim): The project
  Bilayer started from; most of its code, prompts, and documentation still come
  from there.
- [cmp-ai](https://github.com/tzachar/cmp-ai): Reference for the integration with `nvim-cmp`.
- [continue.dev](https://www.continue.dev): not a neovim plugin, but I find a lot LLM models from here.
- [copilot.lua](https://github.com/zbirenbaum/copilot.lua): Reference for the virtual text frontend.
- [llama.vim](https://github.com/ggml-org/llama.vim): Reference for CLI parameters used to launch the llama-cpp server.
- [crates.nvim](https://github.com/saecki/crates.nvim): Reference for in-process LSP implemtation to provide completion.
