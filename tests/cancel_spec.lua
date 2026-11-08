-- Stopping a request whose answer can no longer be used.
--
-- A completion is fetched by a process that keeps running until it is killed.
-- These tests check that dismissing, leaving insert mode, leaving the buffer
-- and moving to another line really stop that process, while typing on the
-- line the request was made at leaves it alone.
local helpers = require 'tests.helpers'

---@class JobBackend
---@field requests integer How many requests the backend has been asked for.
---@field exited integer How many of its processes have exited.

---Replace the backend with one that runs a real command per request.
---
---Each command prints the answer the plugin is given when the process exits.
---Like the real providers, a new request first stops the one before it.
---@param commands string[] One shell command per request; the last one repeats.
---@return JobBackend backend
local function install_job_backend(commands)
    local backend = { requests = 0, exited = 0 }

    package.loaded['bilayer.backends.fake'] = {
        returns_multiple = true,
        complete = function(_, callback)
            local common = require 'bilayer.backends.common'
            common.terminate_all_jobs()

            backend.requests = backend.requests + 1
            local command = commands[math.min(backend.requests, #commands)]

            common.start_job('sh', { '-c', command }, {
                on_exit = function(_, result)
                    backend.exited = backend.exited + 1
                    callback { result.stdout }
                end,
            })
        end,
    }

    return backend
end

---@class ManualBackend
---@field requests integer How many requests the backend has been asked for.
---@field callbacks table<integer, fun(items: string[]?)> Answers wait here for the test.

---Replace the backend with one whose callbacks the test calls.
---@return ManualBackend backend
local function install_manual_backend()
    local backend = { requests = 0, callbacks = {} }

    package.loaded['bilayer.backends.fake'] = {
        returns_multiple = true,
        complete = function(_, callback)
            local common = require 'bilayer.backends.common'
            common.terminate_all_jobs()

            backend.requests = backend.requests + 1
            backend.callbacks[backend.requests] = callback

            -- The answer of a request that is never called back is stopped by
            -- killing the process behind it, so every request has one.
            common.start_job('sleep', { '5' }, { on_exit = function() end })
        end,
    }

    return backend
end

---The text the suggestion shows, as it was read from the buffer decoration.
---@param module table
---@param bufnr integer
---@return string?
local function preview_text(module, bufnr)
    local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
    local details = mark[3]
    if not mark[1] or not details then
        return nil
    end

    local lines = {}

    if details.virt_text then
        lines[1] = details.virt_text[1][1]
    end

    for _, chunk in ipairs(details.virt_lines or {}) do
        lines[#lines + 1] = chunk[1][1]
    end

    return table.concat(lines, '\n')
end

---@param overrides? table
---@return table module
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        notify = false,
        -- These tests are about stopping a request, not about filtering.
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        virtualtext = {
            auto_trigger_ft = {},
            accept_hint = { enable = false },
            trigger = { debounce_ms = 0 },
        },
    }, overrides or {}))

    local module = helpers.reload 'bilayer.virtualtext'

    -- A headless editor never takes insert input, so it is told that it is
    -- looking at one.
    ---@diagnostic disable-next-line: duplicate-set-field
    module.is_active = function()
        return true
    end

    vim.opt.virtualedit = 'all'
    module.setup()

    return module
end

---@param module table
---@param bufnr integer
local function teardown(module, bufnr)
    module.autocmd.on_insert_leave()
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
end

---Start asking for a suggestion and wait for the process to be running.
---@param module table
---@param backend JobBackend
local function start_request(module, backend)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()

    helpers.wait_until(function()
        return backend.requests == 1
    end, 1000, 'the backend was not asked for a completion')
end

---Wait until the process behind the request has exited.
---@param backend JobBackend
local function wait_for_exit(backend)
    helpers.wait_until(function()
        return backend.exited == 1
    end, 1000, 'the killed process did not report its exit')
end

