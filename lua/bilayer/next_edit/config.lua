---@class bilayer.NextEditHistoryConfig
---@field max_events integer
---@field max_total_chars integer
---@field max_event_chars integer
---@field prompt_full_max_chars? integer
---@field max_buffer_chars integer

---@class bilayer.NextEditTriggersConfig
---@field on_edit boolean
---@field on_insert_edit boolean
---@field on_insert_leave boolean
---@field insert_leave_delay_ms integer
---@field after_fim_accept boolean
---@field on_diagnostic boolean
---@field diagnostic_cooldown_ms integer
---@field include_diagnostics boolean
---@field max_diagnostics integer

---@class bilayer.NextEditKeymapConfig
---@field accept_or_jump string|false
---@field jump string|false
---@field apply string|false
---@field next_hunk string|false
---@field prev_hunk string|false
---@field apply_all string|false
---@field dismiss string|false
---@field dismiss_all string|false
---@field predict string|false
---@field share_virtualtext_accept boolean
---@field share_virtualtext_dismiss boolean

---@class bilayer.NextEditSignConfig
---@field reserve_column? boolean
---@field enable boolean
---@field text string
---@field hl_group string
---@field queued_text string
---@field queued_hl_group string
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
---@field require_signal_on_idle boolean
---@field dismiss_backoff_ms integer
---@field max_backoff_ms integer

---@class bilayer.NextEditInlineActivityConfig
---@field enable boolean
---@field delay_ms integer

---@class bilayer.NextEditUIConfig
---@field hunk_queue boolean
---@field inline_diff boolean
---@field inline_activity bilayer.NextEditInlineActivityConfig
---@field sign bilayer.NextEditSignConfig
---@field jump_cue bilayer.NextEditJumpCueConfig
---@field cross_file_box bilayer.NextEditCrossFileBoxConfig

---@class bilayer.NextEditFastPathConfig
---@field enable boolean
---@field rename_propagation boolean
---@field min_ident_len integer

---@class bilayer.NextEditConfig
---@field enable boolean
---@field engine 'auto' | 'rust' | 'lua'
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
---@field fast_path bilayer.NextEditFastPathConfig
---@field tolerant_stale boolean
---@field adaptive_tuning boolean
---@field context_window bilayer.NextEditContextWindowConfig
---@field smart_abstain bilayer.NextEditSmartAbstainConfig
---@field situation bilayer.NextEditSituationConfig
---@field triggers bilayer.NextEditTriggersConfig
---@field keymap bilayer.NextEditKeymapConfig
---@field ui bilayer.NextEditUIConfig
---@field history bilayer.NextEditHistoryConfig
---@field retrieval table
---@field attention table
---@field working_set table
---@field provider table
---@field stream boolean
---@field prompt_variant? 'grounded_v1' | 'proactive_v1'
local M = {
    enable = false,
    engine = 'auto',
    auto_trigger = false,
    debounce = 600,
    timeout_ms = 6000,
    max_edits = 6,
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
    fast_path = {
        enable = true,
        rename_propagation = true,
        min_ident_len = 3,
    },
    tolerant_stale = true,
    adaptive_tuning = true,
    context_window = {
        enable = false,
        lines_before = 60,
        lines_after = 60,
        min_file_lines = 160,
    },
    smart_abstain = {
        enable = true,
        skip_comment_only = true,
        require_signal_on_idle = true,
        dismiss_backoff_ms = 2000,
        max_backoff_ms = 8000,
    },
    situation = {
        enable = true,
        -- The insert-leave fast trigger fires 60 ms after the escape, so this has to stay under it.
        min_idle_ms = 40,
        scroll_settle_ms = 250,
        undo_settle_ms = 300,
        paste_settle_ms = 400,
        max_per_minute = 8,
        backoff = {
            base_ms = 2000,
            max_ms = 30000,
        },
    },
    triggers = {
        on_edit = true,
        on_insert_edit = true,
        on_insert_leave = true,
        insert_leave_delay_ms = 60,
        after_fim_accept = true,
        on_diagnostic = false,
        diagnostic_cooldown_ms = 2500,
        include_diagnostics = true,
        max_diagnostics = 8,
    },
    keymap = {
        accept_or_jump = '<A-a>',
        jump = false,
        apply = false,
        next_hunk = false,
        prev_hunk = false,
        apply_all = false,
        dismiss = '<A-x>',
        dismiss_all = false,
        predict = false,
        share_virtualtext_accept = false,
        share_virtualtext_dismiss = false,
    },
    ui = {
        hunk_queue = true,
        inline_diff = true,
        inline_activity = {
            enable = true,
            delay_ms = 250,
        },
        sign = {
            enable = true,
            text = '✦',
            hl_group = 'BilayerNextEditSign',
            queued_text = '✧',
            queued_hl_group = 'BilayerNextEditQueuedSign',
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
