---Thin Neovim stdio NDJSON-RPC client for the `bilayer-core` Rust daemon.
local M = {}

local uv = vim.uv or vim.loop

local state = {
    ---@type integer?
    job_id = nil,
    ---@type integer
    next_id = 0,
    ---@type string
    stdout_buf = '',
    ---@type table<integer, { on_result: fun(res: any, err: table?), on_notify?: fun(method: string, params: any) }>
    pending = {},
    ---@type string?
    binary = nil,
}

local augroup = vim.api.nvim_create_augroup('BilayerCoreClient', { clear = true })

---@return string?
local function find_binary()
    local files = vim.api.nvim_get_runtime_file('core/target/release/bilayer-core', false)
    if files and files[1] and uv.fs_stat(files[1]) then
        return files[1]
    end
    local debug_files = vim.api.nvim_get_runtime_file('core/target/debug/bilayer-core', false)
    if debug_files and debug_files[1] and uv.fs_stat(debug_files[1]) then
        return debug_files[1]
    end
    local cwd_rel = vim.fn.getcwd() .. '/core/target/release/bilayer-core'
    if uv.fs_stat(cwd_rel) then
        return cwd_rel
    end
    local cwd_dbg = vim.fn.getcwd() .. '/core/target/debug/bilayer-core'
    if uv.fs_stat(cwd_dbg) then
        return cwd_dbg
    end
    return nil
end

local function flush_pending_error(message)
    local pending = state.pending
    state.pending = {}
    for _, entry in pairs(pending) do
        if entry.on_result then
            vim.schedule(function()
                entry.on_result(nil, { code = -1, message = message })
            end)
        end
    end
end

local function handle_line(line)
    if line == '' then
        return
    end
    local ok, msg = pcall(vim.json.decode, line)
    if not ok or type(msg) ~= 'table' then
        return
    end
    if msg.id ~= nil then
        local entry = state.pending[msg.id]
        if entry then
            state.pending[msg.id] = nil
            if entry.on_result then
                vim.schedule(function()
                    entry.on_result(msg.result, msg.error)
                end)
            end
        end
    elseif type(msg.method) == 'string' and type(msg.params) == 'table' then
        local req_id = msg.params.id
        local entry = req_id and state.pending[req_id]
        if entry and entry.on_notify then
            vim.schedule(function()
                entry.on_notify(msg.method, msg.params)
            end)
        end
    end
end

---@return boolean
function M.is_running()
    return state.job_id ~= nil and state.job_id > 0
end

---@param opts? { binary_path?: string }
---@return boolean ok
---@return string? err
function M.start(opts)
    if M.is_running() then
        return true
    end
    opts = opts or {}
    local bin = opts.binary_path or state.binary or find_binary()
    if not bin then
        return false, 'bilayer-core binary not found'
    end
    state.binary = bin
    state.stdout_buf = ''

    local job_id = vim.fn.jobstart({ bin }, {
        rpc = false,
        on_stdout = function(_, data)
            if type(data) ~= 'table' then
                return
            end
            for idx, chunk in ipairs(data) do
                if idx == 1 then
                    state.stdout_buf = state.stdout_buf .. chunk
                else
                    handle_line(state.stdout_buf)
                    state.stdout_buf = chunk
                end
            end
        end,
        on_exit = function(_, code)
            state.job_id = nil
            state.stdout_buf = ''
            flush_pending_error('bilayer-core exited with code ' .. tostring(code))
        end,
    })

    if not job_id or job_id <= 0 then
        return false, 'failed to start bilayer-core'
    end
    state.job_id = job_id

    vim.api.nvim_clear_autocmds { group = augroup }
    vim.api.nvim_create_autocmd('VimLeavePre', {
        group = augroup,
        callback = function()
            M.stop()
        end,
    })
    return true
end

function M.stop()
    local job_id = state.job_id
    state.job_id = nil
    state.stdout_buf = ''
    if job_id and job_id > 0 then
        pcall(vim.fn.chanclose, job_id, 'stdin')
        pcall(vim.fn.jobstop, job_id)
    end
    flush_pending_error 'bilayer-core stopped'
end

---@param method string
---@param params table?
---@param on_result fun(result: any, err: table?)
---@param on_notify? fun(method: string, params: any)
---@return integer? req_id
function M.request(method, params, on_result, on_notify)
    if not M.is_running() then
        local ok, err = M.start()
        if not ok then
            if on_result then
                vim.schedule(function()
                    on_result(nil, { code = -1, message = err or 'not_running' })
                end)
            end
            return nil
        end
    end

    state.next_id = state.next_id + 1
    local id = state.next_id
    state.pending[id] = {
        on_result = on_result,
        on_notify = on_notify,
    }
    local payload = vim.json.encode {
        id = id,
        method = method,
        params = params or {},
    }
    vim.fn.chansend(state.job_id, payload .. '\n')
    return id
end

---@param req_id integer
function M.cancel(req_id)
    if not req_id or not M.is_running() then
        return
    end
    state.pending[req_id] = nil
    M.request('cancel', { id = req_id }, function() end)
end

---@param cb fun(result: any, err: table?)
function M.health(cb)
    return M.request('health', {}, cb)
end

---@param old_line string
---@param new_line string
---@param cb fun(result: any, err: table?)
function M.inline_diff(old_line, new_line, cb)
    return M.request('diff/inline', { old_line = old_line, new_line = new_line }, cb)
end

---@param params table
---@param cb fun(result: any, err: table?)
function M.workspace_search(params, cb)
    return M.request('workspace/search', params, cb)
end

---@param params table
---@param on_result fun(result: any, err: table?)
---@param on_delta? fun(method: string, params: any)
function M.fim(params, on_result, on_delta)
    return M.request('fim/complete', params, on_result, on_delta)
end

---@param params table
---@param cb fun(result: any, err: table?)
function M.cli_run(params, cb)
    return M.request('cli/run', params, cb)
end

return M
