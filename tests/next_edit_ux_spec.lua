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
    }, opts.root_config or {}, opts.config or {}))

    local bufnr = helpers.create_buffer(opts.lines or { 'local a = 1', 'local b = 2' }, opts.cursor or { 1, 0 })
    vim.bo[bufnr].buftype = ''
    vim.api.nvim_buf_set_name(bufnr, root .. '/main.lua')

    local next_edit = helpers.reload 'bilayer.next_edit'
    local interweave = helpers.reload 'bilayer.interweave'
    local interweave_preview = require 'bilayer.interweave.preview'
    local cross_file_box = require 'bilayer.next_edit.cross_file_box'
    next_edit.setup()

    local ok, err = xpcall(function()
        run {
            root = root,
            bufnr = bufnr,
            next_edit = next_edit,
            interweave = interweave,
            interweave_preview = interweave_preview,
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

                helpers.expect_truthy(ctx.interweave.present(snap, pred))
                local marks =
                    vim.api.nvim_buf_get_extmarks(ctx.bufnr, ctx.interweave_preview.ns_id, 0, -1, { details = true })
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
                        return ctx.interweave.action.is_visible()
                    end, 1000, 'same-file prediction should become visible')

                    local marks = vim.api.nvim_buf_get_extmarks(
                        ctx.bufnr,
                        ctx.interweave_preview.ns_id,
                        0,
                        -1,
                        { details = true }
                    )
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
                    helpers.expect_truthy(ctx.interweave.action.is_visible())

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
                    interweave = { preview = { keymap = { apply = false, dismiss = false } } },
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
                helpers.expect_truthy(ctx.interweave.present(snap, pred))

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
                        ctx.interweave.action.is_visible(),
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
                        return ctx.interweave.action.is_visible()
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
                        return ctx.interweave.action.is_visible()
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
                    helpers.expect_falsy(ctx.interweave.action.is_visible())

                    -- Re-predict with fresh queue and test skip from 1 -> 2 -> apply 2.
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, -1, false, { 'local a = 1', 'local b = 2' })
                    ctx.next_edit.action.enable()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.interweave.action.is_visible()
                    end, 500, 'fresh queue should become visible')
                    ctx.next_edit.action.dismiss()
                    helpers.expect_truthy(ctx.interweave.action.is_visible(), 'dismiss on 1/2 should advance to 2/2')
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
                helpers.expect_truthy(ctx.interweave.present(snap, same_pred))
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

                helpers.expect_truthy(ctx.interweave.present(snap, pred))
                local marks =
                    vim.api.nvim_buf_get_extmarks(ctx.bufnr, ctx.interweave_preview.ns_id, 0, -1, { details = true })
                local found_del, found_ins = false, false
                for _, m in ipairs(marks) do
                    local d = m[4]
                    if d and d.hl_group == 'BilayerInterweaveDelete' then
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

                    helpers.expect_truthy(
                        ctx.interweave.action.is_visible(),
                        'tolerant_stale should still present line 15'
                    )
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
        name = 'next-edit ux: interweave preview does not steal <C-y> when next_edit keymap is configured',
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
                helpers.expect_truthy(ctx.interweave.present(snap, pred))
                local buf_cy = vim.fn.maparg('<C-y>', 'i', false, true)
                helpers.expect_falsy(buf_cy.buffer == 1, 'interweave preview must not bind buffer-local <C-y>')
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
                        ctx.interweave.action.is_visible(),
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
        name = 'next-edit ux: interweave repair context preserves multi-line diagnostics and relatedInformation',
        run = function()
            with_workspace({
                lines = { 'local x = contact("a")' },
                cursor = { 1, 10 },
            }, function(ctx)
                local context = require 'bilayer.interweave.context'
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
    {
        name = 'next-edit ux: snappy InsertLeave triggers fast even when cursor lands on an empty line',
        run = function()
            with_workspace({
                lines = { 'local a = 1', '' },
                cursor = { 2, 0 },
                next_edit = {
                    auto_trigger = true,
                    debounce = 800,
                    triggers = {
                        on_edit = false,
                        on_insert_leave = true,
                        insert_leave_delay_ms = 10,
                    },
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
                    vim.api.nvim_exec_autocmds('InsertEnter', { buffer = ctx.bufnr })
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, 1, false, { 'local a = 2' })
                    vim.api.nvim_exec_autocmds('InsertLeave', { buffer = ctx.bufnr })
                    helpers.wait_until(function()
                        return calls >= 1
                    end, 250, 'InsertLeave should trigger fast even on empty line')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: proactive_v1 prompt includes buffer diagnostics in request.build',
        run = function()
            with_workspace({
                lines = { 'local x = unknown_fn()' },
                cursor = { 1, 10 },
                next_edit = {
                    prompt_variant = 'proactive_v1',
                    triggers = { include_diagnostics = true },
                },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local request = require 'bilayer.next_edit.request'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                snap.diagnostics = {
                    { line = 1, severity = 'error', message = 'Undefined global unknown_fn' },
                }
                local body = request.build(snap, {}, {}, opts)
                helpers.expect_truthy(body.messages[1].content:find('Diagnostics are present', 1, true))
                local payload = vim.json.decode(body.messages[2].content)
                helpers.expect_equal(payload.diagnostics[1].message, 'Undefined global unknown_fn')
            end)
        end,
    },
    {
        name = 'next-edit ux: multi-hunk queue shows queued signs, supports next/prev hunk, and apply_all',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2', 'local c = 3' },
                cursor = { 1, 0 },
            }, function(ctx)
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function(_, _, complete)
                    complete(vim.json.encode {
                        edits = {
                            { op = 'replace', old = 'local a = 1', new = 'local a = 10' },
                            { op = 'replace', old = 'local b = 2', new = 'local b = 20' },
                            { op = 'replace', old = 'local c = 3', new = 'local c = 30' },
                        },
                    })
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.interweave.action.is_visible()
                    end, 500, '3-hunk queue should become visible')

                    -- Queued rows 2 and 3 should have queued sign `✧` while row 1 has primary `✦`.
                    local marks = vim.api.nvim_buf_get_extmarks(
                        ctx.bufnr,
                        ctx.interweave_preview.ns_id,
                        0,
                        -1,
                        { details = true }
                    )
                    local queued_count = 0
                    for _, m in ipairs(marks) do
                        if m[4] and m[4].sign_text and m[4].sign_text:find('✧', 1, true) then
                            queued_count = queued_count + 1
                        end
                    end
                    helpers.expect_equal(queued_count, 2, 'expected 2 queued gutter signs for hunks 2 and 3')

                    helpers.expect_equal(ctx.next_edit.lualine_state().label, 'NE L1 1/3')
                    helpers.expect_truthy(ctx.next_edit.action.next_hunk())
                    helpers.expect_equal(ctx.next_edit.lualine_state().label, 'NE L2 2/3')
                    helpers.expect_truthy(ctx.next_edit.action.prev_hunk())
                    helpers.expect_equal(ctx.next_edit.lualine_state().label, 'NE L1 1/3')

                    -- apply_all applies all 3 remaining hunks atomically.
                    helpers.expect_truthy(ctx.next_edit.action.apply_all())
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false), {
                        'local a = 10',
                        'local b = 20',
                        'local c = 30',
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
        name = 'next-edit ux: lualine multi-cell animation presets keep constant width across frames',
        run = function()
            local Lualine = require 'bilayer.lualine'
            local stats = require 'bilayer.stats'
            stats.reset()
            for _, preset in ipairs { 'knight', 'pulse', 'equalizer', 'shimmer', 'comet' } do
                local comp = Lualine:new {
                    show = { 'status' },
                    animation = { style = preset, stream_style = 'equalizer', next_edit_style = 'shimmer' },
                }
                local widths = {}
                for i = 0, 11 do
                    comp.spinner_index = i
                    local frame = comp:format_segment('status', 'fetching', 0)
                    widths[vim.fn.strdisplaywidth(frame)] = true
                end
                helpers.expect_equal(vim.tbl_count(widths), 1, preset .. ' must have constant display width')
            end

            local eq = Lualine:new {
                show = { 'status' },
                animation = { style = 'knight', stream_style = 'equalizer' },
            }
            eq.spinner_index = 0
            helpers.expect_equal(eq:format_segment('status', 'streaming', 0), '▁▃▆')
            eq.spinner_index = 1
            helpers.expect_equal(eq:format_segment('status', 'streaming', 0), '▂▅▇')
        end,
    },
    {
        name = 'next-edit ux: live HUD exposes scan/think/FIX phases and delayed inline activity hint',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
                next_edit = {
                    ui = {
                        inline_activity = { enable = true, delay_ms = 20 },
                    },
                },
            }, function(ctx)
                local Lualine = require 'bilayer.lualine'
                local comp = Lualine:new {
                    show = { 'status', 'next_edit' },
                    animation = { style = 'knight', next_edit_style = 'shimmer' },
                }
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
                    end, 500, 'request should enter think phase')

                    helpers.expect_equal(ctx.next_edit.lualine_state().label, 'NE think')
                    comp.spinner_index = 0
                    helpers.expect_equal(comp:format_segment('next_edit', 'idle', 0), '✦✧· NE think')

                    -- Inline activity hint should appear after 20ms while request is in flight.
                    local activity_ns = vim.api.nvim_get_namespaces()['bilayer.next_edit.activity']
                    helpers.expect_truthy(activity_ns)
                    helpers.wait_until(function()
                        return #vim.api.nvim_buf_get_extmarks(ctx.bufnr, activity_ns, 0, -1, {}) > 0
                    end, 300, 'delayed inline activity hint should render')

                    -- Settling clears the inline activity hint and updates metrics.
                    pending_complete(vim.json.encode {
                        edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 2' } },
                    })
                    helpers.expect_equal(#vim.api.nvim_buf_get_extmarks(ctx.bufnr, activity_ns, 0, -1, {}), 0)
                    local m = ctx.next_edit.metrics()
                    helpers.expect_equal(m.shown, 1)
                    helpers.expect_truthy(m.avg_latency_ms ~= nil)
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: online metrics track accept_rate, survival_rate, and undo',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
            }, function(ctx)
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function(_, _, complete)
                    complete(vim.json.encode {
                        edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 99' } },
                    })
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.interweave.action.is_visible()
                    end, 500, 'prediction should appear')
                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    local m1 = ctx.next_edit.metrics()
                    helpers.expect_equal(m1.accepted, 1)
                    helpers.expect_equal(m1.survival_rate, 1)

                    -- Simulate user undoing the applied hunk back to `local a = 1`.
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 0, 1, false, { 'local a = 1' })
                    vim.api.nvim_exec_autocmds('TextChanged', { buffer = ctx.bufnr })
                    local m2 = ctx.next_edit.metrics()
                    helpers.expect_equal(m2.undone, 1)
                    helpers.expect_equal(m2.survival_rate, 0)
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: 0ms fast_path propagates consistent identifier renames with zero API calls',
        run = function()
            with_workspace({
                lines = {
                    'local function run(user_id)',
                    '    log(user_id)',
                    '    return user_id',
                    'end',
                },
                cursor = { 1, 20 },
                next_edit = {
                    fast_path = { enable = true, rename_propagation = true, min_ident_len = 3 },
                },
            }, function(ctx)
                local history = require 'bilayer.history'
                history.attach(ctx.bufnr)
                vim.api.nvim_buf_set_lines(ctx.bufnr, 0, 1, false, { 'local function run(account_id)' })
                history.flush(ctx.bufnr)

                local calls = 0
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start
                req.start = function()
                    calls = calls + 1
                    return function() end
                end

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.expect_equal(calls, 0, 'fast_path must not invoke LLM API')
                    helpers.expect_truthy(ctx.interweave.action.is_visible())
                    helpers.expect_equal(ctx.next_edit.metrics().fast_path_hits, 1)
                    helpers.expect_equal(ctx.next_edit.status().reason, 'fast_path')

                    helpers.expect_truthy(ctx.next_edit.action.apply_all())
                    helpers.expect_equal(vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false), {
                        'local function run(account_id)',
                        '    log(account_id)',
                        '    return account_id',
                        'end',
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
        name = 'next-edit ux: multi-file targets queues cross-file box right after same-file apply',
        run = function()
            with_workspace({
                lines = { 'local function greet(name, role)', '    return name', 'end' },
                cursor = { 2, 4 },
            }, function(ctx)
                local other = ctx.root .. '/caller.lua'
                vim.fn.writefile({ 'local r = greet("a")' }, other)

                local req = require 'bilayer.next_edit.request'
                local retrieval = require 'bilayer.next_edit.retrieval'
                local orig_start = req.start
                local orig_collect = retrieval.collect
                local orig_current = retrieval.current
                retrieval.collect = function(_, _, _, cb)
                    cb { { path = 'caller.lua', text = 'local r = greet("a")' } }
                end
                retrieval.current = function()
                    return true
                end
                req.start = function(_, _, complete)
                    complete(vim.json.encode {
                        targets = {
                            {
                                path = 'main.lua',
                                edits = {
                                    { op = 'replace', old = '    return name', new = '    return name .. role' },
                                },
                            },
                            {
                                path = 'caller.lua',
                                edits = {
                                    {
                                        op = 'replace',
                                        old = 'local r = greet("a")',
                                        new = 'local r = greet("a", "b")',
                                    },
                                },
                            },
                        },
                    })
                    return function() end
                end
                require('bilayer').config.next_edit.retrieval.enable = true

                local ok, err = pcall(function()
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.interweave.action.is_visible()
                    end, 500, 'same-file target should appear first')

                    helpers.expect_truthy(ctx.next_edit.action.accept_or_jump())
                    helpers.expect_equal(
                        vim.api.nvim_buf_get_lines(ctx.bufnr, 1, 2, false)[1],
                        '    return name .. role'
                    )
                    helpers.expect_truthy(ctx.cross_file_box.is_open(), 'cross-file target should pop up immediately')
                    helpers.expect_equal(ctx.cross_file_box.current().rel_path, 'caller.lua')
                end)
                req.start = orig_start
                retrieval.collect = orig_collect
                retrieval.current = orig_current
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: shared <C-y>/<C-t> stays owned by virtualtext in insert mode and falls through to next_edit',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
                config = {
                    virtualtext = {
                        keymap = {
                            accept = '<C-y>',
                            dismiss = '<C-t>',
                        },
                    },
                    next_edit = {
                        keymap = {
                            accept_or_jump = '<C-y>',
                            dismiss = '<C-t>',
                            share_virtualtext_accept = true,
                            share_virtualtext_dismiss = true,
                        },
                    },
                },
            }, function(ctx)
                local i_maps = vim.api.nvim_get_keymap 'i'
                local i_by_lhs = {}
                for _, m in ipairs(i_maps) do
                    i_by_lhs[m.lhs] = m
                end
                helpers.expect_truthy(i_by_lhs['<C-Y>'] or i_by_lhs['<C-y>'])
                local accept_map = i_by_lhs['<C-Y>'] or i_by_lhs['<C-y>']
                local dismiss_map = i_by_lhs['<C-T>'] or i_by_lhs['<C-t>']
                helpers.expect_equal(accept_map.desc, '[bilayer.virtualtext] accept suggestion')
                helpers.expect_equal(dismiss_map.desc, '[bilayer.virtualtext] dismiss suggestion')

                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 99' } },
                    },
                    snap,
                    opts
                ))
                helpers.expect_truthy(ctx.interweave.present(snap, pred))
                helpers.expect_truthy(ctx.next_edit.action.is_visible())

                -- Calling the <C-t> expression handler while FIM is hidden should dismiss next_edit.
                dismiss_map.callback()
                vim.wait(30, function()
                    return not ctx.next_edit.action.is_visible()
                end)
                helpers.expect_equal(ctx.next_edit.action.is_visible(), false)
            end)
        end,
    },
    {
        name = 'next-edit ux: <C-n>/<C-p> next_hunk/prev_hunk bind normal mode only and require multi-hunk queue',
        run = function()
            with_workspace({
                lines = { 'local a = 1', 'local b = 2' },
                cursor = { 1, 0 },
                config = {
                    next_edit = {
                        keymap = {
                            next_hunk = '<C-n>',
                            prev_hunk = '<C-p>',
                            apply_all = '<C-g>',
                        },
                    },
                },
            }, function(ctx)
                local n_maps = {}
                for _, m in ipairs(vim.api.nvim_get_keymap 'n') do
                    n_maps[m.lhs] = m
                end
                local i_maps = {}
                for _, m in ipairs(vim.api.nvim_get_keymap 'i') do
                    i_maps[m.lhs] = m
                end

                helpers.expect_truthy(n_maps['<C-N>'] or n_maps['<C-n>'])
                helpers.expect_truthy(n_maps['<C-P>'] or n_maps['<C-p>'])
                helpers.expect_truthy(n_maps['<C-G>'] or n_maps['<C-g>'])
                helpers.expect_equal(i_maps['<C-N>'] or i_maps['<C-n>'], nil)
                helpers.expect_equal(i_maps['<C-P>'] or i_maps['<C-p>'], nil)
                helpers.expect_equal(i_maps['<C-G>'] or i_maps['<C-g>'], nil)

                -- With only 1 hunk visible, normal <C-n> returns native fallback termcode instead of ''.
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
                helpers.expect_truthy(ctx.interweave.present(snap, pred))
                local next_map = n_maps['<C-N>'] or n_maps['<C-n>']
                local out = next_map.callback()
                helpers.expect_equal(out, vim.api.nvim_replace_termcodes('<C-n>', true, true, true))
                ctx.next_edit.action.dismiss()
            end)
        end,
    },
    {
        name = 'next-edit ux: predict binds both normal and insert for <C-.>, normal only for <leader>np',
        run = function()
            with_workspace({
                lines = { 'local a = 1' },
                config = {
                    next_edit = {
                        keymap = {
                            predict = '<C-.>',
                        },
                    },
                },
            }, function()
                local n_maps = {}
                for _, m in ipairs(vim.api.nvim_get_keymap 'n') do
                    n_maps[m.lhs] = m
                end
                local i_maps = {}
                for _, m in ipairs(vim.api.nvim_get_keymap 'i') do
                    i_maps[m.lhs] = m
                end
                helpers.expect_truthy(n_maps['<C-.>'])
                helpers.expect_truthy(i_maps['<C-.>'])
            end)
        end,
    },
    {
        name = 'next-edit ux: virtualtext toggle_focus switches <C-n>/<C-p> and resets on second toggle or InsertLeave',
        run = function()
            with_workspace({
                lines = { 'local a = 1' },
                config = {
                    virtualtext = {
                        keymap = {
                            toggle_focus = '<C-;>',
                        },
                    },
                },
            }, function(ctx)
                local vt = require 'bilayer.virtualtext'
                local function buf_i_map(lhs)
                    for _, m in ipairs(vim.api.nvim_buf_get_keymap(ctx.bufnr, 'i')) do
                        if m.lhs:lower() == lhs:lower() then
                            return m
                        end
                    end
                    return nil
                end

                helpers.expect_equal(vt.action.is_fim_focused(), false)
                helpers.expect_equal(buf_i_map '<C-n>', nil)

                vt.action.toggle_focus()
                helpers.expect_equal(vt.action.is_fim_focused(), true)
                helpers.expect_truthy(buf_i_map '<C-n>')
                helpers.expect_truthy(buf_i_map '<C-p>')

                vt.action.toggle_focus()
                helpers.expect_equal(vt.action.is_fim_focused(), false)
                helpers.expect_equal(buf_i_map '<C-n>', nil)

                vt.action.toggle_focus()
                helpers.expect_equal(vt.action.is_fim_focused(), true)
                vt.autocmd.on_insert_leave()
                helpers.expect_equal(vt.action.is_fim_focused(), false)
                helpers.expect_equal(buf_i_map '<C-n>', nil)
            end)
        end,
    },
    {
        name = 'next-edit ux: interweave preview never echoes unchanged cursor line or identical lines in Next Edit mode',
        run = function()
            with_workspace({
                lines = { 'local a = 1', '    ', 'local b = 2' },
                cursor = { 2, 0 },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local preview = require 'bilayer.interweave.preview'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                local pred = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'replace', old = 'local b = 2', new = 'local b = 3' } },
                    },
                    snap,
                    opts
                ))
                helpers.expect_truthy(ctx.interweave.present(snap, pred))
                local marks = vim.api.nvim_buf_get_extmarks(ctx.bufnr, preview.ns_id, 0, -1, { details = true })
                for _, mark in ipairs(marks) do
                    -- Row 1 (0-based) is the unchanged blank cursor line; it must have no extmarks.
                    helpers.expect_truthy(
                        mark[2] ~= 1,
                        'unchanged cursor line must not receive extmarks in Next Edit mode'
                    )
                end
                ctx.next_edit.action.dismiss()
            end)
        end,
    },
    {
        name = 'next-edit ux: protocol.sanitize_prediction rejects blank/whitespace-only edits and heals blank-line drift',
        run = function()
            with_workspace({
                lines = { 'local a = 1', '    ', 'local b = 2' },
                cursor = { 1, 0 },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local opts = require('bilayer').config.next_edit
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))

                local blank_replace = assert(
                    protocol.parse(
                        vim.json.encode { edits = { { op = 'replace', old = '    ', new = '' } } },
                        snap,
                        opts
                    )
                )
                local res1, err1 = protocol.sanitize_prediction(blank_replace)
                helpers.expect_equal(res1, nil)
                helpers.expect_equal(err1, 'trivial_edit')

                local newline_only = assert(protocol.parse(
                    vim.json.encode {
                        edits = { { op = 'insert', anchor = 'local a = 1', position = 'after', text = '\n  ' } },
                    },
                    snap,
                    opts
                ))
                local res2, err2 = protocol.sanitize_prediction(newline_only)
                helpers.expect_equal(res2, nil)
                helpers.expect_equal(err2, 'trivial_edit')

                local trailing_ws = assert(
                    protocol.parse(
                        vim.json.encode { edits = { { op = 'replace', old = 'local a = 1', new = 'local a = 1   ' } } },
                        snap,
                        opts
                    )
                )
                local res3, err3 = protocol.sanitize_prediction(trailing_ws)
                helpers.expect_equal(res3, nil)
                helpers.expect_equal(err3, 'trivial_edit')

                local ws_shuffle = assert(
                    protocol.parse(
                        vim.json.encode { edits = { { op = 'replace', old = 'local a = 1', new = 'local   a  =  1' } } },
                        snap,
                        opts
                    )
                )
                local res4, err4 = protocol.sanitize_prediction(ws_shuffle)
                helpers.expect_equal(res4, nil)
                helpers.expect_equal(err4, 'trivial_edit')

                -- Real edit that accidentally strips trailing spaces on the blank line should be healed.
                local mixed = assert(protocol.parse(
                    vim.json.encode {
                        edits = {
                            {
                                op = 'replace',
                                old = 'local a = 1\n    \nlocal b = 2',
                                new = 'local a = 1\n\nlocal b = 99',
                            },
                        },
                    },
                    snap,
                    opts
                ))
                local healed = assert(protocol.sanitize_prediction(mixed))
                helpers.expect_equal(healed.lines[2], '    ')
                helpers.expect_equal(healed.lines[3], 'local b = 99')
            end)
        end,
    },
    {
        name = 'next-edit ux: runtime predict drops trivial predictions and strips trivial edits from queues',
        run = function()
            with_workspace({
                lines = { 'local a = 1', '    ', 'local b = 2' },
                cursor = { 1, 0 },
            }, function(ctx)
                local req = require 'bilayer.next_edit.request'
                local orig_start = req.start

                local ok, err = pcall(function()
                    req.start = function(_, _, complete)
                        complete(vim.json.encode {
                            edits = { { op = 'replace', old = '    ', new = '' } },
                        })
                        return function() end
                    end
                    ctx.next_edit.predict()
                    vim.wait(30, function()
                        return false
                    end)
                    helpers.expect_equal(ctx.next_edit.action.is_visible(), false)
                    helpers.expect_equal(ctx.next_edit.status().reason, 'trivial_edit')

                    req.start = function(_, _, complete)
                        complete(vim.json.encode {
                            edits = {
                                { op = 'replace', old = '    ', new = '' },
                                { op = 'replace', old = 'local b = 2', new = 'local b = 42' },
                            },
                        })
                        return function() end
                    end
                    ctx.next_edit.predict()
                    helpers.wait_until(function()
                        return ctx.next_edit.action.is_visible()
                    end, 500, 'real edit from mixed queue should appear')
                    helpers.expect_equal(ctx.next_edit.status().reason, 'preview')
                    ctx.next_edit.action.dismiss()
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: triggers.on_insert_edit = false skips TextChangedI and InsertLeave abstains on whitespace-only edits',
        run = function()
            with_workspace({
                lines = { 'local a = 1', '' },
                cursor = { 1, 0 },
                next_edit = {
                    auto_trigger = true,
                    debounce = 0,
                    triggers = {
                        on_edit = true,
                        on_insert_edit = false,
                        on_insert_leave = true,
                        insert_leave_delay_ms = 0,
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
                    vim.api.nvim_exec_autocmds('TextChangedI', { buffer = ctx.bufnr })
                    vim.wait(30, function()
                        return false
                    end)
                    helpers.expect_equal(calls, 0, 'TextChangedI must not trigger when on_insert_edit = false')

                    -- Whitespace-only edit between InsertEnter and InsertLeave must abstain.
                    vim.api.nvim_exec_autocmds('InsertEnter', { buffer = ctx.bufnr })
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 1, 2, false, { '    ' })
                    vim.api.nvim_exec_autocmds('InsertLeave', { buffer = ctx.bufnr })
                    vim.wait(30, function()
                        return false
                    end)
                    helpers.expect_equal(calls, 0, 'whitespace-only InsertLeave should abstain')

                    -- Real code edit between InsertEnter and InsertLeave must trigger.
                    vim.api.nvim_exec_autocmds('InsertEnter', { buffer = ctx.bufnr })
                    vim.api.nvim_buf_set_lines(ctx.bufnr, 1, 2, false, { 'local b = 2' })
                    vim.api.nvim_exec_autocmds('InsertLeave', { buffer = ctx.bufnr })
                    helpers.wait_until(function()
                        return calls >= 1
                    end, 500, 'real code edit on InsertLeave should trigger')
                end)
                req.start = orig_start
                if not ok then
                    error(err)
                end
            end)
        end,
    },
    {
        name = 'next-edit ux: hardened fast_path respects function scope, comments/strings, and existing symbols',
        run = function()
            with_workspace({
                lines = {
                    'local function first(user_id)',
                    '    local msg = "user_id" -- keep user_id comment',
                    '    return normalize(user_id)',
                    'end',
                    'local function second(user_id)',
                    '    return audit(user_id)',
                    'end',
                },
                cursor = { 1, 22 },
            }, function(ctx)
                local protocol = require 'bilayer.next_edit.protocol'
                local fast_path = require 'bilayer.next_edit.fast_path'
                local opts = require('bilayer').config.next_edit

                local before_lines = vim.api.nvim_buf_get_lines(ctx.bufnr, 0, -1, false)
                vim.api.nvim_buf_set_lines(ctx.bufnr, 0, 1, false, { 'local function first(account_id)' })
                local snap = assert(protocol.snapshot(ctx.bufnr, opts))
                local events = {
                    {
                        seq = 1,
                        path = snap.path,
                        representation = 'full',
                        before_lines = before_lines,
                        after_lines = snap.lines,
                    },
                }
                local pred = assert(fast_path.predict(snap, events, opts))
                helpers.expect_equal(pred.lines[2], '    local msg = "user_id" -- keep user_id comment')
                helpers.expect_equal(pred.lines[3], '    return normalize(account_id)')
                helpers.expect_equal(pred.lines[6], '    return audit(user_id)')

                -- Switching an argument to an already-existing symbol must not trigger fast_path.
                local swap_before = {
                    'local primary_url = "a"',
                    'local fallback_url = "b"',
                    'send(primary_url)',
                }
                local swap_after = {
                    'local primary_url = "a"',
                    'local fallback_url = "b"',
                    'send(fallback_url)',
                }
                vim.api.nvim_buf_set_lines(ctx.bufnr, 0, -1, false, swap_after)
                local snap2 = assert(protocol.snapshot(ctx.bufnr, opts))
                local events2 = {
                    {
                        seq = 2,
                        path = snap2.path,
                        representation = 'full',
                        before_lines = swap_before,
                        after_lines = swap_after,
                    },
                }
                helpers.expect_equal(fast_path.predict(snap2, events2, opts), nil)

                -- String literal edit must not trigger fast_path.
                local str_before = { 'local a = { border = "rounded" }', 'local b = { border = "rounded" }' }
                local str_after = { 'local a = { border = "none" }', 'local b = { border = "rounded" }' }
                vim.api.nvim_buf_set_lines(ctx.bufnr, 0, -1, false, str_after)
                local snap3 = assert(protocol.snapshot(ctx.bufnr, opts))
                local events3 = {
                    {
                        seq = 3,
                        path = snap3.path,
                        representation = 'full',
                        before_lines = str_before,
                        after_lines = str_after,
                    },
                }
                helpers.expect_equal(fast_path.predict(snap3, events3, opts), nil)
            end)
        end,
    },
}
