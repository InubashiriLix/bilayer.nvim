local helpers = require 'tests.helpers'

--- The text the collector put after the `call_signature:` line.
---@param text string
---@return string
local function collected_signature(text)
    return assert(text:match 'call_signature: (.*)\n</editor_context>')
end

--- Collect the call signature of `helper(value)` from a definition buffer.
---@param definition string[] Lines of the file holding the definition.
---@param signature_row integer Zero-based row of the definition signature.
---@param config? table Extra settings for the LSP context provider.
---@return string
local function collect(definition, signature_row, config)
    helpers.setup_root_config {
        context_providers = {
            lsp = vim.tbl_extend('force', {
                enable = true,
                symbols = false,
                hover = false,
                call_signature = true,
                async_workspace = false,
            }, config or {}),
        },
    }

    local bufnr = helpers.create_buffer({ 'helper(value)' }, { 1, 8 })
    local target = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_name(target, vim.fn.tempname())
    vim.api.nvim_buf_set_lines(target, 0, -1, false, definition)

    local original = {
        parser = vim.treesitter.get_parser,
        request = vim.lsp.buf_request_sync,
        diagnostic = vim.diagnostic.get,
        clients = vim.lsp.get_clients,
    }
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
        return {}
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.buf_request_sync = function(_, method)
        if method == 'textDocument/definition' then
            return {
                [1] = {
                    result = {
                        uri = vim.uri_from_bufnr(target),
                        range = { start = { line = signature_row, character = 0 } },
                    },
                },
            }
        end
    end

    local ok, text = pcall(function()
        return (helpers.reload 'bilayer.context.lsp').collect(bufnr)
    end)

    vim.treesitter.get_parser = original.parser
    vim.lsp.buf_request_sync = original.request
    vim.diagnostic.get = original.diagnostic
    vim.lsp.get_clients = original.clients
    helpers.delete_buffer(bufnr)
    helpers.delete_buffer(target)
    if not ok then
        error(text, 0)
    end
    return assert(text)
end

return {
    {
        name = 'a short definition shows its doc comment, signature and body',
        run = function()
            local text = collect({
                '/// Adds one.',
                'pub fn helper(value: i32) -> i32 {',
                '    let result = value + 1;',
                '    result',
                '}',
            }, 1)
            helpers.expect_equal(
                collected_signature(text),
                '/// Adds one.\npub fn helper(value: i32) -> i32 {\n    let result = value + 1;\n    result'
            )
        end,
    },
    {
        name = 'definition body lines can be switched off',
        run = function()
            local text = collect({
                '/// Adds one.',
                'pub fn helper(value: i32) -> i32 {',
                '    let result = value + 1;',
                '    result',
                '}',
            }, 1, { definition_body_lines = 0 })
            helpers.expect_equal(collected_signature(text), '/// Adds one.\npub fn helper(value: i32) -> i32 {')
        end,
    },
    {
        name = 'a definition fragment stops at 400 characters',
        run = function()
            local signature = 'pub fn helper(value: i32) -> i32 {'
            local body_line = string.rep('x', 60)
            local definition = { '/// doc', signature }
            for _ = 1, 12 do
                definition[#definition + 1] = body_line
            end
            definition[#definition + 1] = '}'

            local signature_text = collected_signature(collect(definition, 1))
            helpers.expect_equal(vim.fn.strchars(signature_text), 400)
            helpers.expect_equal(signature_text:sub(1, 9), '/// doc\np')
        end,
    },
    {
        name = 'a long doc comment is dropped instead of cutting the signature',
        run = function()
            local signature = 'pub fn helper(value: i32) -> i32 {'
            local doc_line = '/// ' .. string.rep('d', 400)
            local definition = { doc_line, doc_line, doc_line, signature, '}' }

            local text = collected_signature(collect(definition, 3))
            helpers.expect_truthy(vim.fn.strchars(text) <= 400)
            helpers.expect_truthy(vim.endswith(text, signature))
            -- Every documentation line would push the fragment past the cap on
            -- its own, so none of them is kept.
            helpers.expect_equal(text, signature)
        end,
    },
    {
        name = 'documentation lines that fit are kept above the signature',
        run = function()
            local signature = 'pub fn helper(value: i32) -> i32 {'
            local first = '/// ' .. string.rep('a', 196)
            local second = '/// ' .. string.rep('b', 196)
            local definition = { first, second, signature, '}' }

            local text = collected_signature(collect(definition, 2))
            helpers.expect_equal(text, first .. '\n' .. signature)
        end,
    },
    {
        name = 'a signature split across lines is joined before the body',
        run = function()
            local text = collect({
                '/// Adds one.',
                'pub fn helper(',
                '    value: i32,',
                ') -> i32 {',
                '    value',
                '}',
            }, 1)
            helpers.expect_equal(
                collected_signature(text),
                '/// Adds one.\npub fn helper(value: i32, ) -> i32 {\n    value'
            )
        end,
    },
}
