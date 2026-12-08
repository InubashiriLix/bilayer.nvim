-- Where the lines after the first one of a suggestion are drawn.
--
-- The first line is drawn at the cursor, while the following lines are drawn
-- from the left edge of the text area, so they are padded to the cursor column.
local helpers = require 'tests.helpers'

local diagnostic_namespace = vim.api.nvim_create_namespace 'bilayer_virt_lines_spec'

---@class LinesBackend
---@field requests integer
---@field callbacks fun(items: string[]?)[]

---Replace the backend with one whose answers arrive when the test says so.
---@return LinesBackend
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
---@return LinesBackend backend
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        -- Filtering is measured by its own test; these compare against what
        -- the backend sent, so they switch it off.
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        interweave = {
            repair = { keymap = '<leader>ar' },
        },
        virtualtext = {
            auto_trigger_ft = {},
            accept_hint = { enable = false },
            trigger = { debounce_ms = 0 },
        },
    }, overrides or {}))

    local backend = install_fake_backend()
    local module = helpers.reload 'bilayer.virtualtext'

    -- A headless editor never takes insert input, so it is told that it is
    -- looking at one.
    ---@diagnostic disable-next-line: duplicate-set-field
    module.is_active = function()
        return true
    end

    -- The cursor rests past the end of the line, which needs virtualedit.
    vim.opt.virtualedit = 'all'

    module.setup()

    return module, backend
end

---@param module table
---@param backend LinesBackend
---@param text string
local function deliver_suggestion(module, backend, text)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()

    helpers.wait_until(function()
        return backend.requests == 1
    end, 1000, 'the backend was not asked for a completion')

    backend.callbacks[1] { text }
end

---The decoration the suggestion is drawn with.
---@param module table
---@param bufnr integer
---@return table?
local function suggestion_mark(module, bufnr)
    local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
    if not mark[1] then
        return nil
    end

    return mark[3]
end

---@param bufnr integer
---@param lnum integer zero-based line of the diagnostic
local function set_error(bufnr, lnum)
    vim.diagnostic.set(diagnostic_namespace, bufnr, {
        {
            lnum = lnum,
            col = 0,
            end_lnum = lnum,
            end_col = 1,
            severity = vim.diagnostic.severity.ERROR,
            message = 'x',
        },
    })
end

---@param module table
---@param bufnr integer
local function teardown(module, bufnr)
    module.action.dismiss()
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
    vim.diagnostic.reset(diagnostic_namespace)
end

return {
    {
        name = 'lines after the first start under the cursor',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b\nsecond line')

            local details = assert(suggestion_mark(module, bufnr))
            helpers.expect_equal(details.virt_lines[1][1][1], '    second line')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'lines after code on the current line start at column zero instead of under the cursor',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'import "core/models/record.typ";' }, { 1, 32 })

            deliver_suggestion(module, backend, '\n// Path: _lib/author.typ')

            local details = assert(suggestion_mark(module, bufnr))
            helpers.expect_equal(details.virt_lines[1][1][1], '// Path: _lib/author.typ')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'closing braces at column zero stay at column zero when continuing from mid-line',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ '#let f(a, )' }, { 1, 10 })

            deliver_suggestion(module, backend, 'b) = {\n  a + b\n}')

            local details = assert(suggestion_mark(module, bufnr))
            helpers.expect_equal(details.virt_lines[1][1][1], '  a + b')
            helpers.expect_equal(details.virt_lines[2][1][1], '}')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a tab decides the padding by its display width',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ '\t' }, { 1, 1 })

            deliver_suggestion(module, backend, 'return 1\nsecond')

            local details = assert(suggestion_mark(module, bufnr))
            helpers.expect_equal(details.virt_lines[1][1][1], (' '):rep(vim.o.tabstop) .. 'second')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'an empty line at the first column gets no padding',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ '' }, { 1, 0 })

            deliver_suggestion(module, backend, 'return 1\nsecond')

            local details = assert(suggestion_mark(module, bufnr))
            helpers.expect_equal(details.virt_lines[1][1][1], 'second')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'indentation the suggestion already carries is not added twice',
        run = function()
            local module, backend = setup {
                before_cursor_filter_length = 2,
                after_cursor_filter_length = 15,
            }
            local bufnr = helpers.create_buffer({ 'def f():', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, '    return 1\n        second')

            local details = assert(suggestion_mark(module, bufnr))
            helpers.expect_equal(details.virt_text[1][1], 'return 1', 'the indentation should be filtered out')
            helpers.expect_equal(
                details.virt_lines[1][1][1],
                '        second',
                'the continuation keeps its indentation'
            )

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the repair key stays on the last line of the suggestion',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def f():', '    ' }, { 2, 4 })

            set_error(bufnr, 1)
            deliver_suggestion(module, backend, 'return 1\nsecond')

            local details = assert(suggestion_mark(module, bufnr))
            local last_line = details.virt_lines[#details.virt_lines]
            helpers.expect_equal(last_line[1][1], '    second')
            helpers.expect_equal(last_line[2][1], '  Esc <leader>ar to fix')

            teardown(module, bufnr)
        end,
    },
}
