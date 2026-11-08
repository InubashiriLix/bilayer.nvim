local helpers = require 'tests.helpers'

-- The chat templates as they were before the editor context block was added.
local chat_template_without_lsp_context =
    '{{{language}}}\n{{{tab}}}\n<contextAfterCursor>\n{{{context_after_cursor}}}\n<contextBeforeCursor>\n{{{context_before_cursor}}}<cursorPosition>'
local prefix_first_template_without_lsp_context =
    '{{{language}}}\n{{{tab}}}\n<contextBeforeCursor>\n{{{context_before_cursor}}}<cursorPosition>\n<contextAfterCursor>\n{{{context_after_cursor}}}'

local lsp_context = '<editor_context>\nsymbols:\nfunction fake_symbol()\n</editor_context>'

---@param text string?
---@return table
local function make_context(text)
    return {
        lines_before = 'local before = 1',
        lines_after = 'local after = 2',
        opts = {
            is_incomplete_before = false,
            is_incomplete_after = false,
            lsp_context = text,
        },
    }
end

--- Render the first chat input message for the given context.
---@param template table Chat input template values.
---@param context table
---@return string
local function render_shot(template, context)
    local utils = require 'bilayer.utils'
    return utils.make_chat_llm_shot(context, template)[1]
end

--- Render the old template format with the same values as the current one.
---@param current table Current chat input template values.
---@param old_template string
---@param context table
---@return string
local function render_old_shot(current, old_template, context)
    local old = vim.deepcopy(current)
    old.template = old_template
    return render_shot(old, context)
end

return {
    {
        name = 'chat input leaves the prompt unchanged when no editor context is collected',
        run = function()
            helpers.setup_root_config()
            local config = require('bilayer').config

            local bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 0 })
            vim.bo[bufnr].filetype = 'lua'
            vim.bo[bufnr].expandtab = true
            vim.bo[bufnr].softtabstop = 4

            local context = make_context(nil)
            local expected = render_old_shot(config.default_chat_input, chat_template_without_lsp_context, context)
            local shot = render_shot(vim.deepcopy(config.default_chat_input), context)

            helpers.delete_buffer(bufnr)

            helpers.expect_equal(shot, expected, 'prompt without editor context must not change')
            helpers.expect_falsy(shot:find('<editor_context>', 1, true))
        end,
    },
    {
        name = 'chat input puts the collected editor context before the user code',
        run = function()
            helpers.setup_root_config()
            local config = require('bilayer').config

            local bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 0 })
            vim.bo[bufnr].filetype = 'lua'
            vim.bo[bufnr].expandtab = true
            vim.bo[bufnr].softtabstop = 4

            local context = make_context(lsp_context)
            local old_shot = render_old_shot(config.default_chat_input, chat_template_without_lsp_context, context)
            local prefix, suffix = old_shot:match '^(.-)<contextAfterCursor>(.*)$'
            helpers.expect_truthy(prefix)

            local expected = prefix .. lsp_context .. '\n<contextAfterCursor>' .. suffix
            local shot = render_shot(vim.deepcopy(config.default_chat_input), context)

            helpers.delete_buffer(bufnr)

            helpers.expect_equal(shot, expected)
            helpers.expect_match(shot, '<editor_context>')
        end,
    },
    {
        name = 'prefix-first chat input leaves the prompt unchanged when no editor context is collected',
        run = function()
            helpers.setup_root_config()
            local config = require('bilayer').config

            local bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 0 })
            vim.bo[bufnr].filetype = 'lua'
            vim.bo[bufnr].expandtab = true
            vim.bo[bufnr].softtabstop = 4

            local context = make_context(nil)
            local expected = render_old_shot(
                config.default_chat_input_prefix_first,
                prefix_first_template_without_lsp_context,
                context
            )
            local shot = render_shot(vim.deepcopy(config.default_chat_input_prefix_first), context)

            helpers.delete_buffer(bufnr)

            helpers.expect_equal(shot, expected, 'prompt without editor context must not change')
            helpers.expect_falsy(shot:find('<editor_context>', 1, true))
        end,
    },
    {
        name = 'prefix-first chat input puts the collected editor context before the user code',
        run = function()
            helpers.setup_root_config()
            local config = require('bilayer').config

            local bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 0 })
            vim.bo[bufnr].filetype = 'lua'
            vim.bo[bufnr].expandtab = true
            vim.bo[bufnr].softtabstop = 4

            local context = make_context(lsp_context)
            local old_shot = render_old_shot(
                config.default_chat_input_prefix_first,
                prefix_first_template_without_lsp_context,
                context
            )
            local prefix, suffix = old_shot:match '^(.-)<contextBeforeCursor>(.*)$'
            helpers.expect_truthy(prefix)

            local expected = prefix .. lsp_context .. '\n<contextBeforeCursor>' .. suffix
            local shot = render_shot(vim.deepcopy(config.default_chat_input_prefix_first), context)

            helpers.delete_buffer(bufnr)

            helpers.expect_equal(shot, expected)
            helpers.expect_match(shot, '<editor_context>')
        end,
    },
}
