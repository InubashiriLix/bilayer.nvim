local default_prompt_prefix_first = [[
You are an AI code completion engine. Provide contextually appropriate completions:
- Code completions in code context
- Comment/documentation text in comments
- String content in string literals
- Prose in markdown/documentation files

Input markers:
- `<contextAfterCursor>`: Context after cursor
- `<cursorPosition>`: Current cursor location
- `<contextBeforeCursor>`: Context before cursor
]]

local default_prompt = default_prompt_prefix_first
    .. [[

Note that the user input will be provided in **reverse** order: first the
context after cursor, followed by the context before cursor.
]]

local default_guidelines = [[
Guidelines:
1. Offer completions after the `<cursorPosition>` marker.
2. Make sure you have maintained the user's existing whitespace and indentation.
   This is REALLY IMPORTANT!
3. Provide multiple completion options when possible.
4. Return completions separated by the marker <endCompletion>.
5. The returned message will be further parsed and processed. DO NOT include
   additional comments or markdown code block fences. Return the result directly.
6. Keep each completion option concise, limiting it to a single line or a few lines.
7. Create entirely new code completion that DO NOT REPEAT OR COPY any user's existing code around <cursorPosition>.]]

local default_few_shots = {
    {
        role = 'user',
        content = [[
# language: javascript
<contextAfterCursor>
    return result;
}

const processedData = transformData(rawData, {
    uppercase: true,
    removeSpaces: false
});
<contextBeforeCursor>
function transformData(data, options) {
    const result = [];
    for (let item of data) {
        <cursorPosition>]],
    },
    {
        role = 'assistant',
        content = [[
let processed = item;
        if (options.uppercase) {
            processed = processed.toUpperCase();
        }
        if (options.removeSpaces) {
            processed = processed.replace(/\s+/g, '');
        }
        result.push(processed);
    }
<endCompletion>
if (typeof item === 'string') {
            let processed = item;
            if (options.uppercase) {
                processed = processed.toUpperCase();
            }
            if (options.removeSpaces) {
                processed = processed.replace(/\s+/g, '');
            }
            result.push(processed);
        } else {
            result.push(item);
        }
    }
<endCompletion>
]],
    },
}

local default_few_shots_prefix_first = {
    {
        role = 'user',
        content = [[
# language: javascript
<contextBeforeCursor>
function transformData(data, options) {
    const result = [];
    for (let item of data) {
        <cursorPosition>
<contextAfterCursor>
    return result;
}

const processedData = transformData(rawData, {
    uppercase: true,
    removeSpaces: false
});]],
    },
    default_few_shots[2],
}

local n_completion_template = '8. Provide at most %d completion items.'

-- use {{{ and }}} to wrap placeholders, which will be further processesed in other function
local default_system_template = '{{{prompt}}}\n{{{guidelines}}}\n{{{n_completion_template}}}'

local default_fim_prompt = function(context_before_cursor, _, opts)
    local utils = require 'bilayer.utils'
    local header = opts and opts.fim_header
    if header == nil and opts and opts.repo_context and opts.repo_context ~= '' then
        header = 'path'
    end
    if header == 'none' then
        return context_before_cursor
    end
    if header == 'path' then
        local path_comment = utils.add_path_comment(opts and opts.relative_path)
        if path_comment ~= '' then
            return path_comment .. '\n' .. context_before_cursor
        end
        return context_before_cursor
    end
    local language = utils.add_language_comment()
    local tab = utils.add_tab_comment()
    context_before_cursor = language .. '\n' .. tab .. '\n' .. context_before_cursor

    return context_before_cursor
end

local default_fim_suffix = function(_, context_after_cursor, _)
    return context_after_cursor
end

local function default_after_cursor_filter_length()
    local config = require('bilayer').config
    return (config.provider == 'codestral' or config.provider == 'openai_fim_compatible') and 0 or 15
end

local function default_before_cursor_filter_length()
    local config = require('bilayer').config
    return (config.provider == 'codestral' or config.provider == 'openai_fim_compatible') and 0 or 2
end

---@class bilayer.ChatInputExtraInfo
---@field is_incomplete_before boolean
---@field is_incomplete_after boolean
---@field lsp_context string? Editor context collected from language servers.
---@field lsp_placement 'top'|'top_comment'|'before_cursor'|'before_cursor_comment'? Where the FIM prompt puts the editor context; defaults to 'top'.
---@field lsp_stats bilayer.context.lsp.Stats? Collection timing and source character counts.
---@field repo_context string? Workspace context collected from sibling and imported files.
---@field repo_stats bilayer.context.repo.Stats? Timing and source character counts for workspace context.
---@field relative_path string? Workspace-relative path of the current buffer.
---@field fim_header 'default'|'path'|'none'? Header prepended to the current file prefix in FIM prompts.

---@class bilayer.LspContextProvider
---@field enable boolean
---@field max_chars integer
---@field symbols boolean
---@field hover boolean
---@field call_signature boolean
---@field definition_body_lines integer Maximum body lines shown below a definition signature.
---@field async_workspace boolean
---@field timeout_ms integer
---@field max_diagnostics integer
---@field skip_cursor_line_diagnostics boolean Skip diagnostics located on the cursor line.
---@field dedupe_visible boolean Skip context entries already visible in the prompt window.
---@field multiline_call boolean Search previous lines when inside a multiline function call.
---@field member_completion boolean Query LSP completion items after member access operators.
---@field format 'xml'|'comment' Format of emitted LSP context.
---@field recent_edits boolean Include the edits recently made in other buffers.
---@field recent_edits_max integer Maximum number of recent edits kept.
---@field recent_edits_chars integer Maximum characters kept for one recent edit.

---@class bilayer.RepoContextProvider
---@field enable boolean
---@field max_chars integer Maximum total characters in the collected workspace context.
---@field max_files integer Maximum workspace source files indexed.
---@field max_file_bytes integer Skip files larger than this byte count.
---@field max_chunks integer Maximum similar code chunks included.
---@field chunk_lines integer Lines per sliding window chunk.
---@field chunk_stride integer Line step between sliding windows.
---@field max_definitions integer Maximum referenced symbol skeletons included.
---@field include_manifest boolean Include crate or package dependencies and project file list.
---@field include_definitions boolean Include skeletons of referenced and imported symbols.
---@field include_similar boolean Include similar sliding-window chunks from other files.
---@field format 'comment'|'raw' Format snippets as comments or code with path headers.
---@field min_score number Minimum similarity score required to include a chunk.

---@alias bilayer.ChatInputFunction fun(context_before_cursor: string, context_after_cursor: string, opts: bilayer.ChatInputExtraInfo): string
---@alias bilayer.FIMTemplateFunction bilayer.ChatInputFunction

--- Configuration for formatting chat input to the LLM
---@class bilayer.ChatInput
---@field template string Template string with placeholders for context parts
---@field language bilayer.ChatInputFunction function to add language comment based on filetype
---@field tab bilayer.ChatInputFunction function to add indentation style comment
---@field lsp_context bilayer.ChatInputFunction function to add editor context collected from language servers
---@field context_before_cursor bilayer.ChatInputFunction function to process text before cursor
---@field context_after_cursor bilayer.ChatInputFunction function to process text after cursor

---@type bilayer.ChatInput
local default_chat_input = {
    template = '{{{language}}}\n{{{tab}}}\n{{{lsp_context}}}<contextAfterCursor>\n{{{context_after_cursor}}}\n<contextBeforeCursor>\n{{{context_before_cursor}}}<cursorPosition>',
    language = function(_, _, _)
        local utils = require 'bilayer.utils'
        return utils.add_language_comment()
    end,
    tab = function(_, _, _)
        local utils = require 'bilayer.utils'
        return utils.add_tab_comment()
    end,
    -- The value absorbs the separator so an empty context leaves no blank line.
    lsp_context = function(_, _, opts)
        local parts = {}
        if opts and opts.repo_context and opts.repo_context ~= '' then
            parts[#parts + 1] = opts.repo_context
        end
        if opts and opts.lsp_context and opts.lsp_context ~= '' then
            parts[#parts + 1] = opts.lsp_context
        end
        return #parts > 0 and (table.concat(parts, '\n\n') .. '\n') or ''
    end,
    context_before_cursor = function(context_before_cursor, _, opts)
        if opts.is_incomplete_before then
            -- Remove first line when context is incomplete at start
            local _, rest = context_before_cursor:match '([^\n]*)\n(.*)'
            return rest or context_before_cursor
        end
        return context_before_cursor
    end,
    context_after_cursor = function(_, context_after_cursor, opts)
        if opts.is_incomplete_after then
            -- Remove last line when context is incomplete at end
            local content = context_after_cursor:match '(.*)[\n][^\n]*$'
            return content or context_after_cursor
        end
        return context_after_cursor
    end,
}

---@type bilayer.ChatInput
local default_chat_input_prefix_first = vim.deepcopy(default_chat_input)
default_chat_input_prefix_first.template =
    '{{{language}}}\n{{{tab}}}\n{{{lsp_context}}}<contextBeforeCursor>\n{{{context_before_cursor}}}<cursorPosition>\n<contextAfterCursor>\n{{{context_after_cursor}}}'

local M = {
    -- Enable or disable auto-completion. Note that you still need to add
    -- Bilayer to your cmp/blink sources. This option controls whether cmp/blink
    -- will attempt to invoke bilayer when bilayer is included in cmp/blink
    -- sources. This setting has no effect on manual completion; Bilayer will
    -- always be enabled when invoked manually. You can use the command
    -- `BilayerToggleCmp/Blink` to toggle this option.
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
            -- See README section [Built-in Completion, Mini.Completion, and LSP
            -- Setup] for more details on this option.
            adjust_indentation = true,
            -- Enables automatic completion triggering using `vim.lsp.completion.enable`
            enabled_auto_trigger_ft = {},
            -- Filetypes excluded from autotriggering. Useful when `enabled_auto_trigger_ft` = { '*' }
            disabled_auto_trigger_ft = {},
        },
        inline_completion = {
            enable = false,
            -- if true, warn the user when LSP inline completion is enabled
            -- while Bilayer virtual text is also configured for use.
            warn_on_virtualtext = true,
            -- if true, warn the user when both LSP completion and inline
            -- completion are enabled. Enabling only one of them is recommended.
            warn_on_lsp_completion = true,
            -- Enables automatic inline completion for these filetypes.
            enabled_auto_trigger_ft = {},
            -- Filetypes excluded from inline completion autotriggering.
            disabled_auto_trigger_ft = {},
        },
    },
    document_explainer = {
        enable = true,
        enabled = true,
        keymap = 'K',
        first_k = 'prepare', -- 'prepare' or 'original_only'
        input_key = 'i',
        reference_key = 'r',
        retry_key = 'r',
        clear_history_key = 'c',
        diagnostic_key = 'd',
        language = 'zh',
        reference_context_lines = 3,
        max_reference_chars = 6000,
        diagnostic_context_lines = 3,
        max_diagnostic_chars = 2000,
        cache_max_chars = 2 * 1024 * 1024,
        cache_max_entries = 16,
        disabled_filetypes = {},
        style_prompt = [[
Write a clear Chinese Markdown learning card. Keep API names, identifiers, and
code unchanged. Mark information that is not present in the source as “推断”.
]],
        task_prompt = [[
Explain the API documentation below. Include: what it does, when to use it, a
minimal correct example, parameters and return values, boundary conditions,
common mistakes, and a short evidence section.
]],
        max_hover_chars = 12000,
        max_context_chars = 2400,
        max_output_chars = 16000,
        request_timeout_ms = 3000,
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
            -- Switch to the next answer, asking for more answers when the
            -- ones that are known have run out.
            next = '<C-]>',
            -- Switch to the previous answer.
            prev = nil,
            dismiss = nil,
            -- Toggle Insert-mode <C-n>/<C-p> focus between completion menu and FIM.
            toggle_focus = nil,
        },
        -- Whether show virtual text suggestion when the completion menu
        -- (nvim-cmp or blink-cmp) is visible.
        show_on_completion_menu = false,
        -- Refuse accept / accept_word / accept_line when no preview is visible on screen.
        accept_only_when_visible = true,
        -- When true, insert-mode virtualtext keys pass through to Neovim's native
        -- binding (for example <C-u> deleting to line start) if no preview is visible.
        keymap_fallback = false,
        -- Fallback AI preview used when blink.cmp ghost text occupies the inline slot
        -- or a below-cursor menu would hide a leading-newline suggestion.
        fallback_preview = {
            -- 'after_blink' | 'takeover' | 'float' | 'eol' | 'none'
            style = 'after_blink',
            -- Separator inserted before Bilayer text in 'after_blink' mode when
            -- Bilayer diverges from blink.cmp's ghost text or starts with a newline.
            separator = '  │ ✦ ',
            -- 'auto' | 'menu' | 'ghost'
            trigger = 'auto',
            max_lines = 6,
            max_width = 72,
            -- 'none' | 'padded' | 'rounded' | 'single' | 'double' | 'solid' | 'shadow' | 'bold'
            border = 'rounded',
            blend = 0,
        },
        trigger = {
            -- How long typing has to pause, in milliseconds, before a request
            -- is sent.
            debounce_ms = 120,
            -- Longest completion shown as virtual text, in lines. Longer
            -- completions are cut to this many lines so that what is shown is
            -- what gets inserted.
            max_lines = 10,
            -- Skip the request while the cursor sits inside a word.
            skip_in_identifier = true,
            -- How long to wait, in milliseconds, before looking again at a
            -- cursor a request was skipped for.
            retry_ms = 200,
            -- How many times to look again before waiting for the next edit.
            retry_max = 10,
        },
        -- A small box under the suggestion that names the keys which take it.
        accept_hint = {
            -- Draw the box while a suggestion is visible.
            enable = true,
            -- 'float' draws a compact box below/above the suggestion; 'inline' appends a subtle
            -- end-of-line virtualtext badge without covering neighboring code lines.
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
    -- Extra editor context that is attached to each completion request.
    context_providers = {
        -- Collect context from the language servers attached to the buffer and
        -- from the syntax tree.
        lsp = {
            enable = false,
            -- Maximum number of characters in the collected text.
            max_chars = 1200,
            -- Include symbols defined in the current file.
            symbols = false,
            -- Include the hover text of the symbol under the cursor.
            hover = true,
            -- Look up the signature of the function called at the cursor.
            call_signature = true,
            -- Body lines shown below the definition signature of a called
            -- function. A value of 0 keeps only the signature.
            definition_body_lines = 12,
            -- Search workspace symbols when the hover of the called name gives
            -- no signature.
            async_workspace = true,
            -- Shared time budget in milliseconds for collecting editor context.
            timeout_ms = 400,
            -- Maximum number of error and warning diagnostics to include.
            max_diagnostics = 5,
            -- Skip diagnostics on the line currently being edited.
            skip_cursor_line_diagnostics = false,
            -- Skip context entries already visible in the prompt window.
            dedupe_visible = false,
            -- Search preceding lines when inside a multiline function call.
            multiline_call = true,
            -- Query LSP completion items after member access operators (., ->, ::, :).
            member_completion = true,
            -- Format of emitted LSP context: 'xml' (<editor_context>) or 'comment'.
            format = 'xml',
            -- Include edits recently made in other buffers.
            recent_edits = true,
            -- Maximum number of recent edits kept.
            recent_edits_max = 3,
            -- Maximum characters kept for one recent edit.
            recent_edits_chars = 300,
        },
        -- Collect cross-file definitions, similar chunks, and project manifest
        -- locally from the workspace without waiting for a language server.
        repo = {
            enable = false,
            max_chars = 2400,
            max_files = 512,
            max_file_bytes = 131072,
            max_chunks = 4,
            chunk_lines = 48,
            chunk_stride = 24,
            max_definitions = 3,
            include_manifest = true,
            include_definitions = true,
            include_similar = true,
            format = 'comment',
            min_score = 0.06,
        },
    },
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
    ---@type string[] | fun(): string[]
    curl_extra_args = {},
    -- If completion item has multiple lines, create another completion item
    -- only containing its first line. This option only has impact for cmp and
    -- blink. For virtualtext, no single line entry will be added.
    add_single_line_entry = true,
    -- The number of completion items encoded as part of the prompt for the
    -- chat LLM. For FIM model, this is the number of requests to send. It's
    -- important to note that when 'add_single_line_entry' is set to true, the
    -- actual number of returned items may exceed this value. Additionally, the
    -- chat LLM cannot guarantee the exact number of completion items
    -- specified, as this parameter serves only as a prompt guideline.
    n_completions = 3,
    -- Optional routes for workloads that need a different model or transport.
    -- Existing completion settings remain the source of truth unless a route is
    -- configured explicitly.
    ai_routes = {
        profiles = {
            deepseek_fim = {
                transport = 'openai_fim_compatible',
                model = 'deepseek-v4-flash',
                capabilities = { chat = false, fim = true, streaming = true },
            },
            deepseek = {
                transport = 'openai_compatible',
                model = 'deepseek-chat',
                endpoint = 'https://api.deepseek.com/chat/completions',
                api_key = 'DEEPSEEK_API_KEY',
                timeout_ms = 20000,
                stream = true,
                effort_field = 'reasoning_effort',
                capabilities = { chat = true, fim = false, streaming = true },
            },
            deepseek_reasoner = {
                transport = 'openai_compatible',
                model = 'deepseek-reasoner',
                endpoint = 'https://api.deepseek.com/chat/completions',
                api_key = 'DEEPSEEK_API_KEY',
                timeout_ms = 30000,
                stream = true,
                effort_field = 'reasoning_effort',
                capabilities = { chat = true, fim = false, streaming = true, effort = { 'low', 'medium', 'high' } },
            },
            codex = {
                transport = 'codex_cli',
                preset = 'codex',
                timeout_ms = 30000,
                extra_args = {},
                capabilities = { chat = true, fim = false, streaming = false },
            },
            relay = {
                transport = 'openai_compatible',
                model = 'deepseek-chat',
                endpoint = 'https://relay.example.com/v1/chat/completions',
                api_key = 'MY_RELAY_API_KEY',
                timeout_ms = 20000,
                stream = true,
                capabilities = { chat = true, fim = false, streaming = true, effort = { 'low', 'medium', 'high' } },
            },
        },
        workloads = {
            document_explainer = { provider = 'relay', model = 'deepseek-reasoner', effort = 'high' },
            document_explainer_followup = { inherit = 'document_explainer', effort = 'medium' },
            document_diagnostic = { inherit = 'document_explainer', effort = 'high' },
        },
        fallback = {},
    },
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
    after_cursor_filter_length = default_after_cursor_filter_length,
    -- Similar to after_cursor_filter_length but trim the completion item from
    -- prefix instead of suffix.
    before_cursor_filter_length = default_before_cursor_filter_length,
    proxy = nil,
}

M.default_system = {
    template = default_system_template,
    prompt = default_prompt,
    guidelines = default_guidelines,
    n_completion_template = n_completion_template,
}

M.default_system_prefix_first = {
    template = default_system_template,
    prompt = default_prompt_prefix_first,
    guidelines = default_guidelines,
    n_completion_template = n_completion_template,
}

M.default_chat_input = default_chat_input
M.default_chat_input_prefix_first = default_chat_input_prefix_first

M.default_few_shots = default_few_shots
M.default_few_shots_prefix_first = default_few_shots_prefix_first

--- Concise single-completion chat prompt for fast frontier chat models.
M.lean_fim_system = {
    template = '{{{prompt}}}',
    prompt = [[You are an inline code completion engine. Produce the exact code that belongs at `<CURSOR>`.
Rules:
1. Output ONLY the text to insert at `<CURSOR>`. Never wrap output in markdown fences or add explanations.
2. Preserve exact indentation and style matching the surrounding code.
3. Do not repeat any text already present immediately before or after `<CURSOR>`.
4. Keep the completion concise and stop at a natural statement or block boundary.]],
}

---@type bilayer.ChatInput
M.lean_fim_chat_input = {
    template = '{{{lsp_context}}}{{{path}}}\n{{{context_before_cursor}}}<CURSOR>{{{context_after_cursor}}}',
    language = default_chat_input.language,
    tab = default_chat_input.tab,
    lsp_context = default_chat_input.lsp_context,
    path = function(_, _, opts)
        local utils = require 'bilayer.utils'
        local rel = opts and opts.relative_path
        if rel and rel ~= '' then
            return utils.add_path_comment(rel)
        end
        return utils.add_language_comment()
    end,
    context_before_cursor = default_chat_input.context_before_cursor,
    context_after_cursor = default_chat_input.context_after_cursor,
}

--- Configuration for FIM template
---@class bilayer.FIMTemplate
---@field prompt bilayer.FIMTemplateFunction
---@field suffix bilayer.FIMTemplateFunction | boolean

---@type bilayer.FIMTemplate
M.default_fim_template = {
    prompt = default_fim_prompt,
    suffix = default_fim_suffix,
}

M.provider_options = {
    codestral = {
        model = 'codestral-latest',
        end_point = 'https://codestral.mistral.ai/v1/fim/completions',
        api_key = 'CODESTRAL_API_KEY',
        stream = true,
        template = M.default_fim_template,
        optional = {
            stop = nil, -- the identifier to stop the completion generation
            max_tokens = nil,
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
        -- Custom function to extract LLM-generated text from JSON output
        get_text_fn = {},
    },
    openai = {
        model = 'gpt-5.6-luna',
        api_key = 'OPENAI_API_KEY',
        end_point = 'https://api.openai.com/v1/chat/completions',
        system = M.default_system_prefix_first,
        few_shots = M.default_few_shots_prefix_first,
        chat_input = M.default_chat_input_prefix_first,
        stream = true,
        optional = {
            stop = nil,
            max_tokens = nil,
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    },
    claude = {
        max_tokens = 256,
        api_key = 'ANTHROPIC_API_KEY',
        model = 'claude-haiku-5-5',
        end_point = 'https://api.anthropic.com/v1/messages',
        system = M.default_system,
        chat_input = M.default_chat_input,
        few_shots = M.default_few_shots,
        stream = true,
        optional = {
            stop_sequences = nil,
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    },
    openai_compatible = {
        model = 'deepseek/deepseek-v4-flash',
        system = M.default_system_prefix_first,
        chat_input = M.default_chat_input_prefix_first,
        few_shots = M.default_few_shots_prefix_first,
        end_point = 'https://openrouter.ai/api/v1/chat/completions',
        api_key = 'OPENROUTER_API_KEY',
        name = 'Openrouter',
        stream = true,
        optional = {
            stop = nil,
            max_tokens = nil,
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    },
    gemini = {
        model = 'gemini-2.0-flash',
        api_key = 'GEMINI_API_KEY',
        end_point = 'https://generativelanguage.googleapis.com/v1beta/models',
        system = M.default_system_prefix_first,
        chat_input = M.default_chat_input_prefix_first,
        few_shots = M.default_few_shots_prefix_first,
        stream = true,
        optional = {},
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
    },
    openai_fim_compatible = {
        model = 'deepseek-v4-flash',
        end_point = 'https://api.deepseek.com/beta/completions',
        api_key = 'DEEPSEEK_API_KEY',
        name = 'Deepseek',
        stream = true,
        template = M.default_fim_template,
        optional = {
            stop = nil,
            max_tokens = nil,
        },
        -- a list of functions to transform the endpoint, header, and request body
        transform = {},
        -- Custom function to extract LLM-generated text from JSON output
        get_text_fn = {},
    },
}

M.interweave = require 'bilayer.interweave.config'
M.next_edit = require 'bilayer.next_edit.config'

M.presets = {}

-- **List** of functions to execute. If any function returns `false`, Bilayer
-- will not trigger auto-completion. Manual completion can still be invoked,
-- even if these functions evaluate to `false`, when using `nvim-cmp`,
-- `blink-cmp`, or virtual text (excluding LSP).
-- When this list is empty (the default), it always evaluates to `true`.
-- Note that this is called each time Bilayer attempts to trigger
-- auto-completion, so ensure the functions in this list are highly efficient.
---@type (fun(): boolean)[]
M.enable_predicates = {}

return M
