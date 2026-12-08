local helpers = require 'tests.helpers'

local cases = {}
local function case(name, run)
    cases[#cases + 1] = { name = 'next-edit protocol: ' .. name, run = run }
end

---@param lines? string[]
---@return table
local function recorded(lines)
    return {
        bufnr = 987654,
        path = '/workspace/current.lua',
        root = '/workspace',
        changedtick = 12,
        lines = lines or { 'alpha', 'beta', 'gamma' },
        cursor = { 2, 2 },
        filetype = 'lua',
    }
end

---@param body table|string
---@param snapshot? table
---@param opts? table
local function parse(body, snapshot, opts)
    helpers.ensure_runtime()
    return require('bilayer.next_edit.protocol').parse(
        type(body) == 'string' and body or vim.json.encode(body),
        snapshot or recorded(),
        opts
    )
end

---@param run fun(bufnr: integer, root: string, base: string)
local function workspace(run)
    helpers.setup_root_config()
    local base = vim.fn.tempname()
    local root = base .. '/workspace'
    vim.fn.mkdir(root, 'p')
    local bufnr = helpers.create_buffer({ 'alpha', 'beta', 'gamma' }, { 2, 2 })
    vim.bo[bufnr].buftype = ''
    vim.api.nvim_buf_set_name(bufnr, root .. '/current.lua')
    local ok, err = xpcall(function()
        run(bufnr, root, base)
    end, debug.traceback)
    helpers.delete_buffer(bufnr)
    assert(base:match '^/' and root == base .. '/workspace')
    vim.fn.delete(base, 'rf')
    if not ok then
        error(err)
    end
end

case('none is explicit and offline snapshots need no live buffer', function()
    helpers.expect_equal(parse { none = true }, { none = true })
    helpers.expect_falsy(vim.api.nvim_buf_is_valid(recorded().bufnr))
end)

case('replace, delete and both insert positions preserve untouched text', function()
    local operations = {
        { { op = 'replace', old = 'beta', new = 'BETA' }, { 'alpha', 'BETA', 'gamma' } },
        { { op = 'delete', old = 'beta\n' }, { 'alpha', 'gamma' } },
        {
            { op = 'insert', anchor = 'beta', position = 'before', text = 'new\n' },
            { 'alpha', 'new', 'beta', 'gamma' },
        },
        { { op = 'insert', anchor = 'beta', position = 'after', text = '\nnew' }, { 'alpha', 'beta', 'new', 'gamma' } },
    }
    for _, example in ipairs(operations) do
        local prediction, err = parse { edits = { example[1] } }
        helpers.expect_truthy(prediction, err)
        helpers.expect_equal(prediction.lines, example[2])
        helpers.expect_equal(prediction.range, { start_row = 0, end_row = 3 })
        helpers.expect_equal(prediction.original_lines, recorded().lines)
        helpers.expect_equal(#prediction.edits, 1)
    end
end)

case('all operations resolve against original text, not prior replacements', function()
    local snapshot = recorded { 'alpha beta gamma' }
    local prediction, err = parse({
        edits = {
            { op = 'replace', old = 'alpha', new = 'beta' },
            { op = 'replace', old = 'beta', new = 'delta' },
            { op = 'replace', old = 'gamma', new = 'epsilon' },
        },
    }, snapshot)
    helpers.expect_truthy(prediction, err)
    helpers.expect_equal(prediction.lines, { 'beta delta epsilon' })
    local missing, reason = parse({
        edits = {
            { op = 'replace', old = 'alpha', new = 'new_anchor' },
            { op = 'delete', old = 'new_anchor' },
        },
    }, snapshot)
    helpers.expect_falsy(missing)
    helpers.expect_equal(reason, 'missing_match')
end)

case('prediction and snapshot copies are independent', function()
    local snapshot = recorded()
    local before = vim.deepcopy(snapshot)
    local prediction = assert(parse({ edits = { { op = 'replace', old = 'beta', new = 'changed' } } }, snapshot))
    helpers.expect_equal(snapshot, before)
    prediction.original_lines[1] = 'mutated copy'
    prediction.lines[2] = 'mutated result'
    helpers.expect_equal(snapshot, before)
end)

case('empty files and mapped cursors stay valid', function()
    local prediction = assert(parse { edits = { { op = 'delete', old = 'alpha\nbeta\ngamma' } } })
    helpers.expect_equal(prediction.lines, { '' })
    helpers.expect_equal(prediction.cursor, { row_offset = 0, col = 0 })
    local snapshot = recorded { 'first', 'second', 'last' }
    snapshot.cursor = { 3, 3 }
    prediction = assert(parse({ edits = { { op = 'delete', old = 'first\n' } } }, snapshot))
    helpers.expect_equal(prediction.cursor, { row_offset = 1, col = 3 })
    prediction = assert(
        parse({ edits = { { op = 'insert', anchor = 'first', position = 'before', text = 'prefix\n' } } }, snapshot)
    )
    helpers.expect_equal(prediction.cursor, { row_offset = 3, col = 3 })
end)

local invalid_json = { '```json\n{"none":true}\n```', '{"none":true} trailing', '{"none":true}{"none":true}', '{' }
for index, text in ipairs(invalid_json) do
    case('rejects non-single JSON document ' .. index, function()
        local prediction, err = parse(text)
        helpers.expect_falsy(prediction)
        helpers.expect_equal(err, 'invalid_json')
    end)
end

local invalid_schema = {
    'null',
    '[]',
    '{}',
    '{"none":false}',
    '{"none":true,"extra":1}',
    '{"none":true,"edits":[]}',
    '{"edits":null}',
    '{"path":"other.lua","edits":[]}',
    '{"edits":[{"op":"replace","old":"beta","new":null}]}',
    '{"edits":[{"op":"delete","old":"beta","new":""}]}',
    '{"edits":[{"op":"insert","anchor":"beta","text":"x"}]}',
    '{"edits":[{"op":"insert","anchor":"beta","position":"around","text":"x"}]}',
    '{"edits":[{"op":"insert","anchor":"","position":"after","text":"x"}]}',
    '{"edits":[{"op":"replace","old":"","new":"x"}]}',
    '{"edits":[{"op":"shell","old":"beta"}]}',
    '{"edits":[{"op":"delete","old":3}]}',
}
for index, text in ipairs(invalid_schema) do
    case('rejects invalid or cross-file schema ' .. index, function()
        local prediction, err = parse(text)
        helpers.expect_falsy(prediction)
        helpers.expect_equal(err, 'invalid_schema')
    end)
end

case('an empty edit list means nothing is pending', function()
    helpers.expect_equal(parse '{"edits":[]}', { none = true })
    helpers.expect_equal(parse '{"targets":[]}', { none = true })
end)

case('a path repeated inside every edit is read as the target path', function()
    local prediction, err = parse '{"edits":[{"op":"replace","old":"beta","new":"x","path":"other.lua"}]}'
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'cross_file_disabled')
end)

case('duplicate JSON keys are rejected even when escaped or nested', function()
    for _, text in ipairs {
        '{"none":false,"\\u006eone":true}',
        '{"edits":[{"op":"delete","old":"beta","\\u006fld":"beta"}]}',
        '{"edits":[{"op":"replace","old":"beta","new":"BETA","new":"OTHER"}]}',
    } do
        local prediction, err = parse(text)
        helpers.expect_falsy(prediction)
        helpers.expect_equal(err, 'invalid_schema')
    end
end)

case('unique literal anchors reject missing, repeated and overlapping occurrences', function()
    for _, operation in ipairs {
        { op = 'replace', old = 'aa', new = 'x' },
        { op = 'delete', old = 'aa' },
        { op = 'insert', anchor = 'aa', position = 'after', text = 'x' },
    } do
        local prediction, err = parse({ edits = { operation } }, recorded { 'aaa' })
        helpers.expect_falsy(prediction)
        helpers.expect_equal(err, 'ambiguous_match')
    end
    local prediction, err = parse { edits = { { op = 'delete', old = 'absent' } } }
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'missing_match')
    prediction = assert(parse({ edits = { { op = 'replace', old = 'a.b%', new = 'literal' } } }, recorded { 'a.b%' }))
    helpers.expect_equal(prediction.lines, { 'literal' })
end)

