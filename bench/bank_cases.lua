-- Chooses the cases of a run: a frozen bank when BENCH_BANK names one, the
-- project's own candidates otherwise.
local M = {}

local bank_check = require 'bank_check'

---@class bench.BankCase : bench.Case
---@field case_id string Frozen bank id.
---@field case_hash string Frozen bank case hash.

---@param env table<string, string|nil>
---@return string? out Bank directory, or nil when the switch is not set.
local function bank_dir(env)
    local out = env.BENCH_BANK
    if out == nil or out == '' then
        return nil
    end
    return out
end

--- The split a run uses. Held-out cases need an explicit request.
---@param env table<string, string|nil>
---@return string
local function split_for(env)
    local split = env.BENCH_SPLIT
    if split == nil or split == '' then
        return 'dev'
    end
    assert(split == 'dev' or split == 'heldout', 'BENCH_SPLIT must be "dev" or "heldout"')
    return split
end

--- Build the completion cases for one run.
---@param env table<string, string|nil>
---@param project string Project root.
---@param experiment string 'line', 'args' or 'block'.
---@param n integer Number of cases.
---@param block_rows integer? Lines per block case.
---@return (bench.Case|bench.BankCase)[]
function M.load(env, project, experiment, n, block_rows)
    local out = bank_dir(env)
    if not out then
        return require('cases')[experiment](project, n, block_rows)
    end
    local split = split_for(env)
    local frozen_cases = bank_check.load_cases(out, project, split)
    local selected = {}
    for _, case in ipairs(frozen_cases) do
        if case.experiment == experiment then
            selected[#selected + 1] = case
        end
    end
    assert(#selected > 0, ('bank %s has no %s cases for split %s'):format(out, experiment, split))
    local cases = {}
    for index = 1, math.min(n, #selected) do
        cases[index] = selected[index]
    end
    return cases
end

--- Build the repair candidates for one run.
---@param env table<string, string|nil>
---@param project string Project root.
---@return table[]? candidates Nil when BENCH_BANK is not set.
function M.repair(env, project)
    local out = bank_dir(env)
    if not out then
        return nil
    end
    local split = split_for(env)
    local cases = bank_check.load_repair_cases(out, project, split)
    if #cases == 0 then
        error(
            ('the frozen bank has no %s repair cases: %s'):format(
                split,
                table.concat(bank_check.repair_reasons(out), '; ')
            ),
            0
        )
    end
    return cases
end

return M
