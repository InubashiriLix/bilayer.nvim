---A list of the suggestions that can be switched to, drawn in a floating
---window under the suggestion it belongs to.
---
---The list is drawn only; choosing is left to the keys that switch the
---suggestion, so nothing here takes input or moves the cursor.
local M = {}

local api = vim.api

local ns = api.nvim_create_namespace 'bilayer.candidates'

local state = {
    ---@type integer?
    bufnr = nil,
    ---@type integer?
    winid = nil,
    ---@type string?
    drawn = nil,
}

local function define_highlights()
    local groups = {
        BilayerCandidates = { link = 'NormalFloat' },
        BilayerCandidatesSelected = { link = 'PmenuSel' },
        BilayerCandidatesBorder = { link = 'FloatBorder' },
        BilayerCandidatesFooter = { link = 'Comment' },
        BilayerCandidatesIndex = { link = 'NonText' },
        BilayerCandidatesKey = { link = 'Special' },
        BilayerCandidatesBadge = { link = 'NonText' },
    }

    for name, hl in pairs(groups) do
        if vim.tbl_isempty(api.nvim_get_hl(0, { name = name })) then
            api.nvim_set_hl(0, name, hl)
        end
    end
end

---Cut text to the given number of screen cells, marking the cut with `…`.
---@param text string
---@param cells integer
---@return string
local function truncate(text, cells)
    if vim.fn.strdisplaywidth(text) <= cells then
        return text
    end

    local limit = cells - 1
    local parts, width = {}, 0

    for _, char in ipairs(vim.fn.split(text, '\\zs')) do
        local char_width = vim.fn.strdisplaywidth(char)
        if width + char_width > limit then
            break
        end
        width = width + char_width
        table.insert(parts, char)
    end

    return table.concat(parts) .. '…'
end

---@param keys? { next?: string, prev?: string, accept?: string }
---@param count string
---@return string?
local function footer_for(keys, count)
    if not keys then
        return nil
    end

    local parts = { count }
    if keys.next then
        table.insert(parts, keys.next .. ' next')
    end
    if keys.prev then
        table.insert(parts, keys.prev .. ' prev')
    end
    if keys.accept then
        table.insert(parts, keys.accept .. ' accept')
    end

    if #parts == 0 then
        return nil
    end

    return ' ' .. table.concat(parts, '   ')
end

---@class bilayer.CandidatesView
---@field items string[]     The suggestions, in order.
---@field selected integer   Which one the text shows, counting from one.
---@field more? integer      How many candidates are still being fetched.
---@field below? integer     How many screen lines the suggestion takes.
---@field max_width? integer Longest the window may get, in cells.
---@field border? string|string[] Border style for the floating window.
---@field blend? integer How much of what is under it shows through, 0 to 100.
---@field keys? { next?: string, prev?: string, accept?: string }
---@field exclude? integer A float of another module to leave out when finding room.

