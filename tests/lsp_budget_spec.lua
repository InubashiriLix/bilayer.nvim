local helpers = require 'tests.helpers'

--- Run a collector check with a monotonic clock and in-memory language server.
---@param config table
---@param run fun(lsp: table, state: table, config: bilayer.LspContextProvider)
local function with_collector(config, run)
    local root = helpers.setup_root_config {
        context_providers = {
            lsp = vim.tbl_extend('force', {
                enable = true,
                symbols = false,
                hover = false,
                call_signature = false,
                async_workspace = false,
            }, config),
        },
    }
    local original = {
        parser = vim.treesitter.get_parser,
        request = vim.lsp.buf_request_sync,
        diagnostic = vim.diagnostic.get,
        clients = vim.lsp.get_clients,
        hrtime = vim.uv.hrtime,
        now = vim.uv.now,
        bufload = vim.fn.bufload,
    }
    local state = { now = 0, requests = {}, diagnostics = {}, parse_ms = 0, load_ms = 0 }
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.uv.hrtime = function()
        return state.now * 1e6
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.uv.now = function()
        return state.now
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.treesitter.get_parser = function()
        state.now = state.now + state.parse_ms
        return nil
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.diagnostic.get = function()
        return state.diagnostics
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.get_clients = function()
        return {}
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.bufload = function(bufnr)
        state.now = state.now + state.load_ms
        return original.bufload(bufnr)
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.buf_request_sync = function(bufnr, method, params, timeout)
        state.requests[#state.requests + 1] = { bufnr = bufnr, method = method, timeout = timeout }
        if state.respond then
            return state.respond(bufnr, method, params, timeout)
        end
    end
    local buffers = vim.api.nvim_list_bufs()
    local ok, err = xpcall(function()
        run(helpers.reload 'bilayer.context.lsp', state, root.config.context_providers.lsp)
    end, debug.traceback)
    vim.treesitter.get_parser = original.parser
    vim.lsp.buf_request_sync = original.request
    vim.diagnostic.get = original.diagnostic
    vim.lsp.get_clients = original.clients
    vim.uv.hrtime = original.hrtime
    vim.uv.now = original.now
    vim.fn.bufload = original.bufload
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
        name = 'all LSP lookup stages share one monotonic deadline',
        run = function()
            with_collector(
                { symbols = true, hover = true, call_signature = true, async_workspace = true, timeout_ms = 100 },
                function(lsp, state)
                    local bufnr = helpers.create_buffer({ 'helper(value)' }, { 1, 8 })
                    local costs = { 10, 15, 20, 25, 10, 20 }
                    state.respond = function(_, method)
                        local index = #state.requests
                        state.now = state.now + costs[index]
                        if method == 'workspace/symbol' then
                            return {
                                [1] = {
                                    result = {
                                        {
                                            name = 'helper',
                                            location = {
                                                uri = vim.uri_from_bufnr(bufnr),
                                                range = { start = { line = 0, character = 0 } },
                                            },
                                        },
                                    },
                                },
                            }
                        elseif index == 6 then
                            return { [1] = { result = { contents = 'fn helper(value: Item)' } } }
                        end
                    end
                    local text, stats = lsp.collect(bufnr)
                    local timeouts, methods = {}, {}
                    for _, request in ipairs(state.requests) do
                        timeouts[#timeouts + 1] = request.timeout
                        methods[#methods + 1] = request.method
                    end
                    helpers.expect_equal(timeouts, { 100, 90, 75, 55, 30, 20 })
                    helpers.expect_equal(methods, {
                        'textDocument/documentSymbol',
                        'textDocument/hover',
                        'textDocument/definition',
                        'textDocument/hover',
                        'workspace/symbol',
                        'textDocument/hover',
                    })
                    helpers.expect_match(text, 'call_signature: fn helper')
                    helpers.expect_equal(stats.elapsed_ms, 100)
                    helpers.expect_truthy(stats.timed_out)
                    helpers.expect_falsy(stats.cache_hit)
                end
            )
        end,
    },
    {
        name = 'an exhausted deadline skips every fallback but preserves local diagnostics',
        run = function()
            with_collector(
                { symbols = true, hover = true, call_signature = true, async_workspace = true, timeout_ms = 50 },
                function(lsp, state)
                    local bufnr = helpers.create_buffer({ 'helper(value)' }, { 1, 8 })
                    state.diagnostics = { { lnum = 0, severity = 1, message = 'keep this error' } }
                    state.respond = function(_, _, _, timeout)
                        state.now = state.now + timeout
                    end
                    local text, stats = lsp.collect(bufnr)
                    helpers.expect_equal(#state.requests, 1)
                    helpers.expect_equal(state.requests[1].timeout, 50)
                    helpers.expect_match(text, 'keep this error')
                    helpers.expect_equal(stats.elapsed_ms, 50)
                    helpers.expect_truthy(stats.timed_out)
                end
            )
        end,
    },
    {
        name = 'local parsing time reduces the first request timeout',
        run = function()
            with_collector({ symbols = true, timeout_ms = 50 }, function(lsp, state)
                local bufnr = helpers.create_buffer({ 'value' }, { 1, 0 })
                state.parse_ms = 25
                state.respond = function()
                    state.now = state.now + 10
                    return { [1] = { result = { { name = 'value', kind = 13 } } } }
                end
                local text, stats = lsp.collect(bufnr)
                helpers.expect_match(text, 'value')
                helpers.expect_equal(state.requests[1].timeout, 25)
                helpers.expect_equal(stats.elapsed_ms, 35)
                helpers.expect_falsy(stats.timed_out)
            end)
        end,
    },
    {
        name = 'workspace buffer loading consumes the remaining fallback budget',
        run = function()
            with_collector({ call_signature = true, async_workspace = true, timeout_ms = 40 }, function(lsp, state)
                local bufnr = helpers.create_buffer({ 'helper(value)' }, { 1, 8 })
                state.load_ms = 25
                state.respond = function(_, method)
                    state.now = state.now + 5
                    if method == 'workspace/symbol' then
                        return {
                            [1] = {
                                result = {
                                    {
                                        name = 'helper',
                                        location = {
                                            uri = vim.uri_from_bufnr(bufnr),
                                            range = { start = { line = 0, character = 0 } },
                                        },
                                    },
                                },
                            },
                        }
                    end
                end
                local text, stats = lsp.collect(bufnr)
                helpers.expect_equal(text, nil)
                helpers.expect_equal(#state.requests, 3)
                helpers.expect_equal(stats.elapsed_ms, 40)
                helpers.expect_truthy(stats.timed_out)
            end)
        end,
    },
    {
        name = 'nonpositive time budgets never issue synchronous requests',
        run = function()
            with_collector(
                { symbols = true, hover = true, call_signature = true, timeout_ms = 0 },
                function(lsp, state, config)
                    local bufnr = helpers.create_buffer({ 'helper(value)' }, { 1, 8 })
                    state.diagnostics = { { lnum = 0, severity = 1, message = 'local error' } }
                    for _, timeout in ipairs { 0, -1 } do
                        config.timeout_ms = timeout
                        local text, stats = lsp.collect(bufnr)
                        helpers.expect_match(text, 'local error')
                        helpers.expect_truthy(stats.timed_out)
                        helpers.expect_equal(#state.requests, 0)
                    end
                end
            )
        end,
    },
    {
        name = 'tiny character budgets include complete wrappers or omit context',
        run = function()
            with_collector({}, function(lsp, state, config)
                local bufnr = helpers.create_buffer({ 'value' }, { 1, 0 })
                state.diagnostics = { { lnum = 0, severity = 1, message = 'x' } }
                local wrappers = '<editor_context>\n</editor_context>'
                for limit = -1, 60 do
                    config.max_chars = limit
                    local text = lsp.collect(bufnr)
                    if limit < vim.fn.strchars(wrappers) then
                        helpers.expect_equal(text, nil, 'tiny limit ' .. limit)
                    else
                        helpers.expect_truthy(vim.fn.strchars(text) <= limit, 'over budget at ' .. limit)
                        helpers.expect_match(text, '^<editor_context>\n')
                        helpers.expect_match(text, '\n</editor_context>$')
                    end
                end
                helpers.expect_equal(#state.requests, 0)
            end)
        end,
    },
    {
        name = 'character budgets count Unicode characters instead of bytes',
        run = function()
            with_collector({}, function(lsp, state, config)
                local bufnr = helpers.create_buffer({ 'value' }, { 1, 0 })
                state.diagnostics = { { lnum = 0, severity = 1, message = '错误🙂' } }
                local expected = '<editor_context>\ndiagnostics:\nline 1: 错误🙂\n</editor_context>'
                config.max_chars = vim.fn.strchars(expected)
                local text, stats = lsp.collect(bufnr)
                helpers.expect_equal(text, expected)
                helpers.expect_equal(
                    stats.sources.diagnostics.chars,
                    vim.fn.strchars 'diagnostics:\nline 1: 错误🙂'
                )
                helpers.expect_equal(stats.sources.diagnostics.dropped_chars, 0)
                config.max_chars = config.max_chars - 1
                text, stats = lsp.collect(bufnr)
                helpers.expect_truthy(vim.fn.strchars(text) <= config.max_chars)
                helpers.expect_equal(stats.sources.diagnostics.chars, 0)
                helpers.expect_equal(
                    stats.sources.diagnostics.dropped_chars,
                    vim.fn.strchars 'diagnostics:\nline 1: 错误🙂'
                )
            end)
        end,
    },
    {
        name = 'long definition documentation does not discard a signature that fits exactly',
        run = function()
            with_collector({ call_signature = true }, function(lsp, state, config)
                local signature = 'pub fn helper(value: Item) -> Item {'
                local expected = '<editor_context>\ncall_signature: ' .. signature .. '\n</editor_context>'
                config.max_chars = vim.fn.strchars(expected)
                local bufnr = helpers.create_buffer({ 'helper(value)' }, { 1, 8 })
                local target = vim.api.nvim_create_buf(true, true)
                vim.api.nvim_buf_set_name(target, vim.fn.tempname())
                local docs = '/// ' .. string.rep('Long documentation. ', 14)
                vim.api.nvim_buf_set_lines(target, 0, -1, false, { docs, signature, '}' })
                state.respond = function(_, method)
                    if method == 'textDocument/definition' then
                        return {
                            [1] = {
                                result = {
                                    uri = vim.uri_from_bufnr(target),
                                    range = { start = { line = 1, character = 7 } },
                                },
                            },
                        }
                    end
                end
                local text, stats = lsp.collect(bufnr)
                helpers.expect_equal(text, expected)
                helpers.expect_equal(
                    stats.sources.call_signature.chars,
                    vim.fn.strchars('call_signature: ' .. signature)
                )
                helpers.expect_equal(stats.sources.call_signature.dropped_chars, vim.fn.strchars(vim.trim(docs)) + 1)
                config.max_chars = config.max_chars - 1
                text, stats = lsp.collect(bufnr)
                helpers.expect_truthy(vim.fn.strchars(text) <= config.max_chars)
                helpers.expect_falsy(text:find('call_signature:', 1, true))
                helpers.expect_equal(stats.sources.call_signature.chars, 0)
            end)
        end,
    },
    {
        name = 'cached source telemetry is isolated from caller mutations',
        run = function()
            with_collector({}, function(lsp, state)
                local bufnr = helpers.create_buffer({ 'value' }, { 1, 0 })
                state.diagnostics = { { lnum = 0, severity = 1, message = 'local error' } }
                local first, stats = lsp.collect(bufnr)
                local expected_sources = vim.deepcopy(stats.sources)
                stats.sources.diagnostics.chars = -100
                state.now = 17
                local second, cached = lsp.collect(bufnr)
                helpers.expect_equal(second, first)
                helpers.expect_equal(cached.sources, expected_sources)
                helpers.expect_truthy(cached.cache_hit)
                helpers.expect_equal(cached.elapsed_ms, 0)
                helpers.expect_falsy(cached.timed_out)
                cached.sources.diagnostics.chars = -200
                local _, third = lsp.collect(bufnr)
                helpers.expect_equal(third.sources, expected_sources)
            end)
        end,
    },
}