case('overlaps and conflicting same-offset operations are rejected', function()
    local examples = {
        { { op = 'delete', old = 'alpha beta' }, { op = 'replace', old = 'beta', new = 'x' } },
        { { op = 'delete', old = 'alpha' }, { op = 'insert', anchor = 'alpha', position = 'before', text = 'x' } },
        {
            { op = 'insert', anchor = 'alpha', position = 'after', text = 'x' },
            { op = 'insert', anchor = 'alpha', position = 'after', text = 'y' },
        },
        { { op = 'delete', old = 'alpha beta' }, { op = 'insert', anchor = 'alpha', position = 'after', text = 'x' } },
    }
    for _, operations in ipairs(examples) do
        local prediction, err = parse({ edits = operations }, recorded { 'alpha beta gamma' })
        helpers.expect_falsy(prediction)
        helpers.expect_equal(err, 'overlapping_edits')
    end
end)

case('three edits are accepted and four cannot override the hard limit', function()
    local edits = {}
    for _, old in ipairs { 'alpha', 'beta', 'gamma' } do
        edits[#edits + 1] = { op = 'replace', old = old, new = old:upper() }
    end
    helpers.expect_truthy(parse { edits = edits })
    edits[#edits + 1] = { op = 'insert', anchor = 'gamma', position = 'after', text = '\nlast' }
    local prediction, err = parse({ edits = edits }, nil, { max_edits = 99 })
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'edit_limit')
end)

case('80 changed lines pass and 81 fail even with a larger configured limit', function()
    local old, new = {}, {}
    for index = 1, 40 do
        old[index], new[index] = 'old_' .. index, 'NEW_' .. index
    end
    local snapshot = recorded(old)
    local operation = { op = 'replace', old = table.concat(old, '\n'), new = table.concat(new, '\n') }
    local prediction, err = parse({ edits = { operation } }, snapshot)
    helpers.expect_truthy(prediction, err)
    new[#new + 1] = 'EXTRA'
    operation.new = table.concat(new, '\n')
    prediction, err = parse({ edits = { operation } }, snapshot, { max_changed_lines = 999 })
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'line_limit')
end)

case('no-op replacements and empty inserts never become previews', function()
    for _, edit in ipairs {
        { op = 'replace', old = 'beta', new = 'beta' },
        { op = 'insert', anchor = 'beta', position = 'before', text = '' },
        { op = 'insert', anchor = 'beta', position = 'after', text = '' },
    } do
        local prediction, err = parse { edits = { edit } }
        helpers.expect_falsy(prediction)
        helpers.expect_equal(err, 'no_change')
    end
    local prediction, err = parse {
        edits = {
            { op = 'replace', old = 'beta', new = 'beta' },
            { op = 'replace', old = 'gamma', new = 'GAMMA' },
        },
    }
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'no_change')
end)

