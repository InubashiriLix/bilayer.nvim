-- Tests for blink.cmp window avoidance, event-driven yielding, coexistence, and modern UI styling.
local helpers = require 'tests.helpers'

---@return { requests: integer, callbacks: fun(items: string[]?)[] }
local function install_fake_backend()
    local backend = { requests = 0, callbacks = {} }
    package.loaded['bilayer.backends.fake'] = {
        complete = function(_, callback)
            backend.requests = backend.requests + 1
            table.insert(backend.callbacks, callback)
        end,
    }
    return backend
end

---@param overrides? table
---@return table module
---@return table candidates
---@return table utils
---@return { requests: integer, callbacks: fun(items: string[]?)[] } backend
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        virtualtext = {
            auto_trigger_ft = {},
            show_on_completion_menu = false,
            keymap = { accept = '<C-y>', next = '<C-]>' },
            accept_hint = { enable = true },
            trigger = { debounce_ms = 0 },
        },
    }, overrides or {}))

    local backend = install_fake_backend()
    local utils = helpers.reload 'bilayer.utils'
    local candidates = helpers.reload 'bilayer.candidates'
    local module = helpers.reload 'bilayer.virtualtext'

    ---@diagnostic disable-next-line: duplicate-set-field
    module.is_active = function()
        return true
    end

    vim.opt.virtualedit = 'all'
    module.setup()
    return module, candidates, utils, backend
end

