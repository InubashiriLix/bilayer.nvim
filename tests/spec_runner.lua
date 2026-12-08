---Run one spec file's cases and exit non-zero when any case fails.
---
---Each `tests/*_spec.lua` file returns a list of `{ name, run }` cases; loading the
---file alone only registers them, it does not run them.
---
---Usage:
---  nvim --headless -u NONE --cmd "set rtp+=." -l tests/spec_runner.lua -- tests/foo_spec.lua

local root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(root)
package.path = table.concat({
    root .. '/?.lua',
    root .. '/?/init.lua',
    root .. '/lua/?.lua',
    root .. '/lua/?/init.lua',
    root .. '/tests/?.lua',
    root .. '/tests/?/init.lua',
    package.path,
}, ';')

local spec
for _, value in ipairs(arg) do
    if value:match '_spec%.lua$' then
        spec = value
    end
end
assert(spec, 'pass a spec path, for example tests/next_edit_protocol_spec.lua')

local cases = dofile(root .. '/' .. spec)
local failed = 0
for _, case in ipairs(cases) do
    -- Timers scheduled by an earlier case can fire on a stale loop clock.
    vim.uv.update_time()
    local ok, err = xpcall(case.run, debug.traceback)
    if ok then
        print('PASS ' .. case.name)
    else
        failed = failed + 1
        print('FAIL ' .. case.name .. '\n' .. tostring(err))
    end
end
print(('done: %d case(s), %d failed'):format(#cases, failed))
if failed > 0 then
    vim.cmd 'cq'
end
