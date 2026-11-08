-- The current-line blame gitsigns draws, and the room a suggestion needs.
local helpers = require 'tests.helpers'

local api = vim.api

---Replace the backend with one whose answers arrive when the test says so.
---@return table module
---@return fun(text: string) answer
local function setup()
    helpers.setup_root_config {
        provider = 'fake',
        throttle = 0,
        -- Filtering is measured by its own test, so it is switched off here.
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        virtualtext = {
            auto_trigger_ft = {},
            trigger = { debounce_ms = 0 },
        },
    }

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

    local pending = {}
    package.loaded['bilayer.backends.fake'] = {
        complete = function(_, callback)
            table.insert(pending, callback)
        end,
    }

    local function answer(text)
        helpers.wait_until(function()
            return #pending > 0
        end, 1000, 'the backend was not asked for a completion')

        table.remove(pending, 1) { text }
    end

    return module, answer
end

---Pretend gitsigns is installed, and record the blame switches it is asked for.
---@param enabled? boolean Whether its current-line blame is on.
---@return boolean[] calls
local function install_gitsigns(enabled)
    local calls = {}

    package.loaded.gitsigns = {
        toggle_current_line_blame = function(on)
            table.insert(calls, on)
        end,
    }

    package.loaded['gitsigns.config'] = {
        config = { current_line_blame = enabled ~= false },
    }

    return calls
end

---Draw the blame gitsigns would draw on a row.
---@param bufnr integer
---@param row integer Zero-based row.
local function draw_blame(bufnr, row)
    api.nvim_buf_set_extmark(bufnr, api.nvim_create_namespace 'gitsigns_blame', row, 0, {
        id = 1,
        virt_text = { { 'You', 'Comment' } },
    })
end

---@param bufnr integer
local function forget_gitsigns(bufnr)
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
    package.loaded.gitsigns = nil
    package.loaded['gitsigns.config'] = nil
end

return {
    {
        name = 'a suggestion takes the cursor line from the blame and gives it back',
        run = function()
            local module, answer = setup()
            local calls = install_gitsigns()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })
            draw_blame(bufnr, 1)

            vim.b.bilayer_virtual_text_auto_trigger = true
            module.autocmd.on_insert_enter()
            answer 'return a + b'

            helpers.expect_equal(calls, { false }, 'the blame should be switched off for the suggestion')

            module.action.dismiss()

            helpers.expect_equal(calls, { false, true }, 'the blame should be switched back on')

            forget_gitsigns(bufnr)
        end,
    },
    {
        name = 'a suggestion leaves a blame that is switched off alone',
        run = function()
            local module, answer = setup()
            local calls = install_gitsigns(false)
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })
            draw_blame(bufnr, 1)

            vim.b.bilayer_virtual_text_auto_trigger = true
            module.autocmd.on_insert_enter()
            answer 'return a + b'

            module.action.dismiss()

            helpers.expect_equal(calls, {}, 'a blame that is off should stay off')

            forget_gitsigns(bufnr)
        end,
    },
    {
        name = 'the blame is not touched when gitsigns is not installed',
        run = function()
            local module, answer = setup()
            package.loaded.gitsigns = nil
            package.loaded['gitsigns.config'] = nil

            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })
            draw_blame(bufnr, 1)

            vim.b.bilayer_virtual_text_auto_trigger = true
            module.autocmd.on_insert_enter()
            answer 'return a + b'

            module.action.dismiss()

            forget_gitsigns(bufnr)
        end,
    },
}
