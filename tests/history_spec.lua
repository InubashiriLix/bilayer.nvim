local helpers = require 'tests.helpers'
local cases = {}

local function case(name, run)
    cases[#cases + 1] = { name = 'shared history: ' .. name, run = run }
end

---@param run fun(env: table)
---@param overrides? table
local function workspace(run, overrides)
    helpers.setup_root_config()
    local base = vim.fn.tempname()
    local root = base .. '/workspace'
    vim.fn.mkdir(root, 'p')
    local buffers = {}
    local function buffer(name, lines)
        local bufnr = helpers.create_buffer(lines or { 'first', 'second', 'third' })
        buffers[#buffers + 1] = bufnr
        vim.bo[bufnr].buftype = ''
        vim.api.nvim_buf_set_name(bufnr, root .. '/' .. name)
        return bufnr
    end
    local bufnr = buffer 'current.lua'
    local config = vim.tbl_deep_extend('force', vim.deepcopy(require 'bilayer.next_edit.config'), {
        enable = true,
        root = root,
        history = { max_events = 15, max_total_chars = 8000, max_event_chars = 2000 },
    }, overrides or {})
    require('bilayer').config.next_edit = config
    local history = require 'bilayer.history'
    history.setup(config)
    history.attach(bufnr)
    local env = { history = history, config = config, bufnr = bufnr, root = root, base = base, buffer = buffer }
    env.recent = function(opts)
        return history.recent({ root = root, path = root .. '/current.lua', bufnr = bufnr }, opts)
    end
    local ok, err = xpcall(function()
        run(env)
    end, debug.traceback)
    history.reset()
    for _, buffer_id in ipairs(buffers) do
        helpers.delete_buffer(buffer_id)
    end
    assert(base:match '^/' and root == base .. '/workspace')
    vim.fn.delete(base, 'rf')
    if not ok then
        error(err)
    end
end

---@param event table
---@param before string[]
---@param after string[]
local function expect_transition(event, before, after)
    helpers.expect_truthy(event, 'missing actual change event')
    helpers.expect_truthy(type(event.seq) == 'number' and event.seq > 0)
    helpers.expect_truthy(event.changedtick_after > event.changedtick_before)
    if event.representation == 'ranges' then
        helpers.expect_equal(event.before_line_count, #before)
        helpers.expect_equal(event.after_line_count, #after)
        helpers.expect_truthy(type(event.ranges) == 'table' and #event.ranges > 0)
        local result = vim.deepcopy(before)
        local ranges = vim.deepcopy(event.ranges)
        table.sort(ranges, function(a, b)
            return a.before_start_row > b.before_start_row
        end)
        for _, range in ipairs(ranges) do
            helpers.expect_equal(range.before_end_row - range.before_start_row, #range.before_lines)
            helpers.expect_equal(range.after_end_row - range.after_start_row, #range.after_lines)
            helpers.expect_equal(
                vim.list_slice(before, range.before_start_row + 1, range.before_end_row),
                range.before_lines
            )
            helpers.expect_equal(
                vim.list_slice(after, range.after_start_row + 1, range.after_end_row),
                range.after_lines
            )
            helpers.expect_truthy(type(range.context_before) == 'table' and type(range.context_after) == 'table')
            for index = range.before_end_row, range.before_start_row + 1, -1 do
                table.remove(result, index)
            end
            for index = #range.after_lines, 1, -1 do
                table.insert(result, range.before_start_row + 1, range.after_lines[index])
            end
        end
        helpers.expect_equal(result, after, 'lossless ranges must reconstruct the complete actual after state')
    else
        helpers.expect_equal(event.before_lines, before)
        helpers.expect_equal(event.after_lines, after)
    end
end

case('attaching, unchanged flush and repeated attach do not create edits', function()
    workspace(function(env)
        env.history.attach(env.bufnr)
        env.history.flush()
        helpers.expect_equal(env.recent(), {})
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'SECOND' })
        env.history.attach(env.bufnr)
        env.history.flush(env.bufnr)
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        expect_transition(events[1], { 'first', 'second', 'third' }, { 'first', 'SECOND', 'third' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
    end)
end)

case('insertion, replacement and pure deletion retain exact actual before and after', function()
    workspace(function(env)
        local states = {
            { 'first', 'second', 'third' },
            { 'first', 'inserted', 'second', 'third' },
            { 'first', 'inserted', 'changed', 'third' },
            { 'first', 'third' },
        }
        for index = 2, #states do
            vim.api.nvim_buf_set_lines(env.bufnr, 0, -1, false, states[index])
            env.history.flush(env.bufnr)
            local event = env.recent()[1]
            expect_transition(event, states[index - 1], states[index])
            helpers.expect_equal(event.root, env.root)
            helpers.expect_equal(event.path, env.root .. '/current.lua')
            helpers.expect_equal(event.bufnr, env.bufnr)
        end
        helpers.expect_equal(#env.recent(), 3)
    end)
end)

case('continuous typing coalesces original to latest and a net no-op disappears', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 's' })
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'se' })
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'second changed' })
        env.history.flush(env.bufnr)
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        expect_transition(events[1], { 'first', 'second', 'third' }, { 'first', 'second changed', 'third' })
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'temporary' })
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'second changed' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
    end)
