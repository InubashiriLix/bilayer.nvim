-- Timing of a suggestion that arrives in pieces.
--
-- A real backend answers over time: the first pieces of an answer are shown
-- while it is still being written. These tests replace the backend with one
-- that hands its callback to the test, so that every piece can be delivered at
-- an exact point instead of waiting for the network.
local helpers = require 'tests.helpers'

---@class FakeBackend
---@field callback fun(items: string[]?, opts: { partial: boolean }?)?
---@field requests integer

---Replace the backend with one whose answer arrives when the test says so.
---@return FakeBackend
local function install_fake_backend()
    local backend = { callback = nil, requests = 0 }

    package.loaded['bilayer.backends.fake'] = {
        complete = function(_, callback)
            backend.requests = backend.requests + 1
            backend.callback = callback
        end,
    }

    return backend
end

---@param backend FakeBackend
---@param asked? integer How many requests had been made already.
---@return fun(items: string[]?, opts: { partial: boolean }?)
local function wait_for_request(backend, asked)
    asked = asked or 0
    helpers.wait_until(function()
        return backend.requests > asked
    end, 1000, 'the backend was not asked for a completion')

    return backend.callback
end

---Deliver one piece of the answer, as a streaming backend does: the whole text
---it has written so far, marked as partial until the answer is complete.
---@param backend FakeBackend
---@param text string
---@param partial boolean
local function push(backend, text, partial)
    backend.callback({ text }, partial and { partial = true } or nil)
end

