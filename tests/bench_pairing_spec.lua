local helpers = require 'tests.helpers'

helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path

local pairing = require 'pairing'
local report = require 'report'

local function cases()
    return {
        {
            file = '/project/src/a.rs',
            row = 3,
            col = 4,
            expected = 'bar',
            close_col = 8,
        },
        {
            file = '/project/src/b.rs',
            row = 7,
            col = 0,
            expected = 'let x = 1;',
        },
    }
end

local function meta(overrides)
    return vim.tbl_deep_extend('force', {
        experiment = 'args',
        provider = 'fim',
        project = '/project',
        n_cases = 2,
        model = 'model-a',
        max_tokens = 40,
        temperature = 0,
        after_filter = 0,
        no_suffix = false,
        plugin_version = 'v1',
        results_dir = vim.fn.tempname(),
        cases = cases(),
    }, overrides or {})
end

local function write_run(dir, name, payload)
    vim.fn.mkdir(dir, 'p')
    local path = dir .. '/' .. name .. '.json'
    vim.fn.writefile({ vim.json.encode(payload) }, path)
    return path
end

return {
    {
        name = 'bench.pairing.case_manifest_hash does not depend on case order',
        run = function()
            local forward = pairing.case_manifest_hash(cases())
            local backward = pairing.case_manifest_hash { cases()[2], cases()[1] }
            helpers.expect_equal(forward, backward)

            local changed = cases()
            changed[1].expected = 'baz'
            helpers.expect_truthy(forward ~= pairing.case_manifest_hash(changed))
        end,
    },
    {
        name = 'bench.pairing.settings_hash covers the settings that change results',
        run = function()
            local base = {
                model = 'model-a',
                provider = 'fim',
                max_tokens = 40,
                temperature = 0,
                after_filter = 0,
                no_suffix = 0,
                plugin_version = 'v1',
            }
            local reordered = {
                plugin_version = 'v1',
                no_suffix = 0,
                after_filter = 0,
                temperature = 0,
                max_tokens = 40,
                provider = 'fim',
                model = 'model-a',
            }
            local base_hash = pairing.settings_hash(base)
            helpers.expect_equal(base_hash, pairing.settings_hash(reordered))

            for _, change in ipairs {
                { model = 'model-b' },
                { provider = 'chat' },
                { max_tokens = 128 },
                { temperature = 1 },
                { after_filter = 12 },
                { no_suffix = 1 },
                { plugin_version = 'v2' },
            } do
                helpers.expect_truthy(base_hash ~= pairing.settings_hash(vim.tbl_deep_extend('force', base, change)))
            end
        end,
    },
    {
        name = 'bench.report.run_hashes writes the pair id and the individual hashes',
        run = function()
            local run_meta = meta()
            local hashes = report.run_hashes(run_meta)
            local manifest = pairing.case_manifest_hash(run_meta.cases)
            local settings = pairing.settings_hash {
                experiment = run_meta.experiment,
                model = run_meta.model,
                provider = run_meta.provider,
                max_tokens = run_meta.max_tokens,
                temperature = run_meta.temperature,
                after_filter = run_meta.after_filter,
                no_suffix = 0,
                plugin_version = run_meta.plugin_version,
            }
            helpers.expect_equal(hashes.case_manifest_hash, manifest)
            helpers.expect_equal(hashes.settings_hash, settings)
            helpers.expect_equal(hashes.pair_id, pairing.pair_id(manifest, settings))
            helpers.expect_equal(hashes.plugin_version, 'v1')
        end,
    },
    {
        name = 'bench.report.find_peer returns nothing and says so when no run matches',
        run = function()
            local run_meta = meta()
            local peer, message = report.find_peer(run_meta, true)
            helpers.expect_equal(peer, nil)
            helpers.expect_match(message, 'no recorded run')
        end,
    },
    {
        name = 'bench.report.find_peer rejects a run with a different pair id',
        run = function()
            local run_meta = meta()
            local other = meta { model = 'model-b' }
            write_run(run_meta.results_dir, 'other', {
                experiment = 'args',
                context_on = false,
                n_cases = 2,
                matched = 1,
                rate = 0.5,
                pair_id = report.run_hashes(other).pair_id,
            })
            local peer, message = report.find_peer(run_meta, true)
            helpers.expect_equal(peer, nil)
            helpers.expect_match(message, 'no recorded run')
        end,
    },
    {
        name = 'bench.report.find_peer returns the single run of the other context arm',
        run = function()
            local run_meta = meta()
            local pair_id = report.run_hashes(run_meta).pair_id
            write_run(run_meta.results_dir, 'peer', {
                experiment = 'args',
                context_on = false,
                n_cases = 2,
                matched = 1,
                rate = 0.5,
                pair_id = pair_id,
            })
            local peer = report.find_peer(run_meta, true)
            helpers.expect_equal(peer and peer.matched, 1)
        end,
    },
    {
        name = 'bench.report.find_peer refuses to pick one of several matching runs',
        run = function()
            local run_meta = meta()
            local pair_id = report.run_hashes(run_meta).pair_id
            for _, name in ipairs { 'one', 'two' } do
                write_run(run_meta.results_dir, name, {
                    experiment = 'args',
                    context_on = false,
                    n_cases = 2,
                    matched = 1,
                    rate = 0.5,
                    pair_id = pair_id,
                })
            end
            local peer, message = report.find_peer(run_meta, true)
            helpers.expect_equal(peer, nil)
            helpers.expect_match(message, '2 recorded runs')
        end,
    },
}
