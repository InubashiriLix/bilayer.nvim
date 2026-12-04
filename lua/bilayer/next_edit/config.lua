---@class bilayer.NextEditHistoryConfig
---@field max_events integer
---@field max_total_chars integer
---@field max_event_chars integer
---@field prompt_full_max_chars? integer
---@field max_buffer_chars integer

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
    max_buffer_chars = 40000,
    max_response_chars = 64000,
    max_response_bytes = 1048576,
    max_stream_bytes = 1048576,
    enable_predicates = {},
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