return {
    {
        name = 'dismissing a suggestion kills the request and its late answer is not shown',
        run = function()
            local module = setup()
            local backend = install_job_backend { 'exec sleep 5', 'printf fresh' }
            local common = require 'bilayer.backends.common'
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            start_request(module, backend)
            helpers.expect_equal(#common.current_jobs, 1, 'the request should have a running job')

            module.action.dismiss()
            helpers.expect_equal(#common.current_jobs, 0, 'dismissing should stop the job')

            -- A killed job still reports its exit, and that callback must not
            -- put anything back on screen.
            wait_for_exit(backend)
            helpers.expect_falsy(module.action.is_visible(), 'a dismissed answer must not come back')

            -- The state left behind is clean enough to ask again.
            module.action.next()
            helpers.wait_until(function()
                return backend.requests == 2
            end, 1000, 'the next request was not made')
            helpers.wait_until(function()
                return preview_text(module, bufnr) == 'fresh'
            end, 1000, 'the answer of the next request was not shown')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'leaving insert mode kills the request that is still running',
        run = function()
            local module = setup()
            local backend = install_job_backend { 'exec sleep 5' }
            local common = require 'bilayer.backends.common'
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            start_request(module, backend)
            module.autocmd.on_insert_leave()

            helpers.expect_equal(#common.current_jobs, 0, 'leaving insert mode should stop the job')
            wait_for_exit(backend)
            helpers.expect_falsy(module.action.is_visible(), 'the answer must not be shown after the kill')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'leaving the buffer kills the request that is still running',
        run = function()
            local module = setup()
            local backend = install_job_backend { 'exec sleep 5' }
            local common = require 'bilayer.backends.common'
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            start_request(module, backend)
            module.autocmd.on_buf_leave()

            helpers.expect_equal(#common.current_jobs, 0, 'leaving the buffer should stop the job')
            wait_for_exit(backend)
            helpers.expect_falsy(module.action.is_visible(), 'the answer must not be shown after the kill')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'moving to another line kills the request that is still running',
        run = function()
            local module = setup()
            local backend = install_job_backend { 'exec sleep 5' }
            local common = require 'bilayer.backends.common'
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 1, 12 })

            start_request(module, backend)

            vim.api.nvim_win_set_cursor(0, { 2, 4 })
            module.autocmd.on_cursor_moved_i()

            helpers.expect_equal(#common.current_jobs, 0, 'another line is about other code')
            wait_for_exit(backend)
            helpers.expect_falsy(module.action.is_visible(), 'the answer must not be shown after the kill')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'typing on the line the request was made at lets it finish',
        run = function()
            local module = setup()
            local backend = install_job_backend { 'sleep 0.2; printf xylophone' }
            local common = require 'bilayer.backends.common'
            local bufnr = helpers.create_buffer({ 'abc' }, { 1, 3 })

            start_request(module, backend)

            -- The user types a character on the same line while the answer is
            -- still on its way. No new request is made here, so the only
            -- thing that could stop it is the cursor move itself.
            vim.b.bilayer_virtual_text_auto_trigger = false
            vim.api.nvim_buf_set_text(0, 0, 3, 0, 3, { 'x' })
            vim.api.nvim_win_set_cursor(0, { 1, 4 })
            module.autocmd.on_cursor_moved_i()

            helpers.expect_equal(#common.current_jobs, 1, 'typing on the same line must not stop the request')

            helpers.wait_until(function()
                return preview_text(module, bufnr) ~= nil
            end, 2000, 'the answer of the request was not shown')

            -- The typed text is already in the buffer, so it is dropped from
            -- the front of the answer.
            helpers.expect_equal(preview_text(module, bufnr), 'ylophone')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a killed batch of other answers cannot come back or block the next key',
        run = function()
            local module = setup()
            local backend = install_manual_backend()
            local common = require 'bilayer.backends.common'
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            vim.b.bilayer_virtual_text_auto_trigger = true
            module.autocmd.on_insert_enter()
            helpers.wait_until(function()
                return backend.requests == 1
            end, 1000, 'the backend was not asked for a completion')

            backend.callbacks[1] { 'first answer' }
            helpers.expect_equal(preview_text(module, bufnr), 'first answer')

            -- Ask for the other answers, then leave the buffer while the batch
            -- is still on its way.
            module.action.next()
            helpers.expect_equal(backend.requests, 2)
            helpers.expect_equal(#common.current_jobs, 1, 'the batch should have a running job')

            module.autocmd.on_buf_leave()
            helpers.expect_equal(#common.current_jobs, 0, 'leaving the buffer should stop the batch')

            -- The killed batch reports back anyway, and nothing may change.
            backend.callbacks[2] { 'stale answer' }
            helpers.expect_equal(preview_text(module, bufnr), 'first answer')

            -- The next key asks again instead of being blocked by the batch.
            module.action.next()
            helpers.expect_equal(backend.requests, 3, 'a killed batch must not block the next key')
            backend.callbacks[3] { 'second answer' }
            helpers.expect_equal(preview_text(module, bufnr), 'second answer')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'starting a new request kills the one before it',
        run = function()
            local module = setup()
            local backend = install_job_backend { 'exec sleep 5' }
            local common = require 'bilayer.backends.common'
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            start_request(module, backend)
            local first_job = common.current_jobs[1]

            -- No suggestion is on screen yet, so the key asks again.
            module.action.next()

            helpers.wait_until(function()
                return backend.requests == 2
            end, 1000, 'the next request was not made')
            wait_for_exit(backend)

            helpers.expect_equal(#common.current_jobs, 1, 'only the newest request should be running')
            helpers.expect_truthy(common.current_jobs[1].pid ~= first_job.pid, 'the newest job should be running')

            teardown(module, bufnr)
        end,
    },
}