end)

case('undo removes cancelled intent and redo records the actual transition', function()
    workspace(function(env)
        vim.cmd 'let &undolevels = &undolevels'
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'SECOND' })
        vim.cmd 'let &undolevels = &undolevels'
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        vim.cmd 'silent undo'
        helpers.expect_equal(vim.api.nvim_buf_get_lines(env.bufnr, 0, -1, false), { 'first', 'second', 'third' })
        env.history.flush()
        helpers.expect_equal(env.recent(), {}, 'undone edits must not remain as current intent')
        vim.cmd 'silent redo'
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        expect_transition(events[1], { 'first', 'second', 'third' }, { 'first', 'SECOND', 'third' })
    end)
end)

case('unrecordable edits preserve history until the original state returns', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'SECOND' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { string.rep('L', 512) })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1, 'a large edit alone must not erase real earlier history')
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'second' })
        env.history.flush()
        helpers.expect_equal(env.recent(), {}, 'returning to the original text cancels the older edit')
        vim.api.nvim_buf_set_lines(env.bufnr, 2, 3, false, { 'THIRD' })
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        expect_transition(events[1], { 'first', 'second', 'third' }, { 'first', 'second', 'THIRD' })
    end, { history = { max_event_chars = 96 } })
end)

case('undo across an unrecorded large edit clears cancelled intent', function()
    workspace(function(env)
        vim.cmd 'let &undolevels = &undolevels'
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'SECOND' })
        vim.cmd 'let &undolevels = &undolevels'
        env.history.flush()
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { string.rep('L', 512) })
        vim.cmd 'let &undolevels = &undolevels'
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        vim.cmd 'silent undo'
        env.history.flush()
        vim.cmd 'silent undo'
        env.history.flush()
        helpers.expect_equal(vim.api.nvim_buf_get_lines(env.bufnr, 0, -1, false), { 'first', 'second', 'third' })
        helpers.expect_equal(env.recent(), {})
    end, { history = { max_event_chars = 96 } })
end)

case('interleaved buffers stay newest first in capture order', function()
    workspace(function(env)
        local other = env.buffer('other.lua', { 'other' })
        env.history.attach(other)
        vim.api.nvim_buf_set_lines(env.bufnr, 0, 1, false, { 'FIRST' })
        vim.api.nvim_buf_set_lines(other, 0, 1, false, { 'OTHER' })
        vim.api.nvim_buf_set_lines(env.bufnr, 2, 3, false, { 'THIRD' })
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 3)
        helpers.expect_truthy(events[1].seq > events[2].seq and events[2].seq > events[3].seq)
        helpers.expect_equal({ events[1].bufnr, events[2].bufnr, events[3].bufnr }, { env.bufnr, other, env.bufnr })
        expect_transition(events[3], { 'first', 'second', 'third' }, { 'FIRST', 'second', 'third' })
        expect_transition(events[1], { 'FIRST', 'second', 'third' }, { 'FIRST', 'second', 'THIRD' })
    end)
