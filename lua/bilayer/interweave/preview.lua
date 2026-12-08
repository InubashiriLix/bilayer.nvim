local api = vim.api
local utils = require 'bilayer.interweave.utils'
local M = {}

M.ns_id = api.nvim_create_namespace 'bilayer.interweave'

local default_highlights = {
    BilayerInterweaveAdd = 'DiffAdd',
    BilayerInterweaveDelete = 'DiffDelete',
    BilayerInterweaveComment = 'Comment',
    BilayerInterweaveCursor = 'IncSearch',
    BilayerNextEditSign = 'Special',
    BilayerNextEditQueuedSign = 'Comment',
    BilayerNextEditJumpCue = 'Comment',
}

for hl_group, default_link in pairs(default_highlights) do
    if vim.tbl_isempty(api.nvim_get_hl(0, { name = hl_group })) then
        api.nvim_set_hl(0, hl_group, { link = default_link })
    end
end

---@diagnostic disable-next-line: deprecated
local diff = (vim.text and vim.text.diff) or vim.diff

---@alias BilayerInterweaveHunk integer[]

---@return BilayerInterweaveHunk[]
local function get_hunks(state)
    local original
    if not state.original_lines or #state.original_lines == 0 then
        original = ''
    else
        original = table.concat(state.original_lines, '\n') .. '\n'
    end

    local proposed
    if not state.proposed_lines or #state.proposed_lines == 0 then
        proposed = ''
    else
        proposed = table.concat(state.proposed_lines, '\n') .. '\n'
    end

    local hunks = diff(original, proposed, {
        result_type = 'indices',
        algorithm = 'histogram',
        linematch = true,
        ignore_whitespace = false,
        ignore_whitespace_change = false,
        ignore_whitespace_change_at_eol = false,
        ignore_blank_lines = false,
    })

    -- make the LSP type checking happy.
    if type(hunks) == 'string' or hunks == nil then
        return {}
    end
    return hunks
end

local function add_extmark(bufnr, state, row, opts, col)
    state.extmark_ids = state.extmark_ids or {}
    local extmark_id = api.nvim_buf_set_extmark(bufnr, M.ns_id, row, col or 0, opts)
    table.insert(state.extmark_ids, extmark_id)
end

---@param old_line string
---@param new_line string
---@return integer del_start
---@return integer del_end
---@return string ins_text
---@return integer common_bytes
local function compute_inline_diff(old_line, new_line)
    local old_len, new_len = #old_line, #new_line
    local min_len = math.min(old_len, new_len)
    local prefix = 0
    while prefix < min_len and old_line:byte(prefix + 1) == new_line:byte(prefix + 1) do
        prefix = prefix + 1
    end
    while prefix > 0 do
        local b = old_line:byte(prefix + 1)
        if b and b >= 128 and b < 192 then
            prefix = prefix - 1
        else
            break
        end
    end

    local suffix = 0
    local max_suffix = min_len - prefix
    while suffix < max_suffix and old_line:byte(old_len - suffix) == new_line:byte(new_len - suffix) do
        suffix = suffix + 1
    end
    while suffix > 0 do
        local b = old_line:byte(old_len - suffix + 1)
        if b and b >= 128 and b < 192 then
            suffix = suffix - 1
        else
            break
        end
    end

    local del_end = old_len - suffix
    local ins_text = new_line:sub(prefix + 1, new_len - suffix)
    return prefix, del_end, ins_text, prefix + suffix
end

--- Build styled chunks for a proposed line, inserting the cursor character
--- when the cursor falls on this line.
---@param text string the proposed line content
---@param hl_group string highlight group for the text
---@param cursor_col integer|nil byte column of cursor on this line, nil if cursor is elsewhere
---@param cursor_char string the cursor character to render
---@return table[] chunks list of {text, hl_group} pairs
local function make_chunks(text, hl_group, cursor_col, cursor_char)
    if not cursor_col then
        return { { text, hl_group } }
    end
    local before = text:sub(1, cursor_col)
    local after = text:sub(cursor_col + 1)
    local chunks = {}
    if #before > 0 then
        table.insert(chunks, { before, hl_group })
    end
    table.insert(chunks, { cursor_char, 'BilayerInterweaveCursor' })
    if #after > 0 then
        table.insert(chunks, { after, hl_group })
    end
    return chunks
