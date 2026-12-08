-- A preview must never move the text under the user's eyes.
local helpers = require 'tests.helpers'

local cases = {}
local function case(name, run)
    cases[#cases + 1] = { name = 'interweave viewport: ' .. name, run = run }
end

---@param count integer
---@return string[]
local function numbered_lines(count)
    local lines = {}
    for index = 1, count do
        lines[index] = ('local row_%03d = %d'):format(index, index)
    end
    return lines
end

case('a tall insertion keeps the top line and the cursor row', function()
    helpers.setup_root_config {
        provider = 'fake',
        interweave = { preview = { max_rows = 12 } },
        next_edit = { ui = { sign = { reserve_column = false } } },
    }
    local preview = require 'bilayer.interweave.preview'
    local original = numbered_lines(60)
    local bufnr = helpers.create_buffer(original, { 55, 0 })
    vim.cmd 'normal! zt'
    vim.api.nvim_win_set_cursor(0, { 55, 0 })
    vim.cmd 'redraw'

    local proposed = vim.deepcopy(original)
    local inserted = {}
    for index = 1, 20 do
        inserted[index] = ('local extra_%02d = %d'):format(index, index)
    end
    vim.list_extend(proposed, inserted, 55)

    local view = vim.fn.winsaveview()
    local winline = vim.fn.winline()
    preview.render(bufnr, {
        range = { start_row = 55, end_row = 55 },
        original_lines = original,
        proposed_lines = proposed,
        proposed_cursor = { row_offset = 0, col = 0 },
        next_edit_snapshot = { bufnr = bufnr },
    })

    helpers.expect_equal(vim.fn.winsaveview().topline, view.topline)
    helpers.expect_equal(vim.fn.winline(), winline)
    preview.clear(bufnr, { extmark_ids = {} })
    helpers.delete_buffer(bufnr)
end)

case('a hunk off screen adds no virtual lines', function()
    helpers.setup_root_config {
        provider = 'fake',
        interweave = { preview = { max_rows = 12 } },
        next_edit = { ui = { sign = { reserve_column = false } } },
    }
    local preview = require 'bilayer.interweave.preview'
    local original = numbered_lines(80)
    local bufnr = helpers.create_buffer(original, { 10, 0 })
    vim.api.nvim_win_set_cursor(0, { 10, 0 })
    vim.cmd 'normal! zt'
    vim.cmd 'redraw'

    local proposed = vim.deepcopy(original)
    table.insert(proposed, 70, 'local far_away = 1')

    local view = vim.fn.winsaveview()
    preview.render(bufnr, {
        range = { start_row = 69, end_row = 69 },
        original_lines = original,
        proposed_lines = proposed,
        proposed_cursor = { row_offset = 0, col = 0 },
        next_edit_snapshot = { bufnr = bufnr },
    })

    helpers.expect_equal(vim.fn.winsaveview().topline, view.topline)
    preview.clear(bufnr, { extmark_ids = {} })
    helpers.delete_buffer(bufnr)
end)

return cases