end)

case('read copies and historical cutoffs cannot mutate or expose later events', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'one' })
        env.history.flush()
        local first = env.recent()[1]
        local preserved = vim.deepcopy(first)
        if first.representation == 'ranges' then
            first.ranges[1].after_lines[1] = 'corrupted caller copy'
        else
            first.after_lines[1] = 'corrupted caller copy'
        end
        helpers.expect_equal(env.recent()[1], preserved)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'two' })
        env.history.flush()
        local earlier = env.history.recent { root = env.root, history_seq = preserved.seq }
        helpers.expect_equal(#earlier, 1)
        helpers.expect_equal(earlier[1], preserved)
    end)
end)

case('large files use lossless ranges with zero-based exclusive insert and delete positions', function()
    workspace(function(env)
        local before = {}
        for index = 1, 100 do
            before[index] = 'unchanged context line ' .. index
        end
        env.history.reset()
        vim.api.nvim_buf_set_lines(env.bufnr, 0, -1, false, before)
        env.history.setup(env.config)
        env.history.attach(env.bufnr)
        local after = vim.deepcopy(before)
        table.remove(after, 71)
        table.insert(after, 25, 'inserted line')
        after[45] = 'changed line'
        vim.api.nvim_buf_set_lines(env.bufnr, 0, -1, false, after)
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        helpers.expect_equal(events[1].representation, 'ranges')
        expect_transition(events[1], before, after)
    end, { history = { max_event_chars = 250 } })
end)

case('event and total budgets drop oversized edits atomically and cap event count', function()
    workspace(function(env)
        for index = 1, 4 do
            vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'edit ' .. index })
            env.history.flush()
        end
        helpers.expect_equal(#env.recent(), 2)
        helpers.expect_equal(#env.recent { max_events = 1, max_total_chars = 8000, max_event_chars = 2000 }, 1)
        vim.api.nvim_buf_set_lines(env.bufnr, 0, -1, false, { string.rep('x', 500) })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 2, 'oversized edit must not truncate or evict valid earlier events')
        helpers.expect_equal(env.recent { max_events = 10, max_total_chars = 0 }, {})
    end, { history = { max_events = 2, max_event_chars = 100, max_total_chars = 200 } })
end)

case('privacy is checked again when reading previously public history', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'changed' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        env.config.enable_predicates = {
            function()
                return false
            end,
        }
        helpers.expect_equal(env.recent(), {})
    end)
end)

case('root-scoped reads and collection exclude private and special buffers', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'safe' })
        env.history.flush()
        helpers.expect_equal(env.history.recent { root = env.base }, {})
        helpers.expect_equal(env.history.recent { root = env.root .. '/nested' }, {})
        for _, name in ipairs { '.env', '.env.local', 'secret.key' } do
            local denied = env.buffer(name, { 'synthetic private fixture' })
            env.history.attach(denied)
            vim.api.nvim_buf_set_lines(denied, 0, -1, false, { 'changed private fixture' })
        end
        local special = env.buffer('special.lua', { 'special' })
        vim.bo[special].buftype = 'nofile'
        env.history.attach(special)
        vim.api.nvim_buf_set_lines(special, 0, -1, false, { 'changed special' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
    end)
end)

