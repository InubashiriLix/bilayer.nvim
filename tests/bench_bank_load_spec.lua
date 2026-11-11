local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path
local bank_build = require 'bank_build'
local bank_cases = require 'bank_cases'
local bank_check = require 'bank_check'
local cases_mod = require 'cases'

local function write_project(root)
    vim.fn.mkdir(root .. '/src', 'p')
    local definitions = {}
    for index = 1, 4 do
        definitions[#definitions + 1] = ('fn c2_fn%d(alpha: i32, beta: i32) -> i32 { alpha + beta }'):format(index)
    end
    vim.fn.writefile(definitions, root .. '/src/defs.rs')
    for _, name in ipairs { 'alpha', 'beta', 'gamma' } do
        local lines = {}
        for index = 1, 4 do
            lines[#lines + 1] = ('let _ = c2_fn%d(alpha, beta);'):format(index)
        end
        for index = 1, 4 do
            local token = ('doc_%s_%d'):format(name, index)
            lines[#lines + 1] = ('/// The documented value is `%s`.'):format(token)
            lines[#lines + 1] = ('fn documented_%s_%d(value: i32) -> i32 { value }'):format(name, index)
            lines[#lines + 1] = ('let _ = documented_%s_%d(%s);'):format(name, index, token)
        end
        lines[#lines + 1] = ('struct Surface%s {'):format(name)
        for index = 1, 4 do
            lines[#lines + 1] = ('    pub field_%s_%d: i32,'):format(name, index)
        end
        lines[#lines + 1] = '}'
        for index = 1, 4 do
            lines[#lines + 1] = ('consume_%s_%d(field_%s_%d);'):format(name, index, name, index)
        end
        for index = 1, 6 do
            lines[#lines + 1] = ('let total_%s_%d = %d + counter;'):format(name, index, index)
        end
        vim.fn.writefile(lines, root .. '/src/' .. name .. '.rs')
    end
end

---@param path string
---@return table
local function load(path)
    return vim.json.decode(bank_build.read_bytes(path))
end

---@param path string
---@param value table
local function save(path, value)
    vim.fn.writefile({ bank_build.canonical(value) }, path)
end

---@param fn fun(project: string, out: string)
local function with_bank(fn)
    local root = vim.fn.tempname()
    local project = root .. '/fixture'
    write_project(project)
    local out = root .. '/bank'
    bank_build.build { project = project, out = out, per_split = 2, cargo = false }
    local ok, err = xpcall(function()
        fn(project, out)
    end, debug.traceback)
    vim.fn.delete(root, 'rf')
    if not ok then
        error(err, 0)
    end
end

---@param cases table[]
---@return table<string, boolean>
local function ids(cases)
    local out = {}
    for _, case in ipairs(cases) do
        out[case.id or case.case_id] = true
    end
    return out
end

return {
    {
        name = 'bench cases are built from the project when BENCH_BANK is not set',
        run = function()
            with_bank(function(project)
                local env = {}
                local loaded = bank_cases.load(env, project, 'line', 10, 3)
                local generated = cases_mod.line(project, 10, 3)
                helpers.expect_equal(#generated, #loaded)
                for index, case in ipairs(generated) do
                    helpers.expect_equal(case.file, loaded[index].file)
                    helpers.expect_equal(case.row, loaded[index].row)
                    helpers.expect_equal(case.expected, loaded[index].expected)
                    helpers.expect_equal(nil, loaded[index].case_id)
                end
                helpers.expect_equal(nil, bank_cases.repair(env, project))
            end)
        end,
    },
    {
        name = 'a frozen development bank loads its cases in manifest order',
        run = function()
            with_bank(function(project, out)
                local manifest = load(out .. '/manifest.json')
                local wanted = {}
                for _, row in ipairs(manifest.cases) do
                    if row.group == 'C1' then
                        wanted[#wanted + 1] = row.id
                    end
                end
                local loaded = bank_cases.load({ BENCH_BANK = out }, project, 'line', 100, 3)
                helpers.expect_equal(#wanted, #loaded)
                for index, case in ipairs(loaded) do
                    helpers.expect_equal(wanted[index], case.case_id)
                    helpers.expect_equal('dev', case.split)
                    helpers.expect_equal('line', case.experiment)
                    helpers.expect_equal(1, vim.fn.filereadable(case.file))
                    helpers.expect_truthy(case.case_hash ~= nil)
                end
            end)
        end,
    },
    {
        name = 'a held-out id cannot be loaded into a development run',
        run = function()
            with_bank(function(project, out)
                local heldout = ids(load(out .. '/heldout.manifest.json').cases)
                local dev = bank_cases.load({ BENCH_BANK = out }, project, 'line', 100, 3)
                helpers.expect_truthy(#dev > 0)
                for _, case in ipairs(dev) do
                    helpers.expect_equal('dev', case.split)
                    helpers.expect_falsy(heldout[case.case_id])
                end

                local hidden = bank_cases.load({ BENCH_BANK = out, BENCH_SPLIT = 'heldout' }, project, 'line', 100, 3)
                helpers.expect_truthy(#hidden > 0)
                for _, case in ipairs(hidden) do
                    helpers.expect_equal('heldout', case.split)
                    helpers.expect_truthy(heldout[case.case_id])
                end

                -- A held-out file copied over a development id is still rejected.
                local heldout_case = next(heldout)
                local path = out .. '/cases/' .. dev[1].case_id .. '.json'
                save(path, load(out .. '/cases/' .. heldout_case .. '.json'))
                local ok, err = pcall(bank_cases.load, { BENCH_BANK = out }, project, 'line', 100, 3)
                helpers.expect_falsy(ok)
                helpers.expect_match(tostring(err), 'id differ')
            end)
        end,
    },
    {
        name = 'an empty frozen repair section fails closed with its recorded reasons',
        run = function()
            with_bank(function(project, out)
                local ok, err = pcall(bank_cases.repair, { BENCH_BANK = out }, project)
                helpers.expect_falsy(ok)
                helpers.expect_match(tostring(err), 'no dev repair cases')
                helpers.expect_match(tostring(err), 'R1')
                helpers.expect_match(tostring(err), 'cargo proof is disabled')
            end)
        end,
    },
    {
        name = 'a tampered bank is rejected by the checks the bank checker uses',
        run = function()
            with_bank(function(project, out)
                local path = out .. '/cases/C1-001.json'
                local original = load(path)
                local changed = vim.deepcopy(original)
                changed.expected = changed.expected .. 'x'
                save(path, changed)
                local ok, err = pcall(bank_cases.load, { BENCH_BANK = out }, project, 'line', 100, 3)
                helpers.expect_falsy(ok)
                helpers.expect_match(tostring(err), 'case hash mismatch')

                changed.case_hash = nil
                changed.case_hash = vim.fn.sha256(bank_build.canonical(changed))
                save(path, changed)
                ok, err = pcall(bank_cases.load, { BENCH_BANK = out }, project, 'line', 100, 3)
                helpers.expect_falsy(ok)
                helpers.expect_match(tostring(err), 'case file and manifest hash differ')

                save(path, original)
                local manifest = load(out .. '/manifest.json')
                manifest.cases[1].case_hash = vim.fn.sha256 'tampered'
                save(out .. '/manifest.json', manifest)
                ok, err = pcall(bank_cases.load, { BENCH_BANK = out }, project, 'line', 100, 3)
                helpers.expect_falsy(ok)
                helpers.expect_match(tostring(err), 'manifest hash mismatch')

                ok, err = pcall(bank_check.check_bank, out, project, { negative = false })
                helpers.expect_falsy(ok)
                helpers.expect_match(tostring(err), 'hash')
            end)
        end,
    },
}
