-- The box that names the keys for a interweave preview, and the keys it binds.
local helpers = require 'tests.helpers'

local api = vim.api

---@param overrides? table
---@return table preview
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        interweave = {
            preview = {
                cursor = '|',
            },
        },
    }, overrides or {}))

    return helpers.reload 'bilayer.interweave.preview'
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

---Ask for a prediction and show the answer the test supplies.
---
---The virtualtext keymaps are set up the way the plugin does, so tests can see
---which mapping wins while the preview is up.
---@param overrides? table
---@return table interweave
---@return integer bufnr
local function predict(overrides)
    setup(vim.tbl_deep_extend('force', {
        interweave = {
            provider = 'fake',
            editable_region = {
                lines_before = 0,
                lines_after = 0,
                before_region_filter_length = 3,
                after_region_filter_length = 3,
            },
        },
    }, overrides or {}))

    local pending
    package.loaded['bilayer.interweave.backends.fake'] = {
        complete = function(_, callback)
            pending = callback
        end,
    }

    local interweave = helpers.reload 'bilayer.interweave'
    interweave.setup()
    require('bilayer.virtualtext').setup()

    local bufnr = helpers.create_buffer({ 'before', 'return 1', 'after' }, { 2, 8 })
    interweave.action.predict()

    pending [[
<editable_region>
before
return 42<cursor_position/>
after
</editable_region>
]]

    helpers.wait_until(function()
        return interweave.action.is_visible()
    end, 1000, 'the preview should become visible')

    return interweave, bufnr
end

---@param keys string[]
local function clear_completion_keymaps(keys)
    for _, key in ipairs(keys) do
        pcall(vim.keymap.del, 'i', key)
    end
end

return {
    {
        name = 'the preview hint names the keys and goes away with the preview',
        run = function()
            local preview = setup {
                interweave = { preview = { keymap = { apply = '<M-a>', dismiss = '<M-d>' } } },
            }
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
                interweave = { preview = { keymap = { apply = false, dismiss = false } } },
            }
            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            local state = inserted_line_state()

            preview.render(bufnr, state)

            local box = assert(hint_box(), 'the hint should be drawn')
            helpers.expect_equal(box.lines, { ' :Bilayer interweave apply   :Bilayer interweave dismiss' })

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
        name = 'the completion accept key applies a visible preview',
        run = function()
            local interweave, bufnr = predict {
                virtualtext = { keymap = { accept = '<C-y>', dismiss = '<C-x>' } },
            }

            local box = assert(hint_box(), 'the hint should be drawn')
            helpers.expect_equal(box.lines, { ' <C-y> apply   <C-x> dismiss' })

            local mapping = vim.fn.maparg('<C-y>', 'i', false, true)
            helpers.expect_truthy(mapping.buffer, 'the key should be bound to the preview buffer')
            helpers.expect_truthy(mapping.callback == interweave.action.apply, 'the key should apply the preview')

            mapping.callback()

            helpers.expect_equal(api.nvim_buf_get_lines(bufnr, 0, -1, false), { 'before', 'return 42', 'after' })
            helpers.expect_falsy(interweave.action.is_visible(), 'the preview should be gone after applying it')

            local completion = vim.fn.maparg('<C-y>', 'i', false, true)
            helpers.expect_equal(completion.buffer, 0, 'the completion key should be back')
            completion.callback()
            helpers.expect_equal(
                api.nvim_buf_get_lines(bufnr, 0, -1, false),
                { 'before', 'return 42', 'after' },
                'accepting with no suggestion should change nothing'
            )

            clear_completion_keymaps { '<C-y>', '<C-x>' }
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'the completion dismiss key dismisses a visible preview',
        run = function()
            local interweave, bufnr = predict {
                virtualtext = { keymap = { accept = '<C-y>', dismiss = '<C-x>' } },
            }

            local mapping = vim.fn.maparg('<C-x>', 'i', false, true)
            helpers.expect_truthy(mapping.buffer, 'the key should be bound to the preview buffer')
            helpers.expect_truthy(mapping.callback == interweave.action.dismiss, 'the key should dismiss the preview')

            mapping.callback()

            helpers.expect_equal(
                api.nvim_buf_get_lines(bufnr, 0, -1, false),
                { 'before', 'return 1', 'after' },
                'dismissing should leave the buffer alone'
            )
            helpers.expect_falsy(interweave.action.is_visible(), 'the preview should be gone after dismissing it')
            helpers.expect_equal(
                vim.fn.maparg('<C-x>', 'i', false, true).buffer,
                0,
                'the completion key should be back'
            )

            clear_completion_keymaps { '<C-y>', '<C-x>' }
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'the preview keys are not bound until a preview is on screen',
        run = function()
            local preview = setup {
                interweave = { preview = { keymap = { apply = '<M-a>', dismiss = '<M-d>' } } },
            }
            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            helpers.expect_equal(vim.fn.maparg('<M-a>', 'i'), '', 'the apply key should wait for a preview')
            helpers.expect_equal(vim.fn.maparg('<M-d>', 'n'), '', 'the dismiss key should wait for a preview')

            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            local state = inserted_line_state()

            preview.render(bufnr, state)
            helpers.expect_truthy(vim.fn.maparg('<M-a>', 'i', false, true).buffer)
            helpers.expect_truthy(vim.fn.maparg('<M-d>', 'n', false, true).buffer)

            preview.clear(bufnr, state)
            helpers.expect_equal(vim.fn.maparg('<M-a>', 'i'), '', 'the apply key should go with the preview')
            helpers.expect_equal(vim.fn.maparg('<M-d>', 'n'), '', 'the dismiss key should go with the preview')

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'an explicitly configured preview key wins over the completion key',
        run = function()
            local preview = setup {
                interweave = { preview = { keymap = { apply = '<M-a>' } } },
                virtualtext = { keymap = { accept = '<C-y>' } },
            }
            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()
            require('bilayer.virtualtext').setup()

            local bufnr = helpers.create_buffer({ 'alpha' }, { 1, 0 })
            local state = inserted_line_state()
            preview.render(bufnr, state)

            local mapping = vim.fn.maparg('<M-a>', 'i', false, true)
            helpers.expect_truthy(mapping.buffer, 'the configured key should be bound')
            helpers.expect_truthy(
                mapping.callback == interweave.action.apply,
                'the configured key should apply the preview'
            )
            helpers.expect_equal(
                vim.fn.maparg('<C-y>', 'i', false, true).buffer,
                0,
                'the completion key should keep its own mapping'
            )

            local box = assert(hint_box(), 'the hint should be drawn')
            helpers.expect_equal(box.lines, { ' <M-a> apply   :Bilayer interweave dismiss' })

            preview.clear(bufnr, state)
            helpers.expect_equal(vim.fn.maparg('<M-a>', 'i'), '', 'the configured key should go with the preview')

            clear_completion_keymaps { '<C-y>' }
            helpers.delete_buffer(bufnr)
        end,
    },
}
