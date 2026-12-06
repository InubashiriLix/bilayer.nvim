local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path
local rescore = require 'rescore'

local function saved()
    return {
        experiment = 'args',
        n_cases = 3,
        matched = 2,
        context_on = false,
        cases = {
            { expected = 'foo()', output = 'foo()) trailing', match = true },
            { expected = 'bar', output = 'bar', raw_output = 'must not use this)', match = true },
            { expected = 'baz', error = 'offline failure', match = false },
        },
    }
end

return {
    {
        name = 'offline rescoring uses saved filtered output and keeps errors in the denominator',
        run = function()
            local run = saved()
            local before = vim.deepcopy(run)
            local result = rescore.args(run, 'source-content-hash', 'scorer-content-hash')
            helpers.expect_equal(result.original_matched, 2)
            helpers.expect_equal(result.matched, 1)
            helpers.expect_equal(result.arguments_match, 2)
            helpers.expect_equal(result.rate, 1 / 3)
            helpers.expect_equal(result.request_failures, 1)
            helpers.expect_equal(result.automatic_pairing, false)
            helpers.expect_equal(result.pair_id, nil)
            helpers.expect_equal(result.source_hash, 'source-content-hash')
            helpers.expect_equal(result.scorer_hash, 'scorer-content-hash')
            helpers.expect_equal(run, before)
            helpers.expect_equal(result, rescore.args(run, 'source-content-hash', 'scorer-content-hash'))
        end,
    },
    {
        name = 'offline rescoring refuses incomplete or unrelated saved runs',
        run = function()
            local run = saved()
            run.n_cases = 4
            helpers.expect_equal(pcall(rescore.args, run, 'a', 'b'), false)
            run = saved()
            run.cases[1].output = nil
            helpers.expect_equal(pcall(rescore.args, run, 'a', 'b'), false)
            run = saved()
            run.experiment = 'repair'
            helpers.expect_equal(pcall(rescore.args, run, 'a', 'b'), false)
        end,
    },
}
