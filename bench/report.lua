-- Prints the run summary and writes it next to the run as JSON.
local M = {}

local budget = require 'budget'

local RESULTS_DIR = vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)) .. '/results'

---@class bench.Result
---@field expected string
---@field output string?
---@field match boolean
---@field error string?
---@field context_chars integer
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
---@return integer
local function matched(results)
    local n = 0
    for _, r in ipairs(results) do
        if r.match then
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

--- Summary of a previous run of the other context arm, if one is recorded.
---@param meta table
---@param context_on boolean
---@return table?
function M.find_peer(meta, context_on)
    local dir = meta.results_dir or RESULTS_DIR
    local files = vim.fn.glob(dir .. '/*.json', true, true)
    for _, path in ipairs(files) do
        local ok, json = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), '\n'))
        if
            ok
            and type(json) == 'table'
            and json.experiment == meta.experiment
            and (json.provider or 'fim') == (meta.provider or 'fim')
            and json.project == meta.project
            and json.n_cases == meta.n_cases
            and json.context_on ~= context_on
        then
            return json
        end
    end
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
    local n_matched = matched(results)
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
        lines_ok = lines_ok,
        lines_total = lines_total,
        wall_s = wall_s,
        model = meta.model,
        max_tokens = meta.max_tokens,
        temperature = 0,
        concurrency = meta.concurrency,
        lsp_settle_ms = meta.lsp_settle_ms,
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
    local n_matched = matched(results)
    local run_latency = latency(results)
    print(
        ('%-5s %-7s %6s %8s %8s %9s %7s %7s %9s'):format(
            'exp',
            'context',
            'cases',
            'matched',
            'rate',
            'mean_ms',
            'p50_ms',
            'p90_ms',
            'wall_s'
        )
    )
    print(
        ('%-5s %-7s %6d %8d %8s %9.0f %7.0f %7.0f %9.1f'):format(
            meta.experiment,
            context_on and 'on' or 'off',
            #results,
            n_matched,
            pct(n_matched, #results),
            mean(results, 'ms'),
            run_latency.median_ms,
            run_latency.p90_ms,
            wall_s
        )
    )
    if run_latency.over then
        print(('over the %.0f ms budget: %d of %d'):format(run_latency.budget_ms, run_latency.over, #results))
    end
    local peer = M.find_peer(meta, context_on)
    local lines_ok, lines_total = block_lines(results)
    if lines_total > 0 then
        print(('lines: %d/%d matched (%s)'):format(lines_ok, lines_total, pct(lines_ok, lines_total)))
    end
    if peer then
        print(('delta vs ctx-%s: %+.1f pp (%s -> %s)'):format(
            peer.context_on and 'on' or 'off',
            100 * (n_matched / math.max(#results, 1) - peer.rate),
            pct(peer.matched, peer.n_cases),
            pct(n_matched, #results)
        ))
    else
        print('delta: not computed, the other context arm has no recorded run yet')
    end
    print('results: ' .. path)
end

return M
