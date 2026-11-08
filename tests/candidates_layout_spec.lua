-- Where the list of answers is drawn when a completion menu is open.
--
-- The completion menu sits under the cursor line, so the list has to go under
-- the menu instead of on top of it.
local helpers = require 'tests.helpers'

---Load a fresh candidates module.
---@return table
local function setup()
    helpers.setup_root_config {}
    return helpers.reload 'bilayer.candidates'
end

---Screen row of the cursor line, counting from zero.
---@return integer
local function cursor_screen_row()
    return vim.api.nvim_win_get_position(0)[1] + vim.fn.winline() - 1
end

---Open a float that looks like a completion menu.
---@param config? table
---@return integer
local function open_float(config)
    local bufnr = vim.api.nvim_create_buf(false, true)
    local options = vim.tbl_extend('force', {
        relative = 'cursor',
        row = 1,
        col = 0,
        width = 10,
        height = 2,
        style = 'minimal',
    }, config or {})

    return vim.api.nvim_open_win(bufnr, false, options)
end

---@param winids integer[]
local function close_floats(winids)
    for _, winid in ipairs(winids) do
        if vim.api.nvim_win_is_valid(winid) then
            vim.api.nvim_win_close(winid, true)
        end
    end
end

---How far below the cursor line the top of a window is.
---@param winid integer
---@return integer
local function rows_below_cursor(winid)
    return vim.api.nvim_win_get_position(winid)[1] - cursor_screen_row()
end

---Replace a function in `vim.fn` and return a function that puts it back.
---@param name string
---@param replacement function
---@return function
local function stub_vim_fn(name, replacement)
    local original = vim.fn[name]
    rawset(vim.fn, name, replacement)

    return function()
        rawset(vim.fn, name, original)
    end
end

return {
    {
        name = 'the list is drawn under the suggestion when nothing is open',
        run = function()
            local candidates = setup()

            local row, anchor = candidates.place(0, 1, 3, 10)
            helpers.expect_equal(row, 1)
            helpers.expect_equal(anchor, 'NW')

            row, anchor = candidates.place(0, 3, 2, 10)
            helpers.expect_equal(row, 3)
            helpers.expect_equal(anchor, 'NW')
        end,
    },
    {
        name = 'a completion menu pushes the list under itself',
        run = function()
            local candidates = setup()

            -- Four rows below the cursor line are taken, so the list starts on
            -- the fifth.
            local row, anchor = candidates.place(4, 1, 2, 10)
            helpers.expect_equal(row, 5)
            helpers.expect_equal(anchor, 'NW')

            -- The suggestion is taller than the menu, so the list stays under
            -- the suggestion.
            row, anchor = candidates.place(2, 5, 2, 10)
            helpers.expect_equal(row, 5)
            helpers.expect_equal(anchor, 'NW')
        end,
    },
    {
        name = 'the list goes above the cursor line when there is no room below',
        run = function()
            local candidates = setup()

            -- Nine rows below the cursor line are taken, and ten are left.
            local row, anchor = candidates.place(8, 1, 2, 10)
            helpers.expect_equal(row, -2)
            helpers.expect_equal(anchor, 'SW')

            -- The room a list needs is the same as when nothing is open.
            row, anchor = candidates.place(0, 1, 3, 4)
            helpers.expect_equal(row, 1)
            helpers.expect_equal(anchor, 'NW')

            row, anchor = candidates.place(0, 1, 3, 3)
            helpers.expect_equal(row, -2)
            helpers.expect_equal(anchor, 'SW')
        end,
    },
    {
        name = 'a menu placed at the cursor is counted',
        run = function()
            local candidates = setup()
            local winid = open_float { height = 3 }

            helpers.expect_equal(candidates.menu_rows_below_cursor(), 3)

            close_floats { winid }
        end,
    },
    {
        name = 'a menu placed in the editor grid is counted from the cursor line',
        run = function()
            local candidates = setup()
            local winid = open_float { relative = 'editor', row = cursor_screen_row() + 1, height = 4 }

            helpers.expect_equal(candidates.menu_rows_below_cursor(), 4)

            close_floats { winid }
        end,
    },
    {
        name = 'a float above or far from the cursor is not counted',
        run = function()
            local candidates = setup()
            local above = open_float { relative = 'cursor', row = -3, height = 2, anchor = 'SW' }
            local below = open_float { relative = 'editor', row = cursor_screen_row() + 5, height = 2 }

            helpers.expect_equal(candidates.menu_rows_below_cursor(), 0)

            close_floats { above, below }
        end,
    },
    {
        name = 'the border of a menu is counted with it',
        run = function()
            local candidates = setup()
            local winid = open_float { height = 2, border = 'single' }

            -- One border row below the menu and one above it.
            helpers.expect_equal(candidates.menu_rows_below_cursor(), 4)

            close_floats { winid }
        end,
    },
    {
        name = 'the builtin popup menu is counted',
        run = function()
            local candidates = setup()
            local restore_visible = stub_vim_fn('pumvisible', function()
                return 1
            end)
            local restore_position = stub_vim_fn('pum_getpos', function()
                return { row = cursor_screen_row() + 1, height = 5 }
            end)

            local rows = candidates.menu_rows_below_cursor()

            restore_visible()
            restore_position()

            helpers.expect_equal(rows, 5)
        end,
    },
    {
        name = 'the popup menu items are counted when its place is unknown',
        run = function()
            local candidates = setup()
            local restore_visible = stub_vim_fn('pumvisible', function()
                return 1
            end)
            local restore_position = stub_vim_fn('pum_getpos', function()
                return { row = 0, height = 0 }
            end)
            local restore_info = stub_vim_fn('complete_info', function()
                return { items = { { word = 'a' }, { word = 'b' }, { word = 'c' } } }
            end)
            local original_height = vim.o.pumheight

            local all = candidates.menu_rows_below_cursor()
            vim.api.nvim_set_option_value('pumheight', 2, {})
            local capped = candidates.menu_rows_below_cursor()

            restore_visible()
            restore_position()
            restore_info()
            vim.api.nvim_set_option_value('pumheight', original_height, {})

            helpers.expect_equal(all, 3)
            helpers.expect_equal(capped, 2)
        end,
    },
    {
        name = 'the list does not make room for itself',
        run = function()
            local candidates = setup()

            helpers.expect_truthy(candidates.show { items = { 'one', 'two' }, below = 1 })
            helpers.expect_equal(candidates.menu_rows_below_cursor(), 0)

            candidates.hide()
        end,
    },
    {
        name = 'the list is drawn under a menu that is already there',
        run = function()
            local candidates = setup()
            local menu = open_float { height = 2 }

            helpers.expect_truthy(candidates.show { items = { 'one', 'two' }, below = 1 })
            helpers.expect_equal(rows_below_cursor(candidates.winid()), 3)

            candidates.hide()
            close_floats { menu }
        end,
    },
    {
        name = 'the list stays under the taller suggestion',
        run = function()
            local candidates = setup()
            local menu = open_float { height = 2 }

            -- The suggestion takes three rows, which is past the menu's two.
            helpers.expect_truthy(candidates.show { items = { 'one', 'two' }, below = 3 })
            helpers.expect_equal(rows_below_cursor(candidates.winid()), 3)

            candidates.hide()
            close_floats { menu }
        end,
    },
    {
        name = 'the list keeps its place when nothing is open',
        run = function()
            local candidates = setup()

            helpers.expect_truthy(candidates.show { items = { 'one', 'two' }, below = 1 })
            helpers.expect_equal(rows_below_cursor(candidates.winid()), 1)

            candidates.hide()
        end,
    },
}
