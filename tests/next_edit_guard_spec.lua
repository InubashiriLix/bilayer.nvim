-- Offline checks for line-hinted anchors, evidence rescue, and the anti-invalid
-- modification shields.
local helpers = require 'tests.helpers'

local cases = {}
local function case(name, run)
    cases[#cases + 1] = { name = 'next-edit guard: ' .. name, run = run }
end

---@param root string
---@param rel string
---@param lines string[]
---@param extras? table
---@return table
local function snapshot(root, rel, lines, extras)
    return vim.tbl_extend('force', {
        bufnr = 987654,
        path = root .. '/' .. rel,
        root = root,
        changedtick = 1,
        lines = lines,
        cursor = { 1, 0 },
        filetype = 'lua',
    }, extras or {})
end

---@param body table
---@param snap table
---@param opts? table
---@return table?, string?
local function parse(body, snap, opts)
    helpers.ensure_runtime()
    return require('bilayer.next_edit.protocol').parse(vim.json.encode(body), snap, opts)
end

---@param lines string[]
---@param cursor integer[]
---@param edit table
---@param opts? table
---@return table?, string?
local function build(lines, cursor, edit, opts)
    helpers.ensure_runtime()
    return require('bilayer.next_edit.protocol').build_edits(lines, cursor, { edit }, opts or {})
end

---@param run fun(root: string)
local function workspace(run)
    helpers.setup_root_config()
    local base = vim.fn.tempname()
    local root = base .. '/workspace'
    vim.fn.mkdir(root, 'p')
    root = vim.uv.fs_realpath(root) or root
    local ok, err = xpcall(function()
        run(root)
    end, debug.traceback)
    vim.fn.delete(base, 'rf')
    if not ok then
        error(err)
    end
end

---@param path string
---@param lines string[]
local function write_file(path, lines)
    local file = assert(io.open(path, 'w'))
    file:write(table.concat(lines, '\n') .. '\n')
    file:close()
end

case('an ambiguous old text is accepted when the line hint singles it out', function()
    local lines = { 'return nil', 'local a = 1', 'return nil', 'return nil' }
    local snap = snapshot('/workspace', 'a.lua', lines, { cursor = { 2, 0 } })

    local without, err = parse({ edits = { { op = 'replace', old = 'return nil', new = 'return 1' } } }, snap)
    helpers.expect_equal(without, nil)
    helpers.expect_equal(err, 'ambiguous_match')

    local hinted = assert(parse({
        edits = { { op = 'replace', old = 'return nil', new = 'return 1', line = 3 } },
    }, snap))
    helpers.expect_equal(hinted.lines, { 'return nil', 'local a = 1', 'return 1', 'return nil' })

    local far, far_err = parse({
        edits = { { op = 'replace', old = 'return nil', new = 'return 1', line = 40 } },
    }, snap)
    helpers.expect_equal(far, nil)
    helpers.expect_equal(far_err, 'ambiguous_match')

    -- A malformed hint is ignored, so the edit is ambiguous again instead of failing hard.
    local zeroed, zeroed_err =
        parse({ edits = { { op = 'replace', old = 'return nil', new = 'return 1', line = 0 } } }, snap)
    helpers.expect_equal(zeroed, nil)
    helpers.expect_equal(zeroed_err, 'ambiguous_match')

    local fractional, fractional_err = parse({
        edits = { { op = 'replace', old = 'return nil', new = 'return 1', line = 1.5 } },
    }, snap)
    helpers.expect_equal(fractional, nil)
    helpers.expect_equal(fractional_err, 'ambiguous_match')

    local numeric_string = assert(parse({
        edits = { { op = 'replace', old = 'return nil', new = 'return 1', line = '3' } },
    }, snap))
    helpers.expect_equal(numeric_string.lines, { 'return nil', 'local a = 1', 'return 1', 'return nil' })
end)

case('an edit missing from the current file is rescued by one evidence file', function()
    workspace(function(root)
        write_file(root .. '/caller.lua', { 'local total = compute()', 'return total' })
        local snap = snapshot(root, 'current.lua', { 'local a = 1' })
        snap.evidence = { { path = root .. '/caller.lua' } }
        local opts = { cross_file = { enable = true } }

        local rescued = assert(parse({
            edits = { { op = 'replace', old = 'local total = compute()', new = 'local total = compute(1)' } },
        }, snap, opts))
        helpers.expect_equal(rescued.cross_file, true)
        helpers.expect_equal(rescued.target_path, root .. '/caller.lua')
        helpers.expect_equal(rescued.lines, { 'local total = compute(1)', 'return total' })

        local disabled, disabled_err = parse({
            edits = { { op = 'replace', old = 'local total = compute()', new = 'local total = compute(1)' } },
        }, snap)
        helpers.expect_equal(disabled, nil)
        helpers.expect_equal(disabled_err, 'missing_match')
    end)
end)

case('rescue refuses to choose between two matching evidence files', function()
    workspace(function(root)
        write_file(root .. '/one.lua', { 'local total = compute()' })
        write_file(root .. '/two.lua', { 'local total = compute()' })
        local snap = snapshot(root, 'current.lua', { 'local a = 1' })
        snap.evidence = { { path = root .. '/one.lua' }, { path = root .. '/two.lua' } }

        local result, err = parse({
            edits = { { op = 'replace', old = 'local total = compute()', new = 'local total = compute(1)' } },
        }, snap, { cross_file = { enable = true } })
        helpers.expect_equal(result, nil)
        helpers.expect_equal(err, 'ambiguous_match')
    end)
end)

case('lines copied from the numbered excerpt lose their prefixes', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local original = { 'local a = 1', 'local b = 2' }
    local prediction, err = protocol.sanitize_prediction({
        original_lines = original,
        lines = { 'local a = 1', '3| local b = 3' },
        edits = {},
    }, { filetype = 'lua', path = '/workspace/a.lua', lines = original })
    assert(prediction, err)
    helpers.expect_equal(prediction.lines, { 'local a = 1', 'local b = 3' })
end)

case('lazy placeholders are rejected', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local original = { 'local function add(a, b)', '    return a + b', 'end' }
    for _, replacement in ipairs {
        { 'local function add(a, b)', '    // ... existing code ...', 'end' },
        { 'local function add(a, b)', '    -- ...', 'end' },
        { 'local function add(a, b)', '    <...>', 'end' },
    } do
        local prediction, err = protocol.sanitize_prediction({
            original_lines = original,
            lines = replacement,
            edits = {},
        }, { filetype = 'lua', path = '/workspace/a.lua', lines = original })
        helpers.expect_equal(prediction, nil)
        helpers.expect_equal(err, 'placeholder_corruption')
    end
end)

case('duplicate imports and repeated adjacent lines are rejected', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local original = { 'import os', 'local a = 1', 'local b = 2' }
    local duplicate_import, import_err = protocol.sanitize_prediction({
        original_lines = original,
        lines = { 'import os', 'import os', 'local a = 1', 'local b = 2' },
        edits = {},
    }, { filetype = 'python', path = '/workspace/a.py', lines = original })
    helpers.expect_equal(duplicate_import, nil)
    helpers.expect_equal(import_err, 'duplicate_insertion')

    local repeated, repeated_err = protocol.sanitize_prediction({
        original_lines = original,
        lines = { 'import os', 'local a = 1', 'local b = 2', 'local b = 2' },
        edits = {},
    }, { filetype = 'lua', path = '/workspace/a.lua', lines = original })
    helpers.expect_equal(repeated, nil)
    helpers.expect_equal(repeated_err, 'duplicate_insertion')
end)

case('an edit that breaks the grammar is rejected', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local original = { 'local function add(a, b)', '    return a + b', 'end' }
    local prediction, err = protocol.sanitize_prediction({
        original_lines = original,
        lines = { 'local function add(a, b)', '    return a + (b', 'end' },
        edits = {},
    }, { filetype = 'lua', path = '/workspace/a.lua', lines = original })
    helpers.expect_equal(prediction, nil)
    helpers.expect_truthy(err == 'syntax_regression' or err == 'unbalanced_delimiters', err)

    local fine = assert(protocol.sanitize_prediction({
        original_lines = original,
        lines = { 'local function add(a, b)', '    return a + b + 1', 'end' },
        edits = {},
    }, { filetype = 'lua', path = '/workspace/a.lua', lines = original }))
    helpers.expect_equal(fine.lines, { 'local function add(a, b)', '    return a + b + 1', 'end' })
end)

---@return string[]
local function far_apart_file()
    local lines = {}
    for index = 1, 30 do
        if index <= 5 then
            lines[index] = ('local alpha_%d = %d'):format(index, index)
        else
            lines[index] = ('local zeta_%d = %d'):format(index, index)
        end
    end
    return lines
end

case('a distant edit that shares nothing with any recent edit is rejected', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local lines = far_apart_file()
    local snap = snapshot('/workspace', 'a.lua', lines, {
        cursor = { 1, 0 },
        history_events = {
            {
                path = '/workspace/a.lua',
                representation = 'ranges',
                ranges = {
                    {
                        before_start_row = 0,
                        after_start_row = 0,
                        before_lines = { 'local alpha_1 = 0' },
                        after_lines = { 'local alpha_1 = 1' },
                    },
                },
            },
        },
    })

    local distant = assert(protocol.build_edits(lines, { 1, 0 }, {
        { op = 'replace', old = 'local zeta_30 = 30', new = 'local zeta_thirty = 30' },
    }, {}))
    distant.first_row = 30
    local checked, err = protocol.sanitize_prediction(distant, snap)
    helpers.expect_equal(checked, nil)
    helpers.expect_equal(err, 'ungrounded_edit')

    local grounded = assert(protocol.build_edits(lines, { 1, 0 }, {
        { op = 'replace', old = 'local alpha_5 = 5', new = 'local alpha_five = 5' },
    }, {}))
    helpers.expect_truthy(protocol.sanitize_prediction(grounded, snap))
end)

case('a diagnostic fix near the caret survives the revert guard', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local lines = { 'local max_retires = 3', 'return max_retires' }
    local history = {
        {
            path = '/workspace/a.lua',
            representation = 'full',
            before_lines = { 'local max_retries = 3', 'return max_retries' },
            after_lines = lines,
        },
    }
    local prediction = assert(protocol.build_edits(lines, { 1, 0 }, {
        { op = 'replace', old = 'local max_retires = 3', new = 'local max_retries = 3' },
    }, {}))
    prediction.queued_targets = nil

    local without = snapshot('/workspace', 'a.lua', lines)
    without.history_events = history
    helpers.expect_truthy(protocol.reverts_recent_history(prediction, without))

    local with_diagnostic = snapshot('/workspace', 'a.lua', lines)
    with_diagnostic.history_events = history
    with_diagnostic.diagnostics = { { line = 1, severity = 'error', message = 'unknown field max_retires' } }
    helpers.expect_falsy(protocol.reverts_recent_history(prediction, with_diagnostic))
end)

case('an unrelated distant change in full history no longer looks like a revert', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local before = { 'local a = 1', 'local b = 2', 'local c = 3', 'local keep = 4' }
    local after = { 'local a = 1', 'local b = 2', 'local c = 3', 'local keep = 5' }
    local lines = { 'local a = 1', 'local b = 2', 'local c = 3', 'local keep = 5' }
    local prediction = assert(protocol.build_edits(lines, { 3, 0 }, {
        { op = 'replace', old = 'local c = 3', new = 'local c = 30' },
    }, {}))
    local snap = snapshot('/workspace', 'a.lua', lines)
    snap.history_events = {
        { path = '/workspace/a.lua', representation = 'full', before_lines = before, after_lines = after },
    }
    helpers.expect_falsy(protocol.reverts_recent_history(prediction, snap))
end)

case('the fast path propagates Kotlin and C/C++ declarations but not statements', function()
    helpers.ensure_runtime()
    local fast_path = require 'bilayer.next_edit.fast_path'
    local opts = { fast_path = { enable = true, min_ident_len = 3 }, max_edits = 6, max_changed_lines = 80 }
    ---@param lines string[]
    ---@param before string[]
    ---@param after string[]
    ---@return table?, string?
    local function predict(lines, before, after)
        return fast_path.predict({
            bufnr = 987654,
            path = '/workspace/a.txt',
            root = '/workspace',
            changedtick = 1,
            lines = lines,
            cursor = { 1, 0 },
            filetype = 'txt',
        }, {
            { path = '/workspace/a.txt', representation = 'full', before_lines = before, after_lines = after },
        }, opts)
    end

    local kotlin = {
        'class Repo {',
        '    private val maxRetries = 3',
        '    fun load() {',
        '        repeat(maxTries) { attempt() }',
        '    }',
        '}',
    }
    local kotlin_pred = assert(predict(kotlin, { '    private val maxTries = 3', '    fun load() {' }, {
        '    private val maxRetries = 3',
        '    fun load() {',
    }))
    helpers.expect_equal(kotlin_pred.lines[4], '        repeat(maxRetries) { attempt() }')

    local cpp = { 'static int userCount = 0;', 'void tick() { oldCount++; }' }
    local cpp_pred = assert(predict(cpp, { 'static int oldCount = 0;' }, { 'static int userCount = 0;' }))
    helpers.expect_equal(cpp_pred.lines[2], 'void tick() { userCount++; }')

    helpers.expect_equal(predict({ 'local count = 0', 'return count' }, { 'return total' }, { 'return count' }), nil)
end)

case('queued hunks keep the resolved row so they still resolve one by one', function()
    local protocol = require 'bilayer.next_edit.protocol'
    local lines = {}
    for index = 1, 18 do
        lines[index] = 'return nil'
    end
    lines[6] = 'local a = 1'
    lines[12] = 'local b = 2'
    local prediction = assert(protocol.build_edits(lines, { 1, 0 }, {
        { op = 'replace', old = 'return nil', new = 'return 1', line = 3 },
        { op = 'replace', old = 'return nil', new = 'return 2', line = 15 },
    }, {}))
    helpers.expect_equal(#prediction.ordered_edits, 2)
    for _, edit in ipairs(prediction.ordered_edits) do
        helpers.expect_truthy(edit.line)
        local single = assert(protocol.build_single_edit(lines, { 1, 0 }, edit, {}))
        helpers.expect_equal(#single.edits, 1)
    end
end)

case('an empty edit list means nothing is pending', function()
    local snap = snapshot('/workspace', 'a.lua', { 'local a = 1' })
    helpers.expect_equal(parse({ edits = {} }, snap), { none = true })
    helpers.expect_equal(parse({ targets = {} }, snap), { none = true })

    local stray, stray_err = parse({ edits = {}, path = 'a.lua' }, snap)
    helpers.expect_equal(stray, nil)
    helpers.expect_equal(stray_err, 'invalid_schema')
end)

case('a path repeated inside every edit is read as the target file', function()
    workspace(function(root)
        write_file(root .. '/caller.lua', { 'local total = compute()', 'return total' })
        local snap = snapshot(root, 'current.lua', { 'local a = 1' })
        snap.evidence = { { path = root .. '/caller.lua' } }
        local opts = { cross_file = { enable = true } }

        local rescued = assert(parse({
            edits = {
                {
                    op = 'replace',
                    old = 'local total = compute()',
                    new = 'local total = compute(1)',
                    path = 'caller.lua',
                },
            },
        }, snap, opts))
        helpers.expect_equal(rescued.cross_file, true)
        helpers.expect_equal(rescued.rel_path, 'caller.lua')

        local invented, invented_err = parse({
            edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 2', path = 'nowhere.lua' } },
        }, snap, opts)
        helpers.expect_equal(invented, nil)
        helpers.expect_equal(invented_err, 'ungrounded_path')

        local split, split_err = parse({
            edits = {
                {
                    op = 'replace',
                    old = 'local total = compute()',
                    new = 'local total = compute(1)',
                    path = 'caller.lua',
                },
                { op = 'replace', old = 'return total', new = 'return total + 1', path = 'other.lua' },
            },
        }, snap, opts)
        helpers.expect_equal(split, nil)
        helpers.expect_equal(split_err, 'invalid_schema')

        local clash, clash_err = parse({
            edits = {
                {
                    op = 'replace',
                    old = 'local total = compute()',
                    new = 'local total = compute(1)',
                    path = 'caller.lua',
                },
            },
            path = 'current.lua',
        }, snap, opts)
        helpers.expect_equal(clash, nil)
        helpers.expect_equal(clash_err, 'invalid_schema')
    end)
end)

return cases
