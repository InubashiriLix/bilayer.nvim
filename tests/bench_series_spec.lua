-- Checks the shell runner that serializes benchmark repetitions. Every case
-- uses the dry run, which prints the commands and contacts no provider.

local script = vim.fn.getcwd() .. '/bench/series.sh'

---@param args string[]
---@param env table<string, string>
---@return integer exit_code
---@return string output
local function run(args, env)
    local saved = {}
    for key, value in pairs(env) do
        saved[key] = vim.env[key]
        vim.env[key] = value
    end
    local argv = { 'bash', script }
    for _, value in ipairs(args) do
        argv[#argv + 1] = value
    end
    local output = vim.fn.system(argv)
    for key, value in pairs(saved) do
        vim.env[key] = value
    end
    return vim.v.shell_error, output
end

---@param text string
---@return integer
local function count(text, needle)
    local total, start = 0, 1
    while true do
        local found = text:find(needle, start, true)
        if not found then
            return total
        end
        total = total + 1
        start = found + #needle
    end
end

return {
    {
        name = 'a dry run prints one command per repetition and runs nothing',
        run = function()
            local code, output = run(
                { 'stage2', '/tmp/project', 'dev', 'line', 'on', '2' },
                { BENCH_SERIES_DRY_RUN = '1' }
            )
            assert(code == 0, output)
            assert(count(output, 'luafile bench/run.lua') == 2, output)
            assert(output:find('BENCH_EXPERIMENT=line', 1, true), output)
            assert(output:find('BENCH_CONTEXT=on', 1, true), output)
            assert(output:find('BENCH_CONCURRENCY=1', 1, true), output)
        end,
    },
    {
        name = 'a dry run names the bank under the repository bench directory',
        run = function()
            local code, output = run(
                { 'stage2/babel', '/tmp/project', 'dev', 'args', 'off', '1' },
                { BENCH_SERIES_DRY_RUN = '1' }
            )
            assert(code == 0, output)
            assert(output:find('/bench/bank/stage2/babel', 1, true), output)
        end,
    },
    {
        name = 'a context value other than on or off is refused',
        run = function()
            local code, output = run(
                { 'stage2', '/tmp/project', 'dev', 'line', 'maybe' },
                { BENCH_SERIES_DRY_RUN = '1' }
            )
            assert(code == 2, output)
            assert(output:find('context must be on or off', 1, true), output)
        end,
    },
    {
        name = 'an unknown experiment is refused',
        run = function()
            local code, output = run(
                { 'stage2', '/tmp/project', 'dev', 'repair', 'on' },
                { BENCH_SERIES_DRY_RUN = '1' }
            )
            assert(code == 2, output)
            assert(output:find('experiment must be line, args or block', 1, true), output)
        end,
    },
    {
        name = 'too few arguments print the usage line',
        run = function()
            local code, output = run({ 'stage2', '/tmp/project', 'dev' }, { BENCH_SERIES_DRY_RUN = '1' })
            assert(code == 2, output)
            assert(output:find('usage: bench/series.sh', 1, true), output)
        end,
    },
}
