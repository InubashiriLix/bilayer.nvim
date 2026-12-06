-- Checks a case bank against its source project and its frozen manifests.
--
-- The check re-reads every source file, rebuilds the text around each cut
-- point, and scores the reference suffix with the benchmark's own scorer. It
-- also proves that a changed reference text is rejected, and that the case,
-- manifest and bank hashes match the recorded ones.

local M = {}

local bank = require 'bank_build'
local bank_c4 = require 'bank_c4'
local bank_context = require 'bank_context'
local bank_repair = require 'bank_repair'
local scoring = require 'scoring'

local canonical = bank.canonical
local read_bytes = bank.read_bytes
local split_lines = bank.split_lines
local word_count = bank.word_count

---@param path string
---@return table
---@return string
local function load_json(path)
    local raw = read_bytes(path)
    local ok, value = pcall(vim.json.decode, raw)
    assert(ok and type(value) == 'table', 'invalid JSON: ' .. path)
    return value, raw
end

---@param value table
---@param raw string
---@param path string
local function check_canonical(value, raw, path)
    assert(raw == canonical(value) .. '\n', 'non-canonical JSON: ' .. path)
end

---@param case table
local function check_hash(case)
    local copy = vim.deepcopy(case)
    local recorded = copy.case_hash
    copy.case_hash = nil
    assert(recorded == vim.fn.sha256(canonical(copy)), 'case hash mismatch: ' .. tostring(case.id))
end

