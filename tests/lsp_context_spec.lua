local helpers = require 'tests.helpers'

---@return table
local function make_cmp_context()
    return {
        cursor = { line = 0, col = 0, row = 1 },
        cursor_before_line = '',
        cursor_after_line = 'local x = fake_symbol()',
    }
end

return {
    {
        name = 'utils.get_context leaves lsp_context nil while the provider is disabled',
        run = function()
            helpers.setup_root_config()

            local utils = helpers.reload 'bilayer.utils'
            local bufnr = helpers.create_buffer({ 'local x = fake_symbol()' }, { 1, 0 })
            local context = utils.get_context(make_cmp_context())

            helpers.expect_falsy(context.opts.lsp_context)
            helpers.expect_falsy(package.loaded['bilayer.context.lsp'])

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'utils.get_context attaches lsp context when the provider is enabled',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = true,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = fake_symbol()' }, { 1, 0 })
            local utils = helpers.reload 'bilayer.utils'

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/documentSymbol' then
                    return { [1] = { result = { { name = 'fake_symbol', kind = 12, detail = 'value' } } } }
                end
                if method == 'textDocument/hover' then
                    return { [1] = { result = { contents = { kind = 'markdown', value = 'fake hover\nextra' } } } }
                end
                return { [1] = { result = {} } }
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return { { lnum = 0, severity = vim.diagnostic.severity.ERROR, message = 'fake diagnostic' } }
            end

            local ok, context = pcall(function()
                return utils.get_context(make_cmp_context())
            end)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic

            helpers.delete_buffer(bufnr)
            if not ok then
                error(context, 0)
            end

            helpers.expect_match(context.opts.lsp_context, '<editor_context>')
            helpers.expect_match(context.opts.lsp_context, 'fake_symbol')
            helpers.expect_match(context.opts.lsp_context, 'fake hover')
            helpers.expect_match(context.opts.lsp_context, 'line 1: fake diagnostic')
        end,
    },
    {
        name = 'bilayer.context.lsp.collect reuses the cache for the same changedtick',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = true,
                        call_signature = false,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = fake_symbol()' }, { 1, 0 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get
            local symbol_requests = 0

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/documentSymbol' then
                    symbol_requests = symbol_requests + 1
                    return { [1] = { result = { { name = 'fake_symbol', kind = 12 } } } }
                end
                return nil
            end

            local ok, first, second = pcall(function()
                local first_text = lsp.collect(bufnr)
                local second_text = lsp.collect(bufnr)
                return first_text, second_text
            end)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic

            helpers.delete_buffer(bufnr)
            if not ok then
                error(first, 0)
            end

            helpers.expect_match(first, '<editor_context>')
            helpers.expect_equal(first, second)
            helpers.expect_equal(symbol_requests, 1)
        end,
    },
    {
        name = 'bilayer.context.lsp.collect keeps a separate cache entry for each cursor position',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = true,
                        call_signature = false,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local one = 1', 'local two = 2' }, { 1, 0 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get
            local symbol_requests = 0

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/documentSymbol' then
                    symbol_requests = symbol_requests + 1
                    local row = vim.api.nvim_win_get_cursor(0)[1]
                    return { [1] = { result = { { name = 'fake_symbol_' .. row, kind = 12 } } } }
                end
                return nil
            end

            local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)

            local ok, first, second, changedtick_after = pcall(function()
                local first_text = lsp.collect(bufnr)
                vim.api.nvim_win_set_cursor(0, { 2, 0 })
                local second_text = lsp.collect(bufnr)
                return first_text, second_text, vim.api.nvim_buf_get_changedtick(bufnr)
            end)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic

            helpers.delete_buffer(bufnr)
            if not ok then
                error(first, 0)
            end

            helpers.expect_equal(changedtick_after, changedtick)
            helpers.expect_match(first, 'fake_symbol_1')
            helpers.expect_match(second, 'fake_symbol_2')
            helpers.expect_equal(symbol_requests, 2)
        end,
    },
    {
        name = 'bilayer.context.lsp.collect keeps the closing tag when the text is truncated',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = true,
                        max_chars = 40,
                        max_diagnostics = 3,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = fake_symbol()' }, { 1, 0 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/documentSymbol' then
                    return { [1] = { result = { { name = 'a_very_long_fake_symbol_name', kind = 12 } } } }
                end
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {
                    { lnum = 1, severity = vim.diagnostic.severity.WARN, message = 'a diagnostic message' },
                }
            end

            local ok, text = pcall(lsp.collect, bufnr)

            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic

            helpers.delete_buffer(bufnr)
            if not ok then
                error(text, 0)
            end

            helpers.expect_truthy(text)
            helpers.expect_truthy(vim.fn.strchars(text) <= 40)
            helpers.expect_match(text, '^<editor_context>')
            helpers.expect_match(text, '</editor_context>$')
        end,
    },
    {
        name = 'bilayer.context.lsp.collect omits file symbols by default and reads the called signature',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = fake_symbol(1)' }, { 1, 22 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get
            local symbol_requests = 0
            local hover_positions = {}

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method, params)
                if method == 'textDocument/documentSymbol' then
                    symbol_requests = symbol_requests + 1
                    return { [1] = { result = { { name = 'fake_symbol', kind = 12 } } } }
                end
                if method == 'textDocument/hover' then
                    table.insert(hover_positions, params.position)
                    return {
                        [1] = {
                            result = {
                                contents = {
                                    kind = 'markdown',
                                    value = '\n```rust\nfake::module\n```\n\n```rust\nfn fake_symbol(x: integer) -> integer\n```\n',
                                },
                            },
                        },
                    }
                end
                return nil
            end

            local ok, text = pcall(lsp.collect, bufnr)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic

            helpers.delete_buffer(bufnr)
            if not ok then
                error(text, 0)
            end

            helpers.expect_equal(symbol_requests, 0)
            helpers.expect_falsy(text:find('symbols:', 1, true))
            helpers.expect_match(text, 'call_signature: fn fake_symbol%(x: integer%) %-> integer')
            helpers.expect_equal(#hover_positions, 2)
            -- The signature falls back to a hover at the called name, then the
            -- cursor hover asks at the cursor column.
            helpers.expect_equal(hover_positions[1], { line = 0, character = 10 })
            helpers.expect_equal(hover_positions[2], { line = 0, character = 22 })
        end,
    },
    {
        name = 'bilayer.context.lsp.collect quotes the definition site of the called function',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        hover = false,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = fake_symbol(1)' }, { 1, 22 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local target_bufnr = vim.api.nvim_create_buf(true, true)
            vim.api.nvim_buf_set_name(target_bufnr, vim.fn.tempname())
            vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, {
                '/// Adds one to the value.',
                '///',
                '/// The value must fit in the result.',
                'pub fn fake_symbol(',
                '    x: integer,',
                ') -> integer {',
                '    x + 1',
                '}',
            })
            local target_uri = vim.uri_from_bufnr(target_bufnr)

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get
            local hover_requests = 0

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/definition' then
                    return {
                        [1] = {
                            result = {
                                {
                                    targetUri = target_uri,
                                    targetSelectionRange = {
                                        start = { line = 3, character = 7 },
                                        ['end'] = { line = 3, character = 18 },
                                    },
                                },
                            },
                        },
                    }
                end
                if method == 'textDocument/hover' then
                    hover_requests = hover_requests + 1
                end
                return nil
            end

            local ok, text = pcall(lsp.collect, bufnr)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic
            helpers.delete_buffer(bufnr)
            helpers.delete_buffer(target_bufnr)

            if not ok then
                error(text, 0)
            end

            helpers.expect_equal(hover_requests, 0)
            helpers.expect_match(
                text,
                'call_signature: /// Adds one to the value%.\n///\n/// The value must fit in the result%.\n'
                    .. 'pub fn fake_symbol%(x: integer, %) %-> integer {'
            )
        end,
    },
    {
        name = 'bilayer.context.lsp.collect picks up diagnostics that arrive after the first read',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = false,
                        hover = false,
                        call_signature = false,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 0 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_diagnostic = vim.diagnostic.get
            local diagnostics = {}

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return diagnostics
            end

            local ok, first, second = pcall(function()
                local first_text = lsp.collect(bufnr)
                diagnostics = {
                    { lnum = 0, severity = vim.diagnostic.severity.ERROR, message = 'late diagnostic' },
                }
                local second_text = lsp.collect(bufnr)
                return first_text, second_text
            end)

            vim.diagnostic.get = original_diagnostic
            helpers.delete_buffer(bufnr)
            if not ok then
                error(first, 0)
            end

            helpers.expect_falsy(first)
            helpers.expect_match(second, 'line 1: late diagnostic')
        end,
    },
    {
        name = 'bilayer.context.lsp.collect reads the call the cursor is in, not the first call on the line',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = false,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = outer(inner(1))' }, { 1, 22 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get
            local definition_positions = {}

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method, params)
                if method == 'textDocument/definition' then
                    table.insert(definition_positions, params.position.character)
                end
                return nil
            end

            local ok, text = pcall(lsp.collect, bufnr)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic
            helpers.delete_buffer(bufnr)
            if not ok then
                error(text, 0)
            end

            helpers.expect_equal(#definition_positions, 1)
            helpers.expect_equal(definition_positions[1], 16)
        end,
    },
    {
        name = 'bilayer.context.lsp.collect asks again for the same call name in another buffer',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = false,
                        hover = false,
                    },
                },
            }

            local first_bufnr = helpers.create_buffer({ 'local x = helper(1)' }, { 1, 17 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get
            local definition_requests = 0

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/definition' then
                    definition_requests = definition_requests + 1
                    return nil
                end
                if method == 'textDocument/hover' then
                    return {
                        [1] = {
                            result = {
                                contents = { kind = 'markdown', value = 'fn helper(x: integer)' },
                            },
                        },
                    }
                end
                return nil
            end

            local ok, first, second = pcall(function()
                local first_text = lsp.collect(first_bufnr)
                local second_bufnr = helpers.create_buffer({ 'local y = helper(2)' }, { 1, 17 })
                local second_text = lsp.collect(second_bufnr)
                return first_text, second_text, second_bufnr
            end)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic
            helpers.delete_buffer(first_bufnr)
            if not ok then
                error(first, 0)
            end

            helpers.expect_match(first, 'call_signature: fn helper%(x: integer%)')
            helpers.expect_match(second, 'call_signature: fn helper%(x: integer%)')
            helpers.expect_equal(definition_requests, 2)
        end,
    },
    {
        name = 'bilayer.context.lsp.collect keeps the diagnostics when the text is too long',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = true,
                        hover = false,
                        call_signature = false,
                        max_chars = 220,
                        max_diagnostics = 3,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 0 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/documentSymbol' then
                    local symbols = {}
                    for index = 1, 20 do
                        symbols[index] = {
                            name = ('a_rather_long_symbol_name_%d'):format(index),
                            kind = 12,
                            detail = 'fn() -> integer',
                        }
                    end
                    return { [1] = { result = symbols } }
                end
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {
                    { lnum = 0, severity = vim.diagnostic.severity.ERROR, message = 'keep me this diagnostic' },
                }
            end

            local ok, text = pcall(lsp.collect, bufnr)

            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic
            helpers.delete_buffer(bufnr)
            if not ok then
                error(text, 0)
            end

            helpers.expect_truthy(vim.fn.strchars(text) <= 220)
            helpers.expect_match(text, 'symbols:')
            helpers.expect_match(text, 'diagnostics:')
            helpers.expect_match(text, 'keep me this diagnostic')
            helpers.expect_match(text, '</editor_context>$')
        end,
    },
    {
        name = 'bilayer.context.lsp.collect tries a call name again after a failed lookup',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        symbols = false,
                        hover = false,
                    },
                },
            }

            local bufnr = helpers.create_buffer({ 'local x = helper(1, 2)' }, { 1, 17 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_parser = vim.treesitter.get_parser
            local original_request = vim.lsp.buf_request_sync
            local original_diagnostic = vim.diagnostic.get
            local definition_requests = 0

            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/definition' then
                    definition_requests = definition_requests + 1
                    return nil
                end
                if method == 'textDocument/hover' and definition_requests >= 2 then
                    return {
                        [1] = {
                            result = {
                                contents = { kind = 'markdown', value = 'fn helper(a: integer, b: integer)' },
                            },
                        },
                    }
                end
                return nil
            end

            local ok, first, second = pcall(function()
                local first_text = lsp.collect(bufnr)
                vim.api.nvim_win_set_cursor(0, { 1, 20 })
                local second_text = lsp.collect(bufnr)
                return first_text, second_text
            end)

            vim.treesitter.get_parser = original_parser
            vim.lsp.buf_request_sync = original_request
            vim.diagnostic.get = original_diagnostic
            helpers.delete_buffer(bufnr)
            if not ok then
                error(first, 0)
            end

            helpers.expect_equal(definition_requests, 2)
            helpers.expect_falsy(first ~= nil and first:find('call_signature:', 1, true))
            helpers.expect_match(second, 'call_signature: fn helper%(a: integer, b: integer%)')
        end,
    },
}
