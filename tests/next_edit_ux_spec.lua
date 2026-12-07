local helpers = require 'tests.helpers'

local function with_workspace(opts, run)
    if type(opts) == 'function' then
        run = opts
        opts = {}
    end
    local base = vim.fn.tempname()
    local root = base .. '/workspace'
    vim.fn.mkdir(root, 'p')
    root = vim.uv.fs_realpath(root) or root

    local ne_overrides = vim.tbl_deep_extend('force', {
        enable = true,
        auto_trigger = false,
        debounce = 0,
        root = root,
        cross_file = { enable = true },
        retrieval = { enable = false },
        triggers = {
            on_edit = true,
            on_insert_leave = true,
            after_fim_accept = true,
            on_diagnostic = false,
        },
        keymap = {
            accept_or_jump = '<A-a>',
            dismiss = '<A-x>',
            share_virtualtext_accept = false,
        },
        ui = {
            sign = { enable = true, text = '✦', hl_group = 'BilayerNextEditSign', priority = 20 },
            jump_cue = { enable = true, min_distance = 5, icon = '⇥' },
            cross_file_box = {
                position = 'top_right',
                border = 'rounded',
                max_lines = 8,
                max_width = 64,
            },
        },
    }, opts.next_edit or {})

    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        virtualtext = {
            auto_trigger_ft = {},
            keymap = { accept = '<C-y>', dismiss = '<C-t>' },
            accept_hint = { enable = false },
            candidates = { enable = false },
            trigger = { debounce_ms = 0, skip_in_identifier = false },
        },
        next_edit = ne_overrides,
    }, opts.root_config or {}))

    local bufnr = helpers.create_buffer(opts.lines or { 'local a = 1', 'local b = 2' }, opts.cursor or { 1, 0 })
    vim.bo[bufnr].buftype = ''
    vim.api.nvim_buf_set_name(bufnr, root .. '/main.lua')

    local next_edit = helpers.reload 'bilayer.next_edit'
    local duet = helpers.reload 'bilayer.duet'
    local duet_preview = require 'bilayer.duet.preview'
    local cross_file_box = require 'bilayer.next_edit.cross_file_box'
    next_edit.setup()

    local ok, err = xpcall(function()
        run {
            root = root,
            bufnr = bufnr,
            next_edit = next_edit,
            duet = duet,
            duet_preview = duet_preview,
            cross_file_box = cross_file_box,
        }
    end, debug.traceback)

    next_edit.action.dismiss()
    cross_file_box.hide()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b):find(root, 1, true) then
            helpers.delete_buffer(b)
        end
    end
    vim.fn.delete(base, 'rf')
    if not ok then
        error(err)
    end
end

