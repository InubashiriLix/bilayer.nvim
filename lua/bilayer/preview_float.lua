---A compact, non-focusable floating AI preview card shown when the inline
---virtual-text slot is occupied (for example by blink.cmp's ghost text) or
---when a completion menu below the cursor would hide a leading-newline
---suggestion.
local M = {}

local api = vim.api
local candidates = require 'bilayer.candidates'

local ns = api.nvim_create_namespace 'bilayer.preview_float'

local state = {
    ---@type integer?
    bufnr = nil,
    ---@type integer?
    winid = nil,
    ---@type string?
    drawn = nil,
}

local BOLD_BORDER = { '┏', '━', '┓', '┃', '┛', '━', '┗', '┃' }
local PADDED_BORDER = { ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ' }

local function define_highlights()
    local groups = {
        BilayerPreviewFloat = { link = 'NormalFloat' },
        BilayerPreviewBorder = { link = 'FloatBorder' },
        BilayerPreviewTitle = { link = 'Special' },
        BilayerPreviewText = { link = 'BilayerVirtualText' },
        BilayerPreviewFooter = { link = 'BilayerVirtualTextHint' },
        BilayerPreviewKey = { link = 'BilayerVirtualTextHintKey' },
    }

    for name, hl in pairs(groups) do
        if vim.tbl_isempty(api.nvim_get_hl(0, { name = name })) then
            api.nvim_set_hl(0, name, hl)
        end
    end
end

---Resolve a user border setting into Neovim border geometry and title support.
---@param border any
---@return any resolved_border
---@return integer b_rows
---@return integer b_cols
---@return boolean has_title
function M.resolve_border(border)
    if border == nil then
        return 'rounded', 2, 2, true
    end
    if border == 'none' or border == '' or border == false then
        return 'none', 0, 0, false
    end
    if border == 'padded' then
        return PADDED_BORDER, 2, 2, false
    end
    if border == 'shadow' then
        return 'shadow', 1, 1, false
    end
    if border == 'bold' then
        return BOLD_BORDER, 2, 2, true
    end
    return border, 2, 2, true
end

---Cut text to the given number of screen cells, marking the cut with `…`.
---@param text string
---@param cells integer
---@return string
local function truncate(text, cells)
    if cells <= 1 then
        return '…'
    end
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
        parts[#parts + 1] = char
    end
    return table.concat(parts) .. '…'
end

---@param keymap? { accept?: string, accept_word?: string, dismiss?: string }
---@return string?
local function footer_text(keymap)
    if type(keymap) ~= 'table' then
        return nil
    end
    local parts = {}
    if keymap.accept then
        parts[#parts + 1] = keymap.accept .. ' accept'
    end
    if keymap.accept_word then
        parts[#parts + 1] = keymap.accept_word .. ' word'
    end
    if keymap.dismiss then
        parts[#parts + 1] = keymap.dismiss .. ' dismiss'
    end
    if #parts == 0 then
        return nil
    end
    return ' ' .. table.concat(parts, ' · ')
end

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

---@class bilayer.PreviewFloatView
---@field text string
---@field annot? string
---@field max_lines? integer
---@field max_width? integer
---@field border? string|string[]|boolean
---@field blend? integer
---@field keymap? { accept?: string, accept_word?: string, dismiss?: string }
---@field exclude? integer

---Show or update the floating AI preview card around cursor-adjacent obstacles.
---Returns false when there is no unobstructed vertical space above or below.
---@param view bilayer.PreviewFloatView
---@return boolean shown
function M.show(view)
    if not view or type(view.text) ~= 'string' or view.text == '' then
        M.hide()
        return false
    end

    define_highlights()

    local raw_lines = vim.split(view.text, '\n', { plain = true })
    if #raw_lines > 1 and raw_lines[#raw_lines] == '' then
        table.remove(raw_lines)
    end

    local leading_nl = false
    if #raw_lines > 1 and raw_lines[1] == '' then
        table.remove(raw_lines, 1)
        leading_nl = true
    end
    if #raw_lines == 0 then
        M.hide()
        return false
    end

    local max_lines = math.max(view.max_lines or 6, 1)
    local omitted = math.max(0, #raw_lines - max_lines)
    local code_lines = {}
    local tabstop = math.max(vim.bo.tabstop or 4, 1)
    for i = 1, math.min(#raw_lines, max_lines) do
        local expanded = raw_lines[i]:gsub('\t', string.rep(' ', tabstop))
        if i == 1 and leading_nl then
            expanded = '↵ ' .. expanded
        end
        code_lines[#code_lines + 1] = ' ' .. expanded
    end

    local resolved_border, b_rows, b_cols, has_title = M.resolve_border(view.border)
    local max_width = math.min(view.max_width or 72, math.max(16, vim.o.columns - 4 - b_cols))

    local title_text = (view.annot and view.annot ~= '') and (' ✦ AI ' .. view.annot .. ' ') or ' ✦ AI '

    local lines = {}
    local header_row = nil
    if not has_title then
        header_row = 0
        lines[#lines + 1] = vim.trim(title_text) == '✦ AI' and ' ✦ AI' or (' ✦ AI ' .. view.annot)
    end

    local code_start = #lines
    for _, line in ipairs(code_lines) do
        lines[#lines + 1] = line
    end
    local code_end = #lines - 1

    local more_row = nil
    if omitted > 0 then
        more_row = #lines
        lines[#lines + 1] = (' … (+%d more %s)'):format(omitted, omitted == 1 and 'line' or 'lines')
    end

    local footer_row = nil
    local footer = footer_text(view.keymap)
    if footer then
        footer_row = #lines
        lines[#lines + 1] = footer
    end

    local width = 0
    for i, line in ipairs(lines) do
        lines[i] = truncate(line, max_width)
        width = math.max(width, vim.fn.strdisplaywidth(lines[i]))
    end
    width = math.max(width + 1, 18)
    width = math.min(width, math.max(max_width, 18))

    local height = #lines
    local total_height = height + b_rows
    local total_width = width + b_cols

    local winline = vim.fn.winline()
    local room_below = api.nvim_win_get_height(0) - winline
    local room_above = api.nvim_win_get_position(0)[1] + winline - 1
    local bounds = candidates.obstacle_bounds(view.exclude, total_width)

    local row, anchor
    if bounds.menu_below then
        -- Prefer the side opposite an open below-cursor menu so the card stays close to the cursor.
        local above_row = bounds.above > 0 and -bounds.above or 0
        if room_above >= -above_row + total_height then
            row, anchor = above_row, 'SW'
        else
            local below_top = math.max(1, bounds.below + 1)
            if room_below >= below_top + total_height then
                row, anchor = below_top, 'NW'
            end
        end
    else
        row, anchor = candidates.place_around(bounds, 1, total_height, room_below, room_above)
    end

    if not row or not anchor then
        M.hide()
        return false
    end

    local signature = table.concat({
        table.concat(lines, '\n'),
        tostring(row),
        tostring(bounds.clamped_col),
        anchor,
        tostring(view.border),
        tostring(view.blend or 0),
    }, '|')

    if state.drawn == signature and state.winid and api.nvim_win_is_valid(state.winid) then
        return true
    end

    local bufnr = state.bufnr
    if not bufnr or not api.nvim_buf_is_valid(bufnr) then
        bufnr = api.nvim_create_buf(false, true)
        vim.bo[bufnr].bufhidden = 'hide'
        state.bufnr = bufnr
    end

    vim.bo[bufnr].modifiable = true
    api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].modifiable = false

    api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    if header_row ~= nil then
        api.nvim_buf_set_extmark(bufnr, ns, header_row, 0, {
            end_row = header_row,
            end_col = #lines[header_row + 1],
            hl_group = 'BilayerPreviewTitle',
            priority = 110,
        })
    end
    for r = code_start, code_end do
        api.nvim_buf_set_extmark(bufnr, ns, r, 0, {
            end_row = r,
            end_col = #lines[r + 1],
            hl_group = 'BilayerPreviewText',
            priority = 100,
        })
    end
    if more_row ~= nil then
        api.nvim_buf_set_extmark(bufnr, ns, more_row, 0, {
            end_row = more_row,
            end_col = #lines[more_row + 1],
            hl_group = 'BilayerPreviewFooter',
            priority = 100,
        })
    end
    if footer_row ~= nil then
        api.nvim_buf_set_extmark(bufnr, ns, footer_row, 0, {
            end_row = footer_row,
            end_col = #lines[footer_row + 1],
            hl_group = 'BilayerPreviewFooter',
            priority = 100,
        })
        highlight_keys(bufnr, footer_row, lines[footer_row + 1], 'BilayerPreviewKey')
    end

    local win_config = {
        relative = 'cursor',
        row = row,
        col = bounds.clamped_col,
        width = width,
        height = height,
        anchor = anchor,
        style = 'minimal',
        border = resolved_border,
        focusable = false,
        noautocmd = true,
        zindex = 45,
    }
    if has_title then
        win_config.title = title_text
        win_config.title_pos = 'left'
    end

    local winid = state.winid
    if winid and api.nvim_win_is_valid(winid) then
        api.nvim_win_set_config(winid, win_config)
    else
        state.winid = api.nvim_open_win(bufnr, false, win_config)
        winid = state.winid
    end

    vim.wo[winid].winblend = view.blend or 0
    vim.wo[winid].winhl = 'Normal:BilayerPreviewFloat,FloatBorder:BilayerPreviewBorder,FloatTitle:BilayerPreviewTitle'
    state.drawn = signature
    return true
end

function M.hide()
    if state.winid and api.nvim_win_is_valid(state.winid) then
        api.nvim_win_close(state.winid, true)
    end
    state.winid = nil
    state.drawn = nil
end

---@return boolean
function M.is_open()
    return state.winid ~= nil and api.nvim_win_is_valid(state.winid)
end

---@return integer?
function M.winid()
    return M.is_open() and state.winid or nil
end

---@return integer?
function M.bufnr()
    return (state.bufnr and api.nvim_buf_is_valid(state.bufnr)) and state.bufnr or nil
end

return M