end

--- Return the cursor column if the proposed line at `proposed_idx` (0-based)
--- carries the cursor, otherwise nil.
local function cursor_col_for(state, proposed_idx)
    if state.next_edit_snapshot ~= nil then
        return nil
    end
    local c = state.proposed_cursor
    if not c then
        return nil
    end
    if proposed_idx == c.row_offset then
        return c.col
    end
    return nil
end

local function render_inserted_lines(bufnr, state, row, lines, proposed_indices, cursor_char, above)
    if #lines == 0 then
        return
    end

    -- Virtual lines are the only part of the preview that pushes text around,
    -- so the row budget only limits them.
    local limit = #lines
    if state.virt_rows_left then
        limit = math.min(limit, state.virt_rows_left)
    end

    local virt_lines = {}
    for i = 1, limit do
        local col = cursor_col_for(state, proposed_indices[i])
        local chunks = make_chunks(lines[i], 'BilayerInterweaveAdd', col, cursor_char)
        table.insert(virt_lines, chunks)
    end
    if state.virt_rows_left then
        state.virt_rows_left = state.virt_rows_left - limit
    end

    if limit < #lines and limit > 0 then
        table.insert(virt_lines, { { (' … (+%d lines) '):format(#lines - limit), 'BilayerInterweaveComment' } })
    end
    if #virt_lines == 0 then
        return
    end

    add_extmark(bufnr, state, row, {
        virt_lines = virt_lines,
        virt_lines_above = above or false,
    })
end

---@param hunk BilayerInterweaveHunk
local function render_hunk(bufnr, state, hunk, cursor_char)
    local original_start, original_count, proposed_start, proposed_count = unpack(hunk)
    local pair_count = math.min(original_count, proposed_count)
    local first_buffer_row = state.range.start_row + original_start - 1

    if state.next_edit_sign and state.next_edit_sign.enable ~= false then
        local line_count = api.nvim_buf_line_count(bufnr)
        if line_count > 0 then
            local sign_row = original_count > 0 and first_buffer_row or (state.range.start_row + original_start)
            sign_row = math.max(0, math.min(sign_row, line_count - 1))
            add_extmark(bufnr, state, sign_row, {
                sign_text = state.next_edit_sign.text or '✦',
                sign_hl_group = state.next_edit_sign.hl_group or 'BilayerNextEditSign',
                priority = state.next_edit_sign.priority or 20,
            })
        end
    end

    for offset = 0, pair_count - 1 do
        local buffer_row = first_buffer_row + offset
        local buffer_line = api.nvim_buf_get_lines(bufnr, buffer_row, buffer_row + 1, false)[1] or ''
        local proposed_line = state.proposed_lines[proposed_start + offset] or ''
        local proposed_idx = proposed_start + offset - 1 -- 0-based index into proposed_lines
        local col = cursor_col_for(state, proposed_idx)
        if not (buffer_line == proposed_line and col == nil) then
            local used_inline = false
            if state.next_edit_inline_diff and buffer_line ~= proposed_line and #buffer_line > 0 then
                local del_start, del_end, ins_text, common_bytes = compute_inline_diff(buffer_line, proposed_line)
                if common_bytes > 0 and (del_end - del_start) <= math.floor(#buffer_line * 0.75) then
                    used_inline = true
                    if del_end > del_start then
                        add_extmark(bufnr, state, buffer_row, {
                            end_col = del_end,
                            hl_group = 'BilayerInterweaveDelete',
                        }, del_start)
                    end
                    if ins_text ~= '' then
                        add_extmark(bufnr, state, buffer_row, {
                            virt_text = { { ins_text, 'BilayerInterweaveAdd' } },
                            virt_text_pos = 'inline',
                            hl_mode = 'replace',
                        }, del_end)
                    end
                end
            end
            if not used_inline then
                local chunks = make_chunks(proposed_line, 'BilayerInterweaveAdd', col, cursor_char)

                add_extmark(bufnr, state, buffer_row, {
                    end_col = #buffer_line,
                    hl_group = 'BilayerInterweaveDelete',
                    virt_text = chunks,
                    virt_text_pos = 'eol',
                })
            end
        end
    end

    for offset = pair_count, original_count - 1 do
        local buffer_row = first_buffer_row + offset
        local buffer_line = api.nvim_buf_get_lines(bufnr, buffer_row, buffer_row + 1, false)[1] or ''
        add_extmark(bufnr, state, buffer_row, {
            end_col = #buffer_line,
            hl_group = 'BilayerInterweaveDelete',
        })
    end

    if proposed_count > pair_count then
        local inserted_lines = {}
        local proposed_indices = {}
        for offset = pair_count, proposed_count - 1 do
            table.insert(inserted_lines, state.proposed_lines[proposed_start + offset] or '')
            table.insert(proposed_indices, proposed_start + offset - 1) -- 0-based
        end

        local insertion_anchor_row = first_buffer_row + math.max(original_count - 1, 0)
        local render_above = original_count == 0 and original_start == 0

        if original_count == 0 then
            insertion_anchor_row = state.range.start_row
            if original_start > 0 then
                insertion_anchor_row = insertion_anchor_row + original_start - 1
            end
        end

        render_inserted_lines(
            bufnr,
            state,
            insertion_anchor_row,
            inserted_lines,
            proposed_indices,
            cursor_char,
            render_above
        )
    end
end

--- Render the cursor on an unchanged line (not covered by any hunk).
---@param hunks BilayerInterweaveHunk[]
local function render_cursor_on_unchanged_line(bufnr, state, hunks, cursor_char)
    local c = state.proposed_cursor
    if not c then
        return
    end

    local proposed_row_1based = c.row_offset + 1

    -- If the cursor falls inside a hunk it was already rendered there.
    for _, hunk in ipairs(hunks) do
        local _, _, ps, pc = unpack(hunk)
        if proposed_row_1based >= ps and proposed_row_1based < ps + pc then
            return
        end
    end

    -- Map proposed row → original row by undoing the cumulative insert/delete shift.
    local shift = 0
    for _, hunk in ipairs(hunks) do
        local _, oc, ps, pc = unpack(hunk)
        if ps + pc <= proposed_row_1based then
            shift = shift + (pc - oc)
        end
    end

    local original_row_1based = proposed_row_1based - shift
    local buffer_row = state.range.start_row + original_row_1based - 1

    local line_text = state.proposed_lines[proposed_row_1based] or ''
    local chunks = make_chunks(line_text, 'BilayerInterweaveComment', c.col, cursor_char)

    add_extmark(bufnr, state, buffer_row, {
        virt_text = chunks,
        virt_text_pos = 'eol',
    })
end

-- The small box that names the keys which take or drop the preview.
local hint = {
    ---@type integer?
    bufnr = nil,
    ---@type integer?
    target = nil,
    ---@type integer?
    winid = nil,
    ---@type string?
    drawn = nil,
}

---@class bilayer.InterweavePreviewKeys
---@field apply? string
---@field dismiss? string

---The keys that apply or dismiss a preview.
---
---A key set in `interweave.preview.keymap` is used as it is. An unset one falls back
---to the matching key in `virtualtext.keymap`; false binds no key.
---@return bilayer.InterweavePreviewKeys
function M.keys()
    local config = require('bilayer').config
    local preview_keymap = config.interweave.preview.keymap or {}
    local virtualtext_keymap = config.virtualtext.keymap or {}

    local apply = preview_keymap.apply
    if apply == nil then
        apply = virtualtext_keymap.accept
    end

    local dismiss = preview_keymap.dismiss
    if dismiss == nil then
        dismiss = virtualtext_keymap.dismiss
    end

    return { apply = apply or nil, dismiss = dismiss or nil }
end

---The keys that apply or discard the preview, written as one line.
---@return string
local function hint_text()
    local keys = M.keys()

    local apply = keys.apply and (keys.apply .. ' apply') or ':Bilayer interweave apply'
    local dismiss = keys.dismiss and (keys.dismiss .. ' dismiss') or ':Bilayer interweave dismiss'

    return ' ' .. apply .. '   ' .. dismiss
end

---@class bilayer.InterweavePreviewBinding
---@field mode string
---@field key string

---Remove the preview keys bound for a buffer.
---@param bufnr integer
---@param state table
local function unbind_keys(bufnr, state)
    for _, binding in ipairs(state.bound_keys or {}) do
        pcall(vim.keymap.del, binding.mode, binding.key, { buffer = bufnr })
    end

    state.bound_keys = nil
end

---Bind the keys that apply and dismiss this preview in its buffer, so they
---last only as long as the preview.
---@param bufnr integer
---@param state table
local function bind_keys(bufnr, state)
    unbind_keys(bufnr, state)

    local actions = require('bilayer.interweave').action
    if state.next_edit_snapshot ~= nil then
        local ne_cfg = require('bilayer').config.next_edit
        local km = ne_cfg and ne_cfg.keymap or {}
        if
            (type(km.accept_or_jump) == 'string' and km.accept_or_jump ~= '')
            or (type(km.apply) == 'string' and km.apply ~= '')
            or (type(km.jump) == 'string' and km.jump ~= '')
            or (type(km.dismiss) == 'string' and km.dismiss ~= '')
        then
            return
        end
        local ne_actions = require('bilayer.next_edit').action
        actions = {
            apply = ne_actions.accept_or_jump,
            dismiss = ne_actions.dismiss,
        }
    end
    local keys = M.keys()

    ---@type bilayer.InterweavePreviewBinding[]
    local bindings = {}

    for _, entry in ipairs {
        { keys.apply, actions.apply, 'apply' },
        { keys.dismiss, actions.dismiss, 'dismiss' },
    } do
        local key, action, name = entry[1], entry[2], entry[3]
        if key then
            for _, mode in ipairs { 'n', 'i' } do
                vim.keymap.set(mode, key, action, {
                    buffer = bufnr,
                    desc = 'Bilayer interweave ' .. name .. ' prediction',
                })
                table.insert(bindings, { mode = mode, key = key })
            end
        end
    end

    state.bound_keys = bindings
end

---Close the box that names the keys.
function M.hide_hint()
    if hint.winid and api.nvim_win_is_valid(hint.winid) then
        api.nvim_win_close(hint.winid, true)
    end

    hint.winid = nil
    hint.drawn = nil
end

---Whether the box that names the preview keys is on screen.
---@return boolean
function M.key_box_visible()
    return hint.winid ~= nil and api.nvim_win_is_valid(hint.winid)
end

---How many screen lines the preview takes below the cursor line, counting it.
---@param bufnr integer
---@return integer
local function rows_below_cursor(bufnr)
    local cursor_row = api.nvim_win_get_cursor(0)[1] - 1
    local bottom = cursor_row

    for _, mark in ipairs(api.nvim_buf_get_extmarks(bufnr, M.ns_id, 0, -1, { details = true })) do
        local row, details = mark[2], mark[4]
        local extra = 0
        if details and details.virt_lines and not details.virt_lines_above then
            extra = #details.virt_lines
        end
        bottom = math.max(bottom, row + extra)
    end

    return bottom - cursor_row + 1
end

---Draw the keys for the preview in a small box under it.
---@param bufnr integer
---@param state table
local function update_hint(bufnr, state)
    if not M.is_visible(bufnr, state) then
        M.hide_hint()
        return
    end

    local text = hint_text()
    local candidates = require 'bilayer.candidates'
    local room = api.nvim_win_get_height(0) - vim.fn.winline()
    local row, anchor =
        candidates.place(candidates.menu_rows_below_cursor(hint.winid), rows_below_cursor(bufnr), 1, room)

    local signature = ('%s|%d|%s'):format(text, row, anchor)

    -- Nothing changed since the last draw, and redrawing a float makes it
    -- flicker.
    if hint.drawn == signature and hint.winid and api.nvim_win_is_valid(hint.winid) then
        return
    end

    local bufnr_hint = hint.bufnr
    if not bufnr_hint or not api.nvim_buf_is_valid(bufnr_hint) then
        bufnr_hint = api.nvim_create_buf(false, true)
        vim.bo[bufnr_hint].bufhidden = 'hide'
        hint.bufnr = bufnr_hint
    end

    vim.bo[bufnr_hint].modifiable = true
    api.nvim_buf_set_lines(bufnr_hint, 0, -1, false, { text })
    vim.bo[bufnr_hint].modifiable = false
    hint.target = bufnr

    local win_config = {
        relative = 'cursor',
        row = row,
        col = 0,
        width = vim.fn.strdisplaywidth(text),
        height = 1,
        anchor = anchor,
        style = 'minimal',
        border = 'none',
        focusable = false,
        noautocmd = true,
        zindex = 60,
    }

    local winid = hint.winid
    if winid and api.nvim_win_is_valid(winid) then
        api.nvim_win_set_config(winid, win_config)
    else
        hint.winid = api.nvim_open_win(bufnr_hint, false, win_config)
        winid = hint.winid
    end

    local candidates_options = require('bilayer').config.virtualtext.candidates or {}
    vim.wo[winid].winblend = candidates_options.blend or 20
    vim.wo[winid].winhl = 'Normal:BilayerVirtualTextHint'

    hint.drawn = signature
end

function M.clear_queued_signs(bufnr, state)
    if not state then
        return
    end
    for _, extmark_id in ipairs(state.queued_sign_ids or {}) do
        pcall(api.nvim_buf_del_extmark, bufnr, M.ns_id, extmark_id)
    end
    state.queued_sign_ids = nil
end

---@param bufnr integer
---@param state table
---@param rows integer[] 1-based line numbers
---@param sign_cfg? table
function M.render_queued_signs(bufnr, state, rows, sign_cfg)
    if not state or not api.nvim_buf_is_loaded(bufnr) then
        return
    end
    M.clear_queued_signs(bufnr, state)
    if sign_cfg and sign_cfg.enable == false then
        return
    end
    local line_count = api.nvim_buf_line_count(bufnr)
    if line_count == 0 or type(rows) ~= 'table' or #rows == 0 then
        return
    end
    state.queued_sign_ids = {}
    local seen = {}
    local text = (sign_cfg and sign_cfg.queued_text) or '✧'
    local hl = (sign_cfg and sign_cfg.queued_hl_group) or 'BilayerNextEditQueuedSign'
    local prio = math.max(1, ((sign_cfg and sign_cfg.priority) or 20) - 1)
    for _, r in ipairs(rows) do
        local row0 = math.max(0, math.min((r or 1) - 1, line_count - 1))
        if not seen[row0] then
            seen[row0] = true
            local id = api.nvim_buf_set_extmark(bufnr, M.ns_id, row0, 0, {
                sign_text = text,
                sign_hl_group = hl,
                priority = prio,
            })
            state.queued_sign_ids[#state.queued_sign_ids + 1] = id
        end
    end
end

function M.clear_jump_cue(bufnr, state)
    if state and state.jump_cue_extmark_id then
        pcall(api.nvim_buf_del_extmark, bufnr, M.ns_id, state.jump_cue_extmark_id)
        state.jump_cue_extmark_id = nil
    end
end

---@param bufnr integer
---@param state table
---@param target_row integer
---@param key_label? string
---@param icon? string
function M.render_jump_cue(bufnr, state, target_row, key_label, icon)
    if not state or not api.nvim_buf_is_loaded(bufnr) then
        return
    end
    M.clear_jump_cue(bufnr, state)
    local win = vim.fn.bufwinid(bufnr)
    if win == -1 then
        return
    end
    local cursor_row = math.max(0, api.nvim_win_get_cursor(win)[1] - 1)
    local hint_label = key_label and (' (%s jump)'):format(key_label) or ''
    local text = ('  %s L%d%s'):format(icon or '⇥', target_row, hint_label)
    state.jump_cue_extmark_id = api.nvim_buf_set_extmark(bufnr, M.ns_id, cursor_row, 0, {
        virt_text = { { text, 'BilayerNextEditJumpCue' } },
        virt_text_pos = 'eol',
        hl_mode = 'combine',
    })
end

---@param state table
---@return integer?
function M.first_hunk_row(state)
    if not state or not state.original_lines or not state.proposed_lines then
        return nil
    end
    local hunks = get_hunks(state)
    if #hunks == 0 then
        return nil
    end
    local start_row = state.range and state.range.start_row or 0
    return start_row + math.max(1, hunks[1][1])
end

function M.clear(bufnr, state)
    if not state then
        return
    end

    for _, extmark_id in ipairs(state.extmark_ids or {}) do
        pcall(api.nvim_buf_del_extmark, bufnr, M.ns_id, extmark_id)
    end
    M.clear_queued_signs(bufnr, state)
    M.clear_jump_cue(bufnr, state)

    state.extmark_ids = nil
    state.virt_rows_left = nil

    unbind_keys(bufnr, state)
    M.hide_hint()
    require('bilayer.virtualtext').show_current_line_blame('preview:' .. bufnr)
end

---Rows of virtual lines this preview may add without moving the cursor or scrolling.
---@param state table
---@return integer
local function preview_row_budget(state)
    local first_row = M.first_hunk_row(state)
    if first_row then
        local first_visible, last_visible = vim.fn.line 'w0', vim.fn.line 'w$'
        if first_row < first_visible or first_row > last_visible then
            return 0
        end
    end
    local preview = require('bilayer').config.interweave.preview or {}
    local cap = preview.max_rows or 12
    local room = api.nvim_win_get_height(0) - vim.fn.winline()
    return math.max(0, math.min(cap, room - 1))
end

function M.render(bufnr, state)
    local config = require('bilayer').config.interweave
    -- Reserve the sign column up front, so the text does not shift sideways when
    -- the first gutter marker of a Next Edit preview appears.
    if type(state.next_edit_snapshot) == 'table' then
        local sign = ((require('bilayer').config.next_edit or {}).ui or {}).sign or {}
        if sign.reserve_column ~= false then
            pcall(function()
                local current = vim.wo.signcolumn
                if current == 'auto' or current:match '^auto:' then
                    vim.wo.signcolumn = 'yes:1'
                end
            end)
        end
    end
    -- Only Next Edit previews are kept from scrolling the window; the plain Interweave
    -- preview places the cursor itself and keeps its old behaviour.
    local keep_view = state.next_edit_snapshot ~= nil
    local view = keep_view and vim.fn.winsaveview() or nil

    M.clear(bufnr, state)
    state.virt_rows_left = keep_view and preview_row_budget(state) or nil

    ---@type BilayerInterweaveHunk[]
    local hunks = get_hunks(state)
    local cursor_char = config.preview.cursor

    if #hunks == 0 then
        if state.next_edit_snapshot == nil then
            render_cursor_on_unchanged_line(bufnr, state, hunks, cursor_char)
            if not state.proposed_cursor then
                utils.notify('Bilayer interweave predicts no text changes.', 'warn', vim.log.levels.WARN)
            end
        end
    else
        for _, hunk in ipairs(hunks) do
            render_hunk(bufnr, state, hunk, cursor_char)
        end

        if state.next_edit_snapshot == nil then
            render_cursor_on_unchanged_line(bufnr, state, hunks, cursor_char)
        end
    end

    if M.is_visible(bufnr, state) then
        local virtualtext = require 'bilayer.virtualtext'

        -- The blame sits at the end of the lines the preview writes on, where
        -- the two would run together.
        virtualtext.hide_current_line_blame('preview:' .. bufnr)

        -- Only one box names the keys at a time, and while a preview is up
        -- they are the preview's keys.
        virtualtext.hide_accept_hint()

        bind_keys(bufnr, state)
        update_hint(bufnr, state)
    else
        unbind_keys(bufnr, state)
        M.hide_hint()
    end

    if view then
        local after = vim.fn.winsaveview()
        if after.topline ~= view.topline or after.leftcol ~= view.leftcol then
            vim.fn.winrestview(view)
        end
    end
end

function M.is_visible(bufnr, state)
    if not state then
        return false
    end

    for _, extmark_id in ipairs(state.extmark_ids or {}) do
        local extmark = api.nvim_buf_get_extmark_by_id(bufnr, M.ns_id, extmark_id, {})
        if extmark[1] ~= nil then
            return true
        end
    end
    return false
end

return M
