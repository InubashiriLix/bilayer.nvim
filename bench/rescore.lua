-- Re-score saved answers without constructing requests or changing their text.
local M = {}
local scoring = require 'scoring'

---@param run table
---@param source_hash string
---@param scorer_hash string
---@return table
function M.args(run, source_hash, scorer_hash)
    assert(run.experiment == 'args', 'only saved args runs are supported')
    assert(type(run.cases) == 'table' and #run.cases > 0, 'saved cases are missing')
    assert(run.n_cases == #run.cases, 'saved case count is incomplete')
    local cases, exact, arguments, errors, original = {}, 0, 0, 0, 0
    for index, case in ipairs(run.cases) do
        assert(type(case.expected) == 'string', 'saved expected arguments are missing')
        assert(type(case.match) == 'boolean', 'saved original outcome is missing')
        assert(
            type(case.output) == 'string' or type(case.error) == 'string',
            'saved output or request error is missing'
        )
        local outcome = { match = false, arguments_match = false, closed = false }
        if case.error then
            errors = errors + 1
        else
            outcome = scoring.args(case.output:gsub('\r', ''), case.expected)
        end
        exact = exact + (outcome.match and 1 or 0)
        arguments = arguments + (outcome.arguments_match and 1 or 0)
        original = original + (case.match and 1 or 0)
        cases[#cases + 1] = {
            index = index,
            file = case.file,
            row = case.row,
            original_match = case.match,
            match = outcome.match,
            arguments_match = outcome.arguments_match,
            closed = outcome.closed,
            request_error = case.error ~= nil,
        }
    end
    return {
        schema = 'bilayer-offline-args-rescore-v1',
        source_hash = source_hash,
        scorer_hash = scorer_hash,
        experiment = 'args',
        model = run.model,
        provider = run.provider,
        context_on = run.context_on,
        n_cases = #cases,
        original_matched = original,
        original_reported_matched = run.matched,
        matched = exact,
        rate = exact / #cases,
        arguments_match = arguments,
        arguments_match_rate = arguments / #cases,
        request_failures = errors,
        automatic_pairing = false,
        output_basis = 'saved output; no new generation or filtering',
        cases = cases,
    }
end

return M
