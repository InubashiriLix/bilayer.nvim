-- The checks that decide whether a suggestion is asked for and shown on screen.
--
-- The editor is headless here, so insert mode never happens on its own: the
-- tests call the insert-mode events the way an editing session would.
local helpers = require 'tests.helpers'

---@class GuardsBackend
---@field requests integer
---@field callbacks fun(items: string[]?, opts: { partial: boolean }?)[]

---Replace the backend with one whose answers arrive when the test says so.
---@return GuardsBackend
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

---Every piece of text the suggestion shows, read from the buffer decoration.
---@param module table
---@param bufnr integer
---@return string?
local function preview_text(module, bufnr)
    local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, module.ns_id, 1, { details = true })
    local details = mark[3]
    if not mark[1] or not details then
        return nil
    end

    local chunks = {}

    for _, chunk in ipairs(details.virt_text or {}) do
        chunks[#chunks + 1] = chunk[1]
    end

    for _, line in ipairs(details.virt_lines or {}) do
        for _, chunk in ipairs(line) do
            chunks[#chunks + 1] = chunk[1]
        end
    end

    return table.concat(chunks, '\n')
end

---@param overrides? table
---@return table module
---@return GuardsBackend backend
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
            hint = { enable = false },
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

---@param module table
---@param backend GuardsBackend
---@param asked integer The request count expected once this request is made.
local function request_suggestion(module, backend, asked)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()

    helpers.wait_until(function()
        return backend.requests == asked
    end, 1000, 'the backend was not asked for a completion')
end

---@param module table
---@param bufnrs integer[]
---@param keymaps? string[]
local function teardown(module, bufnrs, keymaps)
    module.action.dismiss()

    for _, bufnr in ipairs(bufnrs) do
        helpers.delete_buffer(bufnr)
    end

    vim.opt.virtualedit = ''

    for _, keymap in ipairs(keymaps or {}) do
        pcall(vim.keymap.del, 'i', keymap)
    end
end

---Open a buffer as the editor does when it loads a file of that type.
---@param buftype string
---@param filetype string
---@param lines string[]
---@return integer
local function open_buffer(buftype, filetype, lines)
    local bufnr = helpers.create_buffer(lines)
    vim.bo[bufnr].buftype = buftype
    vim.bo[bufnr].filetype = filetype
    return bufnr
end

return {
    {
        name = 'a suggestion longer than max_lines is cut to its first lines',
        run = function()
            local module, backend = setup {
                virtualtext = { trigger = { max_lines = 2 } },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            request_suggestion(module, backend, 1)
            backend.callbacks[1] { 'first line\nsecond line\nthird line\nfourth line' }

            helpers.expect_equal(
                preview_text(module, bufnr),
                'first line\nsecond line',
                'the suggestion should show its first two lines only'
            )

            teardown(module, { bufnr })
        end,
    },
    {
        name = 'the accept hint is shown with the first suggestion only',
        run = function()
            local module, backend = setup {
                virtualtext = {
                    hint = { enable = true, once_per_session = true },
                    keymap = { accept = '<C-y>' },
                },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            request_suggestion(module, backend, 1)
            backend.callbacks[1] { 'return a + b' }

            local first = assert(preview_text(module, bufnr))
            helpers.expect_match(first, '<C%-y> to accept', 'the first suggestion should name the accept key')

            request_suggestion(module, backend, 2)
            backend.callbacks[2] { 'return a - b' }

            local later = assert(preview_text(module, bufnr))
            helpers.expect_falsy(later:find('to accept', 1, true), 'the hint should not be shown again')

            teardown(module, { bufnr }, { '<C-y>' })
        end,
    },
    {
        name = 'buffers with no file behind them and commit buffers are not asked about automatically',
        run = function()
            local module, backend = setup {
                virtualtext = { auto_trigger_ft = { 'python', 'gitcommit' } },
            }

            -- A buffer that is not backed by a file: the file type event runs,
            -- but no auto trigger is turned on for it.
            local nofile_bufnr = open_buffer('nofile', 'python', { 'value = 1' })
            helpers.expect_falsy(
                vim.b[nofile_bufnr].bilayer_virtual_text_auto_trigger,
                'a buffer with no file should not auto trigger'
            )

            module.autocmd.on_insert_enter()
            helpers.expect_equal(backend.requests, 0, 'a buffer with no file should not be asked about')

            -- A commit message says how the changes read, not how the code
            -- should go on.
            local commit_bufnr = open_buffer('', 'gitcommit', { 'Add tests' })
            helpers.expect_falsy(
                vim.b[commit_bufnr].bilayer_virtual_text_auto_trigger,
                'a commit buffer should not auto trigger'
            )

            module.autocmd.on_insert_enter()
            helpers.expect_equal(backend.requests, 0, 'a commit buffer should not be asked about')

            -- An ordinary buffer of a file type that is watched does.
            local python_bufnr = open_buffer('', 'python', { 'value = 1' })
            helpers.expect_truthy(
                vim.b[python_bufnr].bilayer_virtual_text_auto_trigger,
                'an ordinary watched buffer should auto trigger'
            )

            module.autocmd.on_insert_enter()
            helpers.wait_until(function()
                return backend.requests == 1
            end, 1000, 'an ordinary buffer was never asked about')

            teardown(module, { nofile_bufnr, commit_bufnr, python_bufnr })
        end,
    },
    {
        name = 'a suggestion for a position the cursor has left is not shown',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            -- The cursor moves to another line while the answer is on its way.
            request_suggestion(module, backend, 1)
            vim.api.nvim_win_set_cursor(0, { 1, 0 })
            backend.callbacks[1] { 'return a + b' }

            helpers.expect_falsy(module.action.is_visible(), 'an answer for another line should not be shown')

            -- The cursor moves backwards on the same line while another answer
            -- is on its way.
            vim.api.nvim_win_set_cursor(0, { 2, 4 })
            request_suggestion(module, backend, 2)
            vim.api.nvim_win_set_cursor(0, { 2, 2 })
            backend.callbacks[2] { 'return a + b' }

            helpers.expect_falsy(module.action.is_visible(), 'an answer for an earlier column should not be shown')

            -- The cursor moves forward by text the answer was written to
            -- follow, so only what was not typed is left to show.
            vim.api.nvim_win_set_cursor(0, { 2, 4 })
            request_suggestion(module, backend, 3)
            vim.api.nvim_buf_set_text(0, 1, 4, 1, 4, { 'ret' })
            vim.api.nvim_win_set_cursor(0, { 2, 7 })
            backend.callbacks[3] { 'return a + b' }

            helpers.expect_equal(preview_text(module, bufnr), 'urn a + b', 'the typed part should not be shown again')

            teardown(module, { bufnr })
        end,
    },
    {
        name = 'a request already made at this position is not started again',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            request_suggestion(module, backend, 1)

            -- A trigger while the first request is still unanswered. The
            -- insert-mode cursor event fires for the same position, so the
            -- request already made for it stands.
            module.autocmd.on_cursor_moved_i()
            vim.wait(100)

            helpers.expect_equal(backend.requests, 1, 'a second request was started for the same position')

            teardown(module, { bufnr })
        end,
    },
}
