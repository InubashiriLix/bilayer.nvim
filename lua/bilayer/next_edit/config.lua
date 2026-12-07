---@class bilayer.NextEditHistoryConfig
---@field max_events integer
---@field max_total_chars integer
---@field max_event_chars integer
---@field prompt_full_max_chars? integer
---@field max_buffer_chars integer

---@class bilayer.NextEditTriggersConfig
---@field on_edit boolean
---@field on_insert_leave boolean
---@field after_fim_accept boolean
---@field on_diagnostic boolean
---@field diagnostic_cooldown_ms integer

---@class bilayer.NextEditKeymapConfig
---@field accept_or_jump string|false
---@field jump string|false
---@field apply string|false
---@field dismiss string|false
---@field predict string|false
---@field share_virtualtext_accept boolean

---@class bilayer.NextEditSignConfig
---@field enable boolean
---@field text string
---@field hl_group string
---@field priority integer

---@class bilayer.NextEditJumpCueConfig
---@field enable boolean
---@field min_distance integer
---@field icon string

---@class bilayer.NextEditCrossFileBoxConfig
---@field position 'top_right'|'cursor'
---@field border string|string[]|false
---@field max_lines integer
---@field max_width integer
---@field blend integer
---@field title string

---@class bilayer.NextEditCrossFileConfig
---@field enable boolean
---@field lsp_references boolean
---@field lsp_definitions boolean
---@field lsp_timeout_ms integer
---@field lsp_max_items integer
---@field lsp_max_chars integer

---@class bilayer.NextEditContextWindowConfig
---@field enable boolean
---@field lines_before integer
---@field lines_after integer
---@field min_file_lines integer

---@class bilayer.NextEditSmartAbstainConfig
---@field enable boolean
---@field skip_comment_only boolean
---@field dismiss_backoff_ms integer
---@field max_backoff_ms integer

---@class bilayer.NextEditUIConfig
---@field hunk_queue boolean
---@field inline_diff boolean
---@field sign bilayer.NextEditSignConfig
---@field jump_cue bilayer.NextEditJumpCueConfig
---@field cross_file_box bilayer.NextEditCrossFileBoxConfig

---@class bilayer.NextEditConfig
---@field enable boolean
---@field auto_trigger boolean
---@field debounce integer
---@field timeout_ms integer
---@field max_edits integer
---@field max_changed_lines integer
---@field max_buffer_chars integer
---@field max_response_chars integer
---@field max_response_bytes integer
---@field max_stream_bytes integer
---@field root? string
---@field enable_predicates (fun(bufnr: integer): boolean)[]
---@field cross_file bilayer.NextEditCrossFileConfig
---@field tolerant_stale boolean
---@field context_window bilayer.NextEditContextWindowConfig
---@field smart_abstain bilayer.NextEditSmartAbstainConfig
---@field triggers bilayer.NextEditTriggersConfig
---@field keymap bilayer.NextEditKeymapConfig
---@field ui bilayer.NextEditUIConfig
---@field history bilayer.NextEditHistoryConfig
---@field retrieval table
---@field attention table
---@field working_set table
---@field provider table
---@field stream boolean
---@field prompt_variant? 'grounded_v1'
local M = {
    enable = false,
    auto_trigger = false,
    debounce = 600,
    timeout_ms = 6000,
    max_edits = 3,
    max_changed_lines = 80,
    max_buffer_chars = 262144,
    max_response_chars = 64000,
    max_response_bytes = 1048576,
    max_stream_bytes = 1048576,
    enable_predicates = {},
    cross_file = {
        enable = true,
        lsp_references = true,
        lsp_definitions = true,
        lsp_timeout_ms = 180,
        lsp_max_items = 3,
        lsp_max_chars = 2400,
    },
    tolerant_stale = true,
    context_window = {
        enable = false,
        lines_before = 60,
        lines_after = 60,
        min_file_lines = 160,
    },
    smart_abstain = {
        enable = true,
        skip_comment_only = true,
        dismiss_backoff_ms = 2000,
        max_backoff_ms = 8000,
    },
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
        hunk_queue = true,
        inline_diff = true,
        sign = {
            enable = true,
            text = '✦',
            hl_group = 'BilayerNextEditSign',
            priority = 20,
        },
        jump_cue = {
            enable = true,
            min_distance = 5,
            icon = '⇥',
        },
        cross_file_box = {
            position = 'top_right',
            border = 'rounded',
            max_lines = 8,
            max_width = 64,
            blend = 0,
            title = '✦ Next Edit',
        },
    },
    history = {
        max_events = 15,
        max_total_chars = 8000,
        max_event_chars = 2000,
        prompt_full_max_chars = 512,
        max_buffer_chars = 1000000,
    },
    retrieval = {
        enable = true,
        max_chars = 6000,
        timeout_ms = 250,
        max_files = 64,
        max_file_chars = 40000,
        max_items = 6,
    },
    attention = {
        enable = false,
        max_buffers = 8,
        max_positions = 16,
    },
    working_set = {
        enable = false,
        idle_prepare = true,
        max_files = 6,
        max_candidates = 3,
        max_chars = 3000,
    },
    stream = false,
    prefetch_on_cursor_hold = false,
    prefetch_cooldown_ms = 3000,
    provider = {
        end_point = 'https://api.openai.com/v1/chat/completions',
        model = 'gpt-4.1',
        api_key = 'OPENAI_API_KEY',
        optional = { temperature = 0, max_tokens = 2048 },
        transform = {},
    },
}

return M