---@param lines string[]
---@param span number[]
---@return string
local function span_text(lines, span)
    local start_line, start_col, end_line, end_col = span[1], span[2], span[3], span[4]
    assert(start_line >= 1 and end_line <= #lines, 'dependency span is outside the file')
    if start_line == end_line then
        return lines[start_line]:sub(start_col + 1, end_col)
    end
    local text = lines[start_line]:sub(start_col + 1)
    for line = start_line + 1, end_line - 1 do
        text = text .. '\n' .. lines[line]
    end
    return text .. '\n' .. lines[end_line]:sub(1, end_col)
end

---@param case table
---@param root string
local function check_repair_dependency(case, root)
    local dependency = case.dependency
    assert(type(dependency.kind) == 'string', 'dependency has no kind')
    if dependency.kind == 'none' then
        assert(case.ablation.after_removal == 'none', 'dependency-free repair claims an ablation')
        return
    end
    assert(dependency.kind == 'diagnostic', 'a repair case must depend on a diagnostic')
    assert(dependency.block == 'diagnostics', 'a repair dependency must name the diagnostics block')
    assert(type(dependency.note) == 'string' and dependency.note ~= '', 'dependency has no note')
    assert(type(dependency.code) == 'string' and dependency.code ~= '', 'dependency has no code: ' .. case.id)
    assert(type(dependency.probe) == 'string' and dependency.probe ~= '', 'dependency has no probe: ' .. case.id)
    assert(dependency.token == dependency.probe, 'a repair token is the recorded probe: ' .. case.id)
    assert(dependency.file == nil and dependency.span == nil, 'a repair dependency records no span: ' .. case.id)
    assert(case.ablation.after_removal ~= 'absent', 'a repair dependency cannot be absent: ' .. case.id)
    assert(root ~= '', 'repair dependency needs a project root')
end

---@param case table
local function check_shape(case)
    assert(case.schema == 'bilayer.case/2', 'unexpected case schema: ' .. tostring(case.id))
    -- An id is its group name, a dash and three digits, so a bank can label its
    -- groups however it likes and the group can be read off the id.
    local label = type(case.id) == 'string' and case.id:match '^([%a][%w_]*)%-%d%d%d$'
    assert(label, 'invalid case id: ' .. tostring(case.id))
    assert(case.group == label, 'case group does not match its id: ' .. case.id)
    assert(case.split == 'dev' or case.split == 'heldout', 'invalid case split: ' .. tostring(case.split))
    assert(
        case.experiment == 'line'
            or case.experiment == 'args'
            or case.experiment == 'block'
            or case.experiment == 'repair',
        'invalid case experiment: ' .. tostring(case.experiment)
    )
    assert(type(case.project) == 'string' and case.project ~= '', 'case has no project')
    assert(type(case.path) == 'string' and case.path:sub(1, 1) ~= '/', 'case path must be relative')
    assert(not case.path:find '%.%.', 'case path must stay inside the project')
    if case.source_project ~= nil then
        assert(case.source_project == 'fixture', 'unexpected source project: ' .. tostring(case.source_project))
    end
    assert(type(case.pristine_sha256) == 'string' and #case.pristine_sha256 == 64, 'case has no pristine hash')
    assert(type(case.dependency) == 'table', 'case has no dependency record')
    assert(type(case.ablation) == 'table', 'case has no ablation record')
    if case.experiment == 'repair' then
        assert(type(case.kind) == 'string' and case.kind ~= '', 'repair case has no kind')
        assert(type(case.edit) == 'table' and type(case.fix) == 'table', 'repair case has no edit or fix')
        assert(type(case.edit.line) == 'number' and case.edit.line >= 1, 'repair edit line is invalid')
        assert(type(case.edit.find) == 'string' and case.edit.find ~= '', 'repair edit has no text')
        assert(type(case.edit.replace) == 'string', 'repair edit has no replacement')
        assert(type(case.fix.find) == 'string' and case.fix.find ~= '', 'repair fix has no text')
        assert(type(case.fix.replace) == 'string', 'repair fix has no replacement')
        assert(type(case.original) == 'string' and case.original ~= '', 'repair case has no original line')
        assert(type(case.broken) == 'string' and case.broken ~= case.original, 'repair case has no broken line')
        assert(case.expected == nil and case.reference_suffix == nil, 'repair case carries completion fields')
        assert(type(case.error) == 'table', 'repair case has no error record')
        assert(type(case.error.code) == 'string', 'repair error has no code')
        assert(type(case.error.line) == 'number' and case.error.line >= 1, 'repair error line is invalid')
        assert(type(case.error.fragments) == 'table' and #case.error.fragments >= 1, 'repair error has no fragments')
        assert(type(case.error.check_exit) == 'table', 'repair case has no exit codes')
        assert(case.error.check_exit.before ~= 0, 'repair before exit must be non-zero')
        assert(case.error.check_exit.after == 0, 'repair after exit must be zero')
    else
        assert(type(case.expected) == 'string' and case.expected ~= '', 'case has no expected text')
        assert(type(case.reference_suffix) == 'string' and case.reference_suffix ~= '', 'case has no reference suffix')
    end
    if case.experiment ~= 'repair' then
        assert(type(case.row) == 'number' and case.row >= 0, 'case row is invalid')
        assert(type(case.col) == 'number' and case.col >= 0, 'case col is invalid')
    end
    for _, key in ipairs { 'created_at', 'time', 'timestamp' } do
        assert(case[key] == nil, 'case carries a runtime field: ' .. key)
    end
    if case.group == 'C4' then
        assert(case.source_project == 'fixture', 'C4 case must name its fixture source')
        assert(case.experiment == 'line', 'C4 case must cut one line')
        assert(case.dependency.kind == 'diagnostic', 'C4 case must depend on a diagnostic')
        local record = case.diagnostic
        assert(type(record) == 'table', 'C4 case has no observed diagnostic')
        assert(type(record.code) == 'string' and record.code ~= '', 'C4 diagnostic has no code')
        assert(type(record.message) == 'string' and record.message ~= '', 'C4 diagnostic has no message')
        assert(type(record.severity) == 'number', 'C4 diagnostic has no severity')
        assert(record.method == 'textDocument/publishDiagnostics', 'C4 diagnostic method is unexpected')
        assert(type(record.range) == 'table', 'C4 diagnostic has no range')
        for _, point in ipairs { record.range.start, record.range['end'] } do
            assert(
                type(point) == 'table' and type(point.line) == 'number' and type(point.character) == 'number',
                'C4 diagnostic range is invalid'
            )
        end
    end
end

---@param case table
---@param data string
---@return string Cut buffer text.
---@return string Prefix text.
---@return string Removed source text.
---@return string Rest text.
local function rebuild(case, data)
    local lines, offsets = split_lines(data)
    assert(case.row < #lines, 'case row is past the end of ' .. case.path)
    local row = case.row + 1
    local start, finish
    if case.experiment == 'line' then
        assert(case.nrows == 1, 'line case must remove one line')
        assert(case.col == 0, 'line case cuts at the start of the line')
        assert(case.expected == lines[row], 'line expected text differs from the source')
        assert(case.reference_suffix == lines[row] .. '\n', 'line reference suffix differs from the source')
        start = offsets[row]
        finish = offsets[row + 1]
    elseif case.experiment == 'block' then
        assert(type(case.nrows) == 'number' and case.nrows >= 1, 'block case has no line count')
        local expected, raw = {}, {}
        for index = row, row + case.nrows - 1 do
            expected[#expected + 1] = vim.trim(lines[index])
            raw[#raw + 1] = lines[index]
        end
        assert(case.expected == table.concat(expected, '\n'), 'block expected text differs from the source')
        assert(
            case.reference_suffix == table.concat(raw, '\n') .. '\n',
            'block reference suffix differs from the source'
        )
        start = offsets[row]
        finish = offsets[row + case.nrows]
    else
        assert(type(case.close_col) == 'number', 'args case has no closing parenthesis')
        local line = lines[row]
        assert(line:sub(case.col, case.col) == '(', 'args case does not start at an opening parenthesis')
        assert(line:sub(case.close_col, case.close_col) == ')', 'args case does not end at a closing parenthesis')
        assert(
            case.expected == line:sub(case.col + 1, case.close_col - 1),
            'args expected text differs from the source'
        )
        assert(case.reference_suffix == case.expected .. ')', 'args reference suffix is not expected plus ")"')
        start = offsets[row] + case.col
        finish = offsets[row] + case.close_col
    end
    local prefix = data:sub(1, start)
    local removed = data:sub(start + 1, finish)
    local rest = data:sub(finish + 1)
    assert(prefix .. case.reference_suffix .. rest == data, 'case text does not rebuild the source: ' .. case.id)
    assert(case.reference_suffix == removed, 'case reference suffix is not the removed source text: ' .. case.id)
    local visible = vim.deepcopy(lines)
    if case.experiment == 'line' then
        table.remove(visible, row)
    elseif case.experiment == 'block' then
        for _ = 1, case.nrows do
            table.remove(visible, row)
        end
    else
        visible[row] = lines[row]:sub(1, case.col) .. lines[row]:sub(case.close_col + 1)
    end
    return table.concat(visible, '\n'), prefix, removed, rest
end

---@param case table
---@param text string
---@return boolean
local function accepted(case, text)
    if case.experiment == 'line' then
        return vim.trim(scoring.first_line(text) or '') == vim.trim(case.expected)
    end
    if case.experiment == 'block' then
        return vim.deep_equal(scoring.block_lines(text), scoring.block_lines(case.expected))
    end
    return scoring.args(text, case.expected).match
end

---@param case table
---@param cut string Cut buffer text.
---@param root string
local function check_dependency(case, cut, root)
    local dependency = case.dependency
    assert(type(dependency.kind) == 'string', 'dependency has no kind')
    if dependency.kind == 'none' then
        assert(case.ablation.after_removal == 'none', 'dependency-free case claims an ablation')
        return
    end
    assert(
        dependency.kind == 'definition' or dependency.kind == 'doc' or dependency.kind == 'diagnostic',
        'unexpected dependency kind: ' .. tostring(dependency.kind)
    )
    assert(type(dependency.note) == 'string' and dependency.note ~= '', 'dependency has no note')
    assert(type(dependency.token) == 'string' and dependency.token ~= '', 'dependency has no token')
    assert(type(dependency.probe) == 'string' and dependency.probe ~= '', 'dependency has no probe: ' .. case.id)
    assert(type(dependency.block) == 'string' and dependency.block ~= '', 'dependency has no block: ' .. case.id)
    if case.experiment ~= 'repair' then
        assert(
            case.reference_suffix:find(dependency.token, 1, true),
            'dependency token is not in the reference text: ' .. case.id
        )
    end
    if dependency.kind == 'diagnostic' then
        assert(dependency.block == 'diagnostics', 'a diagnostic arrives in the diagnostics block: ' .. case.id)
        assert(type(dependency.code) == 'string' and dependency.code ~= '', 'diagnostic dependency has no code')
        assert(case.experiment == 'repair' or case.group == 'C4', 'unexpected diagnostic dependency: ' .. case.id)
        if case.group == 'C4' then
            local record = case.diagnostic
            assert(type(record) == 'table', 'diagnostic dependency has no observation: ' .. case.id)
            local first = vim.trim((record.message or ''):match '^[^\n]*' or '')
            assert(
                dependency.probe == vim.fn.strcharpart(first, 0, 160),
                'the diagnostic probe is not the collected message line: ' .. case.id
            )
            assert(dependency.code == record.code, 'diagnostic dependency code differs from the observation: ' .. case.id)
            assert(
                dependency.probe:find(dependency.token, 1, true),
                'the C4 probe does not carry the missing field name: ' .. case.id
            )
        end
        assert(dependency.file == nil and dependency.span == nil, 'a diagnostic carries no span: ' .. case.id)
        assert(case.ablation.after_removal == 'unverified', 'diagnostic ablation must be unverified: ' .. case.id)
        if case.experiment ~= 'repair' then
            assert(word_count(cut, dependency.token) == 0, 'the token is already in the cut buffer: ' .. case.id)
        end
        return
    end
    assert(dependency.block == 'call_signature', 'definition and doc dependencies arrive in call_signature')
    assert(type(dependency.file) == 'string', 'dependency has no file')
    local span = dependency.span
    assert(type(span) == 'table' and #span == 4, 'dependency span must have four numbers')
    for _, value in ipairs(span) do
        assert(type(value) == 'number' and value >= 0, 'dependency span must use non-negative numbers')
    end
    local data = read_bytes(root .. '/' .. dependency.file)
    local lines = split_lines(data)
    assert(
        span_text(lines, span):find(dependency.token, 1, true),
        'dependency token is not inside its span: ' .. case.id
    )
    assert(
        span_text(lines, span):find(dependency.probe, 1, true),
        'dependency probe is not inside its span: ' .. case.id
    )
    if case.ablation.after_removal == 'absent' then
        assert(dependency.file == case.path, 'an absent ablation needs the dependency in the same file')
        assert(word_count(cut, dependency.token) == 1, 'token is not unique in the cut buffer: ' .. case.id)
    else
        assert(case.ablation.after_removal == 'unverified', 'ablation must be absent or unverified: ' .. case.id)
    end
end

--- Re-check one repair case against its source and, when asked, cargo.
---@param root string Project root.
---@param case table
---@param opts table
---@return table
local function check_repair_case(root, case, opts)
    local data = read_bytes(root .. '/' .. case.path)
    assert(vim.fn.sha256(data) == case.pristine_sha256, 'source file changed: ' .. case.id .. ' ' .. case.path)
    local lines = split_lines(data)
    assert(lines[case.edit.line] == case.original, 'recorded original text differs from the source: ' .. case.id)
    local recorded = vim.deepcopy(lines)
    recorded[case.edit.line] = case.broken
    local recorded_broken = table.concat(recorded, '\n')
    local restored = bank_repair.replace_on_line(recorded_broken, case.edit.line, case.fix.find, case.fix.replace)
    assert(restored == data, 'recorded fix does not restore the source: ' .. case.id)
    local broken = bank_repair.replace_on_line(data, case.edit.line, case.edit.find, case.edit.replace)
    assert(broken ~= data, 'repair edit does not change the source: ' .. case.id)
    assert(broken == recorded_broken, 'recorded broken text differs from the edit: ' .. case.id)
    assert(case.error.line <= #lines, 'recorded error line is past the end of the file: ' .. case.id)
    check_repair_dependency(case, root)
    local observed = false
    if opts.cargo then
        local work = opts.work
        local temporary = false
        if not work then
            work = vim.fn.tempname()
            bank_repair.copy_project(root, work)
            temporary = true
        end
        local function prove()
            local target = work .. '/' .. case.path
            bank_repair.write_bytes(target, broken)
            local before = bank_repair.cargo_check(work)
            bank_repair.write_bytes(target, data)
            assert(before.code ~= 0, 'the broken copy compiles: ' .. case.id)
            local diagnostics = bank_repair.diagnostics(before.stdout, case.path)
            local matched = false
            for _, item in ipairs(diagnostics) do
                if item.line == case.error.line and item.code == case.error.code then
                    matched = true
                end
            end
            assert(
                matched,
                ('recorded error is not reproduced at %s:%d: %s'):format(case.path, case.error.line, case.id)
            )
            for _, fragment in ipairs(case.error.fragments) do
                local found = false
                for _, item in ipairs(diagnostics) do
                    if item.line == case.error.line and item.text:find(fragment, 1, true) then
                        found = true
                    end
                end
                assert(found, 'recorded error fragment is not reproduced: ' .. fragment)
            end
            local after = bank_repair.cargo_check(work)
            assert(after.code == 0, 'the restored copy does not compile: ' .. case.id)
            assert(after.code == case.error.check_exit.after, 'recorded after exit does not match: ' .. case.id)
            observed = true
        end
        local ok, err = xpcall(prove, debug.traceback)
        if temporary then
            vim.fn.delete(work, 'rf')
        end
        if not ok then
            error(err, 0)
        end
    end
    return {
        id = case.id,
        group = case.group,
        split = case.split,
        path = case.path,
        experiment = case.experiment,
        cargo_observed = observed,
    }
end

--- Check one case against its source file.
---@param project string Project root.
---@param case table
---@param opts? { negative?: boolean, cargo?: boolean, server?: boolean, work?: string, fixture_root?: string }
---@return table
function M.check_case(project, case, opts)
    opts = opts or {}
    check_shape(case)
    check_hash(case)
    local root
    if case.source_project == 'fixture' then
        local fixture_root = assert(opts.fixture_root, 'fixture root is required for C4 cases')
        root = assert(vim.uv.fs_realpath(fixture_root), 'fixture does not exist: ' .. tostring(fixture_root))
    else
        root = assert(vim.uv.fs_realpath(project), 'project does not exist: ' .. project)
    end
    assert(case.project == vim.fs.basename(root), 'case project does not match the source root: ' .. case.id)
    if case.experiment == 'repair' then
        return check_repair_case(root, case, opts)
    end
    local data = read_bytes(root .. '/' .. case.path)
    assert(vim.fn.sha256(data) == case.pristine_sha256, 'source file changed: ' .. case.id .. ' ' .. case.path)
    local cut = rebuild(case, data)
    assert(accepted(case, case.reference_suffix), 'reference suffix does not score as correct: ' .. case.id)
    check_dependency(case, cut, root)
    if opts.negative ~= false then
        local index = case.reference_suffix:find '%a'
        assert(index, 'reference suffix has no identifier to change: ' .. case.id)
        local char = case.reference_suffix:sub(index, index)
        local changed = char == 'a' and 'b' or 'a'
        local mutated = case.reference_suffix:sub(1, index - 1) .. changed .. case.reference_suffix:sub(index + 1)
        assert(not accepted(case, mutated), 'a changed reference text still scores as correct: ' .. case.id)
        if case.experiment == 'args' then
            local unclosed = case.reference_suffix:sub(1, -2)
            local outcome = scoring.args(unclosed, case.expected)
            assert(
                not outcome.match and outcome.arguments_match,
                'unclosed reference text is not rejected: ' .. case.id
            )
        end
    end
    return {
        id = case.id,
        group = case.group,
        split = case.split,
        path = case.path,
        row = case.row,
        experiment = case.experiment,
    }
end

---@param rows table[]
---@return string
local function rows_hash(rows)
    local lines = {}
    for _, row in ipairs(rows) do
        lines[#lines + 1] = row.id .. '\t' .. row.case_hash
    end
    table.sort(lines)
    return vim.fn.sha256(table.concat(lines, '\n'))
end

---@param manifest table
---@param split string
---@param out string
---@param project string
---@param opts { negative?: boolean }
---@return table[]
---@return table[]
local function check_manifest(manifest, split, out, project, opts)
    assert(manifest.schema == 'bilayer.manifest/1', 'unexpected manifest schema')
    assert(manifest.split == split, 'manifest split mismatch: ' .. tostring(manifest.split))
    assert(type(manifest.cases) == 'table', 'manifest has no cases')
    local previous = ''
    local checked, rows = {}, {}
    for _, row in ipairs(manifest.cases) do
        assert(type(row.id) == 'string' and row.id > previous, 'manifest ids are not sorted and unique')
        previous = row.id
        local path = out .. '/cases/' .. row.id .. '.json'
        local case, raw = load_json(path)
        check_canonical(case, raw, path)
        check_hash(case)
        assert(case.id == row.id, 'case file and manifest id differ: ' .. row.id)
        assert(case.group == row.group, 'case file and manifest group differ: ' .. row.id)
        assert(case.case_hash == row.case_hash, 'case file and manifest hash differ: ' .. row.id)
        assert(case.split == split, 'case split is not the manifest split: ' .. row.id)
        checked[#checked + 1] = M.check_case(project, case, opts)
        rows[#rows + 1] = { id = case.id, group = case.group, case_hash = case.case_hash }
    end
    return checked, rows
end

---@param out string Bank output root.
---@param root string Resolved bank root.
---@param project string Project root.
---@param opts table
---@return table
local function check_bank_inner(out, root, project, opts)
    local manifest, manifest_raw = load_json(root .. '/manifest.json')
    local heldout, heldout_raw = load_json(root .. '/heldout.manifest.json')
    local frozen, frozen_raw = load_json(root .. '/FROZEN.json')
    check_canonical(manifest, manifest_raw, root .. '/manifest.json')
    check_canonical(heldout, heldout_raw, root .. '/heldout.manifest.json')
    check_canonical(frozen, frozen_raw, root .. '/FROZEN.json')

    opts.fixture_root = opts.fixture_root or (out .. '/c4_fixture')
    local dev_cases, dev_rows = check_manifest(manifest, 'dev', root, project, opts)
    local heldout_cases, heldout_rows = check_manifest(heldout, 'heldout', root, project, opts)
    local seen = {}
    for _, case in ipairs(dev_cases) do
        seen[case.id] = true
    end
    for _, case in ipairs(heldout_cases) do
        assert(not seen[case.id], 'a held-out case is also in the development manifest: ' .. case.id)
    end

    assert(frozen.schema == 'bilayer.frozen/2', 'unexpected frozen schema')
    assert(frozen.dev_manifest_hash == rows_hash(dev_rows), 'development manifest hash mismatch')
    assert(frozen.heldout_manifest_hash == rows_hash(heldout_rows), 'held-out manifest hash mismatch')
    local all = vim.list_extend(vim.deepcopy(dev_rows), vim.deepcopy(heldout_rows))
    assert(frozen.bank_hash == rows_hash(all), 'bank hash mismatch')
    assert(frozen.manifest_sha256 == vim.fn.sha256(manifest_raw), 'manifest file hash mismatch')
    assert(
        vim.deep_equal(frozen.case_count, { dev = #dev_rows, heldout = #heldout_rows, total = #all }),
        'case count mismatch'
    )
    assert(type(frozen.git_commit) == 'string' and frozen.git_commit ~= '', 'frozen file has no commit')
    assert(type(frozen.toolchain) == 'table', 'frozen file has no toolchain')
    assert(
        type(frozen.created_at) == 'string' and frozen.created_at:match '^%d%d%d%d%-%d%d%-%d%dT',
        'frozen file has no time'
    )

    local repair_count, cargo_observed = 0, 0
    local groups = {}
    for _, item in ipairs(dev_cases) do
        groups[item.group] = (groups[item.group] or 0) + 1
        if item.experiment == 'repair' then
            repair_count = repair_count + 1
            if item.cargo_observed then
                cargo_observed = cargo_observed + 1
            end
        end
    end
    for _, item in ipairs(heldout_cases) do
        groups[item.group] = (groups[item.group] or 0) + 1
        if item.experiment == 'repair' then
            repair_count = repair_count + 1
            if item.cargo_observed then
                cargo_observed = cargo_observed + 1
            end
        end
    end
    if frozen.repair then
        assert(type(frozen.repair) == 'table', 'frozen repair record is invalid')
        assert(frozen.repair.proven == repair_count, 'frozen repair count mismatch')
        assert(type(frozen.repair.groups) == 'table', 'frozen repair record has no groups')
        local recorded = 0
        for _, group in ipairs(bank_repair.GROUPS) do
            local state = frozen.repair.groups[group]
            assert(type(state) == 'table', 'frozen repair record has no group: ' .. group)
            assert(
                state.status == 'proven' or state.status == 'partial' or state.status == 'unavailable',
                'invalid repair status: ' .. group
            )
            assert(type(state.cases) == 'number' and state.cases >= 0, 'repair group has no case count: ' .. group)
            if state.status == 'unavailable' then
                assert(
                    type(state.reason) == 'string' and state.reason ~= '',
                    'unavailable repair group has no reason: ' .. group
                )
            else
                recorded = recorded + state.cases
                if state.status == 'partial' then
                    assert(
                        type(state.reason) == 'string' and state.reason ~= '',
                        'partial repair group has no reason: ' .. group
                    )
                end
            end
        end
        assert(recorded == repair_count, 'frozen repair case count mismatch')
    end
    local c4_cases = {}
    for _, item in ipairs(vim.list_extend(vim.deepcopy(dev_rows), vim.deepcopy(heldout_rows))) do
        if item.group == 'C4' then
            c4_cases[#c4_cases + 1] = assert(load_json(root .. '/cases/' .. item.id .. '.json'))
        end
    end
    local c4_count = #c4_cases
    if c4_count > 0 or frozen.c4 ~= nil then
        assert(type(frozen.c4) == 'table', 'frozen file has no c4 record')
        assert(frozen.c4.source_project == 'fixture', 'frozen c4 source project mismatch')
        assert(
            type(frozen.c4.fixture) == 'table' and type(frozen.c4.fixture.hash) == 'string',
            'frozen c4 has no fixture hash'
        )
        assert(frozen.c4.emitted == c4_count, 'frozen c4 count mismatch')
        assert(
            type(frozen.c4.candidates) == 'number' and frozen.c4.candidates >= c4_count,
            'frozen c4 has no candidate count'
        )
        local fixture_root = out .. '/c4_fixture'
        assert(
            bank_c4.manifest_hash(bank_c4.root_manifest(fixture_root)) == frozen.c4.fixture.hash,
            'the c4 fixture files changed'
        )
        if c4_count == 0 then
            assert(type(frozen.c4.reason) == 'string' and frozen.c4.reason ~= '', 'empty c4 record has no reason')
        else
            assert(frozen.c4.status == 'proven', 'frozen c4 status is not proven')
            assert(frozen.c4.observed == c4_count, 'frozen c4 observed count mismatch')
        end
    elseif c4_count > 0 then
        error 'c4 cases have no frozen record'
    end
    local server_observed = 0
    if opts.server and c4_count > 0 then
        local work = vim.fn.tempname()
        local ok, err = pcall(function()
            bank_c4.materialize(work)
            local verified, failures = bank_c4.verify(work, c4_cases)
            assert(#failures == 0, 'c4 diagnostic proof failed: ' .. vim.json.encode(failures[1] or {}))
            assert(verified == c4_count, 'only ' .. verified .. ' of ' .. c4_count .. ' c4 diagnostics were observed')
            server_observed = verified
        end, debug.traceback)
        vim.fn.delete(work, 'rf')
        if not ok then
            error(err, 0)
        end
    end
    local dependency_context
    if opts.context then
        dependency_context = bank_context.run(root, project)
    end
    return {
        dev = #dev_cases,
        heldout = #heldout_cases,
        total = #dev_cases + #heldout_cases,
        repair = repair_count,
        cargo_observed = cargo_observed,
        c4 = c4_count,
        diagnostics_observed = server_observed,
        groups = groups,
        bank_hash = frozen.bank_hash,
        dependency_context = dependency_context,
    }
end

--- Check every case and every recorded hash in the bank.
---@param out string Bank output root.
---@param project string Project root.
---@param opts? { negative?: boolean, cargo?: boolean, server?: boolean, context?: boolean, work?: string, fixture_root?: string }
---@return table
function M.check_bank(out, project, opts)
    opts = opts or {}
    local root = assert(vim.uv.fs_realpath(out), 'bank directory does not exist: ' .. out)
    local own_work = false
    if opts.cargo and not opts.work then
        opts.work = vim.fn.tempname()
        bank_repair.copy_project(assert(vim.uv.fs_realpath(project)), opts.work)
        own_work = true
    end
    local ok, summary = xpcall(function()
        return check_bank_inner(out, root, project, opts)
    end, debug.traceback)
    if own_work then
        vim.fn.delete(opts.work, 'rf')
    end
    if not ok then
        error(summary, 0)
    end
    return summary
end

---@type table<string, string>
local MANIFEST_FILES = { dev = 'manifest.json', heldout = 'heldout.manifest.json' }

---@param root string
---@return table
local function load_frozen(root)
    local frozen, raw = load_json(root .. '/FROZEN.json')
    check_canonical(frozen, raw, root .. '/FROZEN.json')
    assert(frozen.schema == 'bilayer.frozen/2', 'unexpected frozen schema')
    return frozen
end

--- Load one split's manifest and check it against the frozen hashes.
---@param root string
---@param split string
---@param frozen table
---@return table[]
local function verified_manifest(root, split, frozen)
    local name = assert(MANIFEST_FILES[split], 'unknown bank split: ' .. tostring(split))
    local path = root .. '/' .. name
    local manifest, raw = load_json(path)
    check_canonical(manifest, raw, path)
    assert(manifest.schema == 'bilayer.manifest/1', 'unexpected manifest schema')
    assert(manifest.split == split, 'manifest split mismatch: ' .. tostring(manifest.split))
    assert(type(manifest.cases) == 'table', 'manifest has no cases')
    local previous = ''
    for _, row in ipairs(manifest.cases) do
        assert(type(row.id) == 'string' and row.id > previous, 'manifest ids are not sorted and unique')
        assert(type(row.case_hash) == 'string' and #row.case_hash == 64, 'manifest row has no case hash: ' .. previous)
        previous = row.id
    end
    local manifest_hash = rows_hash(manifest.cases)
    if split == 'dev' then
        assert(frozen.dev_manifest_hash == manifest_hash, 'development manifest hash mismatch')
        assert(frozen.manifest_sha256 == vim.fn.sha256(raw), 'manifest file hash mismatch')
        assert(
            type(frozen.case_count) == 'table' and frozen.case_count.dev == #manifest.cases,
            'development case count mismatch'
        )
    else
        assert(frozen.heldout_manifest_hash == manifest_hash, 'held-out manifest hash mismatch')
        assert(
            type(frozen.case_count) == 'table' and frozen.case_count.heldout == #manifest.cases,
            'held-out case count mismatch'
        )
    end
    return manifest.cases
end

--- Read every case of one split, in manifest order, and check its file and hash.
---@param out string Bank directory.
---@param project string Project root.
---@param split string
---@return table[] cases The verified case files.
---@return string root The resolved bank directory.
---@return string project_root The resolved project root.
local function verified_cases(out, project, split)
    assert(split == 'dev' or split == 'heldout', 'split must be "dev" or "heldout"')
    local root = assert(vim.uv.fs_realpath(out), 'bank directory does not exist: ' .. tostring(out))
    local project_root = assert(vim.uv.fs_realpath(project), 'project does not exist: ' .. tostring(project))
    local frozen = load_frozen(root)
    local rows = verified_manifest(root, split, frozen)
    local cases = {}
    for _, row in ipairs(rows) do
        local path = root .. '/cases/' .. row.id .. '.json'
        local case, raw = load_json(path)
        check_canonical(case, raw, path)
        check_hash(case)
        check_shape(case)
        assert(case.id == row.id, 'case file and manifest id differ: ' .. row.id)
        assert(case.group == row.group, 'case file and manifest group differ: ' .. row.id)
        assert(case.case_hash == row.case_hash, 'case file and manifest hash differ: ' .. row.id)
        assert(case.split == split, 'case split is not the manifest split: ' .. row.id)
        local base
        if case.source_project == 'fixture' then
            base = root .. '/c4_fixture'
        else
            assert(
                case.project == vim.fs.basename(project_root),
                'case project does not match the source root: ' .. row.id
            )
            base = project_root
        end
        local data = read_bytes(base .. '/' .. case.path)
        assert(vim.fn.sha256(data) == case.pristine_sha256, 'source file changed: ' .. row.id .. ' ' .. case.path)
        cases[#cases + 1] = case
    end
    return cases, root, project_root
end

--- Load the completion cases of one split as benchmark cases.
---@param out string Bank directory.
---@param project string Project root.
---@param split string 'dev' or 'heldout'.
---@return table[]
function M.load_cases(out, project, split)
    local cases, root, project_root = verified_cases(out, project, split)
    local loaded = {}
    for _, case in ipairs(cases) do
        if case.experiment ~= 'repair' then
            local base = case.source_project == 'fixture' and (root .. '/c4_fixture') or project_root
            loaded[#loaded + 1] = {
                file = base .. '/' .. case.path,
                row = case.row,
                col = case.col,
                close_col = case.close_col,
                nrows = case.nrows,
                expected = case.expected,
                experiment = case.experiment,
                case_id = case.id,
                case_hash = case.case_hash,
                split = case.split,
                group = case.group,
            }
        end
    end
    return loaded
end

--- Load the repair cases of one split as repair candidates.
---@param out string Bank directory.
---@param project string Project root.
---@param split string 'dev' or 'heldout'.
---@return table[]
function M.load_repair_cases(out, project, split)
    local cases = verified_cases(out, project, split)
    local loaded = {}
    for _, case in ipairs(cases) do
        if case.experiment == 'repair' then
            loaded[#loaded + 1] = {
                case_id = case.id,
                case_hash = case.case_hash,
                group = case.group,
                relative = case.path,
                kind = case.kind,
                line = case.edit.line,
                find = case.edit.find,
                replace = case.edit.replace,
                expected = case.error.fragments,
                note = case.dependency.note or case.kind,
                error_code = case.error.code,
                pristine_sha256 = case.pristine_sha256,
            }
        end
    end
    return loaded
end

--- Reasons the frozen bank records for its repair groups.
---@param out string Bank directory.
---@return string[]
function M.repair_reasons(out)
    local root = assert(vim.uv.fs_realpath(out), 'bank directory does not exist: ' .. tostring(out))
    local frozen = load_frozen(root)
    local reasons = {}
    for _, group in ipairs(bank_repair.GROUPS) do
        local state = frozen.repair and frozen.repair.groups and frozen.repair.groups[group]
        if type(state) == 'table' then
            reasons[#reasons + 1] = group .. ': ' .. tostring(state.reason or state.status)
        end
    end
    if #reasons == 0 then
        reasons[1] = 'the frozen bank records no repair cases'
    end
    return reasons
end

--- Check the bank named by the environment and print a summary.
function M.main()
    local bench_dir = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2)))
    local repo = vim.fs.dirname(bench_dir)
    local project = vim.env.BENCH_BANK_PROJECT or vim.env.BENCH_PROJECT
    if not project or project == '' then
        io.stderr:write 'bank check failed: BENCH_BANK_PROJECT or BENCH_PROJECT is required\n'
        os.exit(1)
    end
    local out = vim.env.BENCH_BANK_OUT
    if not out or out == '' then
        out = repo .. '/bench/bank/stage1'
    end
    local cargo = vim.env.BENCH_BANK_CARGO == '1'
    local server = vim.env.BENCH_BANK_SERVER == '1'
    local context = vim.env.BENCH_BANK_CONTEXT == '1'
    for _, value in ipairs(_G.arg or {}) do
        if value == '--cargo' then
            cargo = true
        elseif value == '--server' then
            server = true
        elseif value == '--context' then
            context = true
        end
    end
    local ok, summary = xpcall(function()
        return M.check_bank(out, project, { cargo = cargo, server = server, context = context })
    end, debug.traceback)
    if not ok then
        io.stderr:write('bank check failed: ' .. tostring(summary) .. '\n')
        os.exit(1)
    end
    ---@cast summary table
    print(
        ('bank check: %d cases (%d dev, %d heldout, %d repair, %d c4; cargo observed %d, diagnostic observed %d), bank_hash %s'):format(
            summary.total,
            summary.dev,
            summary.heldout,
            summary.repair,
            summary.c4,
            summary.cargo_observed,
            summary.diagnostics_observed,
            summary.bank_hash
        )
    )
    local context = summary.dependency_context
    if context then
        print(
            ('dependency context: %d cases (%d with a dependency, %d without), absent %d, unverified %d, unchecked %d, located %d, unlocated %d, collector deadline hits %d; summary %s'):format(
                context.cases,
                context.dependency,
                context.none,
                context.absent,
                context.unverified,
                context.unchecked,
                context.located,
                context.unlocated,
                context.deadline_hits or 0,
                context.summary_path
            )
        )
        local kinds = vim.tbl_keys(context.by_kind)
        table.sort(kinds)
        for _, kind in ipairs(kinds) do
            local bucket = context.by_kind[kind]
            print(
                ('  %s: %d cases, absent %d, unverified %d, unchecked %d'):format(
                    kind,
                    bucket.total,
                    bucket.absent,
                    bucket.unverified,
                    bucket.unchecked
                )
            )
        end
        local blocks = vim.tbl_keys(context.by_block or {})
        table.sort(blocks)
        for _, block in ipairs(blocks) do
            local bucket = context.by_block[block]
            print(('  block %s: %d cases, absent %d, unverified %d'):format(
                block,
                bucket.total,
                bucket.absent,
                bucket.unverified
            ))
        end
        for _, group in ipairs(context.unchecked_reasons) do
            print(('  unchecked: %s (%s)'):format(group.reason, table.concat(group.ids, ',')))
        end
        local source = context.source_content_unique
        if source then
            print(
                ('source content: absent %d, unverified %d, unchecked %d, located %d, unlocated %d'):format(
                    source.absent,
                    source.unverified,
                    source.unchecked,
                    source.located,
                    source.unlocated
                )
            )
            local source_blocks = vim.tbl_keys(source.by_block or {})
            table.sort(source_blocks)
            for _, block in ipairs(source_blocks) do
                local bucket = source.by_block[block]
                print(('  source block %s: %d cases, absent %d, unverified %d'):format(
                    block,
                    bucket.total,
                    bucket.absent,
                    bucket.unverified
                ))
            end
            for _, group in ipairs(source.unchecked_reasons) do
                print(('  source unchecked: %s (%s)'):format(group.reason, table.concat(group.ids, ',')))
            end
        end
    end
end

return M
