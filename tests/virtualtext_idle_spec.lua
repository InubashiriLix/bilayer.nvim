-- When a request is made.
--
-- A suggestion is asked for after the buffer has been left alone for the
-- debounce window. A cursor in a position a request is skipped for is looked at
-- again after the retry delay instead of waiting for the next keystroke.
local helpers = require 'tests.helpers'

---@class IdleFakeBackend
---@field requests integer

---Replace the backend with one that counts the requests it is given.
---@return IdleFakeBackend
local function install_fake_backend()
    local backend = { requests = 0 }

    package.loaded['bilayer.backends.fake'] = {
        complete = function()
            backend.requests = backend.requests + 1
        end,
    }

    return backend
end

---@param overrides? table
---@return table module
---@return IdleFakeBackend backend
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        virtualtext = {
            auto_trigger_ft = {},
            accept_hint = { enable = false },
            trigger = { debounce_ms = 0, retry_ms = 20, retry_max = 3 },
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

    vim.opt.virtualedit = 'all'

    module.setup()

    return module, backend
end

---@param module table
---@param bufnr integer
local function teardown(module, bufnr)
    module.action.dismiss()
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
end

return {
    {
        name = 'a request that was skipped is made once the buffer is left alone',
        run = function()
            local calls = 0
            local module, backend = setup {
                enable_predicates = {
                    function()
                        calls = calls + 1
                        -- Skipped the first time, allowed to go through at the
                        -- retry that follows without another keystroke.
                        return calls > 1
                    end,
                },
            }

            local bufnr = helpers.create_buffer({ 'local value = 1' }, { 1, 14 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            helpers.wait_until(function()
                return backend.requests == 1
            end, 1000, 'the skipped request was never looked at again')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the requests stop after the retry budget is spent',
        run = function()
            local calls = 0
            local module, backend = setup {
                enable_predicates = {
                    function()
                        calls = calls + 1
                        return false
                    end,
                },
            }

            local bufnr = helpers.create_buffer({ 'local value = 1' }, { 1, 14 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            vim.wait(400)

            -- One attempt plus the three retries the setup allows.
            helpers.expect_equal(calls, 4)
            helpers.expect_equal(backend.requests, 0)
            teardown(module, bufnr)
        end,
    },
    {
        name = 'the retry budget starts over when the user edits again',
        run = function()
            local allowed = false
            local module, backend = setup {
                enable_predicates = {
                    function()
                        return allowed
                    end,
                },
            }

            local bufnr = helpers.create_buffer({ 'local value = 1' }, { 1, 14 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            vim.wait(300)

            -- The budget for sitting still is spent, but an edit earns a new
            -- one.
            allowed = true
            module.autocmd.on_cursor_moved_i()

            helpers.wait_until(function()
                return backend.requests == 1
            end, 1000, 'the edit did not ask for a suggestion')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a cursor resting inside a word is asked about',
        run = function()
            local module, backend = setup {
                virtualtext = { trigger = { skip_in_identifier = false } },
            }

            local bufnr = helpers.create_buffer({ 'local valueName = 1' }, { 1, 8 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            helpers.wait_until(function()
                return backend.requests == 1
            end, 1000, 'no request was made inside a word')

            teardown(module, bufnr)
        end,
    },
}
