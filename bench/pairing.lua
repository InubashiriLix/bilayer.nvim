-- Identifiers that say whether two benchmark runs measured the same thing.
local M = {}

---@param text string
---@return string
function M.hash(text)
    return vim.fn.sha256(text)
end

--- Hash of the cases a run measured. The order does not matter, so the same
--- sampled cases always give the same hash.
---@param cases table[]
---@return string
function M.case_manifest_hash(cases)
    local rows = {}
    for _, case in ipairs(cases) do
        if case.case_id and case.case_hash then
            rows[#rows + 1] = case.case_id .. '\t' .. case.case_hash
        else
            rows[#rows + 1] = table.concat({
                case.file,
                tostring(case.row),
                tostring(case.col),
                tostring(case.close_col or ''),
                tostring(case.nrows or 1),
                case.expected,
            }, '\t')
        end
    end
    table.sort(rows)
    return M.hash(table.concat(rows, '\n'))
end

--- Hash of the settings that change the result of a run. Keys are sorted, so
--- the order they are written in does not matter.
---@param settings table<string, string|number|boolean>
---@return string
function M.settings_hash(settings)
    local keys = {}
    for key in pairs(settings) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    local rows = {}
    for _, key in ipairs(keys) do
        rows[#rows + 1] = key .. '=' .. tostring(settings[key])
    end
    return M.hash(table.concat(rows, '\n'))
end

--- The two context arms of one measurement share this id. A pair differs in
--- the context arm only, which this id leaves out.
---@param case_manifest_hash string
---@param settings_hash string
---@return string
function M.pair_id(case_manifest_hash, settings_hash)
    return M.hash(case_manifest_hash .. '\n' .. settings_hash)
end

return M
