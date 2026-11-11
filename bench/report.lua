-- Prints the run summary and writes it next to the run as JSON.
local M = {}

local budget = require 'budget'
local pairing = require 'pairing'
local runtime = require 'runtime'

local RESULTS_DIR = vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)) .. '/results'

---@class bench.Result
---@field expected string
---@field output string?
---@field got string?
---@field match boolean Exact match.
---@field arguments_match boolean The arguments match, with a missing final `)` tolerated.
---@field error string?
---@field context_chars integer
---@field collection_stats? bilayer.context.lsp.Stats Collection timing and source character counts.
---@field ms number
---@field file string
---@field row integer
---@field lines_ok? integer Lines of a block completion that matched.
---@field lines_total? integer Lines the block has.

---@param n integer
---@param d integer
---@return string
local function pct(n, d)
    if d == 0 then
        return 'n/a'
    end
    return ('%.1f%%'):format(100 * n / d)
end

---@param results bench.Result[]
---@param key 'ms'|'context_chars'
---@return number
local function mean(results, key)
    local sum = 0
    for _, r in ipairs(results) do
        sum = sum + (r[key] or 0)
    end
    return #results > 0 and sum / #results or 0
end

---@param results bench.Result[]
---@param key 'match'|'arguments_match'
---@return integer
local function counted(results, key)
    local n = 0
    for _, r in ipairs(results) do
        if r[key] then
            n = n + 1
        end
    end
    return n
end

--- Lines of the block completions that matched and were expected, summed over
--- the cases, which is zero for single-line experiments.
---@param results bench.Result[]
---@return integer ok
---@return integer total
local function block_lines(results)
    local ok, total = 0, 0
    for _, r in ipairs(results) do
        ok = ok + (r.lines_ok or 0)
        total = total + (r.lines_total or 0)
    end
    return ok, total
end

