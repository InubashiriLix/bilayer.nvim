local helpers = require 'tests.helpers'

--- Load a fresh edits module on top of the default configuration.
---@return table
local function fresh_edits()
    helpers.setup_root_config {}
    return require 'bilayer.context.edits'
end

---@param lines string[]
---@param name string
---@return integer
local function named_buffer(lines, name)
    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.api.nvim_buf_set_name(bufnr, name)
    return bufnr
end

--- Collect the editor context of a buffer with no language server answers.
---@param bufnr integer
---@return string?
local function collect_context(bufnr)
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
    vim.lsp.buf_request_sync = function() end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.diagnostic.get = function()
        return {}
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.get_clients = function()
        return {}
    end

    local ok, text = pcall(function()
        return (helpers.reload 'bilayer.context.lsp').collect(bufnr)
    end)

    vim.treesitter.get_parser = original.parser
    vim.lsp.buf_request_sync = original.request
    vim.diagnostic.get = original.diagnostic
    vim.lsp.get_clients = original.clients
    if not ok then
        error(text, 0)
    end
    return text
end

return {
    {
        name = 'a change records the new text of the changed lines',
        run = function()
            local edits = fresh_edits()
            local path = vim.fn.tempname() .. '.lua'
            local bufnr = named_buffer({ 'one', 'two' }, path)
            helpers.expect_truthy(edits.attach(bufnr))

            vim.api.nvim_buf_set_lines(bufnr, 0, 2, false, { 'first', 'second', 'third' })

            local records = edits.recent()
            helpers.expect_equal(#records, 1)
            helpers.expect_equal(records[1].path, vim.fs.normalize(vim.fn.fnamemodify(path, ':p')))
            helpers.expect_equal(records[1].first_line, 1)
            helpers.expect_equal(records[1].last_line, 3)
            helpers.expect_equal(records[1].text, 'first\nsecond\nthird')
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'adjacent changes to the same file merge into one record',
        run = function()
            local edits = fresh_edits()
            local path = vim.fn.tempname() .. '.lua'
            local bufnr = named_buffer({ 'a', 'b', 'c' }, path)
            edits.attach(bufnr)

            vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { 'x' })
            vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, { 'y' })

            local records = edits.recent()
            helpers.expect_equal(#records, 1)
            helpers.expect_equal(records[1].first_line, 2)
            helpers.expect_equal(records[1].last_line, 3)
            helpers.expect_equal(records[1].text, 'x\ny')
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'old records are dropped once more than recent_edits_max are kept',
        run = function()
            local edits = fresh_edits()
            edits.seed('/project/one.lua', 1, 'one')
            edits.seed('/project/two.lua', 10, 'two')
            edits.seed('/project/three.lua', 20, 'three')
            edits.seed('/project/four.lua', 30, 'four')

            local texts = {}
            for _, record in ipairs(edits.recent()) do
                texts[#texts + 1] = record.text
            end
            helpers.expect_equal(texts, { 'four', 'three', 'two' })
        end,
    },
    {
        name = 'buffers without a file path are not recorded',
        run = function()
            local edits = fresh_edits()
            local unnamed = vim.api.nvim_create_buf(true, true)
            vim.api.nvim_set_current_buf(unnamed)
            helpers.expect_falsy(edits.attach(unnamed))
            vim.api.nvim_buf_set_lines(unnamed, 0, -1, false, { 'no file' })

            local nofile = vim.api.nvim_create_buf(true, true)
            vim.api.nvim_buf_set_name(nofile, vim.fn.tempname())
            vim.bo[nofile].buftype = 'nofile'
            helpers.expect_falsy(edits.attach(nofile))
            vim.api.nvim_buf_set_lines(nofile, 0, -1, false, { 'scratch' })

            helpers.expect_equal(#edits.recent(), 0)
            helpers.delete_buffer(unnamed)
            helpers.delete_buffer(nofile)
        end,
    },
    {
        name = 'the revision counter grows with every recorded change',
        run = function()
            local edits = fresh_edits()
            local before = edits.revision()
            edits.seed('/project/one.lua', 1, 'one')
            local after_first = edits.revision()
            edits.seed('/project/one.lua', 2, 'two')
            local after_merge = edits.revision()
            helpers.expect_truthy(after_first > before)
            helpers.expect_truthy(after_merge > after_first)
        end,
    },
    {
        name = 'rendering skips an edit on the cursor line of the current file',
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
            local edits = require 'bilayer.context.edits'
            local root = vim.fn.tempname()
            vim.fn.mkdir(root .. '/src', 'p')
            local own_path = root .. '/src/own.lua'
            local other_path = root .. '/src/helper.lua'
            local bufnr = named_buffer({ 'own line' }, own_path)

            edits.seed(own_path, 1, 'own line text')
            edits.seed(other_path, 5, 'other text')

            local text = collect_context(bufnr)
            helpers.expect_match(text, 'recent_edits:')
            helpers.expect_match(text, 'src/helper.lua:5: other text')
            helpers.expect_falsy(text:find('own line text', 1, true))
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'seeded edit text is capped at recent_edits_chars characters',
        run = function()
            local edits = fresh_edits()
            edits.seed('/project/one.lua', 1, string.rep('x', 500))
            helpers.expect_equal(vim.fn.strchars(edits.recent()[1].text), 300)
            vim.uv.update_time()
        end,
    },
}
