local M = {}
local utils = require 'bilayer.utils'

-- Currently running completion jobs, basically forked curl processes.
M.current_jobs = {}
M.document_jobs = {}

---@type table<integer, boolean>
local aborted_pids = {}

---Return whether `job` was deliberately terminated by Bilayer and clear its flag.
---@param job? vim.SystemObj
---@return boolean
function M.consume_aborted(job)
    local pid = job and job.pid
    if not pid then
        return false
    end
    local was_aborted = aborted_pids[pid] == true
    aborted_pids[pid] = nil
    return was_aborted
end

---@param job vim.SystemObj
function M.register_job(job, group)
    local jobs = group == 'document' and M.document_jobs or M.current_jobs
    table.insert(jobs, job)
    utils.notify('Registered completion job', 'debug')
end

---@param job vim.SystemObj
function M.remove_job(job, group)
    local jobs = group == 'document' and M.document_jobs or M.current_jobs
    for i, j in ipairs(jobs) do
        if j.pid == job.pid then
            table.remove(jobs, i)
            utils.notify('Completion job ' .. job.pid .. ' finished and removed from current_jobs', 'debug')
            break
        end
    end
end

---@param job vim.SystemObj
local function terminate_job(job)
    local ok = pcall(job.kill, job, 'sigterm')
    if not ok then
        utils.notify('Failed to terminate completion job ' .. job.pid, 'warn', vim.log.levels.WARN)
        return false
    end

    utils.notify('Terminate completion job ' .. job.pid, 'debug')

    return true
end

function M.terminate_all_jobs()
    for _, job in ipairs(M.current_jobs) do
        if job.pid then
            aborted_pids[job.pid] = true
        end
        terminate_job(job)
    end

    M.current_jobs = {}
end

function M.terminate_document_jobs()
    for _, job in ipairs(M.document_jobs) do
        if job.pid then
            aborted_pids[job.pid] = true
        end
        terminate_job(job)
    end
    M.document_jobs = {}
end

---@class bilayer.JobHandlers
---@field on_exit fun(job: vim.SystemObj, result: vim.SystemCompleted)
---@field on_spawn_error? fun()
---@field on_stdout? fun(chunk: string) Called with output as it arrives. The
---output is then no longer collected into the exit result.

---@param command string
---@param args string[]
---@param handlers bilayer.JobHandlers
---@return vim.SystemObj?
function M.start_job(command, args, handlers)
    local cmd = { command }
    vim.list_extend(cmd, args)

    ---@type vim.SystemObj?
    local job
    local finished = false

    ---@type vim.SystemOpts
    local opts = { text = true }

    local on_stdout = handlers.on_stdout
    local job_group = handlers.job_group
    if on_stdout then
        opts.stdout = function(_, data)
            if finished or not data then
                return
            end

            on_stdout(data)
        end
    end

    local ok, result = pcall(
        vim.system,
        cmd,
        opts,
        vim.schedule_wrap(function(out)
            if not job then
                return
            end

            finished = true
            M.remove_job(job, job_group)
            handlers.on_exit(job, out)
        end)
    )

    if not ok then
        utils.notify('Failed to start completion job: ' .. result, 'error', vim.log.levels.ERROR)
        if handlers.on_spawn_error then
            handlers.on_spawn_error()
        end
        return nil
    end

    ---@cast result vim.SystemObj
    job = result
    M.register_job(result, job_group)

    return job
end

---@param items_raw string?
---@param provider string
---@return table<string>
function M.parse_completion_items(items_raw, provider)
    local success, items_table = pcall(vim.split, items_raw, '<endCompletion>')
    if not success then
        utils.notify('Failed to parse ' .. provider .. "'s content text", 'error', vim.log.levels.INFO)
        return {}
    end

    return items_table
end

function M.filter_context_sequences_in_items(items, context)
    items = vim.tbl_map(function(x)
        return utils.filter_text(x, context)
    end, items)

    return items
end

---@param str_list string[]
---@return table
function M.create_chat_messages_from_list(str_list)
    local result = {}
    local roles = { 'user', 'assistant' }
    for i, content in ipairs(str_list) do
        table.insert(result, { role = roles[(i - 1) % 2 + 1], content = content })
    end
    return result
end

---@param transform fun(data: { end_point: string, headers: table, body: table })[]?
---@param end_point string
---@param headers table
---@param body table
---@return { end_point: string, headers: table, body: table }
function M.apply_transforms(transform, end_point, headers, body)
    local transformed_data = {
        end_point = end_point,
        headers = headers,
        body = body,
    }

    for _, fun in ipairs(transform or {}) do
        transformed_data = fun(transformed_data)
    end

    return transformed_data
end

return M
