-- What the list says when the provider has nothing more to offer.
--
-- A batch of other answers can come back empty, fail, or be dropped because
-- the suggestion it belonged to is gone. These tests check that the list
-- settles in every case and that the user hears about it.
local helpers = require 'tests.helpers'

---@class HonestBackend
---@field requests integer
---@field contexts table[]
---@field callbacks table<integer, fun(items: string[]?)>
---@field fail_on? integer

---Replace the backend with one whose answers arrive when the test says so.
---@param settings? { returns_multiple?: boolean, fail_on?: integer }
---@return HonestBackend
local function install_fake_backend(settings)
    settings = settings or {}

    local backend = { requests = 0, contexts = {}, callbacks = {}, fail_on = settings.fail_on }

    package.loaded['bilayer.backends.fake'] = {
        returns_multiple = settings.returns_multiple,
        complete = function(context, callback)
            backend.requests = backend.requests + 1
            table.insert(backend.contexts, context)

            if backend.requests == backend.fail_on then
                error 'the backend fell over'
            end

            backend.callbacks[backend.requests] = callback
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

---@param candidates table
---@return string[]?
local function panel_lines(candidates)
    local bufnr = candidates.bufnr()
    if not bufnr or not candidates.winid() then
        return nil
    end

    return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
end

---@param messages { msg: string, level: integer }[]
---@return { msg: string, level: integer }[]
local function notices_about(messages, text)
    return vim.tbl_filter(function(message)
        return message.msg:find(text, 1, true) ~= nil
    end, messages)
end

---@param overrides? table
---@param settings? { returns_multiple?: boolean, fail_on?: integer }
---@return table module
---@return HonestBackend backend
---@return table candidates
local function setup(overrides, settings)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        -- Nothing is said below warn, so these tests set the level the user
        -- sees by default.
        notify = 'warn',
        -- Filtering is measured by its own test; these compare against what
        -- the backend sent, so they switch it off.
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        virtualtext = {
            auto_trigger_ft = {},
            accept_hint = { enable = false },
            trigger = { debounce_ms = 0 },
        },
    }, overrides or {}))

    local backend = install_fake_backend(settings)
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
---@param backend HonestBackend
---@param text string
local function first_suggestion(module, backend, text)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()

    helpers.wait_until(function()
        return backend.requests == 1
    end, 1000, 'the backend was not asked for a completion')

    backend.callbacks[1] { text }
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
        name = 'a batch that fails leaves nothing pending and can be asked for again',
        run = function()
            local module, backend = setup(nil, { fail_on = 2 })
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')

            local messages, restore = helpers.capture_notifications()
            module.action.next()
            restore()

            helpers.expect_equal(backend.requests, 2)
            local failed = notices_about(messages, 'could not ask')
            helpers.expect_equal(#failed, 1, 'the failure should be told to the user')
            helpers.expect_equal(failed[1].level, vim.log.levels.ERROR)

            -- The key works again instead of being blocked for the rest of the
            -- session.
            module.action.next()
            helpers.expect_equal(backend.requests, 3)
            helpers.expect_truthy(backend.contexts[3].request.all_candidates, 'the second try should be a batch')

            backend.callbacks[3] { 'return a - b' }
            helpers.expect_equal(preview_text(module, bufnr), 'return a - b')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a failed batch takes the fetching row away',
        run = function()
            local module, backend, candidates = setup(nil, { fail_on = 2 })
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()

            local lines = assert(panel_lines(candidates))
            for _, line in ipairs(lines) do
                helpers.expect_falsy(line:find('fetching', 1, true), 'nothing is on its way any more')
            end

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a batch still on its way is dropped with the suggestion it belonged to',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')

            module.action.next()
            local stale_callback = backend.callbacks[2]

            module.action.dismiss()
            module.action.next()
            backend.callbacks[3] { 'return a - b' }

            helpers.expect_equal(preview_text(module, bufnr), 'return a - b')

            -- The batch was written for the suggestion that is gone.
            stale_callback { 'stale answer' }
            helpers.expect_equal(preview_text(module, bufnr), 'return a - b', 'a dropped batch should change nothing')

            -- The next key asks again: the dropped batch no longer blocks it.
            module.action.next()
            helpers.expect_equal(backend.requests, 4)
            helpers.expect_truthy(backend.contexts[4].request.all_candidates, 'a new batch should be asked for')

            backend.callbacks[4] { 'return a * b' }
            helpers.expect_equal(preview_text(module, bufnr), 'return a * b')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a batch that brings nothing new says so once and stays out of the way',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')

            local messages, restore = helpers.capture_notifications()
            module.action.next()
            backend.callbacks[2] { 'return a + b' }
            -- Nothing new was found, so another batch is asked for at once.
            helpers.expect_equal(backend.requests, 3)
            backend.callbacks[3] { 'return a + b' }
            restore()

            local notices = notices_about(messages, 'no other answer')
            helpers.expect_equal(#notices, 1, 'the user should be told that nothing new came back')
            helpers.expect_equal(notices[1].level, vim.log.levels.INFO)
            helpers.expect_equal(preview_text(module, bufnr), 'return a + b', 'the answer on screen should stay')

            -- The same position does not say the same thing again.
            messages, restore = helpers.capture_notifications()
            module.action.next()
            backend.callbacks[4] { 'return a + b' }
            backend.callbacks[5] { 'return a + b' }
            restore()

            helpers.expect_equal(#notices_about(messages, 'no other answer'), 0, 'the message should not repeat')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a provider that returns one answer at a time is not asked for a batch',
        run = function()
            local module, backend = setup(nil, { returns_multiple = false })
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')

            local messages, restore = helpers.capture_notifications()
            module.action.next()
            restore()

            helpers.expect_equal(backend.requests, 1, 'a batch would only repeat the answer on screen')
            local notices = notices_about(messages, 'one answer at a time')
            helpers.expect_equal(#notices, 1)
            helpers.expect_equal(notices[1].level, vim.log.levels.INFO)
            helpers.expect_equal(preview_text(module, bufnr), 'return a + b')

            -- The same position does not say it again.
            messages, restore = helpers.capture_notifications()
            module.action.next()
            restore()
            helpers.expect_equal(backend.requests, 1)
            helpers.expect_equal(#notices_about(messages, 'one answer at a time'), 0)

            -- Another position is told again.
            vim.api.nvim_win_set_cursor(0, { 2, 3 })
            messages, restore = helpers.capture_notifications()
            module.action.next()
            restore()
            helpers.expect_equal(#notices_about(messages, 'one answer at a time'), 1)

            teardown(module, bufnr)
        end,
    },
}
