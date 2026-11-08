-- A backend that never answers, and the plugin giving up on it.
local helpers = require 'tests.helpers'

---@class UnansweredBackend
---@field requests integer
---@field callbacks fun(items: string[]?)[]

---Replace the backend with one whose answers arrive only when the test says so.
---@return UnansweredBackend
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
---@return UnansweredBackend backend
---@return table candidates
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        -- The test does not wait seconds for the plugin to give up.
        unanswered_timeout_ms = 20,
        virtualtext = {
            auto_trigger_ft = {},
            trigger = { debounce_ms = 0 },
        },
    }, overrides or {}))

    local backend = install_fake_backend()
    local candidates = helpers.reload 'bilayer.candidates'
    local module = helpers.reload 'bilayer.virtualtext'

    ---@diagnostic disable-next-line: duplicate-set-field
    module.is_active = function()
        return true
    end

    vim.opt.virtualedit = 'all'
    module.setup()

    return module, backend, candidates
end

return {
    {
        name = 'a batch that is never answered is asked for again',
        run = function()
            local module, backend, _ = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            vim.b.bilayer_virtual_text_auto_trigger = true
            module.autocmd.on_insert_enter()

            helpers.wait_until(function()
                return backend.requests == 1
            end, 1000, 'the backend was not asked for a completion')

            backend.callbacks[1] { 'return a + b' }

            -- The first switch opens the list and asks for the other answers.
            -- That answer never arrives.
            module.action.next()
            helpers.expect_equal(backend.requests, 2, 'the other answers should be asked for')

            -- Once the plugin has given up on it, the key asks again instead of
            -- waiting on a batch that will never settle.
            vim.wait(120)

            module.action.next()
            helpers.expect_equal(backend.requests, 3, 'the plugin should ask again after giving up')

            module.action.dismiss()
            helpers.delete_buffer(bufnr)
            vim.opt.virtualedit = ''
        end,
    },
}