case('rename and reset invalidate pending old capture callbacks', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'before rename' })
        vim.api.nvim_buf_set_name(env.bufnr, env.root .. '/renamed.lua')
        env.history.flush()
        helpers.expect_equal(env.recent(), {})
        env.history.reset()
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'after reset' })
        helpers.expect_equal(env.recent(), {})
        env.history.setup(env.config)
        env.history.attach(env.bufnr)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'fresh capture' })
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        expect_transition(events[1], { 'first', 'after reset', 'third' }, { 'first', 'fresh capture', 'third' })
    end)
end)

case('disabled and oversized buffers never capture plaintext changes', function()
    workspace(function(env)
        env.config.enable = false
        env.history.setup(env.config)
        vim.api.nvim_buf_set_lines(env.bufnr, 0, -1, false, { 'disabled change' })
        env.history.flush()
        helpers.expect_equal(env.recent(), {})
        env.config.enable = true
        env.config.history.max_buffer_chars = 4
        env.history.setup(env.config)
        env.history.attach(env.bufnr)
        vim.api.nvim_buf_set_lines(env.bufnr, 0, -1, false, { 'too large' })
        env.history.flush()
        helpers.expect_equal(env.recent(), {})
    end)
end)

case('both legacy consumers read the same actual replacements and pure deletes', function()
    workspace(function(env)
        local context = require 'bilayer.context.edits'
        local interweave = require 'bilayer.interweave.edits'
        helpers.expect_truthy(context.attach(env.bufnr))
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'SECOND' })
        env.history.flush()
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, {})
        interweave.flush(env.bufnr)
        local actual, fim, repair = env.recent(), context.recent(), interweave.get_events(env.bufnr)
        helpers.expect_equal(#actual, 2)
        helpers.expect_equal(#fim, 2)
        helpers.expect_equal(#repair, 2)
        helpers.expect_truthy(fim[1].text:find('-SECOND', 1, true), 'FIM adapter must retain pure deletion')
        helpers.expect_truthy(fim[2].text:find('-second', 1, true))
        helpers.expect_truthy(fim[2].text:find('+SECOND', 1, true))
        helpers.expect_equal(fim[1].seq, actual[1].seq)
        helpers.expect_equal(fim[2].seq, actual[2].seq)
        helpers.expect_equal(repair[1].seq, actual[2].seq)
        helpers.expect_equal(repair[2].seq, actual[1].seq)
        repair[2].text = 'caller mutation'
        fim[1].text = 'caller mutation'
        helpers.expect_truthy(interweave.get_events(env.bufnr)[2].text:find('-SECOND', 1, true))
        helpers.expect_truthy(context.recent()[1].text:find('-SECOND', 1, true))
        env.config.enable_predicates = {
            function()
                return false
            end,
        }
        helpers.expect_equal(context.recent(), {})
        helpers.expect_equal(interweave.get_events(env.bufnr), {})
    end)
end)

case('read revalidation rejects a path changed into a symlink escape', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'changed' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        vim.fn.writefile({ 'outside fixture' }, env.base .. '/outside.lua')
        assert(vim.uv.fs_symlink(env.base .. '/outside.lua', env.root .. '/current.lua'))
        helpers.expect_equal(env.recent(), {})
    end)
end)

case('a change captured while a privacy predicate denies access never becomes history', function()
    workspace(function(env)
        local allowed = true
        env.config.enable_predicates = {
            function()
                return allowed
            end,
        }
        env.history.setup(env.config)
        env.history.attach(env.bufnr)
        allowed = false
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'denied capture fixture' })
        allowed = true
        env.history.flush()
        helpers.expect_equal(env.recent(), {}, 'reenabling privacy must not publish a previously denied transition')
    end)
end)

case('renaming an origin buffer to a private path hides its finalized events', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'previous public edit' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        vim.api.nvim_buf_set_name(env.bufnr, env.root .. '/.env.local')
        helpers.expect_equal(env.recent(), {}, 'old canonical path must not bypass the current private identity')
    end)
end)