case('unchanged anchor context is not charged as changed lines', function()
    local lines = {}
    for index = 1, 90 do
        lines[index] = 'context_' .. index
    end
    lines[45] = 'old_value'
    local new = vim.deepcopy(lines)
    new[45] = 'new_value'
    local prediction, err = parse({
        edits = {
            { op = 'replace', old = table.concat(lines, '\n'), new = table.concat(new, '\n') },
        },
    }, recorded(lines), { max_changed_lines = 2 })
    helpers.expect_truthy(prediction, err)
    helpers.expect_equal(prediction.lines, new)
end)

case('response, original and resulting file byte budgets are enforced', function()
    local prediction, err = parse('{"none":true}', nil, { max_response_chars = 2 })
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'size_limit')
    prediction, err = parse({ none = true }, nil, { max_buffer_chars = 2 })
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'size_limit')
    prediction, err = parse(
        { edits = { { op = 'replace', old = 'beta', new = string.rep('x', 50) } } },
        nil,
        { max_buffer_chars = 20 }
    )
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'size_limit')
end)

case('snapshot eligibility and current identity are checked without cursor invalidation', function()
    workspace(function(bufnr, root)
        local protocol = require 'bilayer.next_edit.protocol'
        local opts = { root = root }
        local snapshot = assert(protocol.snapshot(bufnr, opts))
        helpers.expect_equal(snapshot.lines, { 'alpha', 'beta', 'gamma' })
        helpers.expect_equal(snapshot.cursor, { 2, 2 })
        vim.api.nvim_win_set_cursor(0, { 1, 1 })
        helpers.expect_truthy(protocol.current(snapshot, opts))
        local forged = vim.deepcopy(snapshot)
        forged.lines[1] = 'not actual source'
        helpers.expect_falsy(protocol.current(forged, opts))
        vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { 'changed' })
        local current, reason = protocol.current(snapshot, opts)
        helpers.expect_falsy(current)
        helpers.expect_equal(reason, 'stale_snapshot')
    end)
