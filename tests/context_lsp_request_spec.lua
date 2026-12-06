local helpers = require 'tests.helpers'
helpers.ensure_runtime()

--- Collect the editor context of `helper(1)` while recording every language
--- server request the collector makes.
---@param config? table Settings for the LSP context provider.
---@param respond fun(method: string): table? Response for one request method.
---@return string? text
---@return bilayer.context.lsp.Stats stats
---@return { method: string, character: integer? }[] requests
local function collect(config, respond)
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

    local bufnr = helpers.create_buffer({ 'local x = helper(1)' }, { 1, 17 })

    local original = {
        parser = vim.treesitter.get_parser,
        request = vim.lsp.buf_request_sync,
        diagnostic = vim.diagnostic.get,
    }
    local requests = {}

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
        requests[#requests + 1] = {
            method = method,
            character = params and params.position and params.position.character,
        }
        return respond(method)
    end

    local ok, text, stats = pcall(function()
        return (helpers.reload 'bilayer.context.lsp').collect(bufnr)
    end)

    vim.treesitter.get_parser = original.parser
    vim.lsp.buf_request_sync = original.request
    vim.diagnostic.get = original.diagnostic
    helpers.delete_buffer(bufnr)
    if not ok then
        error(text, 0)
    end
    return text, stats, requests
end

return {
    {
        name = 'the definition request is made before the cursor hover request',
        run = function()
            local _, _, requests = collect({ hover = true }, function()
                return nil
            end)
            -- The definition is asked about the called name. When it finds
            -- nothing, the signature falls back to the hover at that name,
            -- and only then does the cursor hover run at the cursor column.
            helpers.expect_equal(#requests, 3)
            helpers.expect_equal(requests[1].method, 'textDocument/definition')
            helpers.expect_equal(requests[1].character, 10)
            helpers.expect_equal(requests[2].method, 'textDocument/hover')
            helpers.expect_equal(requests[2].character, 10)
            helpers.expect_equal(requests[3].method, 'textDocument/hover')
            helpers.expect_equal(requests[3].character, 17)
        end,
    },
    {
        name = 'collection statistics record the time spent per request method',
        run = function()
            local _, stats = collect({}, function(method)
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
            end)
            local definition_ms = stats.request_ms['textDocument/definition']
            local hover_ms = stats.request_ms['textDocument/hover']
            helpers.expect_equal(type(definition_ms), 'number')
            helpers.expect_equal(type(hover_ms), 'number')
            helpers.expect_truthy(definition_ms >= 0)
            helpers.expect_truthy(hover_ms >= 0)
        end,
    },
}
