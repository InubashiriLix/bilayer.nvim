-- referenced from copilot.lua https://github.com/zbirenbaum/copilot.lua
local M = {}
local utils = require 'bilayer.utils'
local routes = require 'bilayer.ai_routes'
local candidates = require 'bilayer.candidates'
local preview_float = require 'bilayer.preview_float'
local common = require 'bilayer.backends.common'
local api = vim.api
local uv = vim.uv or vim.loop

M.ns_id = api.nvim_create_namespace 'bilayer.virtualtext'
M.augroup = api.nvim_create_augroup('BilayerVirtualText', { clear = true })

if vim.tbl_isempty(api.nvim_get_hl(0, { name = 'BilayerVirtualText' })) then
    api.nvim_set_hl(0, 'BilayerVirtualText', { link = 'Comment' })
end

if vim.tbl_isempty(api.nvim_get_hl(0, { name = 'BilayerVirtualTextHint' })) then
    api.nvim_set_hl(0, 'BilayerVirtualTextHint', { link = 'NonText' })
end

if vim.tbl_isempty(api.nvim_get_hl(0, { name = 'BilayerVirtualTextHintBorder' })) then
    api.nvim_set_hl(0, 'BilayerVirtualTextHintBorder', { link = 'FloatBorder' })
end

if vim.tbl_isempty(api.nvim_get_hl(0, { name = 'BilayerVirtualTextHintKey' })) then
    api.nvim_set_hl(0, 'BilayerVirtualTextHintKey', { link = 'Special' })
end

-- gitsigns draws its current-line blame at the end of the line, where a
-- suggestion would run into it. The blame is switched off while a Bilayer
-- overlay needs the line, and switched back on once the last one is gone.
local blame = {
    ---@type table<string, true>
    owners = {},
    ---@type boolean?
    was_enabled = nil,
}

---The module that draws the blame, when gitsigns is installed and set up.
---@return table?
local function gitsigns_module()
    if package.loaded.gitsigns == nil then
        return nil
    end

    local ok, gitsigns = pcall(require, 'gitsigns')
    if ok and type(gitsigns) == 'table' and type(gitsigns.toggle_current_line_blame) == 'function' then
        return gitsigns
    end

    return nil
end

---Whether gitsigns has its current-line blame switched on.
---@return boolean
local function blame_enabled()
    local ok, module = pcall(require, 'gitsigns.config')
    if not ok or type(module) ~= 'table' or type(module.config) ~= 'table' then
        return false
    end
    return module.config.current_line_blame == true
end

---Whether gitsigns draws its blame on the cursor line right now.
---@return boolean
function M.gitsigns_blame_visible()
    local ns = api.nvim_create_namespace 'gitsigns_blame'
    local mark = api.nvim_buf_get_extmark_by_id(0, ns, 1, {})
    return mark[1] == api.nvim_win_get_cursor(0)[1] - 1
end

---Switch the current-line blame off while `owner` needs the line.
---@param owner string
function M.hide_current_line_blame(owner)
    if blame.owners[owner] then
        return
    end
    blame.owners[owner] = true

    local gitsigns = gitsigns_module()
    if not gitsigns or not blame_enabled() then
        return
    end

    blame.was_enabled = true
    pcall(gitsigns.toggle_current_line_blame, false)
end

---Switch the current-line blame back on once no owner needs it hidden.
---@param owner string
function M.show_current_line_blame(owner)
    if not blame.owners[owner] then
        return
    end
    blame.owners[owner] = nil

    if next(blame.owners) ~= nil or not blame.was_enabled then
        return
    end

    blame.was_enabled = nil
    local gitsigns = gitsigns_module()
    if gitsigns then
        pcall(gitsigns.toggle_current_line_blame, true)
    end
end

local internal = {
    augroup = M.augroup,
    ns_id = M.ns_id,
    extmark_id = 1,
    suffix_extmark_id = 2,

    timer = nil,
    context = {},
    throttle_until = 0,
    current_completion_timestamp = 0,
    last_request_key = nil,
    hold_until_key = nil,
    retry_count = 0,
    accepted_at = nil,
    streaming = false,
    candidates_pending = false,
    candidates_request_id = 0,
    ---@type 'inline' | 'after_blink' | 'float' | 'eol' | nil
    preview_mode = nil,
    -- Where the answer on screen or on its way was asked for.
    ---@type { bufnr: integer, row: integer }?
    request_position = nil,
    fim_focus = false,
    ---@type integer?
    fim_focus_bufnr = nil,
}

-- Whether the editor is taking insert input right now, which is the only time
-- a suggestion belongs on screen.
---@return boolean
function M.is_active()
    return vim.fn.mode():match '^[iR]' ~= nil
end

local function should_auto_trigger()
    return vim.b.bilayer_virtual_text_auto_trigger
end

---@param bufnr? integer
---@return bilayer.VirtualtextSuggestionContext
local function get_ctx(bufnr)
    bufnr = bufnr or api.nvim_get_current_buf()
    if bufnr == 0 then
        bufnr = api.nvim_get_current_buf()
    end
    local ctx = internal.context[bufnr]
    if not ctx then
        ctx = {}
        internal.context[bufnr] = ctx
    end
    return ctx
end

---Identify the buffer state a suggestion belongs to.
---@param bufnr integer
---@return string
local function position_key(bufnr)
    local row, col = unpack(api.nvim_win_get_cursor(0))
    return ('%d:%d:%d:%d'):format(bufnr, row, col, api.nvim_buf_get_changedtick(bufnr))
end

---@return string[]?
local function get_last_typed_text(ctx)
    ctx = ctx or get_ctx()
    local last_typed = nil
    local last_pos = ctx.last_pos
    if not last_pos then
        return { '' }
    end

    local current_pos = api.nvim_win_get_cursor(0)

    -- Convert 1-based line to 0-based for nvim_buf_get_text
    local start_row = last_pos[1] - 1
    local start_col = last_pos[2]
    local end_row = current_pos[1] - 1
    local end_col = current_pos[2]

    if start_row < end_row or (start_row == end_row and start_col <= end_col) then
        last_typed = api.nvim_buf_get_text(0, start_row, start_col, end_row, end_col, {})
    end

    return last_typed
end

---Read the buffer text that starts at the cursor and spans at most n_lines lines.
---@param n_lines integer
---@return string
local function get_text_after_cursor(n_lines)
    local cursor = api.nvim_win_get_cursor(0)
    local row = cursor[1] - 1
    local end_row = math.min(row + n_lines - 1, api.nvim_buf_line_count(0) - 1)

    return table.concat(api.nvim_buf_get_text(0, row, cursor[2], end_row, -1, {}), '\n')
end

---Filter a suggestion against the buffer text around the cursor as it is now.
---
---The backend filters completions against the text it read when it sent the
---request. The buffer can change while the request is in flight, so the same
---filter runs again here, and its result is what gets shown and inserted.
---@param text string?
---@return string?
function M.filter_at_cursor(text)
    if not text then
        return nil
    end

    local cursor = api.nvim_win_get_cursor(0)
    local row, col = cursor[1] - 1, cursor[2]
    local line = api.nvim_get_current_line()

    local n_lines = #vim.split(text, '\n', { plain = true }) + 1
    local before = api.nvim_buf_get_lines(0, math.max(row - n_lines, 0), row, false)
    local after = api.nvim_buf_get_lines(0, row + 1, row + 1 + n_lines, false)

    local lines_before = table.concat(before, '\n') .. '\n' .. string.sub(line, 1, col)
    local lines_after = string.sub(line, col + 1) .. '\n' .. table.concat(after, '\n')

    local filtered = utils.filter_text(text, { lines_before = lines_before, lines_after = lines_after })

    if filtered ~= text then
        utils.notify(
            string.format(
                'Bilayer: suggestion %q trimmed to %q, text after the cursor starts with %q',
                text,
                tostring(filtered),
                string.sub(lines_after, 1, 20)
            ),
            'debug',
            vim.log.levels.DEBUG
        )
    end

    if filtered == nil or vim.trim(filtered) == '' then
        return nil
    end

    return filtered
end

local MATCHING_OPENER = {
    [')'] = '(',
    [']'] = '[',
    ['}'] = '{',
}

local OPENERS = {
    ['('] = true,
    ['['] = true,
    ['{'] = true,
}

---Return the quote character that is still unclosed at the end of `text`, if any.
---@param text string
---@return string?
local function unclosed_quote(text)
    local quote = nil
    local i = 1
    local len = #text
    while i <= len do
        local ch = text:sub(i, i)
        if quote then
            if ch == '\\' then
                i = i + 1
            elseif ch == quote then
                quote = nil
            end
        elseif ch == '"' or ch == '`' then
            quote = ch
        elseif ch == "'" then
            local prev = i > 1 and text:sub(i - 1, i - 1) or ''
            local after = text:sub(i + 1)
            local is_apostrophe = prev:match '[%w_]' ~= nil
            local is_lifetime = (prev == '<' or prev == '&')
                and after:match '^[%a_][%w_]*' ~= nil
                and not after:match "^[%a_][%w_]*'"
            if not is_apostrophe and not is_lifetime then
                quote = ch
            end
        end
        i = i + 1
    end
    return quote
end

