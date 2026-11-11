-- Reports how many bank cases need editor context: their answer carries an
-- identifier that does not appear in the text the model can see.
--
-- Visible text is the source file with the case's cut span deleted, rebuilt as
-- prefix .. suffix. The window the prompt builder applies is a later
-- refinement.
--
-- BENCH_BANK and BENCH_PROJECT are required. BENCH_SPLIT is dev or heldout
-- (default dev); BENCH_CASE_IDS limits the report to comma-separated ids.

local M = {}

local bank_check = require 'bank_check'
local read_bytes = require('bank_build').read_bytes

---@type table<string, boolean>
local KEYWORDS = {}
for word in ([[
and as async await break const continue crate do dyn else elseif end enum
extern false fn for function goto if impl in let local loop match mod move
mut nil not or pub ref repeat return self Self static struct super then trait
true type unsafe until use where while
]]):gmatch '%S+' do
    KEYWORDS[word] = true
end

--- The identifiers of an answer, without repeats and without keywords.
---@param expected string
---@return string[]
local function identifiers(expected)
    local seen, words = {}, {}
    for word in expected:gmatch '[%a_][%w_]*' do
        if #word >= 2 and not KEYWORDS[word] and not seen[word] then
            seen[word] = true
            words[#words + 1] = word
        end
    end
    return words
end

--- The file text with the case's cut span deleted.
---@param case table
---@param data string
---@return string
local function visible_text(case, data)
    local lines = vim.split(data, '\n', { plain = true })
    local row = case.row + 1
    if case.experiment == 'line' then
        table.remove(lines, row)
    elseif case.experiment == 'block' then
        for _ = 1, case.nrows do
            table.remove(lines, row)
        end
    else
        lines[row] = lines[row]:sub(1, case.col) .. lines[row]:sub(case.close_col + 1)
    end
    return table.concat(lines, '\n')
end

--- Keep the cases whose ids are listed.
---@param cases table[]
---@param ids string? Comma-separated case ids.
---@return table[]
local function select_cases(cases, ids)
    if ids == nil or ids == '' then
        return cases
    end
    local wanted = {}
    for id in ids:gmatch '[^,]+' do
        wanted[vim.trim(id)] = true
    end
    return vim.tbl_filter(function(case)
        return wanted[case.case_id] == true
    end, cases)
end

--- Count cases whose answer has an identifier outside the visible text.
---@param cases table[]
---@return { total: number, needs_context: number, fully_visible: number, by_experiment: table, by_group: table, needs_ids: string[], visible_ids: string[] }
function M.summarize(cases)
    local summary = {
        total = 0,
        needs_context = 0,
        fully_visible = 0,
        by_experiment = {},
        by_group = {},
        needs_ids = {},
        visible_ids = {},
    }
    for _, case in ipairs(cases) do
        local visible = visible_text(case, read_bytes(case.file))
        local needs = false
        for _, word in ipairs(identifiers(case.expected)) do
            if not visible:find(word, 1, true) then
                needs = true
            end
        end
        local outcome = needs and 'needs_context' or 'fully_visible'
        local state = needs and 'needs' or 'visible'
        summary.total = summary.total + 1
        summary[outcome] = summary[outcome] + 1
        local ids = summary[outcome == 'needs_context' and 'needs_ids' or 'visible_ids']
        ids[#ids + 1] = case.case_id
        for _, field in ipairs { 'by_experiment', 'by_group' } do
            local name = case[field == 'by_experiment' and 'experiment' or 'group']
            local bucket = summary[field][name] or { needs = 0, visible = 0 }
            bucket[state] = bucket[state] + 1
            summary[field][name] = bucket
        end
    end
    return summary
end

---@param label string
---@param counts table<string, { needs: number, visible: number }>
local function print_buckets(label, counts)
    local names = vim.tbl_keys(counts)
    table.sort(names)
    for _, name in ipairs(names) do
        print(
            ('  %s %s: %d needs context, %d fully visible'):format(
                label,
                name,
                counts[name].needs,
                counts[name].visible
            )
        )
    end
end

---@param label string
---@param ids string[]
local function print_ids(label, ids)
    print(('  %s: %s'):format(label, #ids > 0 and table.concat(ids, ', ', 1, math.min(12, #ids)) or 'none'))
end

--- Print the answerability report for the bank named by the environment.
function M.main()
    local out = assert(vim.env.BENCH_BANK, 'BENCH_BANK is required')
    local project = assert(vim.env.BENCH_PROJECT, 'BENCH_PROJECT is required')
    local split = vim.env.BENCH_SPLIT
    if split == nil or split == '' then
        split = 'dev'
    end
    local cases = bank_check.load_cases(out, project, split)
    local summary = M.summarize(select_cases(cases, vim.env.BENCH_CASE_IDS))
    print(
        ('answerability (split %s): %d cases, %d need context, %d fully visible'):format(
            split,
            summary.total,
            summary.needs_context,
            summary.fully_visible
        )
    )
    print_buckets('experiment', summary.by_experiment)
    print_buckets('group', summary.by_group)
    print_ids('needs context', summary.needs_ids)
    print_ids('fully visible', summary.visible_ids)
end

return M
