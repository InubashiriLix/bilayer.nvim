-- Run with nvim --headless -u NONE -i NONE -n -l bench/rescore_saved.lua.
local dir = vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2))
package.path = dir .. '/?.lua;' .. package.path
local rescore = require 'rescore'
local input = vim.env.BENCH_RESCORE_INPUT or dir .. '/results'
local output = assert(vim.env.BENCH_RESCORE_OUTPUT, 'BENCH_RESCORE_OUTPUT must name a new directory')
assert(vim.uv.fs_stat(output) == nil, 'rescore output must not already exist')
local files = vim.fn.glob(input .. '/args*.json', false, true)
table.sort(files)
assert(#files > 0, 'no saved args runs found')
local scorer_hash = vim.fn.sha256(table.concat({
    vim.fn.sha256(table.concat(vim.fn.readfile(dir .. '/scoring.lua', 'b'), '\n')),
    vim.fn.sha256(table.concat(vim.fn.readfile(dir .. '/rescore.lua', 'b'), '\n')),
}, '\n'))
local summaries = {}
for _, path in ipairs(files) do
    local text = table.concat(vim.fn.readfile(path, 'b'), '\n')
    local run = vim.json.decode(text)
    local rescored = rescore.args(run, vim.fn.sha256(text), scorer_hash)
    rescored.source = vim.fn.fnamemodify(path, ':p')
    summaries[#summaries + 1] = { name = vim.fs.basename(path), result = rescored }
end
vim.fn.mkdir(output, 'p')
local lines = {
    '# Offline rescoring of saved argument completions',
    '',
    'No answers were generated or filtered. Each row is one saved run, not a paired context comparison.',
    '',
    '| Saved run | Cases | Original matches | Exact with closing `)` | Arguments match | Request failures |',
    '| --- | ---: | ---: | ---: | ---: | ---: |',
}
for _, item in ipairs(summaries) do
    local result = item.result
    vim.fn.writefile({ vim.json.encode(result) }, output .. '/' .. item.name .. '.rescored.json')
    lines[#lines + 1] = ('| %s | %d | %d | %d | %d | %d |'):format(
        item.name,
        result.n_cases,
        result.original_matched,
        result.matched,
        result.arguments_match,
        result.request_failures
    )
end
vim.fn.writefile(lines, output .. '/SUMMARY.md')
print(('Re-scored %d saved runs into %s; no API calls.'):format(#summaries, output))
vim.cmd 'qa!'
