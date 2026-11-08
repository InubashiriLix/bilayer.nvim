local helpers = require 'tests.helpers'

local function common()
    return require 'bilayer.backends.common'
end

local function virtualtext()
    helpers.ensure_runtime()
    return require 'bilayer.virtualtext'
end

return {
    {
        name = 'the backend filter cannot trim a quote that was not there when the request was sent',
        run = function()
            helpers.setup_root_config { after_cursor_filter_length = 1 }
            local module = virtualtext()
            local utils = require 'bilayer.utils'

            -- The cursor sits on the last character, so nothing follows it but
            -- that character.
            local bufnr = helpers.create_buffer({ 'celsius = x' }, { 1, 10 })

            local stale_context = utils.get_context(utils.make_cmp_context())
            local filtered = common().filter_context_sequences_in_items({ '0"' }, stale_context)[1]

            -- Nothing here duplicates what follows the cursor, so nothing is
            -- trimmed and the closing quote survives.
            helpers.expect_equal(filtered, '0"')

            -- The user turns that character into a pair of quotes while the
            -- request is in flight.
            vim.api.nvim_buf_set_text(0, 0, 10, 0, 11, { '""' })
            helpers.expect_equal(vim.api.nvim_get_current_line(), 'celsius = ""')

            -- Filtered again against the buffer as it is now, the quote the
            -- buffer already holds is removed.
            helpers.expect_equal(module.filter_at_cursor(filtered), '0')

            helpers.delete_buffer(bufnr)
            helpers.setup_root_config {}
        end,
    },
    {
        name = 'a closing bracket that follows the cursor is trimmed as well',
        run = function()
            helpers.setup_root_config { after_cursor_filter_length = 1 }
            local module = virtualtext()

            local bufnr = helpers.create_buffer({ 'call()' }, { 1, 5 })
            helpers.expect_equal(module.filter_at_cursor 'foo)', 'foo')

            helpers.delete_buffer(bufnr)
            helpers.setup_root_config {}
        end,
    },
}
