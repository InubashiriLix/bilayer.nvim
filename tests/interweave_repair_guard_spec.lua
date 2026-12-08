-- A repair that is already running is not started again.
--
-- A repair request takes a moment to answer. Asking again while the first one
-- is still on its way would send a second request for the same problem, so the
-- repeat is refused and said so.
local helpers = require 'tests.helpers'

local diagnostic_namespace = vim.api.nvim_create_namespace 'bilayer_interweave_repair_guard_spec'

---@class RepairGuardBackend
---@field requests integer
---@field contexts table[]

---Replace the backend with one that counts the requests and leaves them
---unanswered, so a repair stays in flight for as long as the test needs it.
---@return RepairGuardBackend
local function install_fake_backend()
    local backend = { requests = 0, contexts = {} }

    package.loaded['bilayer.interweave.backends.test'] = {
        complete = function(context)
            backend.requests = backend.requests + 1
            table.insert(backend.contexts, context)
        end,
    }

    return backend
end

---@param overrides? table
---@return table interweave
---@return RepairGuardBackend backend
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        notify = 'verbose',
        interweave = {
            provider = 'test',
        },
    }, overrides or {}))

    local backend = install_fake_backend()
    local interweave = helpers.reload 'bilayer.interweave'
    interweave.setup()

    return interweave, backend
end

---Put one error on a line and clear anything else the buffer holds.
---@param bufnr integer
---@param lnum integer zero-based line of the diagnostic
local function set_error(bufnr, lnum)
    vim.diagnostic.reset(nil, bufnr)
    vim.diagnostic.set(diagnostic_namespace, bufnr, {
        {
            lnum = lnum,
            col = 0,
            end_lnum = lnum,
            end_col = 1,
            severity = vim.diagnostic.severity.ERROR,
            message = 'undefined value',
        },
    })
end

---@param bufnr integer
local function teardown(bufnr)
    helpers.delete_buffer(bufnr)
    vim.diagnostic.reset(diagnostic_namespace)
end

---Whether one of the notifications holds the text.
---@param notifications table[]
---@param text string
---@return boolean
local function notified(notifications, text)
    for _, notification in ipairs(notifications) do
        if notification.msg:find(text, 1, true) then
            return true
        end
    end

    return false
end

return {
    {
        name = 'a second repair is refused while the first one is still running',
        run = function()
            local interweave, backend = setup()
            local bufnr = helpers.create_buffer({ 'return value' }, { 1, 8 })
            set_error(bufnr, 0)

            local notifications, restore_notifications = helpers.capture_notifications()
            local ok, err = xpcall(function()
                interweave.action.repair()
                interweave.action.repair()
            end, debug.traceback)
            restore_notifications()

            teardown(bufnr)

            if not ok then
                error(err)
            end

            helpers.expect_equal(backend.requests, 1, 'the second repair should not ask the provider again')
            helpers.expect_truthy(
                notified(notifications, 'already repairing'),
                'expected a message that a repair is already running'
            )
        end,
    },
}
