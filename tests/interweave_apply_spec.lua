-- Applying a prediction must not touch the buffer when nothing really changes.
local helpers = require 'tests.helpers'

local cases = {}
local function case(name, run)
    cases[#cases + 1] = { name = 'interweave apply: ' .. name, run = run }
end

---@return table interweave module with a configured root
local function setup()
    helpers.setup_root_config { provider = 'fake' }
    return require 'bilayer.interweave'
end

case('writing identical lines leaves the buffer untouched', function()
    local interweave = setup()
    local bufnr = helpers.create_buffer { 'local a = 1', 'local b = 2' }
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    local modified = vim.bo[bufnr].modified

    helpers.expect_truthy(interweave._apply_lines(bufnr, 0, 2, { 'local a = 1', 'local b = 2' }))
    helpers.expect_equal(vim.api.nvim_buf_get_changedtick(bufnr), tick)
    helpers.expect_equal(vim.bo[bufnr].modified, modified)
    helpers.delete_buffer(bufnr)
end)

case('a real change is written and the result is verified', function()
    local interweave = setup()
    local bufnr = helpers.create_buffer { 'local a = 1', 'local b = 2', 'local c = 3' }

    helpers.expect_truthy(interweave._apply_lines(bufnr, 0, 3, { 'local a = 1', 'local b = 20', 'local c = 3' }))
    helpers.expect_equal(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), {
        'local a = 1',
        'local b = 20',
        'local c = 3',
    })

    helpers.expect_truthy(interweave._apply_lines(bufnr, 0, 3, { 'local a = 1', 'local b = 20' }))
    helpers.expect_equal(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { 'local a = 1', 'local b = 20' })
    helpers.delete_buffer(bufnr)
end)

case('a write that ends up different is rolled back', function()
    local interweave = setup()
    local bufnr = helpers.create_buffer { 'local a = 1', 'local b = 2' }
    local original = vim.api.nvim_buf_set_lines
    local tampered = false
    vim.api.nvim_buf_set_lines = function(buf, start_row, end_row, strict, lines)
        original(buf, start_row, end_row, strict, lines)
        if not tampered then
            tampered = true
            original(buf, start_row, start_row + 1, strict, { 'tampered' })
        end
    end

    local ok, err = xpcall(function()
        helpers.expect_falsy(interweave._apply_lines(bufnr, 0, 2, { 'local a = 1', 'local b = 3' }))
        helpers.expect_equal(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), { 'local a = 1', 'local b = 2' })
    end, debug.traceback)
    vim.api.nvim_buf_set_lines = original
    helpers.delete_buffer(bufnr)
    if not ok then
        error(err)
    end
end)

return cases