---Count how many leading bytes of `after_cursor` are already closed by
---`first_line` and should be replaced instead of pushed to the right.
---@param before_cursor string Text on the current line before the cursor.
---@param first_line string First line of the suggestion being previewed or inserted.
---@param after_cursor string Text on the current line starting at the cursor.
---@return integer
function M.compute_replace_len(before_cursor, first_line, after_cursor)
    if after_cursor == '' or first_line == '' then
        return 0
    end

    local in_quote = unclosed_quote(before_cursor)
    local quote_from_before = in_quote ~= nil
    local stack = {}
    local ai = 1
    local alen = #after_cursor
    local matched_closing = false
    local best_len = 0

    local function next_after_index(idx)
        local j = idx
        while j <= alen and (after_cursor:sub(j, j) == ' ' or after_cursor:sub(j, j) == '\t') do
            j = j + 1
        end
        return j
    end

    local i = 1
    local flen = #first_line
    while i <= flen and ai <= alen do
        local ch = first_line:sub(i, i)
        if in_quote then
            if ch == '\\' then
                i = i + 1
            elseif ch == in_quote then
                local was_from_before = quote_from_before
                in_quote = nil
                quote_from_before = false
                if was_from_before then
                    local j = next_after_index(ai)
                    if j <= alen and after_cursor:sub(j, j) == ch then
                        ai = j + 1
                        matched_closing = true
                        best_len = ai - 1
                    end
                end
            end
        elseif ch == '"' or ch == "'" or ch == '`' then
            local prev = i > 1 and first_line:sub(i - 1, i - 1) or ''
            local after_q = first_line:sub(i + 1)
            local skip_single = ch == "'"
                and (
                    prev:match '[%w_]' ~= nil
                    or (
                        (prev == '<' or prev == '&')
                        and after_q:match '^[%a_][%w_]*' ~= nil
                        and not after_q:match "^[%a_][%w_]*'"
                    )
                )
            if not skip_single then
                in_quote = ch
                quote_from_before = false
            end
        elseif OPENERS[ch] then
            local j = next_after_index(ai)
            if matched_closing and #stack == 0 and j <= alen and after_cursor:sub(j, j) == ch then
                ai = j + 1
                local rem = after_cursor:sub(ai)
                if rem:match '^%s*$' or rem:match '^[%)%]%};:,]' then
                    best_len = ai - 1
                end
                local k = next_after_index(ai)
                local closer = ch == '{' and '}' or (ch == '(' and ')' or ']')
                if not (k <= alen and after_cursor:sub(k, k) == closer) then
                    stack[#stack + 1] = ch
                end
            else
                stack[#stack + 1] = ch
            end
        elseif MATCHING_OPENER[ch] then
            if #stack > 0 and stack[#stack] == MATCHING_OPENER[ch] then
                stack[#stack] = nil
            elseif #stack == 0 then
                local j = next_after_index(ai)
                if j <= alen and after_cursor:sub(j, j) == ch then
                    ai = j + 1
                    matched_closing = true
                    best_len = ai - 1
                end
            end
        elseif #stack == 0 and (ch == ';' or ch == ':' or ch == ',') then
            local j = next_after_index(ai)
            if j <= alen and after_cursor:sub(j, j) == ch then
                local next_ai = j + 1
                local rem = after_cursor:sub(next_ai)
                if matched_closing then
                    ai = next_ai
                    if rem:match '^%s*$' or rem:match '^[%)%]%};:,]' or ch == ';' or ch == ':' then
                        best_len = ai - 1
                    end
                elseif (ch == ';' or ch == ':') and rem:match '^%s*$' then
                    ai = next_ai
                    best_len = ai - 1
                end
            end
        end
        i = i + 1
    end

    return best_len
end

---Whether a suggestion says anything the buffer does not already have.
---
---A suggestion is hidden when it is blank, when it repeats the text that
---already follows the cursor, or when it repeats what the user typed since the
---suggestion was shown.
---@param suggestion string Text the model proposes to insert at the cursor.
---@param text_after string Text that already follows the cursor.
---@param typed_text string Text typed since the suggestion was shown.
---@return boolean
function M.should_display(suggestion, text_after, typed_text)
    if vim.trim(suggestion) == '' then
        return false
    end

    -- Compare the suggestion against the text after the cursor line by line,
    -- ignoring trailing whitespace so that invisible differences do not count.
    local suggestion_lines = vim.split(suggestion, '\n', { plain = true })
    local after_lines = vim.split(text_after, '\n', { plain = true })

    local already_there = #after_lines >= #suggestion_lines
    if already_there then
        for i, line in ipairs(suggestion_lines) do
            if line:gsub('%s+$', '') ~= after_lines[i]:gsub('%s+$', '') then
                already_there = false
                break
            end
        end
    end

    if already_there then
        return false
    end

    if typed_text ~= '' and vim.trim(typed_text) == vim.trim(suggestion) then
        return false
    end

    return true
end

---@class bilayer.VirtualtextSuggestionContext
---@field suggestions? string[]
---@field choice? integer
---@field shown_choices? table<string, true>
---@field seen? table<string, true> Every answer already shown at this spot.
---@field last_pos integer[]
---@field dismissed? { text: string, key: string }
---@field panel_open? boolean
---@field want_next? boolean
---@field candidates_notice_at? string Position where the user was last told there is nothing more to ask for.

---@param ctx bilayer.VirtualtextSuggestionContext
local function reset_ctx(ctx)
    ctx.suggestions = nil
    ctx.choice = nil
    ctx.shown_choices = nil
    ctx.seen = nil
    ctx.last_pos = nil
    ctx.panel_open = nil
    ctx.want_next = nil
    ctx.candidates_notice_at = nil
end

local function stop_timer()
    if internal.timer and not internal.timer:is_closing() then
        internal.timer:stop()
        internal.timer:close()
        internal.timer = nil
    end
end

local function set_list_keymaps()
    if utils.completion_menu_visible() then
        return
    end
    for key, action in pairs { ['<C-n>'] = 'next', ['<C-p>'] = 'prev' } do
        vim.keymap.set('i', key, function()
            require('bilayer.virtualtext').action[action]()
        end, { buffer = true, desc = '[bilayer.virtualtext] switch answer' })
    end
end

local function clear_list_keymaps()
    if internal.fim_focus then
        return
    end
    for _, key in ipairs { '<C-n>', '<C-p>' } do
        pcall(vim.keymap.del, 'i', key, { buffer = true })
    end
end

local function emit_focus_changed()
    pcall(api.nvim_exec_autocmds, 'User', {
        pattern = 'BilayerFocusChanged',
        modeline = false,
    })
end

local function clear_fim_focus()
    if not internal.fim_focus and not internal.fim_focus_bufnr then
        return
    end
    local bufnr = internal.fim_focus_bufnr
    internal.fim_focus = false
    internal.fim_focus_bufnr = nil
    if bufnr and api.nvim_buf_is_valid(bufnr) then
        for _, key in ipairs { '<C-n>', '<C-p>' } do
            pcall(vim.keymap.del, 'i', key, { buffer = bufnr })
        end
    end
    emit_focus_changed()
end

---@param direction 'next' | 'prev'
local function focus_step(direction)
    local ctx = get_ctx()
    local has_fim = action.is_visible() or (ctx.suggestions ~= nil and #ctx.suggestions > 0)
    if has_fim then
        action[direction]()
        return
    end
    local ne_cfg = require('bilayer').config.next_edit
    if ne_cfg and ne_cfg.enable then
        local next_edit = require 'bilayer.next_edit'
        if next_edit.action.is_visible() then
            if direction == 'next' then
                next_edit.action.next_hunk()
            else
                next_edit.action.prev_hunk()
            end
            return
        end
    end
    action[direction]()
end

---@param enabled boolean
local function set_fim_focus(enabled)
    if not enabled then
        clear_fim_focus()
        return
    end
    local ok, blink = pcall(require, 'blink.cmp')
    if ok and type(blink.hide) == 'function' then
        pcall(blink.hide)
    end
    local bufnr = api.nvim_get_current_buf()
    if
        internal.fim_focus_bufnr
        and internal.fim_focus_bufnr ~= bufnr
        and api.nvim_buf_is_valid(internal.fim_focus_bufnr)
    then
        for _, key in ipairs { '<C-n>', '<C-p>' } do
            pcall(vim.keymap.del, 'i', key, { buffer = internal.fim_focus_bufnr })
        end
    end
    internal.fim_focus = true
    internal.fim_focus_bufnr = bufnr
    for key, dir in pairs { ['<C-n>'] = 'next', ['<C-p>'] = 'prev' } do
        vim.keymap.set('i', key, function()
            focus_step(dir)
        end, { buffer = bufnr, silent = true, desc = '[bilayer.virtualtext] FIM focus ' .. dir })
    end
    emit_focus_changed()
end

local function hide_candidates()
    candidates.hide()
    clear_list_keymaps()
end

-- The small box that names the keys for the suggestion on screen.
local hint = {
    ---@type integer?
    bufnr = nil,
    ---@type integer?
    winid = nil,
    ---@type string?
    drawn = nil,
}

---The keys that take or dismiss a suggestion, written as one line.
---@return string?
local function accept_hint_text()
    local keymap = require('bilayer').config.virtualtext.keymap

    local parts = {}
    for _, entry in ipairs {
        { keymap.accept, 'accept' },
        { keymap.accept_word, 'word' },
        { keymap.accept_line, 'line' },
        { keymap.dismiss, 'dismiss' },
    } do
        if entry[1] then
            table.insert(parts, ('%s %s'):format(entry[1], entry[2]))
        end
    end

    if #parts == 0 then
        return nil
    end

    return ' ' .. table.concat(parts, '   ')
end

---Build compact styled chunks for the inline accept hint, dropping lower-priority
---keys so the hint stays within `avail_cols` without clipping off-screen.
---@param avail_cols integer Remaining display columns on the line.
---@return { [1]: string, [2]: string }[]?
local function accept_hint_inline_chunks(avail_cols)
    local keymap = require('bilayer').config.virtualtext.keymap
    local entries = {}
    for _, entry in ipairs {
        { keymap.accept, 'accept' },
        { keymap.accept_word, 'word' },
        { keymap.accept_line, 'line' },
        { keymap.dismiss, 'dismiss' },
    } do
        if entry[1] then
            entries[#entries + 1] = entry
        end
    end
    if #entries == 0 then
        return nil
    end

    local chunks = {}
    local used = 2 -- leading separator space
    for i, entry in ipairs(entries) do
        local key, label = entry[1], entry[2]
        local sep = i == 1 and '  ' or ' · '
        local piece_w = vim.fn.strdisplaywidth(sep) + vim.fn.strdisplaywidth(key) + 1 + #label
        if i > 1 and avail_cols > 0 and used + piece_w > avail_cols then
            break
        end
        chunks[#chunks + 1] = { sep, 'BilayerVirtualTextHint' }
        chunks[#chunks + 1] = { key, 'BilayerVirtualTextHintKey' }
        chunks[#chunks + 1] = { ' ' .. label, 'BilayerVirtualTextHint' }
        used = used + piece_w
    end
    return #chunks > 0 and chunks or nil
end

function M.hide_accept_hint()
    if hint.winid and api.nvim_win_is_valid(hint.winid) then
        api.nvim_win_close(hint.winid, true)
    end

    hint.winid = nil
    hint.drawn = nil
end

---Whether a repair preview is already naming its keys on screen.
---
---The interweave module is only loaded when interweave is in use, and without it no
---preview can be on screen.
---@return boolean
local function repair_keys_shown()
    local preview = package.loaded['bilayer.interweave.preview']
    if type(preview) ~= 'table' or type(preview.key_box_visible) ~= 'function' then
        return false
    end

    return preview.key_box_visible() == true
end

---Draw the keys for the suggestion in a small box under it.
---
---The list of answers names the same keys in its footer, so the box is left
---out while the list is open. A repair preview names its own keys, so the box
---stands down while one is on screen.
---@param lines integer How many screen lines the suggestion takes.
local function update_accept_hint(lines)
    local config = require('bilayer').config
    local options = config.virtualtext.accept_hint

    if
        not options
        or not options.enable
        or options.style == 'inline'
        or candidates.is_open()
        or repair_keys_shown()
    then
        M.hide_accept_hint()
        return
    end

    local text = accept_hint_text()
    if not text then
        M.hide_accept_hint()
        return
    end

    local border = options.border or 'none'
    local has_border = border ~= 'none' and border ~= ''
    local b_rows = has_border and 2 or 0
    local b_cols = has_border and 2 or 0
    local width = math.min(vim.fn.strdisplaywidth(text) + 1, math.max(12, vim.o.columns - 4 - b_cols))

    local winline = vim.fn.winline()
    local room_below = api.nvim_win_get_height(0) - winline
    local room_above = api.nvim_win_get_position(0)[1] + winline - 1
    local bounds = candidates.obstacle_bounds(hint.winid, width + b_cols)
    local row, anchor = candidates.place_around(bounds, lines, 1 + b_rows, room_below, room_above)

    if not row or not anchor then
        M.hide_accept_hint()
        return
    end

    -- When a completion menu is open and the box would sit above the cursor
    -- alongside an already-occupied region, stand down instead of risking overlap.
    if anchor == 'SW' and bounds.menu_above and utils.completion_menu_visible() then
        M.hide_accept_hint()
        return
    end

    local signature = ('%s|%d|%d|%s|%s'):format(text, row, bounds.clamped_col, anchor, tostring(border))

    if hint.drawn == signature and hint.winid and api.nvim_win_is_valid(hint.winid) then
        return
    end

    local bufnr = hint.bufnr
    if not bufnr or not api.nvim_buf_is_valid(bufnr) then
        bufnr = api.nvim_create_buf(false, true)
        vim.bo[bufnr].bufhidden = 'hide'
        hint.bufnr = bufnr
    end

    vim.bo[bufnr].modifiable = true
    api.nvim_buf_set_lines(bufnr, 0, -1, false, { text })
    vim.bo[bufnr].modifiable = false

    api.nvim_buf_clear_namespace(bufnr, internal.ns_id, 0, -1)
    local init = 1
    while true do
        local s, e = text:find('<[^%s>]+>', init)
        if not s then
            break
        end
        api.nvim_buf_set_extmark(bufnr, internal.ns_id, 0, s - 1, {
            end_row = 0,
            end_col = e,
            hl_group = 'BilayerVirtualTextHintKey',
            priority = 120,
        })
        init = e + 1
    end

    local win_config = {
        relative = 'cursor',
        row = row,
        col = bounds.clamped_col,
        width = width,
        height = 1,
        anchor = anchor,
        style = 'minimal',
        border = border,
        focusable = false,
        noautocmd = true,
        zindex = 45,
    }

    local winid = hint.winid
    if winid and api.nvim_win_is_valid(winid) then
        api.nvim_win_set_config(winid, win_config)
    else
        hint.winid = api.nvim_open_win(bufnr, false, win_config)
        winid = hint.winid
    end

    local blend = options.blend
    if blend == nil then
        blend = 0
    end
    vim.wo[winid].winblend = blend
    vim.wo[winid].winhl = 'Normal:BilayerVirtualTextHint,FloatBorder:BilayerVirtualTextHintBorder'

    hint.drawn = signature
end

local function clear_preview()
    -- A batch still on its way belongs to the suggestion that is going away.
    internal.candidates_request_id = internal.candidates_request_id + 1
    internal.candidates_pending = false
    internal.preview_mode = nil

    api.nvim_buf_del_extmark(0, internal.ns_id, internal.extmark_id)
    api.nvim_buf_del_extmark(0, internal.ns_id, internal.suffix_extmark_id)
    preview_float.hide()
    require('bilayer.stats').on_preview_state(false)
    M.show_current_line_blame 'suggestion'
    hide_candidates()
    M.hide_accept_hint()
end

---Build compact end-of-line pill chunks when inline virtual text is occupied.
---@param suggestion string
---@param annot string
---@param keymap table
---@param avail_cols integer
---@return { [1]: string, [2]: string }[]?
local function build_eol_pill_chunks(suggestion, annot, keymap, avail_cols)
    local raw_lines = vim.split(suggestion, '\n', { plain = true })
    if #raw_lines > 1 and raw_lines[#raw_lines] == '' then
        table.remove(raw_lines)
    end
    local leading_nl = #raw_lines > 1 and raw_lines[1] == ''
    if leading_nl then
        table.remove(raw_lines, 1)
    end
    local head = ''
    for _, line in ipairs(raw_lines) do
        local t = vim.trim(line)
        if t ~= '' then
            head = t
            break
        end
    end
    if head == '' then
        return nil
    end
    if leading_nl then
        head = '↵ ' .. head
    end

    local extra = math.max(0, #raw_lines - 1)
    local extra_str = extra > 0 and (' (+%dL)'):format(extra) or ''
    local annot_str = annot ~= '' and (' ' .. annot) or ''
    local keys = {}
    if keymap.accept then
        keys[#keys + 1] = keymap.accept
    end
    if keymap.accept_word then
        keys[#keys + 1] = keymap.accept_word
    end
    local key_str = #keys > 0 and ('  ' .. table.concat(keys, ' · ')) or ''

    local prefix = '  ✦ ▸ '
    local fixed_w = vim.fn.strdisplaywidth(prefix .. extra_str .. annot_str .. key_str)
    local max_head = avail_cols > 0 and math.max(8, avail_cols - fixed_w) or 48
    max_head = math.min(max_head, 48)
    if vim.fn.strdisplaywidth(head) > max_head then
        local parts, w = {}, 0
        for _, ch in ipairs(vim.fn.split(head, '\\zs')) do
            local cw = vim.fn.strdisplaywidth(ch)
            if w + cw > max_head - 1 then
                break
            end
            w = w + cw
            parts[#parts + 1] = ch
        end
        head = table.concat(parts) .. '…'
    end

    local chunks = {
        { prefix, 'BilayerVirtualTextHintKey' },
        { head, 'BilayerVirtualText' },
    }
    if extra_str ~= '' then
        chunks[#chunks + 1] = { extra_str, 'BilayerVirtualTextHint' }
    end
    if annot_str ~= '' then
        chunks[#chunks + 1] = { annot_str, 'BilayerVirtualTextHint' }
    end
    if key_str ~= '' then
        chunks[#chunks + 1] = { key_str, 'BilayerVirtualTextHintKey' }
    end
    return chunks
end

-- Stop the request the plugin is waiting for. Nothing it still delivers can
-- be used, and the process behind it is killed.
local function abort_stream()
    internal.streaming = false
    internal.current_completion_timestamp = 0
    internal.candidates_pending = false
    internal.request_position = nil

    -- A batch still on its way belongs to the answer that is going away.
    internal.candidates_request_id = internal.candidates_request_id + 1

    common.terminate_all_jobs()
end

---@param ctx? bilayer.VirtualtextSuggestionContext
local function get_current_suggestion(ctx)
    ctx = ctx or get_ctx()

    ---@type string?
    local suggestion = nil

    pcall(function()
        if M.is_active() and ctx.suggestions and #ctx.suggestions > 0 then
            suggestion = ctx.suggestions[ctx.choice]
        end
    end)

    if not suggestion then
        return nil
    end

    -- Text still arriving is shown as it is: the filter compares it against
    -- the buffer, and half a line would be cut differently at every step.
    if not internal.streaming then
        suggestion = M.filter_at_cursor(suggestion)
        if not suggestion then
            return nil
        end
    end

    local max_lines = require('bilayer').config.virtualtext.trigger.max_lines
    if max_lines and max_lines > 0 then
        local lines = vim.split(suggestion, '\n', { plain = true })
        if #lines > max_lines then
            suggestion = table.concat(vim.list_slice(lines, 1, max_lines), '\n')
        end
    end

    return suggestion
end

---Whether the line the cursor is on has an error or a warning, which is what
---the repair command takes.
---@return boolean
local function repair_wanted()
    local repair = require('bilayer').config.interweave.repair

    if not repair or not repair.enable or not repair.key_hint or type(repair.keymap) ~= 'string' then
        return false
    end

    local row = api.nvim_win_get_cursor(0)[1] - 1
    local diagnostics = vim.diagnostic.get(api.nvim_get_current_buf(), {
        severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
    })

    for _, diagnostic in ipairs(diagnostics) do
        if diagnostic.lnum <= row and row <= (diagnostic.end_lnum or diagnostic.lnum) then
            return true
        end
    end

    return false
end

---@param ctx? bilayer.VirtualtextSuggestionContext
local function update_preview(ctx)
    ctx = ctx or get_ctx()

    local suggestion = get_current_suggestion(ctx)
    local display_lines = suggestion and vim.split(suggestion, '\n', { plain = true }) or {}

    -- A line break at the end says that a line is starting, not that an empty
    -- one is there. Showing it would put a blank line under the suggestion
    -- until that line arrives.
    if #display_lines > 1 and display_lines[#display_lines] == '' then
        table.remove(display_lines)
    end

    api.nvim_buf_del_extmark(0, internal.ns_id, internal.extmark_id)
    api.nvim_buf_del_extmark(0, internal.ns_id, internal.suffix_extmark_id)

    local config = require('bilayer').config
    local show_on_completion_menu = config.virtualtext.show_on_completion_menu
    local menu_visible = utils.completion_menu_visible()
    local blink_ghost = utils.blink_ghost_text_visible()

    if not suggestion or #display_lines == 0 or (not show_on_completion_menu and menu_visible) then
        internal.preview_mode = nil
        preview_float.hide()
        require('bilayer.stats').on_preview_state(false)
        M.show_current_line_blame 'suggestion'
        hide_candidates()
        M.hide_accept_hint()
        return
    end

    local typed = get_last_typed_text(ctx)
    local typed_text = typed and table.concat(typed, '\n') or ''

    if not M.should_display(suggestion, get_text_after_cursor(#display_lines), typed_text) then
        internal.preview_mode = nil
        preview_float.hide()
        require('bilayer.stats').on_preview_state(false)
        M.show_current_line_blame 'suggestion'
        hide_candidates()
        M.hide_accept_hint()
        return
    end

    -- This exact suggestion was dismissed here, and nothing has changed since.
    local dismissed = ctx.dismissed
    if dismissed and dismissed.text == suggestion and dismissed.key == position_key(api.nvim_get_current_buf()) then
        internal.preview_mode = nil
        preview_float.hide()
        require('bilayer.stats').on_preview_state(false)
        M.show_current_line_blame 'suggestion'
        hide_candidates()
        M.hide_accept_hint()
        return
    end

    local shown = candidates.is_open()

    local annot = ''

    if ctx.suggestions and #ctx.suggestions > 1 and not shown then
        annot = '(' .. ctx.choice .. '/' .. #ctx.suggestions .. ')'
    end

    local cursor_col = vim.fn.col '.'
    local cursor_line = vim.fn.line '.'

    local fb = config.virtualtext.fallback_preview or {}
    local fb_style = fb.style or 'after_blink'
    local fb_trigger = fb.trigger or 'auto'
    if fb_style == 'takeover' and blink_ghost then
        if utils.clear_blink_ghost_text() then
            blink_ghost = false
        end
    end
    local menu_below = menu_visible and candidates.obstacle_bounds(hint.winid, 1).menu_below
    local leading_nl_blocked = menu_below and #display_lines > 1 and display_lines[1] == ''
    local multiline_menu = fb_trigger == 'menu' and menu_below and #display_lines > 1
    local needs_fallback = blink_ghost or (fb_trigger ~= 'ghost' and leading_nl_blocked) or multiline_menu

    if needs_fallback then
        if fb_style == 'none' then
            internal.preview_mode = nil
            preview_float.hide()
            require('bilayer.stats').on_preview_state(false)
            M.show_current_line_blame 'suggestion'
            hide_candidates()
            M.hide_accept_hint()
            return
        end

        M.hide_accept_hint()

        if fb_style == 'after_blink' then
            preview_float.hide()
            local blink_info = blink_ghost and utils.blink_ghost_text_info(api.nvim_get_current_buf()) or nil
            local blink_text = blink_info and blink_info.text or ''
            local anchor_col = (blink_info and blink_info.row == cursor_line - 1 and blink_info.col) or (cursor_col - 1)
            local sep = type(fb.separator) == 'string' and fb.separator or '  │ ✦ '
            local chunks = {}
            local meta_suffix = {}

            if display_lines[1] == '' then
                local first_line = ''
                local first_idx = #display_lines
                for i = 2, #display_lines do
                    if display_lines[i] ~= '' then
                        first_line = display_lines[i]
                        first_idx = i
                        break
                    end
                end
                if sep ~= '' then
                    table.insert(chunks, { sep, 'BilayerVirtualTextHint' })
                end
                table.insert(chunks, { '↵ ' .. vim.trim(first_line), 'BilayerVirtualText' })
                local extra = #display_lines - first_idx
                if extra > 0 then
                    table.insert(meta_suffix, {
                        (' (+%d %s)'):format(extra, extra == 1 and 'line' or 'lines'),
                        'BilayerVirtualTextHint',
                    })
                end
            elseif blink_text ~= '' and display_lines[1]:sub(1, #blink_text) == blink_text then
                local tail = display_lines[1]:sub(#blink_text + 1)
                if tail ~= '' then
                    table.insert(chunks, { tail, 'BilayerVirtualText' })
                    if #display_lines > 1 then
                        local extra = #display_lines - 1
                        table.insert(meta_suffix, {
                            (' (+%d %s)'):format(extra, extra == 1 and 'line' or 'lines'),
                            'BilayerVirtualTextHint',
                        })
                    end
                elseif #display_lines > 1 then
                    local next_line = ''
                    local next_idx = #display_lines
                    for i = 2, #display_lines do
                        if display_lines[i] ~= '' then
                            next_line = display_lines[i]
                            next_idx = i
                            break
                        end
                    end
                    if sep ~= '' then
                        table.insert(chunks, { sep, 'BilayerVirtualTextHint' })
                    end
                    table.insert(chunks, { '↵ ' .. vim.trim(next_line), 'BilayerVirtualText' })
                    local extra = #display_lines - next_idx
                    if extra > 0 then
                        table.insert(meta_suffix, {
                            (' (+%d %s)'):format(extra, extra == 1 and 'line' or 'lines'),
                            'BilayerVirtualTextHint',
                        })
                    end
                else
                    table.insert(chunks, { sep ~= '' and sep or ' ', 'BilayerVirtualTextHint' })
                end
            else
                if sep ~= '' then
                    table.insert(chunks, { sep, 'BilayerVirtualTextHint' })
                end
                table.insert(chunks, { display_lines[1], 'BilayerVirtualText' })
                if #display_lines > 1 then
                    local extra = #display_lines - 1
                    table.insert(meta_suffix, {
                        (' (+%d %s)'):format(extra, extra == 1 and 'line' or 'lines'),
                        'BilayerVirtualTextHint',
                    })
                end
            end

            if #annot > 0 then
                table.insert(meta_suffix, { ' ' .. annot, 'BilayerVirtualTextHint' })
            end

            local after_cursor = api.nvim_get_current_line():sub(cursor_col)
            if after_cursor ~= '' and #meta_suffix > 0 then
                api.nvim_buf_set_extmark(0, internal.ns_id, cursor_line - 1, 0, {
                    id = internal.suffix_extmark_id,
                    virt_text = meta_suffix,
                    virt_text_pos = 'eol',
                    hl_mode = 'combine',
                })
            elseif #meta_suffix > 0 then
                vim.list_extend(chunks, meta_suffix)
            end

            api.nvim_buf_set_extmark(0, internal.ns_id, cursor_line - 1, anchor_col, {
                id = internal.extmark_id,
                virt_text = chunks,
                virt_text_pos = 'inline',
                priority = 8000,
                hl_mode = 'replace',
            })
            internal.preview_mode = 'after_blink'

            if M.gitsigns_blame_visible() then
                M.hide_current_line_blame 'suggestion'
            end

            local is_new = not ctx.shown_choices[suggestion]
            if is_new then
                ctx.shown_choices[suggestion] = true
            end
            require('bilayer.stats').on_preview_state(true, is_new)
            ctx.last_pos = api.nvim_win_get_cursor(0)
            M.update_candidates(ctx, 1)
            return
        end

        local used_float = false
        if fb_style == 'float' and not shown then
            used_float = preview_float.show {
                text = suggestion,
                annot = annot,
                max_lines = fb.max_lines,
                max_width = fb.max_width,
                border = fb.border,
                blend = fb.blend,
                keymap = config.virtualtext.keymap,
                exclude = hint.winid,
            }
        else
            preview_float.hide()
        end

        if used_float then
            internal.preview_mode = 'float'
        else
            local textoff = vim.fn.getwininfo(api.nvim_get_current_win())[1]
            local gutter = textoff and textoff.textoff or 0
            local line_w = vim.fn.strdisplaywidth(api.nvim_get_current_line())
            local avail_cols = math.max(16, api.nvim_win_get_width(0) - gutter - line_w - 1)
            local pill = build_eol_pill_chunks(suggestion, annot, config.virtualtext.keymap, avail_cols)
            if not pill then
                internal.preview_mode = nil
                require('bilayer.stats').on_preview_state(false)
                return
            end
            api.nvim_buf_set_extmark(0, internal.ns_id, cursor_line - 1, 0, {
                id = internal.suffix_extmark_id,
                virt_text = pill,
                virt_text_pos = 'eol',
                hl_mode = 'combine',
            })
            internal.preview_mode = 'eol'
        end

        if M.gitsigns_blame_visible() then
            M.hide_current_line_blame 'suggestion'
        end

        local is_new = not ctx.shown_choices[suggestion]
        if is_new then
            ctx.shown_choices[suggestion] = true
        end
        require('bilayer.stats').on_preview_state(true, is_new)
        ctx.last_pos = api.nvim_win_get_cursor(0)
        M.update_candidates(ctx, 1)
        return
    end

    preview_float.hide()
    internal.preview_mode = 'inline'

    -- When coexisting with a below-cursor completion menu (blink.cmp / nvim-cmp / pum),
    -- collapse multi-line virt_lines so they never collide with the menu dropdown.
    local hidden_extra_lines = 0
    if menu_below and #display_lines > 1 then
        hidden_extra_lines = #display_lines - 1
        display_lines = { display_lines[1] }
    end

    local suffix = {}
    if hidden_extra_lines > 0 then
        table.insert(suffix, {
            (' (+%d %s)'):format(hidden_extra_lines, hidden_extra_lines == 1 and 'line' or 'lines'),
            'BilayerVirtualTextHint',
        })
    end
    if #annot > 0 then
        table.insert(suffix, { ' ' .. annot, 'BilayerVirtualTextHint' })
    end

    -- The line has a problem the repair command would take: say which key
    -- reaches it while the cursor is still where the problem is. A key that
    -- starts with a character people type is bound in normal mode only, so it
    -- is named together with the Escape that gets there.
    local repair_keymap = config.interweave.repair.keymap
    if repair_wanted() and type(repair_keymap) == 'string' then
        local key_text = utils.starts_with_typed_char(repair_keymap) and ('Esc %s'):format(repair_keymap)
            or repair_keymap
        table.insert(suffix, { ('  %s to fix'):format(key_text), 'BilayerVirtualTextHint' })
    end

    local current_line = api.nvim_get_current_line()
    local before_cursor = current_line:sub(1, cursor_col - 1)
    local after_cursor = current_line:sub(cursor_col)
    local replace_len = M.compute_replace_len(before_cursor, display_lines[1], after_cursor)
    local kept_after = after_cursor:sub(replace_len + 1)

    local first_virt = display_lines[1]
    if replace_len > 0 and #display_lines > 1 then
        local pad = vim.fn.strdisplaywidth(after_cursor) - vim.fn.strdisplaywidth(first_virt)
        if pad > 0 then
            first_virt = first_virt .. string.rep(' ', pad)
        end
    end

    local extmark = {
        id = internal.extmark_id,
        virt_text = { { first_virt, 'BilayerVirtualText' } },
        virt_text_pos = replace_len > 0 and 'overlay' or 'inline',
    }
    if replace_len > 0 and #display_lines == 1 and kept_after ~= '' then
        table.insert(extmark.virt_text, { kept_after, 'Normal' })
    end

    local cursor_width = vim.fn.strdisplaywidth(before_cursor)
    local before_has_code = before_cursor:find '%S' ~= nil
    local tabstop = math.max(vim.bo.tabstop or 4, 1)
    local last_line_width = cursor_width + vim.fn.strdisplaywidth(display_lines[1]) + vim.fn.strdisplaywidth(kept_after)

    if #display_lines > 1 then
        extmark.virt_lines = {}
        for i = 2, #display_lines do
            local line = display_lines[i]
            local leading = line:match '^[ \t]*' or ''
            -- Continuation lines start at column 0 in the buffer when accepted,
            -- so keep their real indentation whenever the cursor follows code or
            -- the suggestion begins on a new line. Only pad unindented lines on
            -- a whitespace-only indented line where line 1 starts at the cursor.
            local padding = 0
            if not before_has_code and display_lines[1] ~= '' then
                padding = math.max(cursor_width - vim.fn.strdisplaywidth(leading), 0)
            end
            local rendered = string.rep(' ', padding) .. line:gsub('\t', string.rep(' ', tabstop))
            extmark.virt_lines[i - 1] = { { rendered, 'BilayerVirtualText' } }
            if i == #display_lines then
                if replace_len > 0 and kept_after ~= '' then
                    table.insert(extmark.virt_lines[i - 1], { kept_after, 'Normal' })
                    last_line_width = vim.fn.strdisplaywidth(rendered) + vim.fn.strdisplaywidth(kept_after)
                else
                    last_line_width = vim.fn.strdisplaywidth(rendered)
                end
            end
        end
    end

    local accept_hint_cfg = config.virtualtext.accept_hint
    if
        accept_hint_cfg
        and accept_hint_cfg.enable
        and accept_hint_cfg.style == 'inline'
        and not shown
        and not repair_keys_shown()
    then
        local textoff = vim.fn.getwininfo(api.nvim_get_current_win())[1]
        local gutter = textoff and textoff.textoff or 0
        local avail_cols = math.max(0, api.nvim_win_get_width(0) - gutter - last_line_width - 1)
        local inline_chunks = accept_hint_inline_chunks(avail_cols)
        if inline_chunks then
            vim.list_extend(suffix, inline_chunks)
        end
    end

    local suffix_on_eol = #display_lines == 1 and #suffix > 0 and replace_len == 0 and after_cursor ~= ''
    if #display_lines > 1 then
        vim.list_extend(extmark.virt_lines[#display_lines - 1], suffix)
    elseif not suffix_on_eol then
        vim.list_extend(extmark.virt_text, suffix)
    end

    extmark.hl_mode = 'replace'

    api.nvim_buf_set_extmark(0, internal.ns_id, cursor_line - 1, cursor_col - 1, extmark)
    if suffix_on_eol then
        api.nvim_buf_set_extmark(0, internal.ns_id, cursor_line - 1, 0, {
            id = internal.suffix_extmark_id,
            virt_text = suffix,
            virt_text_pos = 'eol',
            hl_mode = 'combine',
        })
    end

    -- gitsigns draws its blame at the end of this line, where it would run
    -- into the suggestion.
    if M.gitsigns_blame_visible() then
        M.hide_current_line_blame 'suggestion'
    end

    local is_new = not ctx.shown_choices[suggestion]
    if is_new then
        ctx.shown_choices[suggestion] = true
    end
    require('bilayer.stats').on_preview_state(true, is_new)

    ctx.last_pos = api.nvim_win_get_cursor(0)

    M.update_candidates(ctx, #display_lines)
    update_accept_hint(#display_lines)
end

---@param ctx? bilayer.VirtualtextSuggestionContext
local function cleanup(ctx)
    ctx = ctx or get_ctx()
    stop_timer()

    -- The suggestion is going away for good, so the request behind it is
    -- stopped and its late answers are ignored.
    abort_stream()

    reset_ctx(ctx)
    clear_preview()
end

---Draw the list of the other answers at the cursor.
---
---One answer on its own is not a choice, so the list is only drawn once there
---is more than one, or once the keys that switch answers were used.
---@param ctx bilayer.VirtualtextSuggestionContext
---@param lines integer How many screen lines the suggestion takes.
function M.update_candidates(ctx, lines)
    local config = require('bilayer').config
    local options = config.virtualtext.candidates

    if not options or not options.enable or not ctx.suggestions then
        hide_candidates()
        return
    end

    if #ctx.suggestions <= 1 and not ctx.panel_open then
        hide_candidates()
        return
    end

    candidates.show {
        items = ctx.suggestions,
        selected = ctx.choice or 1,
        more = internal.candidates_pending and 1 or 0,
        below = lines,
        max_width = options.max_width,
        border = options.border,
        blend = options.blend,
        keys = options.keys and config.virtualtext.keymap or nil,
        exclude = hint.winid,
    }

    set_list_keymaps()
end

local advance

---Ask the model for the other answers it can give at the cursor.
---
---With `fresh`, every answer on screen has been seen. The answers asked for
---then replace them, so that the keys that switch answers keep offering
---something new instead of going round in a circle.
---@param fresh? boolean
local function request_candidates(fresh)
    local config = require('bilayer').config
    local options = config.virtualtext.candidates

    if not options or not options.enable then
        return
    end

    local ctx = get_ctx()

    -- Starting a request stops the one before it, and what is being read now is
    -- the answer the list is growing from.
    if internal.streaming or internal.candidates_pending then
        return
    end

    if not M.is_active() or not ctx.suggestions or (not fresh and #ctx.suggestions >= options.max) then
        return
    end

    local bufnr = api.nvim_get_current_buf()
    local row, col = unpack(api.nvim_win_get_cursor(0))
    internal.request_position = { bufnr = bufnr, row = row }

    local backend = routes.backend_for(config, 'completion', 'completion')
    local provider = backend and require('bilayer.backends.' .. backend) or nil
    if not provider then
        return
    end

    -- A backend that leaves this out is asked as before. One that can only
    -- answer with a single suggestion per request sets it to false.
    if provider.returns_multiple == false then
        ctx.want_next = nil
        local key = position_key(bufnr)
        if ctx.candidates_notice_at ~= key then
            ctx.candidates_notice_at = key
            utils.notify('Bilayer: this provider returns one answer at a time', 'warn', vim.log.levels.INFO)
        end
        return
    end

    local context = utils.get_context(utils.make_cmp_context())
    context.request = {
        stream = false,
        all_candidates = true,
        body = {
            n = fresh and options.count or math.min(options.count, options.max - #ctx.suggestions + 1),
        },
    }

    local request_id = internal.candidates_request_id + 1
    internal.candidates_request_id = request_id
    internal.candidates_pending = true
    update_preview(ctx)

    -- A backend that never answers would leave the list saying it is still
    -- fetching, and the keys that switch answers would never ask again.
    vim.defer_fn(function()
        if request_id ~= internal.candidates_request_id or not internal.candidates_pending then
            return
        end

        internal.candidates_pending = false
        update_preview(get_ctx())
    end, config.unanswered_timeout_ms)

    local ok, err = pcall(routes.complete, config, 'completion', context, function(data)
        -- A newer request has taken over, and this answer is about code the
        -- list no longer shows.
        if request_id ~= internal.candidates_request_id then
            return
        end

        internal.candidates_pending = false

        local cursor = api.nvim_win_get_cursor(0)

        -- The answers were written for the cursor position the request started
        -- from; anywhere else they would be about different code.
        if api.nvim_get_current_buf() ~= bufnr or not M.is_active() or cursor[1] ~= row or cursor[2] ~= col then
            update_preview(get_ctx())
            return
        end

        local now = get_ctx()
        now.seen = now.seen or {}

        for _, text in ipairs(now.suggestions or {}) do
            now.seen[text] = true
        end

        local found = {}
        for _, text in ipairs(data or {}) do
            if not now.seen[text] then
                now.seen[text] = true
                table.insert(found, text)
            end
        end

        -- With an answer still to move to, another batch follows at once, so
        -- the user is only told when there is nothing else coming.
        if #found == 0 and (fresh or not now.want_next) then
            local key = position_key(bufnr)
            if now.candidates_notice_at ~= key then
                now.candidates_notice_at = key
                utils.notify('Bilayer: no other answer at this position', 'warn', vim.log.levels.INFO)
            end
        end

        -- Replacing answers that were all seen is only worth it when there is
        -- something new to replace them with.
        if fresh and #found == 0 then
            update_preview(now)
            return
        end

        local merged = {}
        if not fresh then
            vim.list_extend(merged, now.suggestions or {})
        end
        for _, text in ipairs(found) do
            if #merged < options.max then
                table.insert(merged, text)
            end
        end

        now.suggestions = merged
        if fresh then
            now.choice = 1
        end

        if now.want_next then
            now.want_next = nil
            advance(1, now)
        else
            update_preview(now)
        end
    end)

    if not ok then
        if request_id == internal.candidates_request_id then
            internal.candidates_request_id = request_id + 1
            internal.candidates_pending = false
        end
        utils.notify('Bilayer: could not ask for more answers: ' .. tostring(err), 'error', vim.log.levels.ERROR)
        update_preview(ctx)
    end
end

---@param ctx bilayer.VirtualtextSuggestionContext
---@return boolean Returns true if there are suggestions matching the user’s typed text; otherwise, false.
local function update_suggestion_on_typing(ctx)
    if not (ctx and ctx.suggestions and ctx.choice) then
        return false
    end

    local last_typed_text = get_last_typed_text()
    if not (last_typed_text and #last_typed_text > 0) then
        return false
    end

    local typed = table.concat(last_typed_text, '\n')
    if #typed == 0 or typed ~= ctx.suggestions[ctx.choice]:sub(1, #typed) then
        return false
    end

    for i, suggestion in ipairs(ctx.suggestions) do
        if suggestion:sub(1, #typed) == typed then
            ctx.suggestions[i] = suggestion:sub(#typed + 1, -1)
        else
            ctx.suggestions[i] = ''
        end
    end

    update_preview(ctx)
    stop_timer()
    return true
end

---Drop the part of each completion that the user has already typed.
---
---A completion is written for the text that was in the buffer when the request
---started. If typing moved the cursor forward on the same line, a completion is
---still valid as long as the typed text is exactly what it expected there; the
---typed part is removed because the buffer already holds it.
---@param completions string[]
---@param typed string Text typed since the request started.
---@return string[] Completions that still apply, without their typed prefix.
function M.skip_typed_prefix(completions, typed)
    if typed == '' then
        return completions
    end

    local kept = {}
    for _, completion in ipairs(completions) do
        if completion:sub(1, #typed) == typed then
            table.insert(kept, completion:sub(#typed + 1))
        end
    end

    return kept
end

local function trigger(bufnr)
    if bufnr ~= api.nvim_get_current_buf() or not M.is_active() then
        return
    end

    -- The answers being read now were written for the buffer this request
    -- replaces, and the new request stops the job that is reading them.
    internal.candidates_request_id = internal.candidates_request_id + 1
    internal.candidates_pending = false

    utils.notify('Bilayer virtual text started', 'verbose')

    local config = require('bilayer').config

    local context = utils.get_context(utils.make_cmp_context())

    local backend = routes.backend_for(config, 'completion', 'completion')
    local provider = backend and require('bilayer.backends.' .. backend) or nil
    if not provider then
        utils.notify('Bilayer completion route is not available', 'warn', vim.log.levels.WARN)
        return
    end
    local timestamp = uv.now()
    internal.current_completion_timestamp = timestamp

    local start_row, start_col = unpack(api.nvim_win_get_cursor(0))
    internal.request_position = { bufnr = bufnr, row = start_row }
    start_row = start_row - 1

    routes.complete(config, 'completion', context, function(data, request_opts)
        if timestamp ~= internal.current_completion_timestamp then
            internal.streaming = false

            if data and next(data) then
                -- Notify if outdated (and non-empty) completion items arrive
                utils.notify('Completion items arrived, but too late, aborted', 'debug', 'info')
            end
            return
        end

        internal.streaming = (request_opts and request_opts.partial) == true

        data = utils.list_dedup(data or {})

        -- The buffer the request was made for is no longer the current one.
        if api.nvim_get_current_buf() ~= bufnr then
            internal.streaming = false
            return
        end

        -- The completions were written for the cursor position the request
        -- started from. Typing may have moved the cursor since then.
        local row, col = unpack(api.nvim_win_get_cursor(0))
        row = row - 1
        if row ~= start_row or col < start_col then
            data = {}
        elseif col > start_col then
            local typed = api.nvim_buf_get_text(0, start_row, start_col, start_row, col, {})[1] or ''
            data = M.skip_typed_prefix(data, typed)
        end

        local ctx = get_ctx()

        if next(data) then
            ctx.suggestions = data
            if not ctx.choice then
                ctx.choice = 1
            end
            ctx.shown_choices = {}
        end

        update_preview(ctx)
    end)
end

advance = function(count, ctx)
    if ctx ~= get_ctx() then
        return
    end

    -- Moving forward from the last answer means none of the answers fits, so
    -- the next one is asked for rather than the first coming back.
    if count > 0 and ctx.choice + count > #ctx.suggestions then
        request_candidates(true)
        return
    end

    ctx.choice = (ctx.choice + count) % #ctx.suggestions
    if ctx.choice < 1 then
        ctx.choice = #ctx.suggestions
    end

    update_preview(ctx)
end

---Whether a suggestion is worth asking for at the cursor as it is now.
---@return boolean
local function request_allowed()
    local config = require('bilayer').config

    if not config.virtualtext.show_on_completion_menu and utils.completion_menu_visible() then
        return false
    end

    if not utils.run_hooks_until_failure(config.enable_predicates) then
        return false
    end

    -- Inside a word the next characters are the rest of that word, which the
    -- model can only guess.
    if config.virtualtext.trigger.skip_in_identifier then
        local col = api.nvim_win_get_cursor(0)[2]
        local line = api.nvim_get_current_line()
        if line:sub(col, col):match '[%w_]' and line:sub(col + 1, col + 1):match '[%w_]' then
            return false
        end
    end

    return true
end

local attempt

---Look again after the retry delay while the buffer stays untouched, so that a
---cursor resting in a place a suggestion is unwanted for now is asked about
---again without needing another keystroke.
local function retry_later()
    local config = require('bilayer').config
    internal.retry_count = internal.retry_count + 1
    if internal.retry_count > config.virtualtext.trigger.retry_max then
        return
    end
    internal.timer = vim.defer_fn(attempt, config.virtualtext.trigger.retry_ms)
end

function attempt()
    local config = require('bilayer').config
    local bufnr = api.nvim_get_current_buf()

    if not M.is_active() then
        return
    end

    if not request_allowed() then
        retry_later()
        return
    end

    local request_key = position_key(bufnr)

    -- Part of a suggestion was just accepted; its remainder is still on
    -- screen and should not be replaced by a new answer.
    if request_key == internal.hold_until_key then
        internal.hold_until_key = nil
        return
    end

    -- Nothing the request depends on has changed since the last one.
    if request_key == internal.last_request_key then
        return
    end
    internal.last_request_key = request_key

    internal.throttle_until = vim.uv.now() + config.throttle

    trigger(bufnr)
end

local function schedule()
    stop_timer()

    local config = require('bilayer').config

    internal.retry_count = 0

    -- A request may not start before the throttle has passed, but it should
    -- still start on its own instead of waiting for the next keystroke.
    local delay = config.virtualtext.trigger.debounce_ms
    local remaining = internal.throttle_until - vim.uv.now()
    if remaining > delay then
        delay = remaining
    end

    internal.timer = vim.defer_fn(attempt, delay)
end

local action = {}

action.next = function()
    local ctx = get_ctx()

    -- no suggestion request yet
    if not ctx.suggestions then
        trigger(api.nvim_get_current_buf())
        return
    end

    ctx.panel_open = true

    if #ctx.suggestions > 1 then
        advance(1, ctx)
    else
        -- The switch key was pressed with one answer known: show the list and
        -- move to the answer that is being asked for now.
        ctx.want_next = true
        request_candidates()
    end
end

action.prev = function()
    local ctx = get_ctx()

    -- no suggestion request yet
    if not ctx.suggestions then
        trigger(api.nvim_get_current_buf())
        return
    end

    ctx.panel_open = true

    if #ctx.suggestions > 1 then
        advance(-1, ctx)
    else
        request_candidates()
    end
end

---@param text string
---@param opts? { keep_suggestion: boolean } Keep the rest of the suggestion on
---screen instead of asking for a new one at the position it leaves behind.
local function insert_text(text, opts)
    local target_bufnr = api.nvim_get_current_buf()
    local lines = vim.split(text, '\n', { plain = true })
    local cursor = api.nvim_win_get_cursor(0)
    local line, col = cursor[1] - 1, cursor[2]

    -- Close any open completion menu (builtin pum, blink.cmp, or nvim-cmp) so
    -- accepted text is never reverted or covered by a stale popup.
    utils.close_completion_menu()

    vim.schedule(function()
        if not api.nvim_buf_is_valid(target_bufnr) or api.nvim_get_current_buf() ~= target_bufnr then
            return
        end
        if line >= api.nvim_buf_line_count(target_bufnr) then
            return
        end
        local cur_line = api.nvim_buf_get_lines(target_bufnr, line, line + 1, false)[1] or ''
        local safe_col = math.min(col, #cur_line)
        local replace_len = M.compute_replace_len(cur_line:sub(1, safe_col), lines[1] or '', cur_line:sub(safe_col + 1))
        api.nvim_buf_set_text(0, line, safe_col, line, safe_col + replace_len, lines)
        local new_col = #lines[#lines]
        -- For single-line suggestions, adjust the column position by adding the
        -- current column offset
        if #lines == 1 then
            new_col = new_col + safe_col
        end
        api.nvim_win_set_cursor(0, { line + #lines, new_col })

        if opts and opts.keep_suggestion then
            -- Accepting part of a suggestion leaves the rest of it on screen.
            -- Asking the model again here would replace that remainder with a
            -- different answer, so the next request is skipped at this exact
            -- position.
            internal.hold_until_key = position_key(api.nvim_get_current_buf())

            -- Inserting this text moved the cursor. That is not the user
            -- typing, and the rest of the answer is still on its way here.
            internal.accepted_at = { line + #lines, new_col }
            if internal.request_position then
                internal.request_position.row = line + #lines
            end

            update_preview(get_ctx())
        else
            local ne_cfg = require('bilayer').config.next_edit
            if ne_cfg and ne_cfg.enable and ne_cfg.triggers and ne_cfg.triggers.after_fim_accept then
                pcall(function()
                    require('bilayer.next_edit').on_fim_accepted(target_bufnr)
                end)
            end
        end
    end)
end

---@param n_lines? integer Number of lines to accept from the suggestion. If nil, accepts all lines.
---Accepts the current suggestion by inserting it at the cursor position.
---If n_lines is provided, only the first n_lines of the suggestion are inserted.
---After insertion, moves the cursor to the end of the inserted text.
function action.accept(n_lines)
    local config = require('bilayer').config
    if config.virtualtext.accept_only_when_visible ~= false and not action.is_visible() then
        return
    end

    local ctx = get_ctx()

    local suggestion = get_current_suggestion(ctx)
    if not suggestion then
        return
    end

    -- Accept what is on screen, so the stream stops after it has been read.
    abort_stream()

    local suggestions = vim.split(suggestion, '\n')
    local remaining_suggestions = {}

    if n_lines then
        -- NOTE: If the first line is an empty string (""), it indicates that
        -- the original suggestion began with a newline character. This
        -- typically occurs during partial completion: when the user accepts
        -- the first line, the remaining suggestion may start with '\n'. In
        -- this scenario, we increment n_lines by 1 because the user intends to
        -- accept the next visible line of text, which corresponds to the
        -- subsequent element in the suggestions list.
        if suggestions[1] == '' then
            n_lines = n_lines + 1
        end
        n_lines = math.min(n_lines, #suggestions)
        remaining_suggestions = vim.list_slice(suggestions, n_lines + 1, #suggestions)
        suggestions = vim.list_slice(suggestions, 1, n_lines)
    end

    if #remaining_suggestions <= 0 then
        reset_ctx(ctx)
    end

    clear_preview()
    require('bilayer.stats').on_accept()
    utils.run_event('BilayerSuggestionAccepted', { kind = n_lines and 'line' or 'full' })

    insert_text(table.concat(suggestions, '\n'))
end

---Accept the current suggestion up to the end of its first word.
---
---Leading whitespace and punctuation stay with the word, so accepting one word
---of `"hello world"` inserts `"hello`.
function action.accept_word()
    local config = require('bilayer').config
    if config.virtualtext.accept_only_when_visible ~= false and not action.is_visible() then
        return
    end

    local ctx = get_ctx()

    local suggestion = get_current_suggestion(ctx)
    if not suggestion then
        return
    end

    local head, word = suggestion:match '^([ \t\r\n]*[^%w_\r\n]-)([%w_]+)'
    local text = head and (head .. word) or (suggestion:match '^[\r\n]*[^\r\n]+' or suggestion)

    -- An answer that is still arriving is left running: the part accepted here
    -- is dropped from the start of what comes next, because the cursor has
    -- moved past it, so the rest keeps growing where it now sits.
    local rest = suggestion:sub(#text + 1)

    if rest == '' then
        reset_ctx(ctx)
    else
        -- The other answers were written for the position this one was taken
        -- from, so they no longer describe the line.
        ctx.suggestions = { rest }
        ctx.choice = 1
    end

    clear_preview()
    require('bilayer.stats').on_accept()
    utils.run_event('BilayerSuggestionAccepted', { kind = 'word' })

    insert_text(text, { keep_suggestion = rest ~= '' })
end

function action.accept_n_lines()
    local cursor_pos = vim.api.nvim_win_get_cursor(0)
    local n = vim.fn.input 'accept n lines: '

    -- FIXME: vim.fn.input may change cursor position, we need to restore the
    -- cursor position after the user input.

    vim.api.nvim_win_set_cursor(0, cursor_pos)

    ---@diagnostic disable-next-line:cast-local-type
    n = tonumber(n)
    if not n then
        return
    end
    if n > 0 then
        action.accept(n)
    else
        vim.notify('Invalid number of lines', vim.log.levels.ERROR)
    end
end

function action.accept_line()
    action.accept(1)
end

function action.dismiss()
    local ctx = get_ctx()

    -- Remember what was rejected here so that the same suggestion does not
    -- come back at the same spot.
    local suggestion = get_current_suggestion(ctx)
    if suggestion then
        ctx.dismissed = { text = suggestion, key = position_key(api.nvim_get_current_buf()) }
    end

    cleanup(ctx)
end

function action.is_visible()
    if internal.preview_mode == 'float' and preview_float.is_open() then
        return true
    end
    if api.nvim_buf_get_extmark_by_id(0, internal.ns_id, internal.extmark_id, { details = false })[1] then
        return true
    end
    if
        internal.preview_mode == 'eol'
        and api.nvim_buf_get_extmark_by_id(0, internal.ns_id, internal.suffix_extmark_id, { details = false })[1]
    then
        return true
    end
    return false
end

function action.disable_auto_trigger()
    vim.b.bilayer_virtual_text_auto_trigger = false
    vim.notify('Bilayer Virtual Text auto trigger disabled', vim.log.levels.INFO)
end

function action.enable_auto_trigger()
    vim.b.bilayer_virtual_text_auto_trigger = true
    vim.notify('Bilayer Virtual Text auto trigger enabled', vim.log.levels.INFO)
end

---Whether virtualtext auto-trigger is currently enabled for the current buffer.
---@return boolean
function M.is_auto_trigger_enabled()
    return should_auto_trigger()
end

function action.toggle_auto_trigger()
    vim.b.bilayer_virtual_text_auto_trigger = not should_auto_trigger()
    vim.notify(
        'Bilayer Virtual Text auto trigger ' .. (should_auto_trigger() and 'enabled' or 'disabled'),
        vim.log.levels.INFO
    )
end

---Whether Insert-mode <C-n>/<C-p> focus is currently locked onto FIM.
---@return boolean
function action.is_fim_focused()
    return internal.fim_focus == true
end

---Set Insert-mode <C-n>/<C-p> focus to FIM (`true`) or restore completion menu (`false`).
---@param enabled boolean
function action.set_fim_focus(enabled)
    set_fim_focus(enabled == true)
end

---Toggle Insert-mode <C-n>/<C-p> focus between completion menu and FIM.
function action.toggle_focus()
    set_fim_focus(not internal.fim_focus)
end

M.action = action

local autocmd = {}

function autocmd.on_insert_leave()
    clear_fim_focus()
    cleanup()
end

function autocmd.on_buf_leave()
    clear_fim_focus()
    -- The answer was asked for in the buffer that is being left.
    if vim.fn.mode():match '^[iR]' then
        autocmd.on_insert_leave()
    else
        abort_stream()
    end
end

function autocmd.on_insert_enter()
    -- A new insert session may ask again for the position it starts at.
    internal.last_request_key = nil

    if should_auto_trigger() then
        schedule()
    end
end

function autocmd.on_buf_enter()
    if vim.fn.mode():match '^[iR]' then
        autocmd.on_insert_enter()
    end
end

function autocmd.on_cursor_moved_i()
    local ctx = get_ctx()

    -- The cursor also moves when accepted text is inserted, which says nothing
    -- about what the user is typing.
    local accepted_at = internal.accepted_at
    if accepted_at then
        internal.accepted_at = nil

        local cursor = api.nvim_win_get_cursor(0)
        if cursor[1] == accepted_at[1] and cursor[2] == accepted_at[2] then
            return
        end
    end

    -- The answer was written for the line the request was made at. A different
    -- line or buffer holds different code, so the answer goes with the old
    -- position.
    local requested = internal.request_position
    local cursor = api.nvim_win_get_cursor(0)
    local left_position = requested and (api.nvim_get_current_buf() ~= requested.bufnr or cursor[1] ~= requested.row)

    -- Typing makes the rest of an answer that is still arriving wrong: it was
    -- written for the text the buffer held when the request was sent.
    if internal.streaming or left_position then
        cleanup(ctx)
    end

    if update_suggestion_on_typing(ctx) then
        return
    end

    -- we don't cleanup immediately if the completion has arrived but not
    -- display yet.
    if ctx.shown_choices and next(ctx.shown_choices) then
        cleanup(ctx)
    end
    if should_auto_trigger() then
        schedule()
    end
end

function autocmd.on_cursor_hold_i()
    update_preview()
end

function autocmd.on_text_changed_p()
    autocmd.on_cursor_moved_i()
end

---@param info { buf: integer }
function autocmd.on_buf_unload(info)
    internal.context[info.buf] = nil
end

---React immediately when a completion menu (blink.cmp, nvim-cmp, or builtin pum) opens.
function autocmd.on_menu_open()
    -- Always yield <C-n>/<C-p> while a completion menu is open so menu navigation works.
    clear_list_keymaps()

    local config = require('bilayer').config
    if not config.virtualtext.show_on_completion_menu then
        internal.preview_mode = nil
        api.nvim_buf_del_extmark(0, internal.ns_id, internal.extmark_id)
        api.nvim_buf_del_extmark(0, internal.ns_id, internal.suffix_extmark_id)
        preview_float.hide()
        require('bilayer.stats').on_preview_state(false)
        M.show_current_line_blame 'suggestion'
        hide_candidates()
        M.hide_accept_hint()
        return
    end

    if M.is_active() then
        update_preview(get_ctx())
        -- blink.cmp draws its inline ghost text inside vim.schedule, one tick after BlinkCmpShow.
        vim.schedule(function()
            if M.is_active() then
                update_preview(get_ctx())
            end
        end)
    end
end

---Re-place floating UI when blink.cmp moves or resizes its menu.
function autocmd.on_menu_update()
    if not M.is_active() then
        return
    end
    local ctx = get_ctx()
    if ctx.suggestions then
        update_preview(ctx)
    end
end

---Refresh inline preview after blink.cmp changes the selected menu item.
function autocmd.on_menu_select()
    if not M.is_active() then
        return
    end
    local ctx = get_ctx()
    if not ctx.suggestions then
        return
    end
    update_preview(ctx)
    vim.schedule(function()
        if M.is_active() then
            local next_ctx = get_ctx()
            if next_ctx.suggestions then
                update_preview(next_ctx)
            end
        end
    end)
end

---Restore cached preview or schedule a fresh completion when the menu closes.
function autocmd.on_menu_close()
    vim.schedule(function()
        if not M.is_active() or utils.completion_menu_visible() then
            return
        end
        local ctx = get_ctx()
        if ctx.suggestions then
            update_preview(ctx)
        elseif should_auto_trigger() then
            schedule()
        end
    end)
end

---Clear stale preview when the user accepts an item from blink.cmp.
function autocmd.on_menu_accept()
    cleanup(get_ctx())
end

-- Driven directly by the tests, which cannot enter insert mode in a headless
-- editor and move the cursor the way an interactive session does.
M.autocmd = autocmd

local cmp_subscribed = false

local function create_autocmds()
    api.nvim_create_autocmd('InsertLeave', {
        group = internal.augroup,
        callback = autocmd.on_insert_leave,
        desc = '[bilayer.virtualtext] insert leave',
    })

    api.nvim_create_autocmd('BufLeave', {
        group = internal.augroup,
        callback = autocmd.on_buf_leave,
        desc = '[bilayer.virtualtext] buf leave',
    })

    api.nvim_create_autocmd('InsertEnter', {
        group = internal.augroup,
        callback = autocmd.on_insert_enter,
        desc = '[bilayer.virtualtext] insert enter',
    })

    api.nvim_create_autocmd('BufEnter', {
        group = internal.augroup,
        callback = autocmd.on_buf_enter,
        desc = '[bilayer.virtualtext] buf enter',
    })

    api.nvim_create_autocmd('CursorMovedI', {
        group = internal.augroup,
        callback = autocmd.on_cursor_moved_i,
        desc = '[bilayer.virtualtext] cursor moved insert',
    })

    api.nvim_create_autocmd('TextChangedP', {
        group = internal.augroup,
        callback = autocmd.on_text_changed_p,
        desc = '[bilayer.virtualtext] text changed p',
    })

    api.nvim_create_autocmd('BufUnload', {
        group = internal.augroup,
        callback = autocmd.on_buf_unload,
        desc = '[bilayer.virtualtext] buf unload',
    })

    api.nvim_create_autocmd('CompleteChanged', {
        group = internal.augroup,
        callback = autocmd.on_menu_open,
        desc = '[bilayer.virtualtext] yield to builtin popup menu',
    })

    api.nvim_create_autocmd('CompleteDone', {
        group = internal.augroup,
        callback = autocmd.on_menu_close,
        desc = '[bilayer.virtualtext] resume after builtin popup menu closes',
    })

    api.nvim_create_autocmd('User', {
        group = internal.augroup,
        pattern = { 'BlinkCmpMenuOpen', 'BlinkCmpShow' },
        callback = autocmd.on_menu_open,
        desc = '[bilayer.virtualtext] yield to blink.cmp menu',
    })

    api.nvim_create_autocmd('User', {
        group = internal.augroup,
        pattern = 'BlinkCmpMenuPositionUpdate',
        callback = autocmd.on_menu_update,
        desc = '[bilayer.virtualtext] reposition around blink.cmp menu',
    })

    api.nvim_create_autocmd('User', {
        group = internal.augroup,
        pattern = 'BlinkCmpListSelect',
        callback = autocmd.on_menu_select,
        desc = '[bilayer.virtualtext] refresh preview on blink.cmp selection change',
    })

    api.nvim_create_autocmd('User', {
        group = internal.augroup,
        pattern = { 'BlinkCmpMenuClose', 'BlinkCmpHide' },
        callback = autocmd.on_menu_close,
        desc = '[bilayer.virtualtext] resume after blink.cmp menu closes',
    })

    api.nvim_create_autocmd('User', {
        group = internal.augroup,
        pattern = 'BlinkCmpAccept',
        callback = autocmd.on_menu_accept,
        desc = '[bilayer.virtualtext] clear preview after blink.cmp accept',
    })

    if not cmp_subscribed and type(package.loaded.cmp) == 'table' then
        local cmp = package.loaded.cmp
        if type(cmp.event) == 'table' and type(cmp.event.on) == 'function' then
            cmp_subscribed = true
            cmp.event:on('menu_opened', autocmd.on_menu_open)
            cmp.event:on('menu_closed', autocmd.on_menu_close)
        end
    end
end

---Build an insert-mode expression keymap that runs `fn` when a suggestion is
---visible, or optionally passes `lhs` through to Neovim when hidden.
---@param lhs string
---@param fn function
---@param next_edit_action? 'accept' | 'dismiss'
---@return fun(): string
local function make_guarded_keymap(lhs, fn, next_edit_action)
    local fallback = api.nvim_replace_termcodes(lhs, true, true, true)
    return function()
        if action.is_visible() then
            vim.schedule(fn)
            return ''
        end
        if next_edit_action then
            local ne_cfg = require('bilayer').config.next_edit
            local share_flag = next_edit_action == 'accept' and 'share_virtualtext_accept'
                or 'share_virtualtext_dismiss'
            if ne_cfg and ne_cfg.enable and ne_cfg.keymap and ne_cfg.keymap[share_flag] then
                local next_edit = require 'bilayer.next_edit'
                if next_edit.action.is_visible() then
                    vim.schedule(function()
                        if next_edit_action == 'accept' then
                            next_edit.action.accept_or_jump()
                        else
                            next_edit.action.dismiss()
                        end
                    end)
                    return ''
                end
            end
        end
        if require('bilayer').config.virtualtext.keymap_fallback then
            return fallback
        end
        return ''
    end
end

local function set_keymaps(keymap)
    if keymap.accept then
        vim.keymap.set('i', keymap.accept, make_guarded_keymap(keymap.accept, action.accept, 'accept'), {
            desc = '[bilayer.virtualtext] accept suggestion',
            expr = true,
            silent = true,
        })
    end

    if keymap.accept_line then
        vim.keymap.set('i', keymap.accept_line, make_guarded_keymap(keymap.accept_line, action.accept_line), {
            desc = '[bilayer.virtualtext] accept suggestion (line)',
            expr = true,
            silent = true,
        })
    end

    if keymap.accept_word then
        vim.keymap.set('i', keymap.accept_word, make_guarded_keymap(keymap.accept_word, action.accept_word), {
            desc = '[bilayer.virtualtext] accept suggestion (word)',
            expr = true,
            silent = true,
        })
    end

    if keymap.accept_n_lines then
        vim.keymap.set('i', keymap.accept_n_lines, make_guarded_keymap(keymap.accept_n_lines, action.accept_n_lines), {
            desc = '[bilayer.virtualtext] accept suggestion (n lines)',
            expr = true,
            silent = true,
        })
    end

    if keymap.next then
        vim.keymap.set('i', keymap.next, action.next, {
            desc = '[bilayer.virtualtext] next suggestion',
            silent = true,
        })
    end

    if keymap.prev then
        vim.keymap.set('i', keymap.prev, action.prev, {
            desc = '[bilayer.virtualtext] prev suggestion',
            silent = true,
        })
    end

    if keymap.dismiss then
        vim.keymap.set('i', keymap.dismiss, make_guarded_keymap(keymap.dismiss, action.dismiss, 'dismiss'), {
            desc = '[bilayer.virtualtext] dismiss suggestion',
            expr = true,
            silent = true,
        })
    end

    if type(keymap.toggle_focus) == 'string' and keymap.toggle_focus ~= '' then
        vim.keymap.set('i', keymap.toggle_focus, action.toggle_focus, {
            desc = '[bilayer.virtualtext] toggle <C-n>/<C-p> focus',
            silent = true,
        })
    end
end

function M.setup()
    local config = require('bilayer').config
    api.nvim_clear_autocmds { group = M.augroup }

    if #config.virtualtext.auto_trigger_ft > 0 then
        api.nvim_create_autocmd('FileType', {
            pattern = config.virtualtext.auto_trigger_ft,
            callback = function()
                -- Buffers without a file behind them, and commit messages,
                -- have no code to complete.
                if vim.bo.buftype ~= '' or vim.bo.ft == 'gitcommit' or vim.bo.ft == 'gitrebase' then
                    return
                end

                if not vim.tbl_contains(config.virtualtext.auto_trigger_ignore_ft, vim.bo.ft) then
                    vim.b.bilayer_virtual_text_auto_trigger = true
                end
            end,
            group = M.augroup,
            desc = 'bilayer virtual text filetype auto trigger',
        })
    end

    create_autocmds()
    set_keymaps(config.virtualtext.keymap)
end

return M
