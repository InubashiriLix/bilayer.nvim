-- The list of the other answers at the cursor.
--
-- A completion is one answer to a question the model could answer several
-- times. The keys that switch answers ask for the other answers, and the list
-- shows what has been asked for so far.
local helpers = require 'tests.helpers'

---@class CandidatesBackend
---@field requests integer
---@field contexts table[]
---@field callbacks fun(items: string[]?, opts: { partial: boolean }?)[]

---Replace the backend with one whose answers arrive when the test says so.
---@return CandidatesBackend
local function install_fake_backend()
    local backend = { requests = 0, contexts = {}, callbacks = {} }

    package.loaded['bilayer.backends.fake'] = {
        complete = function(context, callback)
            backend.requests = backend.requests + 1
            table.insert(backend.contexts, context)
            table.insert(backend.callbacks, callback)
        end,
    }

    return backend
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

---The rows of the list, when the list is expected to be on screen.
---@param candidates table
---@return string[]
local function open_lines(candidates)
    local lines = panel_lines(candidates)
    if not lines then
        error 'the list is not on screen'
    end

    return lines
end

---The row that is drawn as the chosen answer, counting from zero.
---@param candidates table
---@return integer?
local function selected_row(candidates)
    local namespace = vim.api.nvim_get_namespaces()['bilayer.candidates']
    local marks = vim.api.nvim_buf_get_extmarks(candidates.bufnr(), namespace, 0, -1, { details = true })

    for _, mark in ipairs(marks) do
        if mark[4].hl_group == 'BilayerCandidatesSelected' then
            return mark[2]
        end
    end

    return nil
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
---@return table candidates
---@return CandidatesBackend backend
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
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

    local backend = install_fake_backend()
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

    return module, candidates, backend
end

---@param module table
---@param bufnr integer
local function teardown(module, bufnr)
    module.action.dismiss()
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
end

---Ask for a first suggestion and deliver it.
---@param module table
---@param backend CandidatesBackend
---@param text string
local function first_suggestion(module, backend, text)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()

    helpers.wait_until(function()
        return backend.requests == 1
    end, 1000, 'the backend was not asked for a completion')

    backend.callbacks[1] { text }
end

