-- The box that names the keys for a duet preview, and the blame it covers.
local helpers = require 'tests.helpers'

local api = vim.api

---@param overrides? table
---@return table preview
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        duet = {
            preview = {
                cursor = '|',
                keymap = { apply = '<M-a>', dismiss = '<M-d>' },
            },
        },
    }, overrides or {}))

    return helpers.reload 'bilayer.duet.preview'
end

---A preview that adds one line under the cursor line.
---@return table
local function inserted_line_state()
    return {
        range = { start_row = 0, end_row = 1 },
        original_lines = { 'alpha' },
        proposed_lines = { 'alpha', 'bravo' },
        proposed_cursor = { row_offset = 1, col = 3 },
    }
end

---The small float that is not the current window.
---@return { winid: integer, lines: string[] }?
local function hint_box()
    for _, winid in ipairs(api.nvim_list_wins()) do
        if winid ~= api.nvim_get_current_win() then
            local config = api.nvim_win_get_config(winid)
            if config.focusable == false then
                local bufnr = api.nvim_win_get_buf(winid)
                return { winid = winid, lines = api.nvim_buf_get_lines(bufnr, 0, -1, false) }
            end
        end
    end

    return nil
end

---Screen row of the cursor line, counting from zero.
---@return integer
local function cursor_screen_row()
    return api.nvim_win_get_position(0)[1] + vim.fn.winline() - 1
end

return {
    {
        name = 'the preview hint names the keys and goes away with the preview',
        run = function()
            local preview = setup()
            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            local state = inserted_line_state()

            preview.render(bufnr, state)

            local box = assert(hint_box(), 'the hint should be drawn')
            helpers.expect_equal(box.lines, { ' <M-a> apply   <M-d> dismiss' })
            helpers.expect_equal(
                api.nvim_win_get_position(box.winid)[1] - cursor_screen_row(),
                2,
                'the hint should sit under the preview'
            )

            preview.clear(bufnr, state)

            helpers.expect_falsy(hint_box(), 'the hint should go with the preview')

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'the preview hint names the commands when no key is set',
        run = function()
            local preview = setup {
                duet = { preview = { keymap = { apply = false, dismiss = false } } },
            }
            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            local state = inserted_line_state()

            preview.render(bufnr, state)

            local box = assert(hint_box(), 'the hint should be drawn')
            helpers.expect_equal(box.lines, { ' :Bilayer duet apply   :Bilayer duet dismiss' })

            preview.clear(bufnr, state)
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'the preview hint does not move the box already under the cursor',
        run = function()
            local preview = setup()
            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            local state = inserted_line_state()

            local box_bufnr = api.nvim_create_buf(false, true)
            api.nvim_buf_set_lines(box_bufnr, 0, -1, false, { ' <C-y> accept' })
            local box = api.nvim_open_win(box_bufnr, false, {
                relative = 'cursor',
                row = 1,
                col = 0,
                width = 20,
                height = 1,
                style = 'minimal',
                border = 'none',
                focusable = false,
                noautocmd = true,
            })

            preview.render(bufnr, state)

            helpers.expect_equal(api.nvim_win_get_config(box).row, 1, 'the box should keep its place')
            local hint = assert(hint_box(), 'the hint should be drawn')
            helpers.expect_truthy(hint.winid ~= box, 'the hint should be its own window')
            helpers.expect_truthy(
                api.nvim_win_get_position(hint.winid)[1] > api.nvim_win_get_position(box)[1],
                'the hint should stay under the box'
            )

            preview.clear(bufnr, state)
            api.nvim_win_close(box, true)
            api.nvim_buf_delete(box_bufnr, { force = true })
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'the current-line blame is hidden under a preview and restored after',
        run = function()
            local preview = setup()
            local toggles = {}
            package.loaded.gitsigns = {
                toggle_current_line_blame = function(enabled)
                    table.insert(toggles, enabled)
                end,
            }
            package.loaded['gitsigns.config'] = { config = { current_line_blame = true } }

            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            -- gitsigns writes its current-line blame as extmark 1.
            api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace 'gitsigns_blame', 0, 0, {
                id = 1,
                virt_text = { { 'You', 'Comment' } },
            })

            local state = inserted_line_state()
            preview.render(bufnr, state)

            helpers.expect_equal(toggles, { false }, 'the blame should be switched off')

            preview.clear(bufnr, state)

            helpers.expect_equal(toggles, { false, true }, 'the blame should be switched back on')

            package.loaded.gitsigns = nil
            package.loaded['gitsigns.config'] = nil
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'a preview is drawn without gitsigns installed',
        run = function()
            local preview = setup()
            package.loaded.gitsigns = nil
            package.loaded['gitsigns.config'] = nil

            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            local state = inserted_line_state()

            helpers.expect_truthy(pcall(preview.render, bufnr, state), 'drawing the preview should not need gitsigns')
            helpers.expect_truthy(pcall(preview.clear, bufnr, state), 'clearing the preview should not need gitsigns')

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'the configured preview keys are bound in normal and insert mode only when set',
        run = function()
            setup {
                duet = { preview = { keymap = { apply = '<M-a>', dismiss = false } } },
            }
            local duet = helpers.reload 'bilayer.duet'
            duet.setup()

            helpers.expect_truthy(vim.fn.maparg('<M-a>', 'n') ~= '', 'apply should be bound in normal mode')
            helpers.expect_truthy(vim.fn.maparg('<M-a>', 'i') ~= '', 'apply should be bound in insert mode')
            helpers.expect_equal(vim.fn.maparg('<M-d>', 'n'), '', 'an unset key should not be bound')

            pcall(vim.keymap.del, 'n', '<M-a>')
            pcall(vim.keymap.del, 'i', '<M-a>')
        end,
    },
}
