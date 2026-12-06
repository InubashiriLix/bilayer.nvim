local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path
local bank_build = require 'bank_build'
local bank_check = require 'bank_check'
local answerability = require 'bank_answerability'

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

return {
    {
        name = 'the answerability report splits cases by whether the answer is visible',
        run = function()
            with_bank(function(project, out)
                local cases = bank_check.load_cases(out, project, 'dev')
                local summary = answerability.summarize(cases)
                helpers.expect_equal(8, summary.total)
                helpers.expect_equal(2, summary.needs_context)
                helpers.expect_equal(6, summary.fully_visible)
                helpers.expect_equal({ needs = 2, visible = 0 }, summary.by_experiment.line)
                helpers.expect_equal({ needs = 0, visible = 6 }, summary.by_experiment.args)
                helpers.expect_equal({ needs = 2, visible = 0 }, summary.by_group.C1)
                helpers.expect_equal({ needs = 0, visible = 2 }, summary.by_group.C5)
                helpers.expect_equal({ 'C1-001', 'C1-002' }, summary.needs_ids)
                helpers.expect_equal(
                    { 'C2-001', 'C2-002', 'C3-001', 'C3-002', 'C5-001', 'C5-002' },
                    summary.visible_ids
                )
            end)
        end,
    },
}
