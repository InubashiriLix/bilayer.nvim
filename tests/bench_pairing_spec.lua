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

local function runtime_evidence(context_on)
    local hash = string.rep('1', 64)
    local manifest = {
        schema_version = 1,
        platform = { sysname = 'Linux', release = 'fixture', machine = 'fixture' },
        nvim = {
            entry_path = '/bin/nvim',
            resolved_path = '/bin/nvim',
            sha256 = hash,
            version = 'fixture',
            runtime_root = '/runtime',
            runtime_lua_hash = hash,
        },
        tools = {},
        dispatch = { project_cwd = '/project' },
        compiler = {
            sysroot = '/sysroot',
            drivers = {
                {
                    entry_path = '/sysroot/lib/librustc_driver.so',
                    resolved_path = '/sysroot/lib/librustc_driver.so',
                    sha256 = hash,
                },
            },
            standard_source = { path = '/sysroot/lib/rustlib/src/rust/library', present = false },
        },
        parser = { language = 'rust', state = 'absent', candidates = {} },
    }
    for _, spec in ipairs { { 'rust_analyzer', 'rust-analyzer' }, { 'cargo', 'cargo' }, { 'rustc', 'rustc' } } do
        manifest.tools[spec[1]] = {
            requested_argv = { spec[2] },
            entry_path = '/bin/' .. spec[2],
            resolved_path = '/bin/' .. spec[2],
            sha256 = hash,
            entry_sha256 = hash,
            version = 'fixture',
            dispatch = 'direct',
        }
    end
    local lsp = context_on
            and {
                active = true,
                attached_clients = 1,
                initialized = true,
                cmd = { '/bin/rust-analyzer' },
                server_info = { name = 'rust-analyzer' },
            }
        or { active = false, attached_clients = 0 }
    return {
        runtime_manifest = manifest,
        runtime_manifest_hash = require('identity').value_hash(manifest),
        runtime_observation = {
            context_on = context_on,
            lsp = lsp,
            parser_probe = { state = 'absent', language = 'rust' },
        },
    }
end

---@param overrides? table
---@return table
local function meta(overrides)
    return vim.tbl_deep_extend('force', runtime_evidence(true), {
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
        input_manifest_hash = 'test-project-content',
        context_config_hash = 'test-context-settings',
        implementation_hash = 'test-code-content',
        lsp_settle_ms = 120,
        results_dir = vim.fn.tempname(),
        cases = cases(),
    }, overrides or {})
end

local function write_run(dir, name, payload)
    local observation = payload.runtime_observation or runtime_evidence(payload.context_on).runtime_observation
    payload = vim.tbl_deep_extend('force', meta(), payload)
    payload.runtime_observation = observation
    payload.case_manifest = cases()
    local hashes = report.run_hashes(payload)
    payload.settings_hash = hashes.settings_hash
    payload.case_manifest_hash = hashes.case_manifest_hash
    vim.fn.mkdir(dir, 'p')
    local path = dir .. '/' .. name .. '.json'
    vim.fn.writefile({ vim.json.encode(payload) }, path)
    return path
end

local tests = {
    {
        name = 'bench.report refuses a delta without source and configuration identities',
        run = function()
            for _, field in ipairs {
                'input_manifest_hash',
                'context_config_hash',
                'implementation_hash',
                'runtime_manifest_hash',
            } do
                local run_meta = meta()
                run_meta[field] = nil
                local peer, message = report.find_peer(run_meta, true)
                helpers.expect_equal(peer, nil)
                helpers.expect_truthy(message:find(field, 1, true))
            end
        end,
    },
    {
        name = 'bench.report includes input, config and implementation identities in the pair id',
        run = function()
            local original = report.run_hashes(meta()).pair_id
            for _, field in ipairs {
                'input_manifest_hash',
                'context_config_hash',
                'implementation_hash',
                'runtime_manifest_hash',
                'lsp_settle_ms',
            } do
                local run_meta = meta()
                run_meta[field] = field == 'lsp_settle_ms' and 300 or 'different-content'
                helpers.expect_truthy(original ~= report.run_hashes(run_meta).pair_id)
            end
        end,
    },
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
                input_manifest_hash = run_meta.input_manifest_hash,
                context_config_hash = run_meta.context_config_hash,
                implementation_hash = run_meta.implementation_hash,
                runtime_manifest_hash = run_meta.runtime_manifest_hash,
                lsp_settle_ms = run_meta.lsp_settle_ms,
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

for _, item in ipairs {
    {
        'legacy manifest',
        function(peer)
            peer.runtime_manifest = nil
        end,
    },
    {
        'missing runtime hash',
        function(peer)
            peer.runtime_manifest_hash = nil
        end,
    },
    {
        'inconsistent runtime hash',
        function(peer)
            peer.runtime_manifest.nvim.version = 'forged'
        end,
    },
    {
        'forged stored pair id',
        function(peer)
            peer.model = 'different-recorded-model'
        end,
    },
    {
        'incomplete source identity',
        function(peer)
            peer.input_manifest_hash = nil
        end,
    },
    {
        'invalid off observation',
        function(peer)
            peer.runtime_observation.lsp.active = true
        end,
    },
    {
        'invalid parser observation',
        function(peer)
            peer.runtime_observation.parser_probe.state = 'loaded'
        end,
    },
    {
        'missing case manifest',
        function(peer)
            peer.case_manifest = nil
        end,
    },
    {
        'forged recorded cases',
        function(peer)
            peer.case_manifest[1].expected = 'forged-answer'
        end,
    },
    {
        'recorded runtime drift',
        function(peer)
            peer.identity_errors = { 'RUNTIME_CHANGED: runtime changed' }
        end,
    },
} do
    tests[#tests + 1] = {
        name = 'bench.report rejects peer with ' .. item[1],
        run = function()
            local current = meta()
            local path = write_run(
                current.results_dir,
                'peer',
                { context_on = false, pair_id = report.run_hashes(current).pair_id }
            )
            local peer = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
            item[2](peer)
            vim.fn.writefile({ vim.json.encode(peer) }, path)
            local found, message = report.find_peer(current, true)
            helpers.expect_equal(found, nil)
            helpers.expect_match(message, 'no recorded run')
            vim.fn.delete(current.results_dir, 'rf')
        end,
    }
end

tests[#tests + 1] = {
    name = 'bench.report rejects invalid current runtime observation',
    run = function()
        local current = meta()
        current.runtime_observation.lsp.cmd = { '/other/rust-analyzer' }
        local peer, message = report.find_peer(current, true)
        helpers.expect_equal(peer, nil)
        helpers.expect_match(message, 'invalid on arm')
    end,
}

return tests