--- Latency summary of the run. The comfortable budget is only used when
--- BENCH_COMFORT_BUDGET_S is set.
---@param results bench.Result[]
---@return bench.Budget
local function latency(results)
    local timings = {}
    for _, r in ipairs(results) do
        timings[#timings + 1] = r.ms or 0
    end
    local comfort_s = tonumber(vim.env.BENCH_COMFORT_BUDGET_S or '')
    return budget.summarize(timings, comfort_s and comfort_s * 1000 or nil)
end

---@class bench.RunHashes
---@field pair_id string
---@field case_manifest_hash string
---@field settings_hash string
---@field plugin_version string

--- The case manifest and the settings that change the result of a run. The
--- context arm is left out, because the two arms of one pair differ only in it.
---@param meta table
---@return bench.RunHashes
function M.run_hashes(meta)
    local case_manifest_hash = pairing.case_manifest_hash(meta.case_manifest or meta.cases or {})
    local settings_hash = pairing.settings_hash {
        experiment = meta.experiment,
        model = meta.model or '',
        provider = meta.provider or 'fim',
        max_tokens = meta.max_tokens or 0,
        temperature = meta.temperature or 0,
        after_filter = meta.after_filter or 0,
        -- A missing or false value hashes the same as an explicit 0.
        no_suffix = meta.no_suffix and 1 or 0,
        plugin_version = meta.plugin_version or 'unknown',
        input_manifest_hash = meta.input_manifest_hash or '',
        context_config_hash = meta.context_config_hash or '',
        implementation_hash = meta.implementation_hash or '',
        runtime_manifest_hash = meta.runtime_manifest_hash or '',
        lsp_settle_ms = meta.lsp_settle_ms or 0,
    }
    return {
        pair_id = pairing.pair_id(case_manifest_hash, settings_hash),
        case_manifest_hash = case_manifest_hash,
        settings_hash = settings_hash,
        plugin_version = meta.plugin_version or 'unknown',
    }
end

--- Summary of the recorded run of the other context arm that measured the same
--- cases with the same settings. Returns nothing when none or several recorded
--- runs match, and says which case it is.
---@param meta table
---@param context_on boolean
---@return table? peer
---@return string? message
function M.find_peer(meta, context_on)
    if meta.identity_errors and #meta.identity_errors > 0 then
        local message = 'delta: not computed, ' .. table.concat(meta.identity_errors, '; ')
        print(message)
        return nil, message
    end
    for _, field in ipairs {
        'input_manifest_hash',
        'context_config_hash',
        'implementation_hash',
        'runtime_manifest_hash',
    } do
        if type(meta[field]) ~= 'string' or meta[field] == '' then
            local message = 'delta: not computed, run identity is incomplete: missing ' .. field
            print(message)
            return nil, message
        end
    end
    local valid, runtime_error = runtime.validate(meta, context_on)
    if not valid then
        local message = 'delta: not computed, ' .. runtime_error
        print(message)
        return nil, message
    end
    local dir = meta.results_dir or RESULTS_DIR
    local pair_id = M.run_hashes(meta).pair_id
    local files = vim.fn.glob(dir .. '/*.json', true, true)
    local peers = {}
    for _, path in ipairs(files) do
        local ok, json = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), '\n'))
        if
            ok
            and type(json) == 'table'
            and json.experiment == meta.experiment
            and type(json.context_on) == 'boolean'
            and json.context_on ~= context_on
            and (json.identity_errors == nil or (type(json.identity_errors) == 'table' and #json.identity_errors == 0))
            and json.pair_id == pair_id
            and type(json.case_manifest) == 'table'
            and type(json.input_manifest_hash) == 'string'
            and json.input_manifest_hash ~= ''
            and type(json.context_config_hash) == 'string'
            and json.context_config_hash ~= ''
            and type(json.implementation_hash) == 'string'
            and json.implementation_hash ~= ''
            and runtime.validate(json, json.context_on)
        then
            local hash_ok, hashes = pcall(M.run_hashes, json)
            if
                hash_ok
                and hashes.pair_id == pair_id
                and hashes.pair_id == json.pair_id
                and hashes.settings_hash == json.settings_hash
                and hashes.case_manifest_hash == json.case_manifest_hash
            then
                peers[#peers + 1] = { path = path, json = json }
            end
        end
    end

    local message
    if #peers == 0 then
        message = ('delta: not computed, no recorded run of the other context arm has pair_id %s'):format(
            pair_id:sub(1, 12)
        )
        print(message)
        return nil, message
    end
    if #peers > 1 then
        local paths = {}
        for _, peer in ipairs(peers) do
            paths[#paths + 1] = peer.path
        end
        message = ('delta: not computed, %d recorded runs have pair_id %s: %s'):format(
            #peers,
            pair_id:sub(1, 12),
            table.concat(paths, ', ')
        )
        print(message)
        return nil, message
    end
    return peers[1].json
end

---@param meta table
---@param context_on boolean
---@param results bench.Result[]
---@param wall_s number
---@return string path
function M.write(meta, context_on, results, wall_s)
    local dir = meta.results_dir or RESULTS_DIR
    vim.fn.mkdir(dir, 'p')
    local stamp = os.date '%Y%m%dT%H%M%S'
    local path = ('%s/%s_ctx-%s_n%d_%s.json'):format(
        dir,
        meta.experiment,
        context_on and 'on' or 'off',
        meta.n_cases,
        stamp
    )
    local hashes = M.run_hashes(meta)
    local n_matched = counted(results, 'match')
    local n_arguments = counted(results, 'arguments_match')
    local lines_ok, lines_total = block_lines(results)
    local run_latency = latency(results)
    local payload = {
        experiment = meta.experiment,
        provider = meta.provider,
        context_on = context_on,
        project = meta.project,
        n_cases = meta.n_cases,
        matched = n_matched,
        rate = #results > 0 and n_matched / #results or 0,
        -- The arguments_match outcome only differs from the exact outcome on the
        -- args experiment, where the model has to write the closing `)`.
        arguments_match = n_arguments,
        arguments_match_rate = #results > 0 and n_arguments / #results or 0,
        lines_ok = lines_ok,
        lines_total = lines_total,
        wall_s = wall_s,
        model = meta.model,
        max_tokens = meta.max_tokens,
        edits_on = meta.edits_on == true,
        definition_body_lines = meta.definition_body_lines or 0,
        timeout_ms = meta.timeout_ms or 0,
        temperature = meta.temperature or 0,
        after_filter = meta.after_filter or 0,
        no_suffix = meta.no_suffix == true,
        concurrency = meta.concurrency,
        lsp_settle_ms = meta.lsp_settle_ms,
        request_failures = meta.request_failures or 0,
        pair_id = hashes.pair_id,
        case_manifest_hash = hashes.case_manifest_hash,
        settings_hash = hashes.settings_hash,
        plugin_version = hashes.plugin_version,
        input_manifest_hash = meta.input_manifest_hash,
        context_config_hash = meta.context_config_hash,
        implementation_hash = meta.implementation_hash,
        runtime_manifest = meta.runtime_manifest,
        runtime_manifest_hash = meta.runtime_manifest_hash,
        runtime_observation = meta.runtime_observation,
        identity_errors = meta.identity_errors,
        case_manifest = meta.cases,
        mean_request_ms = mean(results, 'ms'),
        median_request_ms = run_latency.median_ms,
        p90_request_ms = run_latency.p90_ms,
        over_budget = run_latency.over,
        comfort_budget_ms = run_latency.budget_ms,
        mean_context_chars = mean(results, 'context_chars'),
        cases = results,
    }
    vim.fn.writefile({ vim.json.encode(payload) }, path)
    return path
end

---@param meta table
---@param context_on boolean
---@param results bench.Result[]
---@param wall_s number
---@param path string
function M.print_table(meta, context_on, results, wall_s, path)
    local n_matched = counted(results, 'match')
    local n_arguments = counted(results, 'arguments_match')
    local run_latency = latency(results)
    print(
        ('%-5s %-7s %6s %8s %8s %9s %8s %7s %7s %9s'):format(
            'exp',
            'context',
            'cases',
            'matched',
            'rate',
            'mean_ms',
            'args_ok',
            'p50_ms',
            'p90_ms',
            'wall_s'
        )
    )
    print(
        ('%-5s %-7s %6d %8d %8s %9.0f %8d %7.0f %7.0f %9.1f'):format(
            meta.experiment,
            context_on and 'on' or 'off',
            #results,
            n_matched,
            pct(n_matched, #results),
            mean(results, 'ms'),
            n_arguments,
            run_latency.median_ms,
            run_latency.p90_ms,
            wall_s
        )
    )
    print(
        ('exact: %d/%d (%s), arguments_match: %d/%d (%s)'):format(
            n_matched,
            #results,
            pct(n_matched, #results),
            n_arguments,
            #results,
            pct(n_arguments, #results)
        )
    )
    if meta.request_failures and meta.request_failures > 0 then
        print(('request failures: %d of %d cases'):format(meta.request_failures, #results))
    end
    if run_latency.over then
        print(('over the %.0f ms budget: %d of %d'):format(run_latency.budget_ms, run_latency.over, #results))
    end
    local peer = M.find_peer(meta, context_on)
    local lines_ok, lines_total = block_lines(results)
    if lines_total > 0 then
        print(('lines: %d/%d matched (%s)'):format(lines_ok, lines_total, pct(lines_ok, lines_total)))
    end
    if peer then
        print(
            ('delta vs ctx-%s: %+.1f pp (%s -> %s)'):format(
                peer.context_on and 'on' or 'off',
                100 * (n_matched / math.max(#results, 1) - peer.rate),
                pct(peer.matched, peer.n_cases),
                pct(n_matched, #results)
            )
        )
    end
    print('results: ' .. path)
end

return M
