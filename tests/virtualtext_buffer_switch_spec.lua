-- A suggestion belongs to the buffer it was asked for.
--
-- An answer is written for the buffer that was current when the request went
-- out. The user can switch to another buffer while the answer is on its way,
-- and then the answer is about text the user is no longer looking at.
local helpers = require 'tests.helpers'

---@class BufferSwitchBackend
---@field requests integer
---@field callbacks fun(items: string[]?, opts: { partial: boolean }?)[]

---Replace the backend with one whose answers arrive when the test says so.
---@return BufferSwitchBackend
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
---@return BufferSwitchBackend backend
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        -- Filtering is measured by its own test; this one compares the shown
        -- mark against the buffer, so it switches filtering off.
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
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

---The mark that draws the suggestion in a buffer, if the buffer has one.
---@param module table
---@param bufnr integer
---@return table
local function suggestion_mark(module, bufnr)
    return vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, {})
end

---@param module table
---@param bufnrs integer[]
local function teardown(module, bufnrs)
    module.action.dismiss()
    for _, bufnr in ipairs(bufnrs) do
        helpers.delete_buffer(bufnr)
    end
    vim.opt.virtualedit = ''
end

return {
    {
        name = 'an answer for another buffer is dropped when it arrives after the user switches away',
        run = function()
            local module, backend = setup()

            local buffer_a = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })
            vim.b.bilayer_virtual_text_auto_trigger = true
            module.autocmd.on_insert_enter()

            helpers.wait_until(function()
                return backend.requests == 1
            end, 1000, 'the backend was not asked for a completion')

            -- The user moves to another buffer before the answer is in.
            local buffer_b = helpers.create_buffer({ 'local value = 1' }, { 1, 11 })
            helpers.expect_equal(vim.api.nvim_get_current_buf(), buffer_b)

            backend.callbacks[1] { 'return a + b' }

            -- Nothing is drawn in the buffer the user is looking at now.
            helpers.expect_falsy(
                suggestion_mark(module, buffer_b)[1],
                'an answer asked for in another buffer should not be shown here'
            )
            helpers.expect_equal(
                vim.api.nvim_buf_get_extmarks(buffer_b, module.ns_id, 0, -1, {}),
                {},
                'no suggestion should be drawn in the buffer the user switched to'
            )

            -- The answer is dropped altogether rather than kept for the buffer
            -- it was asked for, so switching back does not show it either.
            helpers.expect_falsy(
                suggestion_mark(module, buffer_a)[1],
                'the answer should be dropped rather than kept for the first buffer'
            )

            teardown(module, { buffer_a, buffer_b })
        end,
    },
}
