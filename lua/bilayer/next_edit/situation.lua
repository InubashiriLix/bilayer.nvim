---Situation gate that keeps Next Edit quiet while the user is busy elsewhere.
local api = vim.api

---@class bilayer.NextEditSituationConfig
---@field enable boolean
---@field min_idle_ms integer Milliseconds a key must be idle before a prediction may be shown.
---@field scroll_settle_ms integer Milliseconds the view or insert cursor must rest after moving.
---@field undo_settle_ms integer Milliseconds to wait after an undo or redo.
---@field paste_settle_ms integer Milliseconds to wait after a yank or paste.
---@field max_per_minute integer Most suggestions allowed in a rolling minute.
---@field backoff { base_ms: integer, max_ms: integer } Dismiss backoff base and cap.

local M = {}

local augroup = api.nvim_create_augroup('BilayerNextEditSituation', { clear = true })

---@type table<string, integer>
local counts = {}
---@type string?
local last_reason
---@type integer?
local last_key_ms
---@type integer?
local last_scroll_ms
---@type integer?
local last_undo_ms
---@type integer?
local last_paste_ms
---@type integer?
local last_ignored_ms
local ignored_streak = 0
---@type integer[]
local shown_times = {}
local listeners_installed = false

---Monotonic clock in milliseconds.
---@return integer
M._now = function()
    return math.floor((vim.uv or vim.loop).hrtime() / 1e6)
end

---Record a hold decision.
---@param reason string
---@return boolean, string
local function hold(reason)
    counts[reason] = (counts[reason] or 0) + 1
    last_reason = reason
    return true, reason
end

---Install the listeners that feed the gate. Safe to call more than once.
---@param opts? table Next edit config; the listeners do not depend on it.
function M.setup(opts)
    if listeners_installed then
        return
    end
    listeners_installed = true
    api.nvim_create_autocmd('WinScrolled', {
        group = augroup,
        callback = function()
            last_scroll_ms = M._now()
        end,
    })
    api.nvim_create_autocmd('CursorMovedI', {
        group = augroup,
        callback = function()
            last_scroll_ms = M._now()
        end,
    })
    pcall(api.nvim_create_autocmd, 'UndoRedo', {
        group = augroup,
        callback = function()
            last_undo_ms = M._now()
        end,
    })
    -- Neovim has no UndoRedo event, so an undo is recognised by the undo
    -- sequence moving backwards.
    local last_seq = nil
    api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
        group = augroup,
        callback = function()
            local tree = vim.fn.undotree()
            local seq = type(tree) == 'table' and tree.seq_cur or nil
            if type(seq) ~= 'number' then
                return
            end
            if last_seq and seq < last_seq then
                last_undo_ms = M._now()
            end
            last_seq = seq
        end,
    })
    api.nvim_create_autocmd('TextYankPost', {
        group = augroup,
        callback = function()
            last_paste_ms = M._now()
        end,
    })
    -- The callback returns nothing, which leaves the key unchanged.
    vim.on_key(function()
        last_key_ms = M._now()
    end)
end

---Decide whether a prediction must stay quiet for this buffer.
---@param bufnr integer
---@param opts? table Next edit config, plus `cursor`, `filetype` and `history_events`
---when the caller has them.
---@return boolean, string?
function M.should_hold(bufnr, opts)
    local cfg = (opts and opts.situation) or {}
    if cfg.enable == false then
        return false
    end

    local now = M._now()
    local mode = api.nvim_get_mode().mode
    if vim.fn.reg_recording() ~= '' then
        return hold 'recording'
    end
    if vim.fn.pumvisible() == 1 then
        return hold 'completion_menu'
    end
    if vim.fn.getcmdwintype() ~= '' then
        return hold 'cmdwin'
    end
    if mode ~= 'n' and mode ~= 'i' and mode ~= 'R' then
        return hold 'mode'
    end
    if vim.wo.diff then
        return hold 'diff_mode'
    end
    if not api.nvim_buf_is_valid(bufnr) or not vim.bo[bufnr].modifiable or vim.bo[bufnr].readonly then
        return hold 'not_editable'
    end
    if vim.bo[bufnr].buftype ~= '' then
        return hold 'special_buffer'
    end

    if last_key_ms and now - last_key_ms < (cfg.min_idle_ms or 40) then
        return hold 'typing'
    end
    if last_scroll_ms and now - last_scroll_ms < (cfg.scroll_settle_ms or 250) then
        return hold 'scrolling'
    end
    if last_undo_ms and now - last_undo_ms < (cfg.undo_settle_ms or 300) then
        return hold 'undo'
    end
    if last_paste_ms and now - last_paste_ms < (cfg.paste_settle_ms or 400) then
        return hold 'paste'
    end

    local recent_shown = 0
    for _, at in ipairs(shown_times) do
        if now - at < 60000 then
            recent_shown = recent_shown + 1
        end
    end
    if recent_shown > (cfg.max_per_minute or 8) then
        return hold 'rate_limit'
    end

    if ignored_streak > 0 and last_ignored_ms then
        local base_ms = (cfg.backoff and cfg.backoff.base_ms) or 2000
        local max_ms = (cfg.backoff and cfg.backoff.max_ms) or 30000
        if now - last_ignored_ms < math.min(max_ms, base_ms * 2 ^ (ignored_streak - 1)) then
            return hold 'backoff'
        end
    end

    local row, col
    if type(opts and opts.cursor) == 'table' then
        row, col = opts.cursor[1], opts.cursor[2] or 0
    elseif bufnr == api.nvim_get_current_buf() and api.nvim_buf_is_loaded(bufnr) then
        local pos = api.nvim_win_get_cursor(0)
        row, col = pos[1], pos[2]
    end

    if row and type(opts and opts.history_events) == 'table' and #opts.history_events == 0 then
        local line = api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1]
        if line and vim.trim(line) == '' then
            return hold 'blank_line'
        end
    end

    if row and type(opts and opts.filetype) == 'string' and opts.filetype ~= '' then
        local ok, in_comment_or_string = pcall(function()
            local lang = vim.treesitter.language.get_lang(opts.filetype) or opts.filetype
            local tree = vim.treesitter.get_parser(bufnr, lang):parse()[1]
            if not tree then
                return false
            end
            local node = tree:root():descendant_for_range(row - 1, col, row - 1, col)
            while node do
                local kind = node:type()
                if kind:find('comment', 1, true) or kind:find('string', 1, true) then
                    return true
                end
                node = node:parent()
            end
            return false
        end)
        if ok and in_comment_or_string then
            return hold 'in_comment_or_string'
        end
    end

    return false
end

---Record that a prediction became visible.
function M.note_shown()
    local now = M._now()
    local kept = {}
    for _, at in ipairs(shown_times) do
        if now - at < 60000 then
            kept[#kept + 1] = at
        end
    end
    kept[#kept + 1] = now
    shown_times = kept
end

---Record that the user accepted a prediction, ending any dismiss streak.
function M.note_accepted()
    ignored_streak = 0
    last_ignored_ms = nil
end

---Record that the user dismissed a visible prediction without accepting it.
function M.note_ignored()
    ignored_streak = ignored_streak + 1
    last_ignored_ms = M._now()
end

---@return { counts: table<string, integer>, last_reason: string? }
function M.stats()
    return { counts = vim.deepcopy(counts), last_reason = last_reason }
end

---Clear counters and timestamps.
function M.reset()
    counts = {}
    last_reason = nil
    last_key_ms = nil
    last_scroll_ms = nil
    last_undo_ms = nil
    last_paste_ms = nil
    last_ignored_ms = nil
    ignored_streak = 0
    shown_times = {}
end

return M