end)

case('snapshot rejects unnamed, special, nonmodifiable and oversized buffers', function()
    workspace(function(bufnr, root)
        local protocol = require 'bilayer.next_edit.protocol'
        vim.bo[bufnr].modifiable = false
        local snapshot, err = protocol.snapshot(bufnr, { root = root })
        helpers.expect_falsy(snapshot)
        helpers.expect_equal(err, 'privacy_denied')
        vim.bo[bufnr].modifiable = true
        vim.bo[bufnr].buftype = 'nofile'
        helpers.expect_falsy(protocol.snapshot(bufnr, { root = root }))
        vim.bo[bufnr].buftype = ''
        snapshot, err = protocol.snapshot(bufnr, { root = root, max_buffer_chars = 2 })
        helpers.expect_falsy(snapshot)
        helpers.expect_equal(err, 'size_limit')
        vim.api.nvim_buf_set_name(bufnr, '')
        helpers.expect_falsy(protocol.snapshot(bufnr, { root = root }))
    end)
end)

case('current rejects rename, root switch, unload and changed privacy', function()
    workspace(function(bufnr, root)
        local protocol = require 'bilayer.next_edit.protocol'
        local snapshot = assert(protocol.snapshot(bufnr, { root = root }))
        helpers.expect_falsy(protocol.current(snapshot, {
            root = root,
            enable_predicates = {
                function()
                    return false
                end,
            },
        }))
        vim.fn.mkdir(root .. '/nested')
        helpers.expect_falsy(protocol.current(snapshot, { root = root .. '/nested' }))
        vim.api.nvim_buf_set_name(bufnr, root .. '/renamed.lua')
        helpers.expect_falsy(protocol.current(snapshot, { root = root }))
        vim.api.nvim_buf_set_name(bufnr, snapshot.path)
        helpers.expect_truthy(protocol.current(snapshot, { root = root }))
        vim.api.nvim_buf_delete(bufnr, { unload = true, force = true })
        helpers.expect_falsy(protocol.current(snapshot, { root = root }))
    end)
end)

case('policy denies private paths, sibling roots, directories and symlink escapes', function()
    workspace(function(bufnr, root, base)
        local policy = require 'bilayer.next_edit.policy'
        for _, name in ipairs {
            '.env',
            '.env.local',
            'credentials.json',
            '.ssh/id_ed25519',
            'secrets/token',
            'client.pem',
        } do
            helpers.expect_falsy(policy.allowed(root .. '/' .. name, root, {}), name)
        end
        helpers.expect_truthy(policy.allowed(root .. '/ordinary.lua', root, {}))
        vim.fn.mkdir(base .. '/workspace-sibling')
        helpers.expect_falsy(policy.allowed(base .. '/workspace-sibling/file.lua', root, {}))
        helpers.expect_falsy(policy.allowed(root, root, {}))
        vim.fn.writefile({ 'fixture, not credentials' }, base .. '/outside.lua')
        assert(vim.uv.fs_symlink(base .. '/outside.lua', root .. '/escape.lua'))
        helpers.expect_falsy(policy.allowed(root .. '/escape.lua', root, {}))
        helpers.expect_truthy(policy.check(bufnr, { root = root }))
        helpers.expect_falsy(policy.check(bufnr, {
            root = root,
            enable_predicates = {
                function()
                    error 'predicate failed'
                end,
            },
        }))
    end)
end)

