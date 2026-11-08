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
        BilayerCandidates = { link = 'Pmenu' },
        BilayerCandidatesSelected = { link = 'PmenuSel' },
        BilayerCandidatesBorder = { link = 'FloatBorder' },
        BilayerCandidatesFooter = { link = 'Comment' },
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

---The first line of a suggestion, which is what a list row can show.
---@param suggestion string
---@return string
local function first_line(suggestion)
    return vim.split(suggestion, '\n', { plain = true })[1] or ''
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
---@field blend? integer How much of what is under it shows through, 0 to 100.
---@field keys? { next?: string, prev?: string, accept?: string }
---@field exclude? integer A float of another module to leave out when finding room.

---@param view bilayer.CandidatesView
---@return string[] lines
---@return integer? selected_row Zero-based row of the chosen candidate.
---@return integer? footer_row
local function compose(view)
    local lines = {}

    for i, suggestion in ipairs(view.items) do
        table.insert(lines, (' %d  %s'):format(i, first_line(suggestion)))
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

    return lines, selected_row, footer_row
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

---The last display row below the cursor line that an open completion menu
---covers.
---
---The row just below the cursor line is one, and zero means no menu covers a
---row there. A completion menu starts at the cursor, so a float that starts
---above the cursor line or further down is not taken for one.
---@param exclude? integer Another float to leave out as well as the list itself.
---@return integer
function M.menu_rows_below_cursor(exclude)
    local cursor_row = api.nvim_win_get_position(0)[1] + vim.fn.winline() - 1
    local occupied = 0

    if vim.fn.pumvisible() == 1 then
        local pos = vim.fn.pum_getpos()
        local row = pos.row or 0
        local height = pos.height or 0

        if row > 0 and height > 0 then
            local top = row - cursor_row
            if top >= 0 then
                occupied = top + height - 1
            end
        else
            -- A session without a screen may not report where the menu is.
            -- Count the items it would show instead.
            local items = vim.fn.complete_info({ 'items' }).items or {}
            local count = #items
            local limit = vim.o.pumheight
            if limit > 0 and count > limit then
                count = limit
            end
            occupied = count
        end
    end

    for _, win in ipairs(api.nvim_list_wins()) do
        -- The list itself is a float under the cursor, and it must not make
        -- room for itself on every redraw.
        if win ~= state.winid and win ~= exclude then
            local config = api.nvim_win_get_config(win)
            local top = api.nvim_win_get_position(win)[1] - cursor_row
            local border_rows = config.border and config.border ~= 'none' and config.border ~= '' and 2 or 0

            if config.relative and config.relative ~= '' and not config.external and top >= 0 and top <= 1 then
                local bottom = top + api.nvim_win_get_height(win) + border_rows - 1
                if bottom > occupied then
                    occupied = bottom
                end
            end
        end
    end

    return occupied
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

---@param view bilayer.CandidatesView
---@return boolean shown
function M.show(view)
    if not view or not view.items or #view.items == 0 then
        M.hide()
        return false
    end

    define_highlights()

    local lines, selected_row, footer_row = compose(view)
    local max_width = math.min(view.max_width or 80, vim.o.columns - 4)

    -- Fit every row to the window, then let the longest decide the width.
    local width = 0
    for i, line in ipairs(lines) do
        local room = max_width
        if i == #lines and footer_row then
            -- The footer may only be as wide as the rows themselves, so that a
            -- long key name does not stretch the window.
            room = math.max(max_width, width)
        end
        lines[i] = truncate(line, room)
        width = math.max(width, vim.fn.strdisplaywidth(lines[i]))
    end
    width = math.max(width, 12)
    width = math.min(width, math.max(max_width, 12))

    local height = #lines
    local below = view.below or 0
    local room = api.nvim_win_get_height(0) - vim.fn.winline()
    local row, anchor = M.place(M.menu_rows_below_cursor(view.exclude), below, height, room)

    local signature = table.concat(lines, '\n')
    signature = signature .. '|' .. tostring(selected_row) .. '|' .. tostring(width)
    signature = signature .. '|' .. tostring(row) .. '|' .. anchor

    local bufnr = ensure_buffer()
    local winid = state.winid

    -- Nothing changed since the last draw. Redrawing a floating window makes
    -- it flicker.
    if M.is_open() and state.drawn == signature then
        return true
    end

    local config = {
        relative = 'cursor',
        row = row,
        col = 0,
        width = width,
        height = height,
        anchor = anchor,
        style = 'minimal',
        border = 'none',
        focusable = false,
        noautocmd = true,
        zindex = 60,
    }

    vim.bo[bufnr].modifiable = true
    api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].modifiable = false

    api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)

    local function highlight(row, group)
        api.nvim_buf_set_extmark(bufnr, ns, row, 0, {
            end_row = row + 1,
            end_col = 0,
            hl_group = group,
        })
    end

    if selected_row then
        highlight(selected_row, 'BilayerCandidatesSelected')
    end
    if footer_row then
        highlight(footer_row, 'BilayerCandidatesFooter')
    end

    if winid and api.nvim_win_is_valid(winid) then
        api.nvim_win_set_config(winid, config)
    else
        state.winid = api.nvim_open_win(bufnr, false, config)
        winid = state.winid
    end

    vim.wo[winid].winhl = 'Normal:BilayerCandidates'
    vim.wo[winid].winblend = view.blend or 20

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
