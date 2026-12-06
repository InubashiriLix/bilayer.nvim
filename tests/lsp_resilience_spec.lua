local helpers = require 'tests.helpers'

local function setup_lsp_env(overrides)
    helpers.setup_root_config {
        context_providers = {
            lsp = vim.tbl_deep_extend('force', {
                enable = true,
                symbols = true,
                hover = true,
                call_signature = true,
                async_workspace = true,
                member_completion = true,
                dedupe_visible = false,
                timeout_ms = 80,
            }, overrides or {}),
        },
    }
    local lsp = helpers.reload 'bilayer.context.lsp'
    lsp.reset_health()
    return lsp
end

return {
    {
        name = 'partial LSP (like jsonls) skips unsupported methods without errors or timeout stalls',
        run = function()
            local lsp = setup_lsp_env()
            local bufnr = helpers.create_buffer({ '{ "fn": foo(bar) }' }, { 1, 13 })
            vim.bo[bufnr].filetype = 'json'

            local requested = {}
            local notified_errors = {}
            local orig_clients = vim.lsp.get_clients
            local orig_notify = vim.notify
            local orig_ts = vim.treesitter.get_parser
            local orig_diag = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.notify = function(msg, level)
                if level == vim.log.levels.ERROR then
                    notified_errors[#notified_errors + 1] = msg
                end
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.get_clients = function()
                return {
                    {
                        id = 101,
                        name = 'jsonls',
                        offset_encoding = 'utf-16',
                        supports_method = function(_, method)
                            return method == 'textDocument/documentSymbol' or method == 'textDocument/hover'
                        end,
                        request_sync = function(_, method)
                            requested[#requested + 1] = method
                            if method == 'textDocument/hover' then
                                return { result = { contents = 'json property' } }
                            end
                            return { result = {} }
                        end,
                    },
                }
            end

            local ok, text, stats = pcall(function()
                return lsp.collect(bufnr)
            end)

            vim.lsp.get_clients = orig_clients
            vim.notify = orig_notify
            vim.treesitter.get_parser = orig_ts
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)

            helpers.expect_truthy(ok, tostring(text))
            helpers.expect_equal(#notified_errors, 0)
            helpers.expect_falsy(stats.timed_out)
            helpers.expect_truthy(stats.elapsed_ms < 20)
            -- Unsupported definition/signatureHelp/workspace/symbol must never be called.
            for _, m in ipairs(requested) do
                helpers.expect_truthy(m == 'textDocument/documentSymbol' or m == 'textDocument/hover')
            end
            helpers.expect_match(text, 'json property')
        end,
    },
    {
        name = 'MethodNotFound (-32601) permanently disables that method for the client id until restart',
        run = function()
            local lsp = setup_lsp_env { symbols = false, call_signature = false, async_workspace = false }
            local bufnr = helpers.create_buffer({ 'alpha = 1', 'beta = 2' }, { 1, 2 })

            local client_id = 201
            local hover_calls = 0
            local orig_clients = vim.lsp.get_clients
            local orig_ts = vim.treesitter.get_parser
            local orig_diag = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.get_clients = function()
                return {
                    {
                        id = client_id,
                        name = 'broken_lsp',
                        offset_encoding = 'utf-16',
                        supports_method = function()
                            return true
                        end,
                        request_sync = function(_, method)
                            if method == 'textDocument/hover' then
                                hover_calls = hover_calls + 1
                                return { err = { code = -32601, message = 'Method not found' } }
                            end
                            return { result = nil }
                        end,
                    },
                }
            end

            -- First call triggers once and records -32601.
            lsp.collect(bufnr)
            helpers.expect_equal(hover_calls, 1)

            -- Move cursor to invalidate snapshot cache; -32601 method must not be retried.
            vim.api.nvim_win_set_cursor(0, { 2, 2 })
            lsp.collect(bufnr)
            helpers.expect_equal(hover_calls, 1)

            -- Restarted client gets a new client id and is allowed again.
            client_id = 202
            vim.api.nvim_win_set_cursor(0, { 1, 3 })
            lsp.collect(bufnr)
            helpers.expect_equal(hover_calls, 2)

            vim.lsp.get_clients = orig_clients
            vim.treesitter.get_parser = orig_ts
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'transient errors and timeouts apply backoff cooldown and recover once the server heals',
        run = function()
            local lsp = setup_lsp_env { symbols = false, call_signature = false, async_workspace = false }
            local bufnr = helpers.create_buffer({ 'alpha = 1', 'beta = 2', 'gamma = 3' }, { 1, 2 })

            local calls = 0
            local mode = 'error'
            local fake_now = 10000
            local orig_clients = vim.lsp.get_clients
            local orig_ts = vim.treesitter.get_parser
            local orig_diag = vim.diagnostic.get
            local orig_now = vim.uv.now

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.uv.now = function()
                return fake_now
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.get_clients = function()
                return {
                    {
                        id = 301,
                        name = 'flaky_lsp',
                        offset_encoding = 'utf-16',
                        supports_method = function()
                            return true
                        end,
                        request_sync = function()
                            calls = calls + 1
                            if mode == 'error' then
                                return { err = { code = -32603, message = 'Internal error' } }
                            elseif mode == 'timeout' then
                                return nil, 'timeout'
                            end
                            return { result = { contents = 'recovered: int' } }
                        end,
                    },
                }
            end

            -- 1st failure -> enters 5000ms cooldown.
            lsp.collect(bufnr)
            helpers.expect_equal(calls, 1)

            -- During cooldown (only +1000ms), request is skipped.
            fake_now = fake_now + 1000
            vim.api.nvim_win_set_cursor(0, { 2, 2 })
            lsp.collect(bufnr)
            helpers.expect_equal(calls, 1)

            -- After cooldown (+5000ms), retry is allowed; timeout sets next cooldown.
            fake_now = fake_now + 5000
            mode = 'timeout'
            vim.api.nvim_win_set_cursor(0, { 3, 2 })
            local _, stats = lsp.collect(bufnr)
            helpers.expect_equal(calls, 2)
            helpers.expect_truthy(stats.timed_out)

            -- After 2nd backoff (+15000ms), server recovers and clears health.
            fake_now = fake_now + 16000
            mode = 'ok'
            vim.api.nvim_win_set_cursor(0, { 1, 3 })
            local text = lsp.collect(bufnr)
            helpers.expect_equal(calls, 3)
            helpers.expect_match(text, 'recovered: int')
            helpers.expect_equal(lsp.health()[301].client_failures, 0)

            vim.uv.now = orig_now
            vim.lsp.get_clients = orig_clients
            vim.treesitter.get_parser = orig_ts
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'benign ContentModified (-32801) and RequestCancelled (-32800) do not trigger cooldown',
        run = function()
            local lsp = setup_lsp_env { symbols = false, call_signature = false, async_workspace = false }
            local bufnr = helpers.create_buffer({ 'alpha = 1', 'beta = 2' }, { 1, 2 })

            local calls = 0
            local orig_clients = vim.lsp.get_clients
            local orig_ts = vim.treesitter.get_parser
            local orig_diag = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.get_clients = function()
                return {
                    {
                        id = 401,
                        name = 'busy_lsp',
                        offset_encoding = 'utf-16',
                        supports_method = function()
                            return true
                        end,
                        request_sync = function()
                            calls = calls + 1
                            if calls == 1 then
                                return { err = { code = -32801, message = 'content modified' } }
                            elseif calls == 2 then
                                return { err = { code = -32800, message = 'request cancelled' } }
                            end
                            return { result = { contents = 'ok_after_cancel' } }
                        end,
                    },
                }
            end

            lsp.collect(bufnr)
            vim.api.nvim_win_set_cursor(0, { 2, 2 })
            lsp.collect(bufnr)
            vim.api.nvim_win_set_cursor(0, { 1, 3 })
            local text = lsp.collect(bufnr)

            vim.lsp.get_clients = orig_clients
            vim.treesitter.get_parser = orig_ts
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)

            helpers.expect_equal(calls, 3)
            helpers.expect_match(text, 'ok_after_cancel')
        end,
    },
    {
        name = 'encodes position.character using client offset_encoding for multibyte UTF-8 lines',
        run = function()
            local lsp = setup_lsp_env { symbols = false, call_signature = false, async_workspace = false }
            -- '你' is 3 UTF-8 bytes (1 UTF-16 unit); '"键": val' puts cursor at byte col 9 -> UTF-16 col 7.
            local line = '"键": value'
            local byte_col = line:find('value', 1, true) - 1
            local bufnr = helpers.create_buffer({ line }, { 1, byte_col })

            local seen_character = nil
            local orig_clients = vim.lsp.get_clients
            local orig_ts = vim.treesitter.get_parser
            local orig_diag = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.get_clients = function()
                return {
                    {
                        id = 501,
                        name = 'jsonls',
                        offset_encoding = 'utf-16',
                        supports_method = function()
                            return true
                        end,
                        request_sync = function(_, _, params)
                            seen_character = params.position.character
                            return { result = { contents = 'string' } }
                        end,
                    },
                }
            end

            lsp.collect(bufnr)

            vim.lsp.get_clients = orig_clients
            vim.treesitter.get_parser = orig_ts
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)

            helpers.expect_equal(seen_character, vim.str_utfindex(line, 'utf-16', byte_col))
            helpers.expect_truthy(seen_character < byte_col)
        end,
    },
    {
        name = 'skips bilayer and stopped clients and triggers whole-client cooldown after 3 consecutive failures',
        run = function()
            local lsp = setup_lsp_env { symbols = true, hover = true, call_signature = true, async_workspace = false }
            local bufnr = helpers.create_buffer({ 'foo(bar)' }, { 1, 5 })

            local calls = {}
            local orig_clients = vim.lsp.get_clients
            local orig_ts = vim.treesitter.get_parser
            local orig_diag = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.get_clients = function()
                return {
                    {
                        id = 601,
                        name = 'bilayer',
                        supports_method = function()
                            return true
                        end,
                        request_sync = function(_, method)
                            calls[#calls + 1] = 'bilayer:' .. method
                            return { result = {} }
                        end,
                    },
                    {
                        id = 602,
                        name = 'stopped_lsp',
                        is_stopped = function()
                            return true
                        end,
                        supports_method = function()
                            return true
                        end,
                        request_sync = function(_, method)
                            calls[#calls + 1] = 'stopped:' .. method
                            return { result = {} }
                        end,
                    },
                    {
                        id = 603,
                        name = 'dying_lsp',
                        offset_encoding = 'utf-16',
                        supports_method = function()
                            return true
                        end,
                        request_sync = function(_, method)
                            calls[#calls + 1] = 'dying:' .. method
                            return { err = { code = -32603, message = 'crash' } }
                        end,
                    },
                }
            end

            -- 3 methods fail on dying_lsp (documentSymbol, definition, signatureHelp) -> whole-client cooldown kicks in,
            -- so subsequent hover in the same collect() is skipped immediately.
            lsp.collect(bufnr)

            vim.lsp.get_clients = orig_clients
            vim.treesitter.get_parser = orig_ts
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)

            helpers.expect_equal(#calls, 3)
            helpers.expect_truthy(lsp.health()[603].client_cooldown_until > 0)
        end,
    },
}
