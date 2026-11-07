local helpers = require 'tests.helpers'

local function virtualtext()
    helpers.ensure_runtime()
    return require 'minuet.virtualtext'
end

return {
    {
        name = 'a suggestion that repeats the text after the cursor is not displayed',
        run = function()
            local module = virtualtext()

            -- The cursor sits between two quotes, so the closing quote is
            -- already in the buffer.
            helpers.expect_falsy(module.should_display('"', '"', ''))
            helpers.expect_falsy(module.should_display(')', ')', ''))
            helpers.expect_falsy(module.should_display('end', 'end', ''))

            -- Trailing whitespace is an invisible difference.
            helpers.expect_falsy(module.should_display('foo  ', 'foo', ''))
            helpers.expect_falsy(module.should_display('foo', 'foo   ', ''))
        end,
    },
    {
        name = 'a suggestion that only shares a prefix with the text after the cursor is displayed',
        run = function()
            local module = virtualtext()

            helpers.expect_truthy(module.should_display('foobar', 'foo', ''))
            helpers.expect_truthy(module.should_display('"', '""', ''))
            helpers.expect_truthy(module.should_display('x = 1', '', ''))
        end,
    },
    {
        name = 'a multi-line suggestion counts as already present only when every line matches',
        run = function()
            local module = virtualtext()

            helpers.expect_falsy(module.should_display('foo\nbar', 'foo\nbar\nbaz', ''))
            helpers.expect_truthy(module.should_display('foo\nbar', 'foo', ''))
            helpers.expect_truthy(module.should_display('foo\nbar', 'foo\nqux', ''))
        end,
    },
    {
        name = 'a blank suggestion is not displayed',
        run = function()
            local module = virtualtext()

            helpers.expect_falsy(module.should_display('', '', ''))
            helpers.expect_falsy(module.should_display('   ', '', ''))
            helpers.expect_falsy(module.should_display('\n\t\n', '', ''))
        end,
    },
    {
        name = 'a suggestion that repeats what the user typed is not displayed',
        run = function()
            local module = virtualtext()

            helpers.expect_falsy(module.should_display('print', '', 'print'))
            helpers.expect_falsy(module.should_display('print ', '', 'print'))
            helpers.expect_truthy(module.should_display('print()', '', 'print'))
        end,
    },
    {
        name = 'a completion keeps only the part the user has not typed yet',
        run = function()
            local module = virtualtext()

            helpers.expect_equal(module.skip_typed_prefix({ 'print("hi")', 'pass' }, 'pri'), { 'nt("hi")' })
            helpers.expect_equal(module.skip_typed_prefix({ 'foobar', 'fooqux' }, 'foo'), { 'bar', 'qux' })
            -- Nothing was typed while the request was on the way.
            helpers.expect_equal(module.skip_typed_prefix({ 'foo' }, ''), { 'foo' })
            -- The typed text is not what the completion expected.
            helpers.expect_equal(module.skip_typed_prefix({ 'foo' }, 'bar'), {})
            -- A completion that the typed text exactly covers leaves nothing.
            helpers.expect_equal(module.skip_typed_prefix({ 'foo' }, 'foo'), { '' })
        end,
    },
    {
        name = 'a completion is trimmed against the buffer as it is when it is shown',
        run = function()
            helpers.setup_root_config { after_cursor_filter_length = 1 }
            local module = helpers.reload 'minuet.virtualtext'

            -- The closing quote is in the buffer now, even though it may not
            -- have been there when the request was sent.
            local bufnr = helpers.create_buffer({ 'celsius = ""' }, { 1, 11 })
            helpers.expect_equal(module.filter_at_cursor '0"', '0')
            helpers.expect_equal(module.filter_at_cursor '0', '0')

            -- What the user typed comes first.
            helpers.delete_buffer(bufnr)
            bufnr = helpers.create_buffer({ 'celsius = ' }, { 1, 10 })
            helpers.expect_equal(module.filter_at_cursor '0', '0')
            helpers.delete_buffer(bufnr)

            helpers.setup_root_config {}
        end,
    },
    {
        name = 'a completion that the buffer already holds entirely is dropped',
        run = function()
            helpers.setup_root_config { after_cursor_filter_length = 1 }
            local module = helpers.reload 'minuet.virtualtext'

            local bufnr = helpers.create_buffer({ 'celsius = ""' }, { 1, 11 })
            helpers.expect_falsy(module.filter_at_cursor '"')
            helpers.expect_falsy(module.filter_at_cursor '   ')
            helpers.delete_buffer(bufnr)

            helpers.setup_root_config {}
        end,
    },
    {
        name = 'nothing is trimmed when the filter is switched off',
        run = function()
            helpers.setup_root_config { before_cursor_filter_length = 0, after_cursor_filter_length = 0 }
            local module = helpers.reload 'minuet.virtualtext'

            local bufnr = helpers.create_buffer({ 'celsius = ""' }, { 1, 11 })
            helpers.expect_equal(module.filter_at_cursor '0"', '0"')
            helpers.delete_buffer(bufnr)

            helpers.setup_root_config {}
        end,
    },
    {
        name = 'a completion is trimmed against the lines below the cursor too',
        run = function()
            helpers.setup_root_config { after_cursor_filter_length = 1 }
            local module = helpers.reload 'minuet.virtualtext'

            local bufnr = helpers.create_buffer({ 'foo', 'bar' }, { 1, 2 })
            helpers.expect_equal(module.filter_at_cursor 'xo\nbar', 'x')
            helpers.delete_buffer(bufnr)

            helpers.setup_root_config {}
        end,
    },
}
