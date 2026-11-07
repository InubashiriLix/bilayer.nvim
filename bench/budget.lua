-- Latency summary of a set of cases: how slow the slow tail is, and how many
-- cases fit inside a comfortable wait.
local M = {}

--- Latency a person is willing to wait for one case, in milliseconds.
M.DEFAULT_MS = 6000

---@param sorted number[] Milliseconds, ascending.
---@param p number Between 0 and 100.
---@return number
local function percentile(sorted, p)
    local n = #sorted
    if n == 0 then
        return 0
    end
    local pos = (n - 1) * p / 100
    local lo = math.floor(pos)
    local hi = math.min(lo + 1, n - 1)
    return sorted[lo + 1] + (sorted[hi + 1] - sorted[lo + 1]) * (pos - lo)
end

---@class bench.Budget
---@field budget_ms number?
---@field over integer? Cases slower than the budget, when a budget is given.
---@field median_ms number
---@field p90_ms number

---@param timings number[] Milliseconds per case.
---@param budget_ms number? Comfortable wait per case.
---@return bench.Budget
function M.summarize(timings, budget_ms)
    local sorted = vim.deepcopy(timings)
    table.sort(sorted)
    local summary = {
        budget_ms = budget_ms,
        median_ms = percentile(sorted, 50),
        p90_ms = percentile(sorted, 90),
    }
    if budget_ms then
        summary.over = 0
        for _, ms in ipairs(sorted) do
            if ms > budget_ms then
                summary.over = summary.over + 1
            end
        end
    end
    return summary
end

return M