return {
    {
        name = 'next-edit ux: same-file prediction renders gutter line symbol',
        run = function()
            with_workspace({
                lines = { 'local user_id = 1', 'return user_id' },
                cursor = { 1, 0 },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local snap = assert(protocol.snapshot(ctx.bufnr, require('bilayer').config.next_edit))
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'replace', old = 'return user_id', new = 'return account_id' } },
                    },
                    snap,
                    require('bilayer').config.next_edit
                ))

                helpers.expect_truthy(ctx.duet.present(snap, pred))
                local marks =
                    vim.api.nvim_buf_get_extmarks(ctx.bufnr, ctx.duet_preview.ns_id, 0, -1, { details = true })
                local found_sign = false
                for _, m in ipairs(marks) do
                    if m[4] and m[4].sign_text and m[4].sign_text:find('✦', 1, true) then
                        found_sign = true
                        helpers.expect_equal(m[2], 1, 'sign should sit on hunk row 2 (0-based 1)')
                    end
                end
                helpers.expect_truthy(found_sign, 'expected gutter sign_text on hunk row')
            end)
        end,
    },
    {
        name = 'next-edit ux: remote same-file edit shows jump cue and uses 2-step accept_or_jump',
        run = function()
            local lines = {}
            for i = 1, 20 do
                lines[i] = ('local v_%d = %d'):format(i, i)
            end
            with_workspace({
                lines = lines,
                cursor = { 1, 0 },
            }, function(ctx)
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function(_, _, complete)
                    complete(vim.json.encode {
                        edits = { { op = 'replace', old = 'local v_15 = 15', new = 'local v_15 = 999' } },
                    })
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.duet.action.is_visible()
                    end, 1000, 'same-file prediction should become visible')

                    local marks =
                        vim.api.nvim_buf_get_extmarks(ctx.bufnr, ctx.duet_preview.ns_id, 0, -1, { details = true })
                    local found_cue = false
                    for _, m in ipairs(marks) do
                        if
                            m[4]
                            and m[4].virt_text
                            and m[4].virt_text[1]
                            and m[4].virt_text[1][1]:find('L15', 1, true)
                        then
                            found_cue = true
                        end
                    end
                    helpers.expect_truthy(found_cue, 'expected jump cue L15 at cursor line')

                    -- 1st press jumps to line 15 instead of applying immediately.
                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    helpers.expect_equal(vim.api.nvim_win_get_cursor(0)[1], 15)
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(ctx.bufnr, 14, 15, false)[1], 'local v_15 = 15')

                    -- 2nd press applies the edit.
                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(ctx.bufnr, 14, 15, false)[1], 'local v_15 = 999')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: cross-file protocol accepts grounded path and rejects ungrounded path',
        run = function()
            with_workspace(function(ctx)
                local target = ctx.root .. '/helper.lua'
                vim.fn.writefile({ 'local function greet()', '    return "hi"', 'end' }, target)
                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))

                -- Ungrounded path must be rejected.
                snap.evidence = {}
                local bad, bad_err = protocol.parse(
                    vim.json.encode {
                        path = 'helper.lua',
                        edits = { { op = 'replace', old = 'return "hi"', new = 'return "hello"' } },
                    },
                    snap,
                    opts
                )
                helpers.expect_falsy(bad)
                helpers.expect_equal(bad_err, 'ungrounded_path')

                -- Grounded path in evidence must succeed.
                snap.evidence = { { path = 'helper.lua', text = 'return "hi"' } }
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        path = 'helper.lua',
                        edits = { { op = 'replace', old = 'return "hi"', new = 'return "hello"' } },
                    },
                    snap,
                    opts
                ))
                helpers.expect_truthy(pred.cross_file)
                helpers.expect_equal(pred.rel_path, 'helper.lua')
                helpers.expect_equal(pred.first_row, 2)
                helpers.expect_equal(pred.lines[2], '    return "hello"')
            end)
        end,
    },
    {
        name = 'next-edit ux: cross-file box supports top_right and cursor, jumps to target, and applies on 2nd press',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 30, 100
            with_workspace({
                next_edit = {
                    ui = {
                        cross_file_box = { position = 'top_right', border = 'rounded' },
                    },
                },
            }, function(ctx)
                local target = ctx.root .. '/other.lua'
                vim.fn.writefile({ 'local x = 1', 'local y = 2' }, target)

                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                snap.evidence = { { path = 'other.lua', text = 'local y = 2' } }
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        path = 'other.lua',
                        edits = { { op = 'replace', old = 'local y = 2', new = 'local y = 42' } },
                    },
                    snap,
                    opts
                ))

                -- Test cursor placement mode directly on box.
                helpers.expect_truthy(ctx.cross_file_box.show(pred, { position = 'cursor', border = 'none' }))
                helpers.expect_truthy(ctx.cross_file_box.is_open())
                local cursor_cfg = vim.api.nvim_win_get_config(assert(ctx.cross_file_box.winid()))
                helpers.expect_equal(cursor_cfg.anchor, 'NW')
                helpers.expect_equal(cursor_cfg.row, 1)

                -- Test top_right placement via next_edit request flow.
                ctx.cross_file_box.hide()
                local req = require 'bilayer.next_edit.request'
                local retrieval = require 'bilayer.next_edit.retrieval'
                local orig_start = req.start
                local orig_collect = retrieval.collect
                local orig_current = retrieval.current
                retrieval.collect = function(_, _, _, cb)
                    cb { { path = 'other.lua', text = 'local y = 2' } }
                end
                retrieval.current = function()
                    return true
                end
                req.start = function(_, _, complete)
                    complete(vim.json.encode {
                        path = 'other.lua',
                        edits = { { op = 'replace', old = 'local y = 2', new = 'local y = 42' } },
                    })
                    return function() end
                end
                opts.retrieval.enable = true

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.cross_file_box.is_open()
                    end, 1000, 'cross-file box should open')

                    local box_cfg = vim.api.nvim_win_get_config(assert(ctx.cross_file_box.winid()))
                    helpers.expect_equal(box_cfg.relative, 'win')
                    helpers.expect_equal(box_cfg.anchor, 'NE')

                    -- 1st accept_or_jump opens other.lua at row 2 and shows diff preview.
                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    helpers.expect_falsy(ctx.cross_file_box.is_open())
                    helpers.expect_equal(vim.api.nvim_buf_get_name(0), target)
                    helpers.expect_equal(vim.api.nvim_win_get_cursor(0)[1], 2)
                    helpers.expect_truthy(ctx.duet.action.is_visible())

                    -- 2nd accept_or_jump applies the edit.
                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(0, 1, 2, false)[1], 'local y = 42')
                end)
                req.start = orig_start
                retrieval.collect = orig_collect
                retrieval.current = orig_current
                if not ok then
                    error(err)
                end
            end)
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'next-edit ux: share_virtualtext_accept routes <C-y> to next_edit only when FIM is hidden',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
                root_config = {
                    duet = { preview = { keymap = { apply = false, dismiss = false } } },
                },
                next_edit = {
                    keymap = { share_virtualtext_accept = true },
                },
            }, function(ctx)
                local vt = helpers.reload 'bilayer.virtualtext'
                vt.setup()
                local protocol = require 'bilayer.next_edit.protocol'
                local snap = assert(protocol.snapshot(ctx.bufnr, require('bilayer').config.next_edit))
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 99' } },
                    },
                    snap,
                    require('bilayer').config.next_edit
                ))
                helpers.expect_truthy(ctx.duet.present(snap, pred))

                local map = vim.fn.maparg('<C-y>', 'i', false, true)
                helpers.expect_equal(type(map.callback), 'function')
                helpers.expect_equal(map.callback(), '')
                helpers.wait_until(function()
                    return vim.api.nvim_buf_get_lines(ctx.bufnr, 0, 1, false)[1] == 'local a = 99'
                end, 500, '<C-y> should route to next_edit.action.accept_or_jump when FIM is hidden')
            end)
        end,
    },
    {
        name = 'next-edit ux: after_fim_accept and InsertLeave triggers schedule prediction',
        run = function()
            with_workspace({
                next_edit = {
                    auto_trigger = true,
                    debounce = 0,
                    triggers = {
                        on_edit = false,
                        on_insert_leave = true,
                        after_fim_accept = true,
                    },
                },
            }, function(ctx)
                local calls = 0
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function(_, _, complete)
                    calls = calls + 1
                    complete(vim.json.encode { none = true })
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.on_fim_accepted(ctx.bufnr)
                    helpers.wait_until(function()
                        return calls >= 1
                    end, 500, 'on_fim_accepted should trigger prediction')

                    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, 1, false, { 'local a = 2' })
                    vim.api.nvim_exec_autocmds('InsertLeave', { buffer = ctx.bufnr })
                    helpers.wait_until(function()
                        return calls >= 2
                    end, 500, 'InsertLeave after edit should trigger prediction')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: rejects predictions that delete or revert newly added definitions',
        run = function()
            with_workspace({
                lines = { 'local header = true' },
                cursor = { 1, 0 },
            }, function(ctx)
                local history = require 'bilayer.history'
                history.attach(ctx.bufnr)
                vim.api.nvim_buf_set_lines(ctx.bufnr, 0, -1, false, {
                    'local header = true',
                    '#let contact(name, email, phone) = {',
                    '  (name: name, email: email, phone: phone)',
                    '}',
                })
                history.flush(ctx.bufnr)

                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                local next_payload = vim.json.encode {
                    edits = {
                        {
                            op = 'delete',
                            old = '#let contact(name, email, phone) = {\n  (name: name, email: email, phone: phone)\n}',
                        },
                    },
                }
                req.start = function(_, _, complete)
                    complete(next_payload)
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return not ctx.next_edit.status().pending
                    end, 500, 'prediction should settle')
                    helpers.expect_falsy(
                        ctx.duet.action.is_visible(),
                        'deletion of newly added definition must be blocked'
                    )
                    helpers.expect_equal(ctx.next_edit.status().reason, 'revert_rejected')

                    -- Legitimate forward edit referencing the new definition must still be shown.
                    next_payload = vim.json.encode {
                        edits = {
                            {
                                op = 'insert',
                                anchor = '}',
                                position = 'after',
                                text = '\n#contact("a", "b", "c")',
                            },
                        },
                    }
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.duet.action.is_visible()
                    end, 500, 'forward edit should be presented normally')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: hunk queue steps through multi-edit predictions and dismiss skips to next',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
            }, function(ctx)
                local calls = 0
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function(_, _, complete)
                    calls = calls + 1
                    complete(vim.json.encode {
                        edits = {
                            { op = 'replace', old = 'local a = 1', new = 'local a = 10' },
                            { op = 'replace', old = 'local b = 2', new = 'local b = 20' },
                        },
                    })
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.duet.action.is_visible()
                    end, 500, 'hunk 1/2 should become visible')

                    helpers.expect_equal(ctx.next_edit.lualine_state().label, 'NE L1 1/2')
                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false), {
                        'local a = 10',
                        'local b = 2',
                    })
                    helpers.expect_equal(calls, 1, 'advancing queue must not issue another API call')
                    helpers.expect_equal(ctx.next_edit.lualine_state().label, 'NE L2 2/2')

                    -- Skipping hunk 2 dismisses cleanly.
                    ctx.next_edit.action.dismiss()
                    helpers.expect_falsy(ctx.duet.action.is_visible())

                    -- Re-predict with fresh queue and test skip from 1 -> 2 -> apply 2.
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, -1, false, { 'local a = 1', 'local b = 2' })
                    ctx.next_edit.action.enable()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.duet.action.is_visible()
                    end, 500, 'fresh queue should become visible')
                    ctx.next_edit.action.dismiss()
                    helpers.expect_truthy(ctx.duet.action.is_visible(), 'dismiss on 1/2 should advance to 2/2')
                    helpers.expect_equal(ctx.next_edit.lualine_state().label, 'NE L2 2/2')
                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false), {
                        'local a = 1',
                        'local b = 20',
                    })
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: lsp_refs collects cross-file references and degrades gracefully when unavailable',
        run = function()
            with_workspace({
                lines = { 'local function helper()', 'end' },
                cursor = { 1, 15 },
            }, function(ctx)
                local other = ctx.root .. '/caller.lua'
                vim.fn.writefile({ 'local M = {}', 'function M.run()', '    return helper()', 'end' }, other)

                local lsp_refs = require 'bilayer.next_edit.lsp_refs'
                local protocol = require 'bilayer.next_edit.protocol'
                local retrieval = require 'bilayer.next_edit.retrieval'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))

                local orig_get_clients = vim.lsp.get_clients
                local fake_clients = {}
                ---@diagnostic disable-next-line: duplicate-set-field
                vim.lsp.get_clients = function()
                    return fake_clients
                end

                local ok, err = pcall(function()
                    -- No LSP client attached -> returns empty list synchronously.
                    local empty_res
                    lsp_refs.collect(snap, opts, function(items)
                        empty_res = items
                    end)
                    helpers.expect_equal(empty_res, {})

                    -- Attached client returning a cross-file reference -> produces grounded evidence.
                    fake_clients = {
                        {
                            offset_encoding = 'utf-16',
                            request = function(_, method, _, handler)
                                helpers.expect_equal(method, 'textDocument/references')
                                handler(nil, {
                                    {
                                        uri = vim.uri_from_fname(other),
                                        range = {
                                            start = { line = 2, character = 11 },
                                            ['end'] = { line = 2, character = 17 },
                                        },
                                    },
                                })
                                return true, 1
                            end,
                            cancel_request = function() end,
                        },
                    }
                    local items_res
                    lsp_refs.collect(snap, opts, function(items)
                        items_res = items
                    end)
                    helpers.expect_truthy(items_res and #items_res == 1, 'expected 1 cross-file LSP reference')
                    helpers.expect_equal(items_res[1].path, other)
                    helpers.expect_equal(items_res[1].source, 'lsp_references')
                    helpers.expect_truthy(
                        retrieval.current(items_res, opts),
                        'LSP reference item must pass retrieval.current'
                    )
                end)
                ---@diagnostic disable-next-line: duplicate-set-field
                vim.lsp.get_clients = orig_get_clients
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: lualine next_edit segment formats idle, same-file, and cross-file states',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
            }, function(ctx)
                local Lualine = require 'bilayer.lualine'
                local comp = Lualine:new {
                    show = { 'status', 'next_edit' },
                    display_on_idle = true,
                }
                helpers.expect_equal(comp:format_segment('next_edit', 'idle', 0), nil)

                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                local same_pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 2' } },
                    },
                    snap,
                    opts
                ))
                helpers.expect_truthy(ctx.duet.present(snap, same_pred))
                helpers.expect_equal(comp:format_segment('next_edit', 'idle', 0), '✦ NE L1')
                ctx.next_edit.action.dismiss()

                local other = ctx.root .. '/other.lua'
                vim.fn.writefile({ 'local x = 1', 'local y = 2' }, other)
                snap.evidence = { { path = 'other.lua', text = 'local y = 2' } }
                local cf_pred = assert(protocol.parse(
                    vim.json.encode {
                        path = 'other.lua',
                        edits = { { op = 'replace', old = 'local y = 2', new = 'local y = 3' } },
                    },
                    snap,
                    opts
                ))
                helpers.expect_truthy(ctx.cross_file_box.show(cf_pred, { position = 'top_right' }))
                helpers.expect_equal(comp:format_segment('next_edit', 'idle', 0), '✦ NE other.lua:2')
            end)
        end,
    },
    {
        name = 'next-edit ux: inline diff highlights only changed span on single-line edits',
        run = function()
            with_workspace({
                lines = { 'local user_id = 1' },
                cursor = { 1, 0 },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'replace', old = 'local user_id = 1', new = 'local account_id = 1' } },
                    },
                    snap,
                    opts
                ))

                helpers.expect_truthy(ctx.duet.present(snap, pred))
                local marks =
                    vim.api.nvim_buf_get_extmarks(ctx.bufnr, ctx.duet_preview.ns_id, 0, -1, { details = true })
                local found_del, found_ins = false, false
                for _, m in ipairs(marks) do
                    local d = m[4]
                    if d and d.hl_group == 'BilayerDuetDelete' then
                        found_del = true
                        helpers.expect_equal(m[3], 6, 'delete span should start at "user"')
                        helpers.expect_equal(d.end_col, 10, 'delete span should end after "user"')
                    end
                    if d and d.virt_text_pos == 'inline' and d.virt_text and d.virt_text[1] then
                        found_ins = true
                        helpers.expect_equal(m[3], 10)
                        helpers.expect_equal(d.virt_text[1][1], 'account')
                    end
                    if d and d.virt_text_pos == 'eol' then
                        error 'inline diff should not emit whole-line eol virt_text'
                    end
                end
                helpers.expect_truthy(found_del and found_ins, 'expected inline delete + inline insert extmarks')
            end)
        end,
    },
    {
        name = 'next-edit ux: context_window slices large buffers around cursor in request.build',
        run = function()
            local lines = {}
            for i = 1, 200 do
                lines[i] = ('local line_%d = %d'):format(i, i)
            end
            with_workspace({
                lines = lines,
                cursor = { 100, 0 },
                next_edit = {
                    context_window = {
                        enable = true,
                        lines_before = 10,
                        lines_after = 10,
                        min_file_lines = 50,
                    },
                },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local request = require 'bilayer.next_edit.request'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                local body = request.build(snap, {}, {}, opts)
                local payload = vim.json.decode(body.messages[2].content)
                helpers.expect_equal(payload.window, { start_line = 90, end_line = 110, total_lines = 200 })
                local sent_lines = vim.split(payload.current_file, '\n', { plain = true })
                helpers.expect_equal(#sent_lines, 21)
                helpers.expect_equal(sent_lines[1], 'local line_90 = 90')
                helpers.expect_equal(sent_lines[21], 'local line_110 = 110')
            end)
        end,
    },
    {
        name = 'next-edit ux: tolerant_stale keeps remote prediction when user edits another line in-flight',
        run = function()
            local lines = {}
            for i = 1, 20 do
                lines[i] = ('local v_%d = %d'):format(i, i)
            end
            with_workspace({
                lines = lines,
                cursor = { 1, 0 },
                next_edit = { tolerant_stale = true },
            }, function(ctx)
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                local pending_complete
                req.start = function(_, _, complete)
                    pending_complete = complete
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return pending_complete ~= nil
                    end, 500, 'request should be captured')

                    -- Simulate user editing line 1 while prediction for line 15 is in flight.
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, 1, false, { 'local v_1 = 100' })
                    pending_complete(vim.json.encode {
                        edits = { { op = 'replace', old = 'local v_15 = 15', new = 'local v_15 = 999' } },
                    })

                    helpers.expect_truthy(ctx.duet.action.is_visible(), 'tolerant_stale should still present line 15')
                    ctx.next_edit.action.jump()
                    ctx.next_edit.action.apply()
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(ctx.bufnr, 14, 15, false)[1], 'local v_15 = 999')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: smart_abstain skips auto-trigger on comment-only lines without diagnostics',
        run = function()
            with_workspace({
                lines = { '-- just a comment', 'local a = 1' },
                cursor = { 1, 4 },
                next_edit = {
                    auto_trigger = true,
                    debounce = 0,
                    smart_abstain = { enable = true, skip_comment_only = true },
                },
            }, function(ctx)
                local calls = 0
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function(_, _, complete)
                    calls = calls + 1
                    complete(vim.json.encode { none = true })
                    return function() end
                end

                local ok, err = pcall(function()
                    vim.api.nvim_exec_autocmds('TextChanged', { buffer = ctx.bufnr })
                    vim.wait(30, function()
                        return false
                    end)
                    helpers.expect_equal(calls, 0, 'should abstain on comment-only line')
                    helpers.expect_equal(ctx.next_edit.status().reason, 'abstained')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: smart_abstain respects buffer commentstring so #let in Typst is not treated as comment',
        run = function()
            with_workspace({
                lines = { '#let contact(name) = name', '// real comment' },
                cursor = { 1, 5 },
                next_edit = {
                    auto_trigger = true,
                    debounce = 0,
                    smart_abstain = { enable = true, skip_comment_only = true },
                },
            }, function(ctx)
                vim.bo[ctx.bufnr].commentstring = '// %s'
                local calls = 0
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function(_, _, complete)
                    calls = calls + 1
                    complete(vim.json.encode { none = true })
                    return function() end
                end

                local ok, err = pcall(function()
                    -- Line 1 starts with `#let`, not `//` -> must NOT abstain.
                    vim.api.nvim_exec_autocmds('TextChanged', { buffer = ctx.bufnr })
                    helpers.wait_until(function()
                        return calls >= 1
                    end, 500, '#let in Typst should trigger prediction')

                    -- Line 2 starts with `//` -> MUST abstain.
                    vim.api.nvim_win_set_cursor(0, { 2, 3 })
                    vim.api.nvim_exec_autocmds('TextChanged', { buffer = ctx.bufnr })
                    vim.wait(30, function()
                        return false
                    end)
                    helpers.expect_equal(calls, 1, '// comment line should abstain')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: duet preview does not steal <C-y> when next_edit keymap is configured',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
                next_edit = {
                    keymap = { accept_or_jump = '<A-a>', dismiss = '<A-x>' },
                },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 2' } },
                    },
                    snap,
                    opts
                ))
                helpers.expect_truthy(ctx.duet.present(snap, pred))
                local buf_cy = vim.fn.maparg('<C-y>', 'i', false, true)
                helpers.expect_falsy(buf_cy.buffer == 1, 'duet preview must not bind buffer-local <C-y>')
            end)
        end,
    },
    {
        name = 'next-edit ux: tolerant_stale survives TextChangedI while prediction is in flight',
        run = function()
            local lines = {}
            for i = 1, 20 do
                lines[i] = ('local v_%d = %d'):format(i, i)
            end
            with_workspace({
                lines = lines,
                cursor = { 1, 0 },
                next_edit = {
                    auto_trigger = true,
                    debounce = 200,
                    tolerant_stale = true,
                },
            }, function(ctx)
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                local pending_complete
                req.start = function(_, _, complete)
                    pending_complete = complete
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return pending_complete ~= nil
                    end, 500, 'request should be in flight')

                    -- Simulate user typing on line 1 while auto_trigger schedules a debounced re-predict.
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, 1, false, { 'local v_1 = 42' })
                    vim.api.nvim_exec_autocmds('TextChangedI', { buffer = ctx.bufnr })

                    pending_complete(vim.json.encode {
                        edits = { { op = 'replace', old = 'local v_15 = 15', new = 'local v_15 = 888' } },
                    })
                    helpers.expect_truthy(
                        ctx.duet.action.is_visible(),
                        'in-flight prediction must survive TextChangedI'
                    )
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: large >40KB files succeed with context_window and local anchor disambiguation',
        run = function()
            local lines = {}
            for i = 1, 1500 do
                lines[i] = ('local duplicate_block_value = 1 -- padding_comment_%04d_xxxxxxxxxxxx'):format(i)
            end
            lines[100] = 'local duplicate_target = 1'
            lines[1200] = 'local duplicate_target = 1'
            with_workspace({
                lines = lines,
                cursor = { 1200, 0 },
                next_edit = {
                    context_window = {
                        enable = true,
                        lines_before = 30,
                        lines_after = 30,
                        min_file_lines = 160,
                    },
                },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                helpers.expect_truthy(#table.concat(snap.lines, '\n') > 40000, 'buffer must exceed old 40KB cap')

                local pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = {
                            { op = 'replace', old = 'local duplicate_target = 1', new = 'local duplicate_target = 2' },
                        },
                    },
                    snap,
                    opts
                ))
                helpers.expect_equal(pred.first_row, 1200)
                helpers.expect_equal(pred.lines[1200], 'local duplicate_target = 2')
                helpers.expect_equal(pred.lines[100], 'local duplicate_target = 1')
            end)
        end,
    },
    {
        name = 'next-edit ux: cli_runner builds preset commands and request.start routes transport=cli',
        run = function()
            local cli_runner = require 'bilayer.cli_runner'
            helpers.expect_equal(
                cli_runner.build_command { preset = 'gemini', model = 'gemini-2.5-pro' },
                { 'gemini', '-p', '', '--approval-mode', 'plan', '-m', 'gemini-2.5-pro' }
            )
            helpers.expect_equal(cli_runner.build_command { preset = 'opencode' }, { 'opencode', 'run' })
            helpers.expect_equal(
                cli_runner.build_command { preset = 'codex' },
                { 'codex', 'exec', '--skip-git-repo-check', '-' }
            )
            helpers.expect_equal(cli_runner.strip_code_fence '```json\n{"none":true}\n```', '{"none":true}')

            local orig_run = cli_runner.run
            local seen_prompt, seen_opts
            cli_runner.run = function(prompt, opts, cb)
                seen_prompt, seen_opts = prompt, opts
                cb('```json\n{"none":true}\n```', nil)
                return function() end
            end

            local got_text, got_meta
            local ok, err = pcall(function()
                local request = require 'bilayer.next_edit.request'
                request.start({
                    messages = {
                        { role = 'system', content = 'SYS' },
                        { role = 'user', content = 'USR' },
                    },
                }, {
                    timeout_ms = 5000,
                    provider = { transport = 'cli', preset = 'opencode', model = 'o4-mini' },
                }, function(text, _, meta)
                    got_text, got_meta = text, meta
                end)
            end)
            cli_runner.run = orig_run
            if not ok then
                error(err)
            end
            helpers.expect_equal(seen_prompt, 'SYS\n\nUSR')
            helpers.expect_equal(seen_opts.preset, 'opencode')
            helpers.expect_equal(got_text, '{"none":true}')
            helpers.expect_equal(got_meta.transport, 'cli')
        end,
    },
    {
        name = 'next-edit ux: lsp_refs collects textDocument/definition alongside references',
        run = function()
            with_workspace({
                lines = { 'local res = helper()' },
                cursor = { 1, 13 },
            }, function(ctx)
                local def_file = ctx.root .. '/def.lua'
                vim.fn.writefile({ 'local function helper()', '    return 42', 'end' }, def_file)

                local lsp_refs = require 'bilayer.next_edit.lsp_refs'
                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))

                local orig_get_clients = vim.lsp.get_clients
                ---@diagnostic disable-next-line: duplicate-set-field
                vim.lsp.get_clients = function(filter)
                    if filter and filter.method == 'textDocument/definition' then
                        return {
                            {
                                offset_encoding = 'utf-16',
                                request = function(_, method, _, handler)
                                    helpers.expect_equal(method, 'textDocument/definition')
                                    handler(nil, {
                                        uri = vim.uri_from_fname(def_file),
                                        range = {
                                            start = { line = 0, character = 15 },
                                            ['end'] = { line = 0, character = 21 },
                                        },
                                    })
                                    return true, 1
                                end,
                                cancel_request = function() end,
                            },
                        }
                    end
                    return {}
                end

                local ok, err = pcall(function()
                    local items_res
                    lsp_refs.collect(snap, opts, function(items)
                        items_res = items
                    end)
                    helpers.expect_truthy(items_res and #items_res == 1, 'expected 1 definition evidence item')
                    helpers.expect_equal(items_res[1].path, def_file)
                    helpers.expect_equal(items_res[1].reason, 'lsp_definition')
                end)
                ---@diagnostic disable-next-line: duplicate-set-field
                vim.lsp.get_clients = orig_get_clients
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: duet repair context preserves multi-line diagnostics and relatedInformation',
        run = function()
            with_workspace({
                lines = { 'local x = contact("a")' },
                cursor = { 1, 10 },
            }, function(ctx)
                local context = require 'bilayer.duet.context'
                local built = context.build(ctx.bufnr, {
                    diagnostic = {
                        lnum = 0,
                        end_lnum = 0,
                        col = 10,
                        message = 'missing arguments\nnote: expected 3 args (name, email, phone)',
                        user_data = {
                            lsp = {
                                relatedInformation = {
                                    {
                                        location = {
                                            uri = vim.uri_from_fname(ctx.root .. '/models.typ'),
                                            range = { start = { line = 4, character = 0 } },
                                        },
                                        message = 'contact defined here',
                                    },
                                },
                            },
                        },
                    },
                })
                helpers.expect_truthy(built.diagnostics:find('note: expected 3 args', 1, true))
                helpers.expect_truthy(built.diagnostics:find('note (models.typ:5): contact defined here', 1, true))
            end)
        end,
    },
}