---@param module table
---@param bufnr integer
---@return string?
local function preview_text(module, bufnr)
    local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
    if not mark[1] then
        return nil
    end

    local details = mark[3]
    if not details then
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
---@return FakeBackend backend
local function setup_stream(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        -- Filtering is measured by its own test; the others compare against
        -- what the backend sent so they switch it off.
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
    -- looking at one. Everything else runs the way it does in a session.
    ---@diagnostic disable-next-line: duplicate-set-field
    module.is_active = function()
        return true
    end

    -- A suggestion is inserted at the cursor, which normally sits past the end
    -- of the line, so the cursor has to be allowed to rest there.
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
        name = 'the rest of a streaming suggestion stays and keeps growing after one word is accepted',
        run = function()
            local module, backend = setup_stream()
            local bufnr = helpers.create_buffer({ 'def test_foo(self):', '    ' }, { 2, 4 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            wait_for_request(backend)

            push(backend, 'self', true)
            helpers.expect_equal(preview_text(module, bufnr), 'self')

            push(backend, 'self.run', true)
            helpers.expect_equal(preview_text(module, bufnr), 'self.run')

            module.action.accept_word()
            helpers.wait_until(function()
                return vim.api.nvim_get_current_line() == '    self'
            end, 1000, 'the accepted word was not inserted')

            -- What is left of the answer still applies where the cursor is now.
            helpers.expect_equal(preview_text(module, bufnr), '.run')

            -- Inserting text moves the cursor. That is not the user typing, so
            -- the rest of the answer must survive it.
            module.autocmd.on_cursor_moved_i()
            helpers.expect_equal(preview_text(module, bufnr), '.run')

            -- The answer goes on arriving, and the part already accepted is
            -- dropped from the front of it.
            push(backend, 'self.run(42)', false)
            helpers.expect_equal(preview_text(module, bufnr), '.run(42)')

            -- Only the accepted word was ever put in the buffer.
            helpers.expect_equal(vim.api.nvim_get_current_line(), '    self')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'typing while a suggestion is still streaming drops it at once',
        run = function()
            local module, backend = setup_stream()
            local bufnr = helpers.create_buffer({ 'def test_foo(self):', '    ' }, { 2, 4 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            local first_answer = wait_for_request(backend)

            push(backend, 'self.run', true)
            helpers.expect_equal(preview_text(module, bufnr), 'self.run')

            -- The user starts typing the same thing the model proposed.
            vim.b.bilayer_virtual_text_auto_trigger = false
            vim.api.nvim_buf_set_text(0, 1, 4, 1, 4, { 's' })
            vim.api.nvim_win_set_cursor(0, { 2, 5 })
            module.autocmd.on_cursor_moved_i()

            helpers.expect_falsy(module.action.is_visible(), 'typing should take the suggestion off screen')

            -- What is left of the answer would still line up with what was
            -- typed, so it has to be dropped because it belongs to the request
            -- that was abandoned, not because of its text.
            first_answer({ 'self.run(1)' }, { partial = true })
            helpers.expect_falsy(module.action.is_visible(), 'a dropped answer must not come back on its own')

            -- A request made after typing is answered as usual.
            local asked = backend.requests
            vim.b.bilayer_virtual_text_auto_trigger = true
            module.autocmd.on_insert_enter()
            wait_for_request(backend, asked)

            push(backend, 'private', true)
            helpers.expect_equal(preview_text(module, bufnr), 'private')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'dismissing a suggestion that is still streaming stops it for good',
        run = function()
            local module, backend = setup_stream()
            local bufnr = helpers.create_buffer({ 'def test_foo(self):', '    ' }, { 2, 4 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            local first_answer = wait_for_request(backend)

            push(backend, 'self.run', true)
            helpers.expect_equal(preview_text(module, bufnr), 'self.run')

            module.action.dismiss()
            helpers.expect_falsy(module.action.is_visible(), 'dismissing should take the suggestion off screen')

            -- The rest of the answer is still on its way, and it must not put
            -- the suggestion back.
            first_answer({ 'self.run(1)' }, { partial = true })
            first_answer({ 'self.run(1)' }, nil)
            helpers.expect_falsy(module.action.is_visible(), 'a dismissed answer must not come back')

            -- Asked again at the same spot, the same text stays hidden, while
            -- anything else is shown, so the request itself is still alive.
            module.action.next()
            wait_for_request(backend)

            push(backend, 'self.run', true)
            helpers.expect_falsy(module.action.is_visible(), 'the answer that was dismissed should stay hidden')

            push(backend, 'print(', true)
            helpers.expect_equal(preview_text(module, bufnr), 'print(')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a suggestion that is still arriving is shown as it is and filtered once when it is complete',
        run = function()
            local module, backend = setup_stream { before_cursor_filter_length = 0, after_cursor_filter_length = 1 }

            -- The closing bracket is in the buffer, so a finished answer loses
            -- its own closing bracket.
            local bufnr = helpers.create_buffer({ 'call()' }, { 1, 5 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            local filtered = {}
            local filter_at_cursor = module.filter_at_cursor
            ---@diagnostic disable-next-line: duplicate-set-field
            module.filter_at_cursor = function(text)
                table.insert(filtered, text)
                return filter_at_cursor(text)
            end

            module.autocmd.on_insert_enter()
            wait_for_request(backend)

            push(backend, 'fo', true)
            helpers.expect_equal(preview_text(module, bufnr), 'fo')

            push(backend, 'foo', true)
            helpers.expect_equal(preview_text(module, bufnr), 'foo')

            -- Half a line would be cut differently at every step, so a piece is
            -- shown exactly as it arrived.
            push(backend, 'foo)', true)
            helpers.expect_equal(preview_text(module, bufnr), 'foo)')

            helpers.expect_equal(filtered, {}, 'a suggestion that is still arriving should not be filtered')

            -- Complete now, so the same text is filtered against the buffer and
            -- loses the bracket the buffer already has.
            push(backend, 'foo)', false)
            helpers.expect_equal(preview_text(module, bufnr), 'foo')
            helpers.expect_equal(filtered, { 'foo)' })

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a line break that is the last thing received does not add an empty line',
        run = function()
            local module, backend = setup_stream()
            local bufnr = helpers.create_buffer({ '' }, { 1, 0 })
            vim.b.bilayer_virtual_text_auto_trigger = true

            module.autocmd.on_insert_enter()
            wait_for_request(backend)

            push(backend, 'a\nb', true)
            helpers.expect_equal(preview_text(module, bufnr), 'a\nb')

            -- The answer is not finished: this line break is the start of a
            -- line that has not been written yet, so showing it now would put
            -- an empty line under the suggestion until the rest arrives.
            push(backend, 'a\nb\n', true)
            helpers.expect_equal(preview_text(module, bufnr), 'a\nb')

            push(backend, 'a\nb\nc', true)
            helpers.expect_equal(preview_text(module, bufnr), 'a\nb\nc')

            teardown(module, bufnr)
        end,
    },
}
