local helpers = require 'tests.helpers'

local function has_core_binary()
    local rel = vim.fn.getcwd() .. '/core/target/release/bilayer-core'
    local dbg = vim.fn.getcwd() .. '/core/target/debug/bilayer-core'
    return vim.uv.fs_stat(rel) ~= nil or vim.uv.fs_stat(dbg) ~= nil
end

return {
    {
        name = 'rust-core: health check responds over stdio NDJSON-RPC',
        skip = function()
            if not has_core_binary() then
                return 'bilayer-core binary not built'
            end
        end,
        run = function()
            local client = helpers.reload 'bilayer.core_client'
            local ok, start_err = client.start()
            helpers.expect_truthy(ok, start_err)

            local got_res, got_err
            client.health(function(res, err)
                got_res, got_err = res, err
            end)
            helpers.wait_until(function()
                return got_res ~= nil or got_err ~= nil
            end, 2000, 'health timed out')
            helpers.expect_falsy(got_err)
            helpers.expect_equal(got_res.ok, true)
            helpers.expect_equal(got_res.version, '0.1.0')
            client.stop()
        end,
    },
    {
        name = 'rust-core: diff/inline computes exact UTF-8-safe byte spans',
        skip = function()
            if not has_core_binary() then
                return 'bilayer-core binary not built'
            end
        end,
        run = function()
            local client = helpers.reload 'bilayer.core_client'
            helpers.expect_truthy(client.start())

            local got_res, got_err
            client.inline_diff('local user_id = 1', 'local account_id = 1', function(res, err)
                got_res, got_err = res, err
            end)
            helpers.wait_until(function()
                return got_res ~= nil or got_err ~= nil
            end, 2000, 'diff/inline timed out')
            helpers.expect_falsy(got_err)
            helpers.expect_equal(got_res.del_start, 6)
            helpers.expect_equal(got_res.del_end, 10)
            helpers.expect_equal(got_res.ins_text, 'account')
            client.stop()
        end,
    },
    {
        name = 'rust-core: workspace/search respects .gitignore and ranks matches',
        skip = function()
            if not has_core_binary() then
                return 'bilayer-core binary not built'
            end
        end,
        run = function()
            local base = vim.fn.tempname()
            local root = base .. '/ws'
            vim.fn.mkdir(root .. '/.git', 'p')
            vim.fn.writefile({ 'secret_ignored.lua' }, root .. '/.gitignore')
            vim.fn.writefile({ 'local compute_total = 999' }, root .. '/secret_ignored.lua')
            vim.fn.writefile({ 'local x = compute_total(items)' }, root .. '/main.lua')

            local client = helpers.reload 'bilayer.core_client'
            helpers.expect_truthy(client.start())
            local got_res, got_err
            client.workspace_search({
                root = root,
                query = 'compute_total items',
                max_items = 5,
                max_chars = 4000,
            }, function(res, err)
                got_res, got_err = res, err
            end)
            helpers.wait_until(function()
                return got_res ~= nil or got_err ~= nil
            end, 2000, 'workspace/search timed out')
            client.stop()
            vim.fn.delete(base, 'rf')

            helpers.expect_falsy(got_err)
            helpers.expect_truthy(got_res and #got_res.hits == 1)
            helpers.expect_equal(got_res.hits[1].rel_path, 'main.lua')
        end,
    },
}