---@param module table
---@param backend table
---@param text string
local function deliver(module, backend, text)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()
    helpers.wait_until(function()
        return backend.requests >= 1
    end, 1000, 'backend was not called')
    backend.callbacks[#backend.callbacks] { text }
end

---@param module table
---@param bufnr integer
---@param wins? integer[]
local function teardown(module, bufnr, wins)
    module.action.dismiss()
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
    package.loaded['blink.cmp'] = nil
    package.loaded['blink.cmp.completion.windows.menu'] = nil
    package.loaded['blink.cmp.signature.window'] = nil
    for _, w in ipairs(wins or {}) do
        if vim.api.nvim_win_is_valid(w) then
            vim.api.nvim_win_close(w, true)
        end
    end
end

---@param ft string
---@param opts table
---@return integer
local function open_blink_win(ft, opts)
    local b = vim.api.nvim_create_buf(false, true)
    vim.bo[b].filetype = ft
    return vim.api.nvim_open_win(
        b,
        false,
        vim.tbl_extend('force', {
            relative = 'cursor',
            row = 1,
            col = 0,
            width = 24,
            height = 4,
            style = 'minimal',
            border = 'rounded',
        }, opts)
    )
end

return {
    {
        name = 'utils.completion_menu_visible detects real blink.cmp module and close_completion_menu calls hide',
        run = function()
            local _, _, utils = setup()
            local visible = true
            local hidden = false
            package.loaded['blink.cmp'] = {
                is_visible = function()
                    return visible
                end,
                is_menu_visible = function()
                    return visible
                end,
                hide = function()
                    hidden = true
                    visible = false
                end,
            }

            helpers.expect_truthy(utils.completion_menu_visible(), 'blink.cmp visibility must be detected')
            utils.close_completion_menu()
            helpers.expect_truthy(hidden, 'close_completion_menu must call blink.cmp.hide()')
            helpers.expect_falsy(utils.completion_menu_visible())

            package.loaded['blink.cmp'] = nil
            vim.opt.virtualedit = ''
        end,
    },
    {
        name = 'BlinkCmpMenuOpen yields preview and keymaps and BlinkCmpMenuClose restores cached suggestion',
        run = function()
            local module, candidates, _, backend = setup {
                virtualtext = { show_on_completion_menu = false },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })
            local blink_open = false
            package.loaded['blink.cmp'] = {
                is_visible = function()
                    return blink_open
                end,
                is_menu_visible = function()
                    return blink_open
                end,
                is_ghost_text_visible = function()
                    return false
                end,
            }

            deliver(module, backend, 'return a + b')
            module.action.next()
            backend.callbacks[2] { 'return a - b' }

            helpers.expect_truthy(module.action.is_visible(), 'suggestion should be visible before blink opens')
            helpers.expect_truthy(candidates.is_open(), 'candidates should be open before blink opens')
            helpers.expect_truthy(vim.fn.maparg('<C-n>', 'i', false, true).buffer, '<C-n> bound while candidates open')

            -- blink.cmp menu opens: Bilayer immediately hides preview, floats, and releases <C-n>.
            blink_open = true
            vim.api.nvim_exec_autocmds('User', { pattern = 'BlinkCmpMenuOpen' })

            helpers.expect_falsy(module.action.is_visible(), 'virtualtext must yield when blink.cmp opens')
            helpers.expect_falsy(candidates.is_open(), 'candidates float must yield when blink.cmp opens')
            helpers.expect_equal(vim.fn.maparg('<C-n>', 'i'), '', '<C-n> must be released to blink.cmp')

            -- blink.cmp menu closes: cached suggestion restores with zero extra LLM requests.
            blink_open = false
            vim.api.nvim_exec_autocmds('User', { pattern = 'BlinkCmpMenuClose' })
            helpers.wait_until(function()
                return module.action.is_visible()
            end, 500, 'cached suggestion should restore after BlinkCmpMenuClose')

            helpers.expect_equal(backend.requests, 2, 'must restore cached suggestion without new request')
            teardown(module, bufnr)
        end,
    },
    {
        name = 'coexistence mode collapses multi-line virt_lines when blink menu is below cursor and yields to blink ghost text',
        run = function()
            local module, _, _, backend = setup {
                virtualtext = { show_on_completion_menu = true, accept_hint = { enable = false } },
            }
            local bufnr = helpers.create_buffer({ 'def work():', '    ' }, { 2, 4 })
            local blink_menu_win = open_blink_win('blink-cmp-menu', { row = 1, height = 4 })
            local ghost_open = false
            package.loaded['blink.cmp'] = {
                is_visible = function()
                    return true
                end,
                is_menu_visible = function()
                    return true
                end,
                is_ghost_text_visible = function()
                    return ghost_open
                end,
            }

            deliver(module, backend, 'first_line()\n    second_line()\n    third_line()')

            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            local details = assert(mark[3], 'inline first line should remain visible')
            helpers.expect_equal(details.virt_text[1][1], 'first_line()')
            helpers.expect_falsy(details.virt_lines, 'multi-line virt_lines must collapse when blink menu is below')
            helpers.expect_match(details.virt_text[2][1], '%+%d+ lines')

            -- If blink.cmp also shows its own ghost text, default fallback_preview.style = 'after_blink'
            -- renders Bilayer's inline preview at priority 8000 right after blink's ghost text.
            ghost_open = true
            vim.api.nvim_exec_autocmds('User', { pattern = 'BlinkCmpMenuPositionUpdate' })
            local inline_after = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            helpers.expect_truthy(inline_after[1] ~= nil, 'after_blink should render inline extmark')
            helpers.expect_equal(inline_after[3].virt_text_pos, 'inline')
            helpers.expect_equal(inline_after[3].priority, 8000)
            helpers.expect_falsy(
                require('bilayer.preview_float').is_open(),
                'after_blink should not open a floating card'
            )

            teardown(module, bufnr, { blink_menu_win })
        end,
    },
    {
        name = 'candidates float avoids both below blink menu and above signature window and uses rounded border',
        run = function()
            local _, candidates = setup()
            local bufnr = helpers.create_buffer({ '1', '2', '3', '4', '5', '6', '7', '8', '9', '10' }, { 7, 1 })
            local blink_menu = open_blink_win('blink-cmp-menu', { row = 1, height = 3 })
            local blink_sig = open_blink_win('blink-cmp-signature', { row = 0, anchor = 'SW', height = 2 })

            local ok, err = xpcall(function()
                local bounds = candidates.obstacle_bounds(nil, 20)
                helpers.expect_truthy(bounds.menu_below, 'must detect blink menu below cursor')
                helpers.expect_truthy(bounds.menu_above, 'must detect blink signature above cursor')
                helpers.expect_truthy(bounds.below >= 4, 'must include blink menu height and border')
                helpers.expect_truthy(bounds.above >= 3, 'must include blink signature height and border')

                -- When both below and above are completely blocked, place_around returns nil instead of overlapping.
                local r, a = candidates.place_around(bounds, 1, 5, 6, 4)
                helpers.expect_falsy(r, 'must refuse to overlap blink windows when neither side fits')
                helpers.expect_falsy(a)

                -- With room below, candidates opens below blink menu with rounded border, blend=0, zindex=45, and +NL badge.
                vim.api.nvim_win_close(blink_sig, true)
                helpers.expect_truthy(candidates.show {
                    items = { 'first()\nsecond()\nthird()', 'other()' },
                    selected = 1,
                    below = 1,
                    keys = { accept = '<C-y>', next = '<C-]>' },
                })
                local winid = assert(candidates.winid())
                local cfg = vim.api.nvim_win_get_config(winid)
                helpers.expect_equal(cfg.zindex, 45, 'candidates zindex must stay below blink.cmp')
                helpers.expect_equal(vim.wo[winid].winblend, 0, 'candidates should be opaque by default')
                local lines = vim.api.nvim_buf_get_lines(assert(candidates.bufnr()), 0, -1, false)
                helpers.expect_match(lines[1], '%+2L$', 'multi-line candidate should show +2L badge')
            end, debug.traceback)

            candidates.hide()
            for _, w in ipairs { blink_menu, blink_sig } do
                if vim.api.nvim_win_is_valid(w) then
                    vim.api.nvim_win_close(w, true)
                end
            end
            helpers.delete_buffer(bufnr)
            vim.opt.virtualedit = ''
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'accept_hint style=inline appends hint to EOL without opening a floating box',
        run = function()
            local module, candidates, _, backend = setup {
                virtualtext = {
                    accept_hint = { enable = true, style = 'inline' },
                    keymap = { accept = '<C-y>' },
                },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })
            deliver(module, backend, 'return a + b')

            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            local details = assert(mark[3])
            local joined = {}
            for _, chunk in ipairs(details.virt_text or {}) do
                joined[#joined + 1] = chunk[1]
            end
            helpers.expect_match(table.concat(joined, ''), '<C%-y> accept')

            -- No floating hint window should be opened in inline mode.
            local floats = 0
            for _, w in ipairs(vim.api.nvim_list_wins()) do
                if w ~= vim.api.nvim_get_current_win() and w ~= candidates.winid() then
                    floats = floats + 1
                end
            end
            helpers.expect_equal(floats, 0, 'inline accept_hint must not open a floating window')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'mid-line multi-line virtualtext preserves natural block indentation instead of jumping to cursor column',
        run = function()
            local module, _, _, backend = setup {
                virtualtext = { accept_hint = { enable = false } },
            }
            local bufnr = helpers.create_buffer({ '    local res = client.' }, { 1, 23 })
            deliver(module, backend, 'request({\n        timeout = 400,\n    })')

            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            local details = assert(mark[3])
            helpers.expect_equal(details.virt_text[1][1], 'request({')
            helpers.expect_equal(details.virt_lines[1][1][1], '        timeout = 400,')
            helpers.expect_equal(details.virt_lines[2][1][1], '    })')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'accept_word handles leading newlines and punctuation followed by spaces',
        run = function()
            local module, _, _, backend = setup {
                virtualtext = { accept_hint = { enable = false } },
            }
            local bufnr = helpers.create_buffer({ '#let author = record.author', '' }, { 2, 0 })
            deliver(module, backend, '\n// Path: main.typ\n#let main = 1')

            module.action.accept_word()
            helpers.wait_until(function()
                return vim.api.nvim_buf_line_count(bufnr) == 3
            end, 500, 'first accept_word should advance onto the newline and insert // Path')
            helpers.expect_equal(vim.api.nvim_buf_get_lines(bufnr, 2, 3, false)[1], '// Path')

            module.action.accept_word()
            helpers.wait_until(function()
                return vim.api.nvim_buf_get_lines(bufnr, 2, 3, false)[1] == '// Path: main'
            end, 500, 'second accept_word should advance across colon+space to main')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'compute_replace_len consumes subsumed closing delimiters without eating balanced calls or code',
        run = function()
            local module, _, _, _ = setup {}
            local f = module.compute_replace_len

            -- Autopair closing paren continued by function body.
            helpers.expect_equal(f('#let mk-author(name, email, ', '...) = {}', ')'), 1)
            -- Balanced inner call must keep the outer closing paren.
            helpers.expect_equal(f('foo(', 'bar(1, 2)', ')'), 0)
            -- Balanced inner call followed by an unmatched closer consumes the outer paren.
            helpers.expect_equal(f('foo(', 'bar(1, 2)) + 3', ')'), 1)
            -- Nested parens consume only as many closers as the suggestion closes.
            helpers.expect_equal(f('foo(bar(', 'x) + 1', '))'), 1)
            helpers.expect_equal(f('foo(bar(', 'x) + baz(y)', '))'), 1)
            helpers.expect_equal(f('foo(bar(', 'x)) + 1', '))'), 2)
            -- Closing paren inside a string literal must not close outer parens.
            helpers.expect_equal(f('foo(', '")"', ')'), 0)
            -- Python signature closing paren and colon.
            helpers.expect_equal(f('def f(a, ', 'b: int) -> bool:', '):'), 2)
            -- Block openers after closing parens.
            helpers.expect_equal(f('if (x == ', '0) { return;', ') {'), 3)
            helpers.expect_equal(f('if (x == ', '0) { let o = { a: 1 }; return; }', ') {}'), 4)
            -- Open string quotes and trailing semicolons.
            helpers.expect_equal(f('const s = "hello', ' world";', '"'), 1)
            helpers.expect_equal(f('const s = "hello', ' world";', '";'), 2)
            helpers.expect_equal(f('const s = "hello', ' \\"hi\\"', '"'), 0)
            helpers.expect_equal(f('const s = "hello', ' \\"hi\\""', '"'), 1)
            -- Rust lifetimes must not be misread as unclosed single-quoted strings.
            helpers.expect_equal(f("fn foo<'a>(x: ", 'str) -> ()', ')'), 1)
            -- Standalone trailing statement terminators vs list separator commas.
            helpers.expect_equal(f('let x = 1', ' + 2; // note', ';'), 1)
            helpers.expect_equal(f('foo(a', ', c', ', b)'), 0)
            helpers.expect_equal(f('  a: 1', ', b: 2', ','), 0)
        end,
    },
    {
        name = 'accept and preview replace subsumed closing delimiters instead of pushing them right',
        run = function()
            local module, _, _, backend = setup {
                virtualtext = { accept_hint = { enable = false } },
            }
            local line = '#let mk-author(name, email, orcid, contact, institution,)'
            local bufnr = helpers.create_buffer({ line }, { 1, 56 })
            deliver(module, backend, ' ...) = {}')

            local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
            local details = assert(mark[3])
            helpers.expect_equal(details.virt_text_pos, 'overlay')
            helpers.expect_equal(details.virt_text[1][1], ' ...) = {}')

            module.action.accept()
            helpers.wait_until(function()
                return vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] ~= line
            end, 500, 'accept should replace the subsumed closing paren')
            helpers.expect_equal(
                vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1],
                '#let mk-author(name, email, orcid, contact, institution, ...) = {}'
            )

            teardown(module, bufnr)
        end,
    },
    {
        name = 'multiline accept replaces subsumed closing delimiter on line 1 instead of moving it to the last line',
        run = function()
            local module, _, _, backend = setup {
                virtualtext = { accept_hint = { enable = false } },
            }
            local bufnr = helpers.create_buffer({ '#let f(a, )' }, { 1, 10 })
            deliver(module, backend, 'b) = {\n  a + b\n}')

            module.action.accept()
            helpers.wait_until(function()
                return vim.api.nvim_buf_line_count(bufnr) == 3
            end, 500, 'multiline accept should insert 3 lines')
            helpers.expect_equal(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), {
                '#let f(a, b) = {',
                '  a + b',
                '}',
            })

            teardown(module, bufnr)
        end,
    },
    {
        name = 'accept_word keeps closing delimiter until the accepted chunk actually closes it',
        run = function()
            local module, _, _, backend = setup {
                virtualtext = { accept_hint = { enable = false } },
            }
            local bufnr = helpers.create_buffer({ '#let mk-author(name, )' }, { 1, 21 })
            deliver(module, backend, 'email, ...) = {}')

            module.action.accept_word()
            helpers.wait_until(function()
                return vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == '#let mk-author(name, email)'
            end, 500, 'first word should preserve the closing paren')

            module.action.accept_word()
            helpers.wait_until(function()
                return vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == '#let mk-author(name, email, ...) = {}'
            end, 500, 'second word crossing ) should replace the existing closing paren')

            teardown(module, bufnr)
        end,
    },
}
