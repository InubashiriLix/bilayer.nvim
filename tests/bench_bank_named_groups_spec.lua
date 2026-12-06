local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path
local bank_build = require 'bank_build'
local bank_check = require 'bank_check'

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

local LABELS = { 'field', 'match_arm', 'type_annotation' }

--- Rename the non-C4 cases of one split to named group ids.
---@param out string Bank directory.
---@param rows table[] Manifest rows.
---@param offset integer Non-C4 cases renamed before this split.
---@return table[] rows Updated rows, sorted by id.
---@return integer offset Non-C4 cases renamed so far.
local function rename_split(out, rows, offset)
    local renamed = {}
    for _, row in ipairs(rows) do
        if row.group == 'C4' then
            renamed[#renamed + 1] = row
        else
            offset = offset + 1
            local label = LABELS[(offset - 1) % #LABELS + 1]
            local number = math.floor((offset - 1) / #LABELS) + 1
            local case = load(out .. '/cases/' .. row.id .. '.json')
            case.id = ('%s-%03d'):format(label, number)
            case.group = label
            case.case_hash = nil
            case.case_hash = vim.fn.sha256(bank_build.canonical(case))
            save(out .. '/cases/' .. case.id .. '.json', case)
            vim.fn.delete(out .. '/cases/' .. row.id .. '.json')
            renamed[#renamed + 1] = { id = case.id, group = case.group, case_hash = case.case_hash }
        end
    end
    table.sort(renamed, function(left, right)
        return left.id < right.id
    end)
    return renamed, offset
end

--- Rewrite the frozen hashes so they match the current manifest files.
---@param out string Bank directory.
local function refresh_frozen(out)
    local dev = load(out .. '/manifest.json')
    local heldout = load(out .. '/heldout.manifest.json')
    local frozen = load(out .. '/FROZEN.json')
    local all = vim.list_extend(vim.deepcopy(dev.cases), vim.deepcopy(heldout.cases))
    frozen.dev_manifest_hash = bank_build.rows_hash(dev.cases)
    frozen.heldout_manifest_hash = bank_build.rows_hash(heldout.cases)
    frozen.bank_hash = bank_build.rows_hash(all)
    frozen.manifest_sha256 = vim.fn.sha256(bank_build.read_bytes(out .. '/manifest.json'))
    frozen.case_count = { dev = #dev.cases, heldout = #heldout.cases, total = #all }
    save(out .. '/FROZEN.json', frozen)
end

return {
    {
        name = 'a bank with named group ids loads and an id that breaks the rule is refused',
        run = function()
            with_bank(function(project, out)
                local dev = load(out .. '/manifest.json')
                local heldout = load(out .. '/heldout.manifest.json')
                local expected = #dev.cases
                local dev_rows, offset = rename_split(out, dev.cases, 0)
                local heldout_rows = rename_split(out, heldout.cases, offset)
                dev.cases, heldout.cases = dev_rows, heldout_rows
                save(out .. '/manifest.json', dev)
                save(out .. '/heldout.manifest.json', heldout)
                refresh_frozen(out)

                local loaded = bank_check.load_cases(out, project, 'dev')
                helpers.expect_equal(expected, #loaded)
                local named
                for _, case in ipairs(loaded) do
                    if case.case_id == 'field-001' then
                        named = case
                    end
                end
                helpers.expect_truthy(named, 'the loaded cases do not include field-001')
                helpers.expect_equal('field', named.group)

                -- One case loses the three-digit suffix and the bank is refused.
                local manifest = load(out .. '/manifest.json')
                local row = manifest.cases[1]
                helpers.expect_equal('field-001', row.id)
                local case = load(out .. '/cases/' .. row.id .. '.json')
                vim.fn.delete(out .. '/cases/' .. row.id .. '.json')
                case.id = 'field-1'
                case.case_hash = nil
                case.case_hash = vim.fn.sha256(bank_build.canonical(case))
                save(out .. '/cases/field-1.json', case)
                row.id = case.id
                row.case_hash = case.case_hash
                table.sort(manifest.cases, function(left, right)
                    return left.id < right.id
                end)
                save(out .. '/manifest.json', manifest)
                refresh_frozen(out)

                local ok, err = pcall(bank_check.load_cases, out, project, 'dev')
                helpers.expect_falsy(ok)
                helpers.expect_match(tostring(err), 'invalid case id')
            end)
        end,
    },
}
