local helpers = require 'tests.helpers'

local function make_popup(buf_ft, lines, win_opts)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = buf_ft
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local opts = vim.tbl_extend('force', {
        relative = 'cursor',
        row = 1,
        col = 0,
        width = 24,
        height = #lines,
        style = 'minimal',
        border = 'rounded',
        focusable = false,
        noautocmd = true,
    }, win_opts or {})
    local win = vim.api.nvim_open_win(buf, false, opts)
    return win, buf
end

local function install_fake_blink(opts)
    opts = opts or {}
    local state = {
        menu_open = opts.menu_open == true,
        ghost_open = opts.ghost_open == true,
        hide_calls = 0,
        clear_preview_calls = 0,
    }
    local blink_ns = vim.api.nvim_create_namespace 'fake_blink_ghost_text'
    local ghost_mod = {
        ns = blink_ns,
        extmark_id = nil,
        extmark_buf = nil,
    }

    function ghost_mod.set_text(bufnr, row, col, text)
        ghost_mod.extmark_buf = bufnr
        ghost_mod.extmark_id = vim.api.nvim_buf_set_extmark(bufnr, blink_ns, row, col, {
            id = ghost_mod.extmark_id,
            virt_text = { { text, 'Comment' } },
            virt_text_pos = 'inline',
            priority = 4096,
        })
        state.ghost_open = true
    end

    function ghost_mod.clear_preview()
        state.clear_preview_calls = state.clear_preview_calls + 1
        if ghost_mod.extmark_buf and ghost_mod.extmark_id and vim.api.nvim_buf_is_valid(ghost_mod.extmark_buf) then
            pcall(vim.api.nvim_buf_del_extmark, ghost_mod.extmark_buf, blink_ns, ghost_mod.extmark_id)
        end
        ghost_mod.extmark_id = nil
        ghost_mod.extmark_buf = nil
        state.ghost_open = false
    end

    if opts.ghost_buf and opts.ghost_text then
        ghost_mod.set_text(opts.ghost_buf, opts.ghost_row or 0, opts.ghost_col or 0, opts.ghost_text)
    end

    package.loaded['blink.cmp.completion.windows.ghost_text'] = ghost_mod
    package.loaded['blink.cmp'] = {
        is_visible = function()
            return state.menu_open or state.ghost_open
        end,
        is_menu_visible = function()
            return state.menu_open
        end,
        is_ghost_text_visible = function()
            return state.ghost_open
        end,
        hide = function()
            state.hide_calls = state.hide_calls + 1
            state.menu_open = false
            ghost_mod.clear_preview()
        end,
    }
    return state, ghost_mod
end

