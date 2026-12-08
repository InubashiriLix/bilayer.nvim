-- The key that repairs the line, said in the suggestion shown on that line.
local helpers = require 'tests.helpers'

local diagnostic_namespace = vim.api.nvim_create_namespace 'bilayer_repair_hint_spec'

---@class RepairHintBackend
---@field requests integer
---@field callbacks fun(items: string[]?, opts: { partial: boolean }?)[]

---Replace the backend with one whose answers arrive when the test says so.
---@return RepairHintBackend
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
---@return RepairHintBackend backend
local function setup(overrides)
    helpers.setup_root_config(vim.tbl_deep_extend('force', {
        provider = 'fake',
        throttle = 0,
        -- Filtering is measured by its own test; these compare against what
        -- the backend sent, so they switch it off.
        before_cursor_filter_length = 0,
        after_cursor_filter_length = 0,
        interweave = {
            repair = { keymap = '<leader>ar' },
        },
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

---@param module table
---@param backend RepairHintBackend
---@param text string
local function deliver_suggestion(module, backend, text)
    vim.b.bilayer_virtual_text_auto_trigger = true
    module.autocmd.on_insert_enter()

    helpers.wait_until(function()
        return backend.requests == 1
    end, 1000, 'the backend was not asked for a completion')

    backend.callbacks[1] { text }
end

---@param bufnr integer
---@param lnum integer zero-based line of the diagnostic
local function set_error(bufnr, lnum)
    vim.diagnostic.set(diagnostic_namespace, bufnr, {
        {
            lnum = lnum,
            col = 0,
            end_lnum = lnum,
            end_col = 1,
            severity = vim.diagnostic.severity.ERROR,
            message = 'x',
        },
    })
end

---@param module table
---@param bufnr integer
local function teardown(module, bufnr)
    module.action.dismiss()
    helpers.delete_buffer(bufnr)
    vim.opt.virtualedit = ''
    vim.diagnostic.reset(diagnostic_namespace)
end

return {
    {
        name = 'the suggestion on a line with a problem says which key repairs it',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            set_error(bufnr, 1)
            deliver_suggestion(module, backend, 'return a + b')

            local text = assert(preview_text(module, bufnr))
            helpers.expect_match(text, 'Esc <leader>ar to fix')

            teardown(module, bufnr)
        end,
    },
    {
        name = 'a key that also works in insert mode is named without an Escape',
        run = function()
            local module, backend = setup {
                interweave = { repair = { keymap = '<A-r>' } },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            set_error(bufnr, 1)
            deliver_suggestion(module, backend, 'return a + b')

            local text = assert(preview_text(module, bufnr))
            helpers.expect_match(text, '<A%-r> to fix')
            helpers.expect_falsy(text:find('Esc', 1, true))

            teardown(module, bufnr)
        end,
    },
    {
        name = 'the suggestion on a line with no problem does not say to fix it',
        run = function()
            local module, backend = setup()
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            deliver_suggestion(module, backend, 'return a + b')

            local text = assert(preview_text(module, bufnr))
            helpers.expect_falsy(text:find('to fix', 1, true))

            teardown(module, bufnr)
        end,
    },
    {
        name = 'no key is named when the repair keymap is off',
        run = function()
            local module, backend = setup {
                interweave = { repair = { keymap = false } },
            }
            local bufnr = helpers.create_buffer({ 'def add(a, b):', '    ' }, { 2, 4 })

            set_error(bufnr, 1)
            deliver_suggestion(module, backend, 'return a + b')

            local text = assert(preview_text(module, bufnr))
            helpers.expect_falsy(text:find('to fix', 1, true))

            teardown(module, bufnr)
        end,
    },
}
