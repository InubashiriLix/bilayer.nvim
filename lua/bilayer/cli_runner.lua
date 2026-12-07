---Async runner for local CLI AI agents (`gemini`, `opencode`, `codex`, or custom `cmd`).
local M = {}

local PRESETS = {
    gemini = function(opts)
        local cmd = { 'gemini', '-p', '', '--approval-mode', 'plan' }
        if type(opts.model) == 'string' and opts.model ~= '' then
            table.insert(cmd, '-m')
            table.insert(cmd, opts.model)
        end
        return cmd
    end,
    opencode = function(opts)
        local cmd = { 'opencode', 'run' }
        if type(opts.model) == 'string' and opts.model ~= '' then
            table.insert(cmd, '-m')
            table.insert(cmd, opts.model)
        end
        return cmd
    end,
    codex = function(opts)
        local cmd = { 'codex', 'exec', '--skip-git-repo-check', '-' }
        if type(opts.model) == 'string' and opts.model ~= '' then
            table.insert(cmd, '-m')
            table.insert(cmd, opts.model)
        end
        return cmd
    end,
}

---Build the argv list from `opts.cmd` or `opts.preset` plus `opts.extra_args`.
---@param opts table?
---@return string[]? argv
---@return string? err
function M.build_command(opts)
    opts = opts or {}
    local argv
    if type(opts.cmd) == 'table' and vim.islist(opts.cmd) and #opts.cmd > 0 then
        argv = vim.deepcopy(opts.cmd)
    else
        local preset_name = opts.preset or 'gemini'
        local builder = PRESETS[preset_name]
        if not builder then
            return nil, 'unknown_cli_preset'
        end
        argv = builder(opts)
    end
    if type(opts.extra_args) == 'table' then
        for _, arg in ipairs(opts.extra_args) do
            if type(arg) == 'string' and arg ~= '' then
                argv[#argv + 1] = arg
            end
        end
    end
    return argv
end

---Strip surrounding Markdown code fences when a CLI wraps JSON or code in ```...```.
---@param text string?
---@return string
function M.strip_code_fence(text)
    if type(text) ~= 'string' then
        return ''
    end
    local trimmed = vim.trim(text)
    local inner = trimmed:match '^```[%w_-]*\n(.*)\n```$'
    if inner then
        return vim.trim(inner)
    end
    return trimmed
end

---Run a local CLI command asynchronously with `prompt` on stdin.
---@param prompt string
---@param opts table?
---@param callback fun(stdout: string?, err: string?)
---@return fun() cancel
function M.run(prompt, opts, callback)
    opts = opts or {}
    local argv, cmd_err = M.build_command(opts)
    if not argv then
        vim.schedule(function()
            callback(nil, cmd_err)
        end)
        return function() end
    end

    local cancelled = false
    local obj
    local ok_spawn, spawned = pcall(vim.system, argv, {
        stdin = prompt,
        text = true,
        cwd = opts.cwd,
        env = opts.env,
        timeout = opts.timeout_ms or 20000,
    }, function(res)
        vim.schedule(function()
            if cancelled then
                return
            end
            if not res or res.code ~= 0 then
                local msg = (res and res.stderr and vim.trim(res.stderr) ~= '' and vim.trim(res.stderr))
                    or ('cli_exit_' .. tostring(res and res.code or 'unknown'))
                callback(nil, msg)
                return
            end
            callback(res.stdout or '', nil)
        end)
    end)

    if not ok_spawn or not spawned then
        vim.schedule(function()
            if not cancelled then
                callback(nil, 'cli_spawn_failed')
            end
        end)
        return function()
            cancelled = true
        end
    end
    obj = spawned

    return function()
        cancelled = true
        pcall(function()
            if obj and not obj:is_closing() then
                obj:kill(9)
            end
        end)
    end
end

return M
