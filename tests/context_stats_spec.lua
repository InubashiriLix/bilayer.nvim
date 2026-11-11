local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path

local function stats()
    return {
        elapsed_ms = 12.5,
        cache_hit = false,
        timed_out = true,
        sources = { diagnostics = { chars = 24, dropped_chars = 0 } },
    }
end

return {
    {
        name = 'request context keeps collector statistics even when collected text is empty',
        run = function()
            local root = helpers.setup_root_config { context_providers = { lsp = { enable = true } } }
            local collector = require 'bilayer.context.lsp'
            local original = collector.collect
            local calls = 0
            rawset(collector, 'collect', function()
                calls = calls + 1
                return nil, stats()
            end)
            local ok, err = xpcall(function()
                local utils = require 'bilayer.utils'
                local ctx = utils.get_context(utils.make_cmp_context())
                helpers.expect_equal(ctx.opts.lsp_context, nil)
                helpers.expect_equal(ctx.opts.lsp_stats, stats())
                root.config.context_providers.lsp.enable = false
                ctx = utils.get_context(utils.make_cmp_context())
                helpers.expect_equal(ctx.opts.lsp_stats, nil)
                helpers.expect_equal(calls, 1)
            end, debug.traceback)
            rawset(collector, 'collect', original)
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'benchmark JSON preserves per-case collection statistics without fabricating missing samples',
        run = function()
            local report = require 'report'
            local dir = vim.fn.tempname()
            local ok, err = xpcall(function()
                local path = report.write({ experiment = 'line', n_cases = 2, results_dir = dir }, true, {
                    {
                        expected = 'x',
                        match = false,
                        arguments_match = false,
                        context_chars = 0,
                        ms = 1,
                        file = 'a',
                        row = 0,
                        collection_stats = stats(),
                    },
                    {
                        expected = 'y',
                        match = false,
                        arguments_match = false,
                        context_chars = 0,
                        ms = 2,
                        file = 'a',
                        row = 1,
                    },
                }, 0.1)
                local payload = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
                helpers.expect_equal(payload.cases[1].collection_stats, stats())
                helpers.expect_equal(payload.cases[2].collection_stats, nil)
            end, debug.traceback)
            vim.fn.delete(dir, 'rf')
            if not ok then
                error(err, 0)
            end
        end,
    },
}
