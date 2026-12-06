local helpers = require 'tests.helpers'

--- A fake syntax tree: a chain of nodes, each entry `{ type, start_row }`, from
--- the innermost node outward.
---@param entries table[]
local function node_chain(entries)
    local nodes = {}
    for i, entry in ipairs(entries) do
        local row = entry[2]
        nodes[i] = {
            type = function()
                return entry[1]
            end,
            range = function()
                return row
            end,
        }
    end
    for i = 1, #nodes - 1 do
        nodes[i].parent = function()
            return nodes[i + 1]
        end
    end
    nodes[#nodes].parent = function()
        return nil
    end
    return nodes[1]
end

--- Run one collector check with a fake syntax tree.
---@param entries table[] Node chain, innermost first.
---@param run fun(lsp: table)
local function with_tree(entries, run)
    helpers.setup_root_config {
        context_providers = {
            lsp = { enable = true, symbols = false, hover = false, call_signature = false, async_workspace = false },
        },
    }
    local parser, request, diagnostic, clients =
        vim.treesitter.get_parser, vim.lsp.buf_request_sync, vim.diagnostic.get, vim.lsp.get_clients
    local node = node_chain(entries)
    local bufs_before = vim.api.nvim_list_bufs()
    local state = { diagnostics = {} }
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.treesitter.get_parser = function()
        return {
            parse = function()
                return {
                    {
                        root = function()
                            return {
                                descendant_for_range = function()
                                    return node
                                end,
                            }
                        end,
                    },
                }
            end,
        }
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.buf_request_sync = function() end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.get_clients = function()
        return {}
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.diagnostic.get = function()
        return state.diagnostics
    end
    local ok, err = xpcall(function()
        run(helpers.reload 'bilayer.context.lsp')
    end, debug.traceback)
    vim.treesitter.get_parser, vim.lsp.buf_request_sync, vim.diagnostic.get, vim.lsp.get_clients =
        parser, request, diagnostic, clients
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        if not vim.tbl_contains(bufs_before, bufnr) then
            helpers.delete_buffer(bufnr)
        end
    end
    if not ok then
        error(err, 0)
    end
end

return {
    {
        name = 'a cursor inside a struct field reports the struct header',
        run = function()
            with_tree({
                { 'field_declaration', 1 },
                { 'field_declaration_list', 1 },
                { 'struct_item', 0 },
                { 'source_file', 0 },
            }, function(lsp)
                local bufnr = helpers.create_buffer({
                    'pub struct DoctorCheck {',
                    '    pub status: DoctorStatus,',
                    '}',
                }, { 2, 4 })
                helpers.expect_match(lsp.collect(bufnr), 'enclosing: pub struct DoctorCheck {')
            end)
        end,
    },
    {
        name = 'a cursor inside an impl block reports the impl header',
        run = function()
            with_tree({
                { 'line_comment', 1 },
                { 'declaration_list', 1 },
                { 'impl_item', 0 },
                { 'source_file', 0 },
            }, function(lsp)
                local bufnr = helpers.create_buffer({
                    'impl Display for DoctorCheck {',
                    '    // note',
                    '}',
                }, { 2, 4 })
                helpers.expect_match(lsp.collect(bufnr), 'enclosing: impl Display for DoctorCheck {')
            end)
        end,
    },
    {
        name = 'a struct expression is not an enclosing region',
        run = function()
            with_tree({
                { 'struct_expression', 1 },
                { 'source_file', 0 },
            }, function(lsp)
                local bufnr = helpers.create_buffer({ 'TitleCard { slot: 40 }' }, { 1, 12 })
                helpers.expect_equal(lsp.collect(bufnr), nil)
            end)
        end,
    },
}
