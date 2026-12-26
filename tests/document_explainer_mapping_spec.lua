local helpers = require 'tests.helpers'

helpers.ensure_runtime()

return {
    {
        name = 'Document Explainer reclaims K after LSP keymap refresh',
        run = function()
            local root = helpers.setup_root_config {
                document_explainer = {
                    enable = true,
                    enabled = true,
                    keymap = 'K',
                    disabled_filetypes = {},
                },
            }
            local bufnr = helpers.create_buffer({ 'value' }, { 1, 1 })
            vim.bo[bufnr].filetype = 'cpp'

            local original_get_clients = vim.lsp.get_clients
            vim.lsp.get_clients = function(filter)
                if not filter or filter.bufnr == bufnr then
                    return { { id = 1, name = 'clangd' } }
                end
                return {}
            end

            vim.keymap.set('n', 'K', function() end, { buffer = bufnr, desc = 'Hover' })
            local explainer = helpers.reload 'bilayer.document_explainer'
            explainer.setup()

            -- A later LSP keymap refresh can replace the mapping installed by setup.
            vim.keymap.set('n', 'K', function() end, { buffer = bufnr, desc = 'Hover' })
            vim.api.nvim_exec_autocmds('LspAttach', {
                buffer = bufnr,
                data = { client_id = 1 },
            })

            helpers.wait_until(function()
                local mapping = vim.fn.maparg('K', 'n', false, true)
                return mapping.buffer == 1 and mapping.desc == 'Open Document Explainer'
            end, 500, 'Document Explainer should reclaim K after LSP mappings settle')

            vim.lsp.get_clients = original_get_clients
            helpers.delete_buffer(bufnr)
            root.config.document_explainer = nil
        end,
    },
}
