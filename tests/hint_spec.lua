-- The small box that names the keys which take or dismiss a suggestion.
local helpers = require 'tests.helpers'

---@class HintBackend
---@field requests integer
---@field callbacks fun(items: string[]?)[]

---Replace the backend with one whose answers arrive when the test says so.
---@return HintBackend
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
---@return HintBackend backend
---@return table candidates
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        -- Filtering is measured by its own test; these compare against what
        -- the backend sent, so they switch it off.
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        virtualtext = {
            auto_trigger_ft = {},
            keymap = { accept = '<C-y>' },
            trigger = { debounce_ms = 0 },
        },
    }, overrides or {}))

    local backend = install_fake_backend()
    local candidates = helpers.reload 'bilayer.candidates'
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

    return module, backend, candidates
end

---@param module table
---@param backend HintBackend
---@param text string
local function deliver_suggestion(module, backend, text)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()

    helpers.wait_until(function()
        return backend.requests == 1
    end, 1000, 'the backend was not asked for a completion')

    backend.callbacks[1] { text }
end

---The small float that is not the answer list, with the text it shows.
---@param candidates table
---@return { winid: integer, lines: string[] }?
local function hint_box(candidates)
    local list_winid = candidates.winid()

    for _, winid in ipairs(vim.api.nvim_list_wins()) do
        if winid ~= vim.api.nvim_get_current_win() and winid ~= list_winid then
            local config = vim.api.nvim_win_get_config(winid)
            if config.focusable == false then
                local bufnr = vim.api.nvim_win_get_buf(winid)
                return { winid = winid, lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false) }
            end
        end
    end

    return nil
end

---Screen row of the cursor line, counting from zero.
---@return integer
local function cursor_screen_row()
    return vim.api.nvim_win_get_position(0)[1] + vim.fn.winline() - 1
end

---How far below the cursor line the top of a window is.
---@param winid integer
---@return integer
local function rows_below_cursor(winid)
    return vim.api.nvim_win_get_position(winid)[1] - cursor_screen_row()
end

---Open a float that looks like a completion menu.
---@return integer
local function open_menu()
    local bufnr = vim.api.nvim_create_buf(false, true)

    return vim.api.nvim_open_win(bufnr, false, {
        relative = 'cursor',
        row = 1,
        col = 0,
        width = 10,
        height = 2,
        style = 'minimal',
    })
end

---The text of every key box on screen.
---@param candidates table
---@return string[]
local function key_box_texts(candidates)
    local texts = {}
    local list_winid = candidates.winid()

    for _, winid in ipairs(vim.api.nvim_list_wins()) do
        if winid ~= vim.api.nvim_get_current_win() and winid ~= list_winid then
            local config = vim.api.nvim_win_get_config(winid)
            if config.focusable == false then
                local bufnr = vim.api.nvim_win_get_buf(winid)
                table.insert(texts, table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n'))
            end
        end
    end

    return texts
end

---A preview that adds one line under the line it starts at.
---@return table
local function preview_state()
    return {
        range = { start_row = 0, end_row = 1 },
        original_lines = { 'def add(a, b):' },
        proposed_lines = { 'def add(a, b):', '    return a + b' },
        proposed_cursor = { row_offset = 1, col = 4 },
    }
end

---@param module table
---@param bufnr integer
---@param winids? integer[]
local function teardown(module, bufnr, winids)
    module.action.dismiss()
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''

    for _, winid in ipairs(winids or {}) do
        if vim.api.nvim_win_is_valid(winid) then
            vim.api.nvim_win_close(winid, true)
        end
    end
end

return {
    {
        name = 'the box names the keys that take or dismiss a suggestion',
        run = function()
            local module, backend, candidates = setup {
                virtualtext = {
                    keymap = {
                        accept = '<C-y>',
                        accept_word = '<C-u>',
                        accept_line = '<C-t>',
                        dismiss = '<C-e>',
                    },
                },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')

            local box = assert(hint_box(candidates), 'the box should be drawn')
            helpers.expect_equal(box.lines, { ' <C-y> accept   <C-u> word   <C-t> line   <C-e> dismiss' })
            helpers.expect_equal(rows_below_cursor(box.winid), 1, 'the box should sit under the suggestion')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the box leaves out the keys that are not set',
        run = function()
            local module, backend, candidates = setup {
                virtualtext = { keymap = { accept = '<C-y>' } },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')

            local box = assert(hint_box(candidates), 'the box should be drawn')
            helpers.expect_equal(box.lines, { ' <C-y> accept' })

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the box goes under a completion menu',
        run = function()
            local module, backend, candidates = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })
            local menu = open_menu()

            deliver_suggestion(module, backend, 'return a + b')

            local box = assert(hint_box(candidates), 'the box should be drawn')
            helpers.expect_equal(rows_below_cursor(box.winid), 3, 'the box should clear the menu')

            teardown(module, bufnr, { menu })
        end,
    },
    {
        name = 'the box goes under the last line of the suggestion',
        run = function()
            local module, backend, candidates = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b\n    return c')

            local box = assert(hint_box(candidates), 'the box should be drawn')
            helpers.expect_equal(rows_below_cursor(box.winid), 2, 'the box should sit under both lines')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the box is not drawn while the answer list is open',
        run = function()
            local module, backend, candidates = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')
            helpers.expect_truthy(hint_box(candidates), 'the box should be drawn first')

            -- The first switch opens the list and asks for another answer.
            module.action.next()
            backend.callbacks[2] { 'return a - b' }

            helpers.expect_truthy(candidates.is_open(), 'the list should be open')
            helpers.expect_falsy(hint_box(candidates), 'the list footer carries the keys instead')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the answer list keeps its place when the box is open',
        run = function()
            local module, backend, candidates = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')
            helpers.expect_truthy(hint_box(candidates), 'the box should be drawn first')

            module.action.next()

            helpers.expect_truthy(candidates.is_open(), 'the list should be open')
            helpers.expect_equal(rows_below_cursor(assert(candidates.winid())), 1, 'the box should not push the list')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the box is not drawn when it is turned off',
        run = function()
            local module, backend, candidates = setup {
                virtualtext = { accept_hint = { enable = false } },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')

            helpers.expect_falsy(hint_box(candidates), 'a turned off box should not be drawn')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the box goes away when the suggestion is dismissed',
        run = function()
            local module, backend, candidates = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')
            helpers.expect_truthy(hint_box(candidates), 'the box should be drawn')

            module.action.dismiss()

            helpers.expect_falsy(hint_box(candidates), 'the box should go with the suggestion')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the box goes away when the suggestion is accepted',
        run = function()
            local module, backend, candidates = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')
            helpers.expect_truthy(hint_box(candidates), 'the box should be drawn')

            module.action.accept()

            helpers.expect_falsy(hint_box(candidates), 'the box should go with the suggestion')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the box stands down while a repair preview names its own keys',
        run = function()
            local module, backend, candidates = setup()
            local preview = helpers.reload 'bilayer.interweave.preview'
            local bufnr = helpers.create_buffer({ 'def add(a, b):' }, { 1, 14 })

            deliver_suggestion(module, backend, 'return a + b')
            helpers.expect_truthy(hint_box(candidates), 'the box should be drawn first')

            local state = preview_state()
            preview.render(bufnr, state)

            local texts = key_box_texts(candidates)
            helpers.expect_equal(#texts, 1, 'only the repair box should name keys')
            helpers.expect_truthy(texts[1]:find 'apply', 'the box left should be the repair one')

            preview.clear(bufnr, state)
            teardown(module, bufnr)
        end,
    },
}