local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        virtualtext = {
            auto_trigger_ft = {},
            show_on_completion_menu = true,
            accept_only_when_visible = true,
            keymap_fallback = false,
            keymap = {
                accept = '<C-y>',
                accept_word = '<C-u>',
                dismiss = '<C-t>',
            },
            accept_hint = { enable = false },
            candidates = { enable = false },
            fallback_preview = {
                style = 'float',
                trigger = 'auto',
                max_lines = 6,
                max_width = 72,
                border = 'rounded',
                blend = 0,
            },
            trigger = { debounce_ms = 0, skip_in_identifier = false },
        },
    }, overrides or {}))

    local backend = { callbacks = {} }
    package.loaded['bilayer.backends.fake'] = {
        complete = function(_, cb)
            backend.callbacks[#backend.callbacks + 1] = cb
        end,
    }

    local preview_float = helpers.reload 'bilayer.preview_float'
    local module = helpers.reload 'bilayer.virtualtext'
    ---@diagnostic disable-next-line: duplicate-set-field
    module.is_active = function()
        return true
    end
    vim.opt.virtualedit = 'all'
    module.setup()
    return module, preview_float, backend
end

local function teardown(module, preview_float, bufnr, extra_wins, extra_bufs)
    module.action.dismiss()
    preview_float.hide()
    for _, win in ipairs(extra_wins or {}) do
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
    end
    for _, buf in ipairs(extra_bufs or {}) do
        if vim.api.nvim_buf_is_valid(buf) then
            vim.api.nvim_buf_delete(buf, { force = true })
        end
    end
    package.loaded['blink.cmp'] = nil
    package.loaded['blink.cmp.completion.windows.ghost_text'] = nil
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
end

local function deliver(module, backend, text)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()
    helpers.wait_until(function()
        return #backend.callbacks >= 1
    end, 1000, 'backend was not called')
    backend.callbacks[#backend.callbacks] { text }
end

return {
    {
        name = 'blink ghost text + menu below opens Ghost Card above cursor and marks preview visible',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 32, 100
            local module, preview_float, backend = setup()
            local lines = {}
            for i = 1, 20 do
                lines[i] = 'local x_' .. i .. ' = ' .. i
            end
            local bufnr = helpers.create_buffer(lines, { 12, 12 })
            install_fake_blink { menu_open = true, ghost_open = true }
            local menu_win, menu_buf = make_popup('blink-cmp-menu', { 'item_a', 'item_b', 'item_c', 'item_d' }, {
                row = 1,
                col = 0,
                height = 4,
            })

            deliver(module, backend, 'foo(a, b)\nreturn foo')

            helpers.expect_truthy(preview_float.is_open(), 'Ghost Card should open above cursor')
            helpers.expect_truthy(module.action.is_visible())
            local inline_mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, {})
            helpers.expect_equal(
                inline_mark[1],
                nil,
                'inline extmark must be cleared while blink ghost_text owns inline'
            )

            local cfg = vim.api.nvim_win_get_config(assert(preview_float.winid()))
            helpers.expect_equal(cfg.anchor, 'SW')
            local card_lines = vim.api.nvim_buf_get_lines(assert(preview_float.bufnr()), 0, -1, false)
            helpers.expect_truthy(card_lines[1]:find('foo(a, b)', 1, true))
            helpers.expect_truthy(card_lines[2]:find('return foo', 1, true))

            teardown(module, preview_float, bufnr, { menu_win }, { menu_buf })
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'blink menu above cursor flips Ghost Card below cursor',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 32, 100
            local module, preview_float, backend = setup()
            local lines = {}
            for i = 1, 20 do
                lines[i] = 'local x_' .. i .. ' = ' .. i
            end
            local bufnr = helpers.create_buffer(lines, { 10, 8 })
            install_fake_blink { menu_open = true, ghost_open = true }
            local menu_win, menu_buf = make_popup('blink-cmp-menu', { 'a', 'b', 'c', 'd' }, {
                row = 0,
                col = 0,
                anchor = 'SW',
                height = 4,
            })

            deliver(module, backend, 'bar(1, 2)')

            helpers.expect_truthy(preview_float.is_open())
            local cfg = vim.api.nvim_win_get_config(assert(preview_float.winid()))
            helpers.expect_equal(cfg.anchor, 'NW')

            teardown(module, preview_float, bufnr, { menu_win }, { menu_buf })
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'Ghost Card supports none, padded, rounded, and bold border styles',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 32, 100
            local preview_float = helpers.reload 'bilayer.preview_float'
            local lines = {}
            for i = 1, 20 do
                lines[i] = 'line ' .. i
            end
            local bufnr = helpers.create_buffer(lines, { 12, 4 })

            helpers.expect_truthy(preview_float.show { text = 'hello', border = 'none' })
            local none_cfg = vim.api.nvim_win_get_config(assert(preview_float.winid()))
            helpers.expect_equal(none_cfg.border, 'none')
            local none_lines = vim.api.nvim_buf_get_lines(assert(preview_float.bufnr()), 0, -1, false)
            helpers.expect_truthy(none_lines[1]:find('✦ AI', 1, true))
            preview_float.hide()

            helpers.expect_truthy(preview_float.show { text = 'hello', border = 'padded' })
            local pad_cfg = vim.api.nvim_win_get_config(assert(preview_float.winid()))
            helpers.expect_equal(type(pad_cfg.border), 'table')
            local pad_lines = vim.api.nvim_buf_get_lines(assert(preview_float.bufnr()), 0, -1, false)
            helpers.expect_truthy(pad_lines[1]:find('✦ AI', 1, true))
            preview_float.hide()

            helpers.expect_truthy(preview_float.show { text = 'hello', border = 'rounded' })
            local rnd_cfg = vim.api.nvim_win_get_config(assert(preview_float.winid()))
            helpers.expect_equal(rnd_cfg.border[1], '╭')
            helpers.expect_truthy(rnd_cfg.title ~= nil)
            preview_float.hide()

            helpers.expect_truthy(preview_float.show { text = 'hello', border = 'bold' })
            local bold_cfg = vim.api.nvim_win_get_config(assert(preview_float.winid()))
            helpers.expect_equal(bold_cfg.border[1], '┏')
            preview_float.hide()

            helpers.delete_buffer(bufnr)
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'leading-newline suggestion with below-cursor menu opens Ghost Card with ↵ prefix',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 32, 100
            local module, preview_float, backend = setup()
            local lines = {}
            for i = 1, 20 do
                lines[i] = 'local x_' .. i .. ' = ' .. i
            end
            local bufnr = helpers.create_buffer(lines, { 12, 10 })
            install_fake_blink { menu_open = true, ghost_open = false }
            local menu_win, menu_buf = make_popup('blink-cmp-menu', { 'item_a', 'item_b' }, {
                row = 1,
                col = 0,
                height = 2,
            })

            deliver(module, backend, '\n// Path: foo.typ')

            helpers.expect_truthy(preview_float.is_open())
            local card_lines = vim.api.nvim_buf_get_lines(assert(preview_float.bufnr()), 0, -1, false)
            helpers.expect_truthy(card_lines[1]:find('↵ // Path: foo.typ', 1, true))

            teardown(module, preview_float, bufnr, { menu_win }, { menu_buf })
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'float degrades automatically to compact EOL pill when no vertical room is unobstructed',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            local saved_height = vim.api.nvim_win_get_height(0)
            vim.o.lines, vim.o.columns = 12, 100
            -- There is no UI in a headless run, so shrink the window by hand.
            vim.api.nvim_win_set_height(0, vim.o.lines - 2)
            local module, preview_float, backend = setup()
            -- Cursor on row 1 (room_above = 0) with a tall menu below leaving no room below either.
            local bufnr = helpers.create_buffer({ 'local res = client.' }, { 1, 19 })
            install_fake_blink { menu_open = true, ghost_open = true }
            local menu_win, menu_buf = make_popup('blink-cmp-menu', { 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h' }, {
                row = 1,
                col = 0,
                height = 8,
            })

            deliver(module, backend, 'get_user(id)')

            helpers.expect_falsy(preview_float.is_open())
            helpers.expect_truthy(module.action.is_visible(), 'EOL fallback pill should still be visible')
            local suffix_mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 2, { details = true })
            helpers.expect_equal(suffix_mark[3].virt_text_pos, 'eol')
            helpers.expect_truthy(suffix_mark[3].virt_text[2][1]:find('get_user(id)', 1, true))

            teardown(module, preview_float, bufnr, { menu_win }, { menu_buf })
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
            vim.api.nvim_win_set_height(0, saved_height)
        end,
    },
    {
        name = 'style = eol renders compact EOL pill without opening a floating window',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 30, 100
            local module, preview_float, backend = setup {
                virtualtext = {
                    fallback_preview = { style = 'eol' },
                },
            }
            local bufnr = helpers.create_buffer({ 'local x = ' }, { 1, 10 })
            install_fake_blink { menu_open = true, ghost_open = true }

            deliver(module, backend, 'compute_total(items)')

            helpers.expect_falsy(preview_float.is_open())
            helpers.expect_truthy(module.action.is_visible())
            local suffix_mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 2, { details = true })
            helpers.expect_equal(suffix_mark[3].virt_text_pos, 'eol')
            helpers.expect_truthy(suffix_mark[3].virt_text[2][1]:find('compute_total(items)', 1, true))

            teardown(module, preview_float, bufnr)
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'style = none and show_on_completion_menu = false block blind accept and accept_word',
        run = function()
            local module, preview_float, backend = setup {
                virtualtext = {
                    fallback_preview = { style = 'none' },
                },
            }
            local bufnr = helpers.create_buffer({ 'local x = ' }, { 1, 10 })
            install_fake_blink { menu_open = true, ghost_open = true }

            deliver(module, backend, 'secret_hidden_text')
            helpers.expect_falsy(preview_float.is_open())
            helpers.expect_falsy(module.action.is_visible())

            module.action.accept_word()
            module.action.accept()
            vim.wait(40, function()
                return false
            end)
            helpers.expect_equal(vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1], 'local x = ')

            teardown(module, preview_float, bufnr)
        end,
    },
    {
        name = 'accept_word from Ghost Card closes blink, inserts first word, and transitions remainder inline',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 32, 100
            local module, preview_float, backend = setup()
            local lines = {}
            for i = 1, 20 do
                lines[i] = 'local x_' .. i .. ' = ' .. i
            end
            lines[12] = 'local res = '
            local bufnr = helpers.create_buffer(lines, { 12, 12 })
            local blink_state = install_fake_blink { menu_open = true, ghost_open = true }
            local menu_win, menu_buf = make_popup('blink-cmp-menu', { 'alpha', 'beta' }, {
                row = 1,
                col = 0,
                height = 2,
            })

            deliver(module, backend, 'hello world')
            helpers.expect_truthy(preview_float.is_open())

            module.action.accept_word()
            helpers.wait_until(function()
                return vim.api.nvim_buf_get_lines(bufnr, 11, 12, false)[1] == 'local res = hello'
            end, 500, 'accept_word should insert first word from Ghost Card')

            helpers.expect_equal(blink_state.hide_calls, 1)
            helpers.expect_falsy(preview_float.is_open(), 'Ghost Card should close once blink hides')
            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_equal(mark[3].virt_text[1][1], ' world', 'remaining suggestion should appear inline')

            teardown(module, preview_float, bufnr, { menu_win }, { menu_buf })
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'keymap_fallback=false returns empty string while keymap_fallback=true passes native key through',
        run = function()
            local module, preview_float, _ = setup {
                virtualtext = {
                    keymap_fallback = false,
                },
            }
            local bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 11 })
            local map = vim.fn.maparg('<C-u>', 'i', false, true)
            helpers.expect_equal(type(map.callback), 'function')
            helpers.expect_equal(map.expr, 1)
            helpers.expect_equal(map.callback(), '')

            teardown(module, preview_float, bufnr)

            module, preview_float, _ = setup {
                virtualtext = {
                    keymap_fallback = true,
                },
            }
            bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 11 })
            map = vim.fn.maparg('<C-u>', 'i', false, true)
            helpers.expect_equal(map.callback(), vim.api.nvim_replace_termcodes('<C-u>', true, true, true))

            teardown(module, preview_float, bufnr)
        end,
    },
    {
        name = 'after_blink continues matching blink ghost prefix in strict left-to-right screen order',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 20, 80
            local module, preview_float, backend = setup {
                virtualtext = {
                    fallback_preview = { style = 'after_blink' },
                },
            }
            local bufnr = helpers.create_buffer({ 'local a = foo_' }, { 1, 14 })
            install_fake_blink {
                menu_open = true,
                ghost_open = true,
                ghost_buf = bufnr,
                ghost_row = 0,
                ghost_col = 14,
                ghost_text = 'bar',
            }

            deliver(module, backend, 'bar(x, y)')

            helpers.expect_falsy(preview_float.is_open())
            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_equal(mark[3].virt_text_pos, 'inline')
            helpers.expect_equal(mark[3].priority, 8000)
            helpers.expect_equal(mark[3].virt_text[1][1], '(x, y)')

            vim.cmd 'redraw'
            local row_chars = {}
            for col = 1, 30 do
                row_chars[col] = vim.fn.screenstring(1, col)
            end
            local rendered = table.concat(row_chars)
            helpers.expect_truthy(rendered:find('local a = foo_bar(x, y)', 1, true), 'got: ' .. rendered)

            module.action.accept()
            helpers.wait_until(function()
                return vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == 'local a = foo_bar(x, y)'
            end, 500, 'accept() should insert full Bilayer suggestion including blink prefix')

            teardown(module, preview_float, bufnr)
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'after_blink renders custom separator when Bilayer diverges from blink ghost text',
        run = function()
            local saved_lines, saved_cols = vim.o.lines, vim.o.columns
            vim.o.lines, vim.o.columns = 20, 80
            local module, preview_float, backend = setup {
                virtualtext = {
                    fallback_preview = {
                        style = 'after_blink',
                        separator = '  >> ',
                    },
                },
            }
            local bufnr = helpers.create_buffer({ 'local a = foo_' }, { 1, 14 })
            install_fake_blink {
                menu_open = true,
                ghost_open = true,
                ghost_buf = bufnr,
                ghost_row = 0,
                ghost_col = 14,
                ghost_text = 'bar',
            }

            deliver(module, backend, 'baz(1)')

            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_equal(mark[3].priority, 8000)
            helpers.expect_equal(mark[3].virt_text[1][1], '  >> ')
            helpers.expect_equal(mark[3].virt_text[2][1], 'baz(1)')

            vim.cmd 'redraw'
            local row_chars = {}
            for col = 1, 36 do
                row_chars[col] = vim.fn.screenstring(1, col)
            end
            local rendered = table.concat(row_chars)
            helpers.expect_truthy(rendered:find('foo_bar  >> baz(1)', 1, true), 'got: ' .. rendered)

            teardown(module, preview_float, bufnr)
            vim.o.lines, vim.o.columns = saved_lines, saved_cols
        end,
    },
    {
        name = 'after_blink renders leading newline inline with separator and line count',
        run = function()
            local module, preview_float, backend = setup {
                virtualtext = {
                    fallback_preview = {
                        style = 'after_blink',
                        separator = ' | ',
                    },
                },
            }
            local bufnr = helpers.create_buffer({ 'local a = 1' }, { 1, 11 })
            install_fake_blink {
                menu_open = true,
                ghost_open = true,
                ghost_buf = bufnr,
                ghost_row = 0,
                ghost_col = 11,
                ghost_text = '23',
            }

            deliver(module, backend, '\n// comment\nline2')

            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_equal(mark[3].priority, 8000)
            helpers.expect_equal(mark[3].virt_text[1][1], ' | ')
            helpers.expect_equal(mark[3].virt_text[2][1], '↵ // comment')
            helpers.expect_equal(mark[3].virt_text[3][1], ' (+1 line)')

            teardown(module, preview_float, bufnr)
        end,
    },
    {
        name = 'BlinkCmpListSelect updates after_blink preview when selected item changes',
        run = function()
            local module, preview_float, backend = setup {
                virtualtext = {
                    fallback_preview = {
                        style = 'after_blink',
                        separator = ' | ',
                    },
                },
            }
            local bufnr = helpers.create_buffer({ 'local a = foo_' }, { 1, 14 })
            local _, ghost_mod = install_fake_blink {
                menu_open = true,
                ghost_open = true,
                ghost_buf = bufnr,
                ghost_row = 0,
                ghost_col = 14,
                ghost_text = 'bar',
            }

            deliver(module, backend, 'bar(1)')
            local mark1 = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_equal(mark1[3].virt_text[1][1], '(1)')

            ghost_mod.set_text(bufnr, 0, 14, 'baz')
            vim.api.nvim_exec_autocmds('User', { pattern = 'BlinkCmpListSelect' })
            local mark2 = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_equal(mark2[3].virt_text[1][1], ' | ')
            helpers.expect_equal(mark2[3].virt_text[2][1], 'bar(1)')

            teardown(module, preview_float, bufnr)
        end,
    },
    {
        name = 'style = takeover clears blink ghost text while keeping completion menu open',
        run = function()
            local module, preview_float, backend = setup {
                virtualtext = {
                    fallback_preview = { style = 'takeover' },
                },
            }
            local bufnr = helpers.create_buffer({ 'local a = foo_' }, { 1, 14 })
            local blink_state = install_fake_blink {
                menu_open = true,
                ghost_open = true,
                ghost_buf = bufnr,
                ghost_row = 0,
                ghost_col = 14,
                ghost_text = 'bar',
            }

            deliver(module, backend, 'custom_ai()')

            helpers.expect_equal(blink_state.clear_preview_calls, 1)
            helpers.expect_truthy(blink_state.menu_open, 'takeover should keep blink menu open')
            helpers.expect_equal(blink_state.hide_calls, 0)
            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_equal(mark[3].virt_text[1][1], 'custom_ai()')
            helpers.expect_equal(mark[3].virt_text_pos, 'inline')

            teardown(module, preview_float, bufnr)
        end,
    },
}