case('offline parser rejects invalid snapshot paths and private targets', function()
    for _, path in ipairs {
        '/elsewhere/current.lua',
        '/workspace/../other.lua',
        '/workspace/.env',
        '/workspace/.env.test',
    } do
        local snapshot = recorded()
        snapshot.path = path
        helpers.expect_falsy(parse({ none = true }, snapshot), path)
    end
    local snapshot = recorded()
    snapshot.lines = { 42 }
    local prediction, err = parse({ none = true }, snapshot)
    helpers.expect_falsy(prediction)
    helpers.expect_equal(err, 'invalid_snapshot')
end)

case('line bounds count complete touched lines rather than only changed bytes', function()
    local snapshot = recorded { 'abc' }
    local operation = { op = 'replace', old = 'abc', new = 'a' .. string.rep('\n', 78) .. 'bc' }
    local prediction, err = parse({ edits = { operation } }, snapshot)
    helpers.expect_truthy(prediction, err)
    helpers.expect_equal(#prediction.lines, 79)
    operation.new = 'a' .. string.rep('\n', 79) .. 'bc'
    prediction, err = parse({ edits = { operation } }, snapshot)
    helpers.expect_falsy(prediction, 'one removed plus 80 added lines exceeds the bound')
    helpers.expect_equal(err, 'line_limit')
end)

case('ignore rules are rechecked when the workspace ignore file changes', function()
    workspace(function(bufnr, root)
        local initialized = vim.system({ 'git', 'init', '--quiet', root }, { text = true }):wait()
        helpers.expect_equal(initialized.code, 0, 'local git fixture could not initialize')
        local policy = require 'bilayer.next_edit.policy'
        helpers.expect_truthy(policy.check(bufnr, { root = root }))
        vim.fn.writefile({ 'current.lua' }, root .. '/.gitignore')
        local identity, err = policy.check(bufnr, { root = root })
        helpers.expect_falsy(identity)
        helpers.expect_equal(err, 'privacy_denied')
        helpers.expect_falsy(policy.allowed(root .. '/current.lua', root, {}))
    end)
end)

for index, text in ipairs {
    '{"none":true}' .. string.char(0),
    '{"none":true}' .. string.char(0) .. 'garbage',
    '{"edits":[{"op":"delete","old":"beta"}]}' .. string.char(0) .. 'garbage',
} do
    case('raw NUL cannot hide trailing response bytes ' .. index, function()
        local prediction, err = parse(text)
        helpers.expect_falsy(prediction)
        helpers.expect_equal(err, 'invalid_json')
    end)
end

---@param run fun(root: string, base: string, git: fun(args: string[], expected?: integer): table)
local function isolated_git_workspace(run)
    local keys =
        { 'GIT_CONFIG_NOSYSTEM', 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_SYSTEM', 'GIT_CONFIG_COUNT', 'GIT_CONFIG_PARAMETERS' }
    local saved = {}
    for _, key in ipairs(keys) do
        saved[key] = vim.env[key]
    end
    vim.env.GIT_CONFIG_NOSYSTEM = '1'
    vim.env.GIT_CONFIG_GLOBAL = '/dev/null'
    vim.env.GIT_CONFIG_SYSTEM = '/dev/null'
    vim.env.GIT_CONFIG_COUNT = '0'
    vim.env.GIT_CONFIG_PARAMETERS = nil
    local ok, err = xpcall(function()
        workspace(function(_, root, base)
            local function git(args, expected)
                local command = { 'git' }
                vim.list_extend(command, args)
                local result = vim.system(command, { text = true, timeout = 2000 }):wait(2000)
                helpers.expect_equal(
                    result.code,
                    expected or 0,
                    table.concat(command, ' ') .. ': ' .. (result.stderr or '')
                )
                return result
            end
            git { 'init', '--quiet', root }
            run(root, base, git)
        end)
    end, debug.traceback)
    for _, key in ipairs(keys) do
        vim.env[key] = saved[key]
    end
    if not ok then
        error(err)
    end
end

case('external core.excludesFile changes invalidate the allow cache immediately', function()
    isolated_git_workspace(function(root, base, git)
        local policy = require 'bilayer.next_edit.policy'
        local excludes, target = base .. '/external-ignore', root .. '/current.lua'
        vim.fn.writefile({}, excludes)
        git { '-C', root, 'config', '--local', 'core.excludesFile', excludes }
        helpers.expect_truthy(policy.allowed(target, root, {}))
        local started = vim.uv.hrtime()
        vim.fn.writefile({ 'current.lua' }, excludes)
        git { '-C', root, 'check-ignore', '--no-index', '--quiet', '--', target }
        helpers.expect_falsy(policy.allowed(target, root, {}), 'fresh Git denies the changed external exclude')
        helpers.expect_truthy(
            (vim.uv.hrtime() - started) / 1e6 < 2000,
            'fixture must exercise an unexpired allow cache'
        )
        vim.fn.writefile({}, excludes)
        helpers.expect_truthy(policy.allowed(target, root, {}), 'removing the rule must invalidate a denial too')
    end)
end)

case('linked worktree common info/exclude changes invalidate the allow cache immediately', function()
    isolated_git_workspace(function(root, base, git)
        local policy = require 'bilayer.next_edit.policy'
        local linked = base .. '/linked'
        git { '-C', root, 'worktree', 'add', '--quiet', '--orphan', '-b', 'fixture', linked }
        local target = linked .. '/current.lua'
        local excludes = root .. '/.git/info/exclude'
        vim.fn.writefile({}, excludes)
        helpers.expect_truthy(policy.allowed(target, linked, {}))
        local started = vim.uv.hrtime()
        vim.fn.writefile({ 'current.lua' }, excludes)
        git { '-C', linked, 'check-ignore', '--no-index', '--quiet', '--', target }
        helpers.expect_falsy(
            policy.allowed(target, linked, {}),
            'linked worktrees must observe the common Git directory'
        )
        helpers.expect_truthy(
            (vim.uv.hrtime() - started) / 1e6 < 2000,
            'fixture must exercise an unexpired allow cache'
        )
    end)
end)

case('included Git config changes invalidate effective exclude dependencies immediately', function()
    isolated_git_workspace(function(root, base, git)
        local policy = require 'bilayer.next_edit.policy'
        local included, allow, deny = base .. '/included.conf', base .. '/allow-ignore', base .. '/deny-ignore'
        local target = root .. '/current.lua'
        vim.fn.writefile({}, allow)
        vim.fn.writefile({ 'current.lua' }, deny)
        git { 'config', '--file', included, 'core.excludesFile', allow }
        git { '-C', root, 'config', '--local', 'include.path', included }
        helpers.expect_truthy(policy.allowed(target, root, {}))
        local started = vim.uv.hrtime()
        git { 'config', '--file', included, 'core.excludesFile', deny }
        git { '-C', root, 'check-ignore', '--no-index', '--quiet', '--', target }
        helpers.expect_falsy(
            policy.allowed(target, root, {}),
            'included config can change the effective ignore file without changing .git/config'
        )
        helpers.expect_truthy(
            (vim.uv.hrtime() - started) / 1e6 < 2000,
            'fixture must exercise an unexpired allow cache'
        )
    end)
end)

case('timed-out Git checks deny without caching a transient result', function()
    isolated_git_workspace(function(root)
        local policy = require 'bilayer.next_edit.policy'
        local target = root .. '/current.lua'
        local original = vim.system
        local delayed = false
        vim.system = function(args, ...)
            if not delayed and args[1] == 'git' and args[2] == '-C' and args[3] == root then
                delayed = true
                vim.uv.sleep(65)
            end
            return original(args, ...)
        end
        local ok, err = xpcall(function()
            helpers.expect_falsy(policy.allowed(target, root, {}))
        end, debug.traceback)
        vim.system = original
        if not ok then
            error(err)
        end
        helpers.expect_equal(delayed, true)
        helpers.expect_truthy(policy.allowed(target, root, {}))
    end)
end)

return cases