case('suppressed private rename followed by detach cannot resurrect finalized history', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'previous public edit' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        vim.cmd('noautocmd file ' .. vim.fn.fnameescape(env.root .. '/.env.local'))
        vim.cmd('noautocmd bunload! ' .. env.bufnr)
        helpers.expect_falsy(vim.api.nvim_buf_is_loaded(env.bufnr))
        helpers.expect_equal(
            env.recent(),
            {},
            'detach must invalidate the renamed origin before forgetting its identity'
        )
    end)
end)

case('discarded edits are removed when the same file is reloaded', function()
    workspace(function(env)
        vim.fn.writefile({ 'first', 'second', 'third' }, env.root .. '/current.lua')
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'discarded edit' })
        env.history.flush()
        helpers.expect_equal(#env.recent(), 1)
        vim.cmd 'edit!'
        helpers.expect_equal(vim.api.nvim_buf_get_lines(env.bufnr, 0, -1, false), { 'first', 'second', 'third' })
        helpers.expect_equal(env.recent(), {})
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'fresh edit' })
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        expect_transition(events[1], { 'first', 'second', 'third' }, { 'first', 'fresh edit', 'third' })
    end)
end)

case('unflushed discarded edit does not become history on reload', function()
    workspace(function(env)
        vim.fn.writefile({ 'first', 'second', 'third' }, env.root .. '/current.lua')
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'discarded pending edit' })
        helpers.expect_truthy(env.history.version(env.root) > 0)
        vim.cmd 'edit!'
        helpers.expect_equal(vim.api.nvim_buf_get_lines(env.bufnr, 0, -1, false), { 'first', 'second', 'third' })
        helpers.expect_equal(env.recent(), {})
    end)
end)

case('saved edits survive a same-content file reload', function()
    workspace(function(env)
        vim.fn.writefile({ 'first', 'second', 'third' }, env.root .. '/current.lua')
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'saved edit' })
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        vim.cmd 'write!'
        vim.cmd 'edit!'
        helpers.expect_equal(vim.api.nvim_buf_get_lines(env.bufnr, 1, 2, false), { 'saved edit' })
        helpers.expect_equal(env.recent(), events)
    end)
end)

case('background edit is captured before its buffer unloads', function()
    workspace(function(env)
        local other = env.buffer('background.lua', { 'before' })
        env.history.attach(other)
        vim.api.nvim_set_current_buf(env.bufnr)
        helpers.expect_falsy(vim.api.nvim_get_current_buf() == other)
        vim.api.nvim_buf_set_lines(other, 0, 1, false, { 'after' })
        helpers.expect_equal(env.history.version(env.root), 1)
        vim.cmd('bunload! ' .. other)
        helpers.expect_falsy(vim.api.nvim_buf_is_loaded(other))
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        expect_transition(events[1], { 'before' }, { 'after' })
    end)
end)

case('revoked pending background edit cannot reappear after unload', function()
    workspace(function(env)
        local other = env.buffer('background.lua', { 'before' })
        env.history.attach(other)
        vim.api.nvim_set_current_buf(env.bufnr)
        vim.api.nvim_buf_set_lines(other, 0, 1, false, { 'after' })
        env.config.enable_predicates = {
            function(bufnr)
                return bufnr ~= other
            end,
        }
        vim.cmd('bunload! ' .. other)
        env.config.enable_predicates = {}
        helpers.expect_equal(env.recent(), {})
    end)
end)

case('ordinary public detach preserves valid finalized history', function()
    workspace(function(env)
        vim.api.nvim_buf_set_lines(env.bufnr, 1, 2, false, { 'public edit retained' })
        env.history.flush()
        local events = env.recent()
        helpers.expect_equal(#events, 1)
        vim.cmd('noautocmd bunload! ' .. env.bufnr)
        helpers.expect_falsy(vim.api.nvim_buf_is_loaded(env.bufnr))
        helpers.expect_equal(env.recent(), events, 'normal detach must not erase legitimate public history')
    end)
end)

return cases