return {
    {
        name = 'one answer on its own is not listed',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')

            helpers.expect_truthy(module.action.is_visible(), 'the suggestion should be on screen')
            helpers.expect_falsy(candidates.winid(), 'one answer is not a choice')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the answers are asked for in one request and listed',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')

            module.action.next()

            helpers.expect_equal(backend.requests, 2)

            local request = backend.contexts[2].request
            helpers.expect_equal(request.body.n, 3)
            helpers.expect_equal(request.stream, false)

            -- While the answers are on their way the list says so.
            -- Ctrl+n and Ctrl+p switch answers while the list is on screen.
            helpers.expect_truthy(vim.fn.maparg('<C-n>', 'i', false, true).buffer, 'Ctrl+n should switch answers')

            local lines = assert(open_lines(candidates))
            helpers.expect_equal(#lines, 3)
            helpers.expect_match(lines[2], 'fetching')

            backend.callbacks[2] { 'return a - b', 'return a * b', 'return a / b' }

            lines = assert(open_lines(candidates))
            helpers.expect_equal(#lines, 5, 'four answers and the keys')

            helpers.expect_equal(lines[1], ' 1  return a + b')
            helpers.expect_equal(lines[2], ' 2  return a - b')
            helpers.expect_match(lines[5], 'next')

            -- The key that asked for another answer shows that answer.
            helpers.expect_equal(selected_row(candidates), 1)
            helpers.expect_equal(preview_text(module, bufnr), 'return a - b')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the list is drawn under the suggestion',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()
            backend.callbacks[2] { 'return a - b' }

            -- Window positions are reported in the editor grid, where the
            -- cursor line is the row winline() counts from one.
            local config = vim.api.nvim_win_get_config(candidates.winid())
            helpers.expect_equal(config.row, vim.fn.winline(), 'the list should sit on the line after the suggestion')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the rows follow the answer the text shows',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()
            backend.callbacks[2] { 'return a - b', 'return a * b', 'return a / b' }

            module.action.next()
            helpers.expect_equal(selected_row(candidates), 2)
            helpers.expect_equal(preview_text(module, bufnr), 'return a * b')

            module.action.next()
            helpers.expect_equal(selected_row(candidates), 3)
            helpers.expect_equal(preview_text(module, bufnr), 'return a / b')

            -- Going back walks the same answers the other way, and says
            -- nothing to the provider.
            module.action.prev()
            helpers.expect_equal(selected_row(candidates), 2)
            helpers.expect_equal(preview_text(module, bufnr), 'return a * b')
            helpers.expect_equal(backend.requests, 2)

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the key after the last answer asks for another batch',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()
            backend.callbacks[2] { 'return a - b', 'return a * b', 'return a / b' }

            for _ = 1, 3 do
                module.action.next()
            end

            -- Past the last answer the key asks again instead of bringing back
            -- the answer that was just looked at and set aside.
            helpers.expect_equal(backend.requests, 3)
            helpers.expect_equal(backend.contexts[3].request.body.n, 3)

            backend.callbacks[3] { 'return b + a', 'return a + b' }

            -- What was seen already is not offered a second time, and the new
            -- answers replace the ones they were asked in place of.
            local lines = assert(open_lines(candidates))
            helpers.expect_equal(lines[1], ' 1  return b + a')
            helpers.expect_equal(#lines, 2, 'one new answer and the keys')
            helpers.expect_equal(preview_text(module, bufnr), 'return b + a')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a batch that says nothing new leaves the answers alone',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()
            backend.callbacks[2] { 'return a - b', 'return a * b', 'return a / b' }

            module.action.next()
            module.action.next()
            module.action.next()

            -- The same answers again: there is nothing to switch to, so what is
            -- on screen stays.
            backend.callbacks[3] { 'return a + b', 'return a - b' }

            local lines = assert(open_lines(candidates))
            helpers.expect_equal(#lines, 5, 'four answers and the keys')
            helpers.expect_equal(preview_text(module, bufnr), 'return a / b')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the switch key asks for nothing more while an answer is on its way',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')

            module.action.next()
            module.action.next()

            helpers.expect_equal(backend.requests, 2)

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the list goes away with the suggestion',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()
            backend.callbacks[2] { 'return a - b' }

            helpers.expect_truthy(candidates.winid(), 'the list should be on screen')

            module.action.dismiss()

            helpers.expect_falsy(candidates.winid(), 'dismissing the suggestion should close the list')
            helpers.expect_equal(vim.fn.maparg('<C-n>', 'i'), '', 'Ctrl+n should go back to what it was')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a long answer is cut to the width of the list',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()

            backend.callbacks[2] { 'return ' .. string.rep('x', 200) }

            local lines = assert(open_lines(candidates))
            for _, line in ipairs(lines) do
                helpers.expect_truthy(
                    vim.fn.strdisplaywidth(line) <= 80,
                    ('a row of %d cells is too wide'):format(vim.fn.strdisplaywidth(line))
                )
            end

            helpers.expect_match(lines[2], '…$', 'a cut answer should end with a mark')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'answers asked for at another position are not listed',
        run = function()
            local module, candidates, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()

            -- The user moves the cursor before the answers arrive.
            vim.b.bilayer_virtual_text_auto_trigger = false
            vim.api.nvim_win_set_cursor(0, { 1, 3 })
            module.autocmd.on_cursor_moved_i()

            backend.callbacks[2] { 'return a - b' }

            helpers.expect_falsy(candidates.winid(), 'answers about another position should not be shown')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'nothing is asked for when the list is switched off',
        run = function()
            local module, candidates, backend = setup {
                virtualtext = { candidates = { enable = false } },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            first_suggestion(module, backend, 'return a + b')
            module.action.next()

            helpers.expect_equal(backend.requests, 1)
            helpers.expect_falsy(candidates.winid())

            teardown(module, bufnr)
        end,
    },
}
