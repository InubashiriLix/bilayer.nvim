local helpers = require 'tests.helpers'

--- Run a collector check with an in-memory server and no parser.
---@param run fun(lsp: table, state: table)
local function with_collector(run)
    helpers.setup_root_config {
        context_providers = {
            lsp = { enable = true, symbols = false, hover = false, call_signature = true },
        },
    }
    local parser, request, diagnostic = vim.treesitter.get_parser, vim.lsp.buf_request_sync, vim.diagnostic.get
    local state = { diagnostics = {}, positions = {}, signature = 'fn helper(value: First)' }
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.treesitter.get_parser = function()
        return nil
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.diagnostic.get = function()
        return state.diagnostics
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.buf_request_sync = function(_, method, params)
        if method == 'textDocument/definition' then
            table.insert(state.positions, params.position.character)
        elseif method == 'textDocument/hover' then
            return { [1] = { result = { contents = state.signature } } }
        end
    end
    local buffers = vim.api.nvim_list_bufs()
    local ok, err = xpcall(function()
        run(helpers.reload 'bilayer.context.lsp', state)
    end, debug.traceback)
    vim.treesitter.get_parser, vim.lsp.buf_request_sync, vim.diagnostic.get = parser, request, diagnostic
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        if not vim.tbl_contains(buffers, bufnr) then
            helpers.delete_buffer(bufnr)
        end
    end
    if not ok then
        error(err, 0)
    end
end

return {
    {
        name = 'a cached nonempty snapshot picks up late diagnostics without a text edit',
        run = function()
            with_collector(function(lsp, state)
                local bufnr = helpers.create_buffer({ 'helper(value)' }, { 1, 8 })
                local first = lsp.collect(bufnr)
                helpers.expect_match(first, 'call_signature:')
                state.diagnostics = { { lnum = 0, severity = 1, message = 'late error' } }
                local second = lsp.collect(bufnr)
                helpers.expect_match(second, 'line 1: late error')
                helpers.expect_falsy(first:find('late error', 1, true))
            end)
        end,
    },
    {
        name = 'a completed call before the cursor does not provide a signature',
        run = function()
            with_collector(function(lsp, state)
                local bufnr = helpers.create_buffer({ 'helper(); local value = 2' }, { 1, 22 })
                helpers.expect_equal(lsp.collect(bufnr), nil)
                helpers.expect_equal(#state.positions, 0)
            end)
        end,
    },
    {
        name = 'same-name calls on different receivers on one line get separate lookups',
        run = function()
            with_collector(function(lsp, state)
                local line = 'a.helper(1); b.helper(2)'
                local bufnr = helpers.create_buffer({ line }, { 1, 9 })
                helpers.expect_match(lsp.collect(bufnr), 'First')
                state.signature = 'fn helper(value: Second)'
                vim.api.nvim_win_set_cursor(0, { 1, 22 })
                helpers.expect_match(lsp.collect(bufnr), 'Second')
                helpers.expect_equal(state.positions, { 2, 15 })
            end)
        end,
    },
    {
        name = 'editing a receiver refreshes its call signature immediately',
        run = function()
            with_collector(function(lsp, state)
                local bufnr = helpers.create_buffer({ 'a.helper(value)' }, { 1, 10 })
                helpers.expect_match(lsp.collect(bufnr), 'First')
                state.signature = 'fn helper(value: Second)'
                vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'b.helper(value)' })
                helpers.expect_match(lsp.collect(bufnr), 'Second')
                helpers.expect_equal(#state.positions, 2)
            end)
        end,
    },
    {
        name = 'an unfinished inner call provides the signature instead of its outer call',
        run = function()
            with_collector(function(lsp, state)
                local bufnr = helpers.create_buffer({ 'outer(inner(value' }, { 1, 16 })
                helpers.expect_match(lsp.collect(bufnr), 'call_signature:')
                helpers.expect_equal(state.positions, { 6 })
            end)
        end,
    },
}