---@param view bilayer.CandidatesView
---@return string[] lines
---@return integer? selected_row Zero-based row of the chosen candidate.
---@return integer? footer_row
---@return table<integer, integer> badge_cols Zero-based row -> byte start of `+NL` badge.
local function compose(view)
    local lines = {}
    local badge_cols = {}

    for i, suggestion in ipairs(view.items) do
        local all_lines = vim.split(suggestion, '\n', { plain = true })
        local head = all_lines[1] or ''
        local extra = #all_lines - 1
        local row_text = (' %d  %s'):format(i, head)
        if extra > 0 then
            badge_cols[#lines] = #row_text
            row_text = ('%s +%dL'):format(row_text, extra)
        end
        table.insert(lines, row_text)
    end

    for _ = 1, view.more or 0 do
        table.insert(lines, ' …  fetching')
    end

    local selected_row = nil
    if view.selected and view.items[view.selected] then
        selected_row = view.selected - 1
    end

    local footer_row = nil
    local count = ('%d/%d'):format(view.selected or 1, #view.items + (view.more or 0))
    local footer = footer_for(view.keys, count)
    if footer then
        footer_row = #lines
        table.insert(lines, footer)
    end

    return lines, selected_row, footer_row, badge_cols
end

local function ensure_buffer()
    if state.bufnr and api.nvim_buf_is_valid(state.bufnr) then
        return state.bufnr
    end

    state.bufnr = api.nvim_create_buf(false, true)
    vim.bo[state.bufnr].bufhidden = 'hide'

    return state.bufnr
end

---@return boolean
function M.is_open()
    return state.winid ~= nil and api.nvim_win_is_valid(state.winid)
end

function M.hide()
    if M.is_open() then
        api.nvim_win_close(state.winid, true)
    end

    state.winid = nil
    state.drawn = nil
end

local MENU_FILETYPES = {
    ['blink-cmp-menu'] = true,
    ['blink-cmp-documentation'] = true,
    ['blink-cmp-signature'] = true,
    cmp_menu = true,
    cmp_docs = true,
}

---Collect active window IDs belonging to `blink.cmp` (menu, documentation, signature).
---@return table<integer, boolean>
local function blink_window_ids()
    local ids = {}
    for _, mod_name in ipairs {
        'blink.cmp.completion.windows.menu',
        'blink.cmp.completion.windows.documentation',
        'blink.cmp.signature.window',
    } do
        local mod = package.loaded[mod_name]
        if type(mod) == 'table' and type(mod.win) == 'table' and type(mod.win.get_win) == 'function' then
            local ok, wid = pcall(mod.win.get_win, mod.win)
            if ok and type(wid) == 'number' and api.nvim_win_is_valid(wid) then
                ids[wid] = true
            end
        end
    end
    return ids
end

---Number of extra screen rows and columns a border option adds around a float.
---@param border any
---@return integer rows
---@return integer cols
local function border_padding(border)
    if not border or border == 'none' or border == '' then
        return 0, 0
    end
    if border == 'shadow' then
        return 1, 1
    end
    return 2, 2
end

---@class bilayer.ObstacleBounds
---@field below integer Last display row below the cursor line covered by an overlapping obstacle (0 if none).
---@field above integer Highest display row above the cursor line covered by an overlapping obstacle (0 if none).
---@field menu_below boolean Whether a completion menu or popup covers rows below the cursor.
---@field menu_above boolean Whether a completion menu or popup covers rows above the cursor.
---@field clamped_col integer Cursor-relative column offset (<= 0) keeping the float inside the editor width.

---Measure screen rows below and above the cursor occupied by completion menus
---(builtin pum, blink.cmp menu/docs/signature, nvim-cmp, and cursor-adjacent floats)
---that horizontally overlap a floating window of width `float_width`.
---@param exclude? integer Another float to leave out as well as the list itself.
---@param float_width? integer Total outer width (including border) of the float being placed.
---@return bilayer.ObstacleBounds
function M.obstacle_bounds(exclude, float_width)
    local win_pos = api.nvim_win_get_position(0)
    local cursor_row = win_pos[1] + vim.fn.winline() - 1
    local cursor_col = win_pos[2] + vim.fn.wincol() - 1
    local total_width = math.max(float_width or 1, 1)

    -- Clamp column leftward when the float would extend past the right edge of the editor.
    local max_left = math.max(0, vim.o.columns - total_width - 1)
    local clamped_col = cursor_col > max_left and (max_left - cursor_col) or 0
    local float_left = cursor_col + clamped_col
    local float_right = float_left + total_width

    local occupied_below = 0
    local occupied_above = 0

    if vim.fn.pumvisible() == 1 then
        local pos = vim.fn.pum_getpos()
        local row = pos.row or 0
        local height = pos.height or 0
        local col = pos.col or cursor_col
        local width = pos.width or total_width

        if row > 0 and height > 0 then
            local overlaps_x = width <= 0 or (col < float_right and (col + width) > float_left)
            if overlaps_x then
                local top = row - cursor_row
                local bottom = top + height - 1
                if top >= 0 and bottom > occupied_below then
                    occupied_below = bottom
                elseif bottom < 0 and -top > occupied_above then
                    occupied_above = -top
                end
            end
        else
            local items = vim.fn.complete_info({ 'items' }).items or {}
            local count = #items
            local limit = vim.o.pumheight
            if limit > 0 and count > limit then
                count = limit
            end
            occupied_below = count
        end
    end

    local blink_wins = blink_window_ids()
    for _, win in ipairs(api.nvim_list_wins()) do
        if win ~= state.winid and win ~= exclude and api.nvim_win_is_valid(win) then
            local config = api.nvim_win_get_config(win)
            if config.relative and config.relative ~= '' and not config.external then
                local bufnr = api.nvim_win_get_buf(win)
                local ft = vim.bo[bufnr].filetype or ''
                local is_known_menu = blink_wins[win] == true or MENU_FILETYPES[ft] == true

                local pos = api.nvim_win_get_position(win)
                local b_rows, b_cols = border_padding(config.border)
                local outer_h = api.nvim_win_get_height(win) + b_rows
                local outer_w = api.nvim_win_get_width(win) + b_cols
                local anchor = config.anchor or 'NW'
                local top_screen = anchor:sub(1, 1) == 'S' and (pos[1] - outer_h) or pos[1]
                local left_screen = anchor:sub(2, 2) == 'E' and (pos[2] - outer_w) or pos[2]

                local obs_top = top_screen - cursor_row
                local obs_bottom = obs_top + outer_h - 1
                local obs_left = left_screen
                local obs_right = left_screen + outer_w

                local overlaps_x = float_width == nil or (obs_left < float_right and obs_right > float_left)
                if overlaps_x then
                    local near_below = obs_top >= 0 and (is_known_menu or obs_top <= 1)
                    local near_above = obs_top < 0 and obs_bottom <= 0 and (is_known_menu or obs_bottom >= -2)
                    if near_below and obs_bottom > occupied_below then
                        occupied_below = obs_bottom
                    elseif near_above and -obs_top > occupied_above then
                        occupied_above = -obs_top
                    end
                end
            end
        end
    end

    return {
        below = occupied_below,
        above = occupied_above,
        menu_below = occupied_below > 0,
        menu_above = occupied_above > 0,
        clamped_col = clamped_col,
    }
end

---The last display row below the cursor line that an open completion menu
---covers.
---
---The row just below the cursor line is one, and zero means no menu covers a
---row there. A completion menu starts at the cursor, so a float that starts
---above the cursor line or further down is not taken for one.
---@param exclude? integer Another float to leave out as well as the list itself.
---@return integer
function M.menu_rows_below_cursor(exclude)
    return M.obstacle_bounds(exclude, nil).below
end

---Where the list is drawn, as a row offset from the cursor line and an anchor.
---@param occupied integer Last row below the cursor line a completion menu covers.
---@param below integer Rows the suggestion takes, counting its own cursor line.
---@param height integer Rows in the list.
---@param room integer Rows in the window below the cursor line.
---@return integer row Offset from the cursor line.
---@return string anchor 'NW' draws downwards, 'SW' draws upwards.
function M.place(occupied, below, height, room)
    -- Keep below the suggestion, and below a menu that sits under it.
    local top = below
    if occupied > 0 then
        top = math.max(below, occupied + 1)
    end

    if room >= top + height then
        return top, 'NW'
    end

    return -below - 1, 'SW'
end

---Place a floating window below or above the cursor while avoiding both below-
---and above-cursor obstacles (such as blink.cmp menu, docs, and signature windows).
---Returns nil when neither side has unobstructed room.
---@param bounds bilayer.ObstacleBounds
---@param below integer Rows the suggestion takes, counting its own cursor line.
---@param total_height integer Outer height of the float including borders.
---@param room_below integer Screen rows available below the cursor line.
---@param room_above integer Screen rows available above the cursor line.
---@return integer? row Offset from the cursor line.
---@return string? anchor 'NW' draws downwards, 'SW' draws upwards.
function M.place_around(bounds, below, total_height, room_below, room_above)
    local top = bounds.below > 0 and math.max(below, bounds.below + 1) or below
    if room_below >= top + total_height then
        return top, 'NW'
    end

    -- Above the cursor: anchor='SW' with row=0 places the bottom edge on cursor_row - 1.
    local above_row = bounds.above > 0 and -bounds.above or 0
    if room_above >= -above_row + total_height then
        return above_row, 'SW'
    end

    return nil, nil
end

---Highlight keycap tokens (like `<C-y>` or `<C-]>`) inside a single line.
---@param bufnr integer
---@param row integer Zero-based line index.
---@param line string
---@param group string
local function highlight_keys(bufnr, row, line, group)
    local init = 1
    while true do
        local s, e = line:find('<[^%s>]+>', init)
        if not s then
            break
        end
        api.nvim_buf_set_extmark(bufnr, ns, row, s - 1, {
            end_row = row,
            end_col = e,
            hl_group = group,
            priority = 120,
        })
        init = e + 1
    end
end

---@param view bilayer.CandidatesView
---@return boolean shown
function M.show(view)
    if not view or not view.items or #view.items == 0 then
        M.hide()
        return false
    end

    define_highlights()

    local lines, selected_row, footer_row, badge_cols = compose(view)
    local border = view.border ~= nil and view.border or 'rounded'
    local b_rows, b_cols = border_padding(border)
    local max_width = math.min(view.max_width or 80, math.max(12, vim.o.columns - 4 - b_cols))

    -- Fit every row to the window, then let the longest decide the width.
    local width = 0
    for i, line in ipairs(lines) do
        local room = max_width
        if i == #lines and footer_row then
            room = math.max(max_width, width)
        end
        lines[i] = truncate(line, room)
        width = math.max(width, vim.fn.strdisplaywidth(lines[i]))
    end
    -- Keep one cell of right breathing room inside the panel without mutating line text.
    width = math.max(width + 1, 14)
    width = math.min(width, math.max(max_width, 14))

    local height = #lines
    local below = view.below or 0
    local winline = vim.fn.winline()
    local room_below = api.nvim_win_get_height(0) - winline
    local room_above = api.nvim_win_get_position(0)[1] + winline - 1
    local bounds = M.obstacle_bounds(view.exclude, width + b_cols)
    local row, anchor = M.place_around(bounds, below, height + b_rows, room_below, room_above)
    if not row or not anchor then
        M.hide()
        return false
    end

    local signature = table.concat(lines, '\n')
        .. '|'
        .. tostring(selected_row)
        .. '|'
        .. tostring(width)
        .. '|'
        .. tostring(row)
        .. '|'
        .. tostring(bounds.clamped_col)
        .. '|'
        .. anchor
        .. '|'
        .. tostring(border)

    local bufnr = ensure_buffer()
    local winid = state.winid

    if M.is_open() and state.drawn == signature then
        return true
    end

    local config = {
        relative = 'cursor',
        row = row,
        col = bounds.clamped_col,
        width = width,
        height = height,
        anchor = anchor,
        style = 'minimal',
        border = border,
        focusable = false,
        noautocmd = true,
        zindex = 45,
    }

    vim.bo[bufnr].modifiable = true
    api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].modifiable = false

    api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)

    for i = 0, #lines - 1 do
        local line = lines[i + 1]
        if i == selected_row then
            api.nvim_buf_set_extmark(bufnr, ns, i, 0, {
                end_row = i + 1,
                end_col = 0,
                hl_group = 'BilayerCandidatesSelected',
                hl_eol = true,
                priority = 100,
            })
        elseif i == footer_row then
            api.nvim_buf_set_extmark(bufnr, ns, i, 0, {
                end_row = i + 1,
                end_col = 0,
                hl_group = 'BilayerCandidatesFooter',
                hl_eol = true,
                priority = 100,
            })
            highlight_keys(bufnr, i, line, 'BilayerCandidatesKey')
        else
            -- Dim the leading row index (` 1 `) so code previews stand out cleanly.
            local idx_end = line:find('%s%s', 2)
            if idx_end then
                api.nvim_buf_set_extmark(bufnr, ns, i, 0, {
                    end_row = i,
                    end_col = idx_end,
                    hl_group = 'BilayerCandidatesIndex',
                    priority = 110,
                })
            end
        end

        local badge_col = badge_cols[i]
        if badge_col and badge_col < #line and i ~= selected_row then
            api.nvim_buf_set_extmark(bufnr, ns, i, badge_col, {
                end_row = i,
                end_col = #line,
                hl_group = 'BilayerCandidatesBadge',
                priority = 115,
            })
        end
    end

    if winid and api.nvim_win_is_valid(winid) then
        api.nvim_win_set_config(winid, config)
    else
        state.winid = api.nvim_open_win(bufnr, false, config)
        winid = state.winid
    end

    vim.wo[winid].winhl = 'Normal:BilayerCandidates,FloatBorder:BilayerCandidatesBorder'
    vim.wo[winid].winblend = view.blend ~= nil and view.blend or 0

    state.drawn = signature

    return true
end

---The window the list is drawn in, or nil when it is not on screen.
---@return integer?
function M.winid()
    if M.is_open() then
        return state.winid
    end
    return nil
end

---The buffer the list is drawn in, or nil before it was drawn once.
---@return integer?
function M.bufnr()
    if state.bufnr and api.nvim_buf_is_valid(state.bufnr) then
        return state.bufnr
    end
    return nil
end

return M
