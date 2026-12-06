local helpers = require 'tests.helpers'

helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path

local scoring = require 'scoring'

return {
    {
        name = 'bench.scoring.first_line skips blank leading lines',
        run = function()
            helpers.expect_equal(scoring.first_line '\n  \n\tfoo(bar)\nsecond', '\tfoo(bar)')
            helpers.expect_equal(scoring.first_line '', nil)
        end,
    },
    {
        name = 'bench.scoring.block_lines trims indentation and blank edges',
        run = function()
            helpers.expect_equal(scoring.block_lines '\n    let a = 1;\n      b();\n\n', { 'let a = 1;', 'b();' })
        end,
    },
    {
        name = 'bench.scoring.args requires the closing paren for an exact match',
        run = function()
            local exact = scoring.args('bar)\n', 'bar')
            helpers.expect_equal(exact.match, true)
            helpers.expect_equal(exact.arguments_match, true)
            helpers.expect_equal(exact.got, 'bar)')
            helpers.expect_equal(exact.closed, true)

            local open = scoring.args('bar', 'bar')
            helpers.expect_equal(open.match, false)
            helpers.expect_equal(open.arguments_match, true)
            helpers.expect_equal(open.closed, false)
        end,
    },
    {
        name = 'bench.scoring.args keeps nested calls balanced',
        run = function()
            local exact = scoring.args('Foo::new())\n', 'Foo::new()')
            helpers.expect_equal(exact.match, true)
            helpers.expect_equal(exact.arguments_match, true)

            local open = scoring.args('Foo::new()', 'Foo::new()')
            helpers.expect_equal(open.match, false)
            helpers.expect_equal(open.arguments_match, true)
        end,
    },
    {
        name = 'bench.scoring.args ignores text after the call and counts wrong text as a miss',
        run = function()
            local trailing = scoring.args('bar) then something else', 'bar')
            helpers.expect_equal(trailing.match, true)

            local wrong = scoring.args('baz)', 'bar')
            helpers.expect_equal(wrong.match, false)
            helpers.expect_equal(wrong.arguments_match, false)

            local extra_open = scoring.args('(bar)', 'bar')
            helpers.expect_equal(extra_open.match, false)
            helpers.expect_equal(extra_open.arguments_match, false)
        end,
    },
    {
        name = 'bench.scoring.args skips a parenthesis inside a string',
        run = function()
            local exact = scoring.args('"a)")', '"a)"')
            helpers.expect_equal(exact.match, true)
            helpers.expect_equal(exact.arguments_match, true)
        end,
    },
}
