---Compact floating box displaying a cross-file Next Edit prediction.
local M = {}

local api = vim.api
local candidates = require 'bilayer.candidates'
local preview_float = require 'bilayer.preview_float'

local ns = api.nvim_create_namespace 'bilayer.next_edit.cross_file_box'

local state = {
    ---@type integer?
    bufnr = nil,
    ---@type integer?
    winid = nil,
    ---@type table?
    prediction = nil,
}

local function define_highlights()
    local groups = {
        BilayerNextEditBox = { link = 'NormalFloat' },
        BilayerNextEditBoxBorder = { link = 'FloatBorder' },
        BilayerNextEditBoxTitle = { link = 'Special' },
        BilayerNextEditBoxPath = { link = 'Directory' },
        BilayerNextEditBoxFooter = { link = 'Comment' },
    }
    for name, hl in pairs(groups) do
        if vim.tbl_isempty(api.nvim_get_hl(0, { name = name })) then
            api.nvim_set_hl(0, name, hl)
        end
    end
end

---@param text string
---@param max_width integer
---@return string
local function truncate(text, max_width)
    if vim.fn.strdisplaywidth(text) <= max_width then
        return text
    end
    local clipped = ''
    for idx = 1, vim.fn.strchars(text) do
        local ch = vim.fn.strcharpart(text, idx - 1, 1)
        if vim.fn.strdisplaywidth(clipped .. ch .. '…') > max_width then
            break
        end
        clipped = clipped .. ch
    end
    return clipped .. '…'
end

---@param prediction table
---@param opts? table
---@return boolean
function M.show(prediction, opts)
    if type(prediction) ~= 'table' or not prediction.cross_file then
        return false
    end
    opts = opts or {}
    define_highlights()

    local max_width = math.max(24, opts.max_width or 64)
    local max_lines = math.max(2, opts.max_lines or 8)
    local resolved_border, b_rows, b_cols, has_title = preview_float.resolve_border(opts.border)
    local title_text = opts.title or '✦ Next Edit'

    local lines = {}
    local line_hls = {}
    local path_label = ('%s:%d'):format(prediction.rel_path or prediction.target_path or '', prediction.first_row or 1)
    if has_title then
        table.insert(lines, truncate(path_label, max_width))
    else
        table.insert(lines, truncate(('%s · %s'):format(title_text, path_label), max_width))
    end
    line_hls[#lines] = 'BilayerNextEditBoxPath'

    local diff_items = prediction.preview_diff or {}
    local diff_count = math.min(#diff_items, max_lines)
    for i = 1, diff_count do
        local item = diff_items[i]
        table.insert(lines, truncate(item.text or '', max_width))
        line_hls[#lines] = item.kind == 'del' and 'BilayerInterweaveDelete' or 'BilayerInterweaveAdd'
    end

    local jump_key = opts.jump_key or '<A-a>'
    local dismiss_key = opts.dismiss_key or '<A-x>'
    local footer = truncate(('%s jump & preview  ·  %s dismiss'):format(jump_key, dismiss_key), max_width)
    table.insert(lines, footer)
    line_hls[#lines] = 'BilayerNextEditBoxFooter'

    local content_width = 1
    for _, line in ipairs(lines) do
        content_width = math.max(content_width, vim.fn.strdisplaywidth(line))
    end
    content_width = math.min(max_width, content_width)
    local content_height = #lines

    local editor_cols = vim.o.columns
    local editor_lines = math.max(4, vim.o.lines - vim.o.cmdheight - 1)
    local total_w = math.min(content_width + b_cols, math.max(12, editor_cols - 2))
    local total_h = math.min(content_height + b_rows, math.max(4, editor_lines - 1))

    local win_cfg = {
        width = math.max(1, total_w - b_cols),
        height = math.max(1, total_h - b_rows),
        style = 'minimal',
        border = resolved_border,
        focusable = false,
        noautocmd = true,
        zindex = 65,
    }
    if has_title then
        win_cfg.title = { { ' ' .. title_text .. ' ', 'BilayerNextEditBoxTitle' } }
        win_cfg.title_pos = 'left'
    end

    local placed = false
    if opts.position == 'cursor' then
        local winline = vim.fn.winline()
        local room_below = api.nvim_win_get_height(0) - winline
        local room_above = api.nvim_win_get_position(0)[1] + winline - 1
        local bounds = candidates.obstacle_bounds(state.winid, total_w)
        local row, anchor
        if bounds.menu_below then
            local above_row = bounds.above > 0 and -bounds.above or 0
            if room_above >= -above_row + total_h then
                row, anchor = above_row, 'SW'
            else
                local below_top = math.max(1, bounds.below + 1)
                if room_below >= below_top + total_h then
                    row, anchor = below_top, 'NW'
                end
            end
        else
            row, anchor = candidates.place_around(bounds, 1, total_h, room_below, room_above)
        end
        if row and anchor then
            win_cfg.relative = 'cursor'
            win_cfg.anchor = anchor
            win_cfg.row = row
            win_cfg.col = bounds.clamped_col or 0
            placed = true
        end
    end
    if not placed then
        win_cfg.relative = 'win'
        win_cfg.anchor = 'NE'
        win_cfg.row = 0
        win_cfg.col = math.max(1, api.nvim_win_get_width(0) - 1)
    end

    if not (state.bufnr and api.nvim_buf_is_valid(state.bufnr)) then
        state.bufnr = api.nvim_create_buf(false, true)
        vim.bo[state.bufnr].bufhidden = 'hide'
        vim.bo[state.bufnr].buftype = 'nofile'
        vim.bo[state.bufnr].modifiable = true
    end

    api.nvim_buf_set_lines(state.bufnr, 0, -1, false, lines)
    api.nvim_buf_clear_namespace(state.bufnr, ns, 0, -1)
    for row_idx, hl_group in pairs(line_hls) do
        api.nvim_buf_set_extmark(state.bufnr, ns, row_idx - 1, 0, {
            end_row = row_idx - 1,
            end_col = #lines[row_idx],
            hl_group = hl_group,
        })
    end

    if state.winid and api.nvim_win_is_valid(state.winid) then
        api.nvim_win_set_config(state.winid, win_cfg)
    else
        state.winid = api.nvim_open_win(state.bufnr, false, win_cfg)
    end
    vim.wo[state.winid].winblend = opts.blend or 0
    vim.wo[state.winid].wrap = false
    vim.wo[state.winid].winhl = 'NormalFloat:BilayerNextEditBox,FloatBorder:BilayerNextEditBoxBorder'
    state.prediction = prediction
    return true
end

function M.hide()
    if state.winid and api.nvim_win_is_valid(state.winid) then
        pcall(api.nvim_win_close, state.winid, true)
    end
    state.winid = nil
    state.prediction = nil
end

---@return boolean
function M.is_open()
    return state.winid ~= nil and api.nvim_win_is_valid(state.winid)
end

---@return table?
function M.current()
    return M.is_open() and state.prediction or nil
end

---@return integer?
function M.bufnr()
    return state.bufnr
end

---@return integer?
function M.winid()
    return state.winid
end

return M
