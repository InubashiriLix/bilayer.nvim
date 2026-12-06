local helpers = require 'tests.helpers'

helpers.ensure_runtime()

--- Read the argv that bench/repair.lua passes to `cargo check`.
---@return string[]
local function cargo_check_argv()
    local source = table.concat(vim.fn.readfile(vim.fn.getcwd() .. '/bench/repair.lua'), '\n')
    local literal = source:match 'local CARGO_CHECK_ARGS = (%b{})'
    assert(literal, 'bench/repair.lua has no CARGO_CHECK_ARGS table')
    helpers.expect_truthy(
        source:find('vim.system(CARGO_CHECK_ARGS', 1, true),
        'the cargo check must run the CARGO_CHECK_ARGS command'
    )
    local argv = {}
    for token in literal:gmatch "'([^']*)'" do
        argv[#argv + 1] = token
    end
    return argv
end

return {
    {
        name = 'bench.repair cargo check runs offline against the lockfile',
        run = function()
            -- Exact argv: the check may not download dependencies or update Cargo.lock.
            local expected = { 'cargo', 'check', '--offline', '--locked', '--message-format=json' }
            helpers.expect_equal(cargo_check_argv(), expected)
        end,
    },
}
