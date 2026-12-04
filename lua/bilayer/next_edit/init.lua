local api = vim.api
local M = {}
local pending
local timer
local idle_job
local generation = 0
local accepted
---@class bilayer.NextEditLastRequest
---@field bufnr integer
---@field name string
---@field path string
---@field root string
---@field changedtick integer
---@field history_version integer
---@field row integer
---@field col integer
---@field at number `vim.uv.hrtime()` when the request was sent
---@field failed? boolean Whether the transport returned an error.
local stats = { requests = 0, cancelled = 0 }
local group = api.nvim_create_augroup('BilayerNextEdit', { clear = true })

---@type bilayer.NextEditLastRequest?
local last_request

local function config()
    return require('bilayer').config.next_edit
end

---Whether a cursor hold may start a prediction in this buffer.
---@param bufnr integer
---@return boolean
local function prefetch_allowed(bufnr)
    local opts = config()
    if
        not opts.enable
        or not opts.prefetch_on_cursor_hold
        or bufnr ~= api.nvim_get_current_buf()
        or not api.nvim_buf_is_valid(bufnr)
        or not api.nvim_buf_is_loaded(bufnr)
        or vim.bo[bufnr].buftype ~= ''
        or not vim.bo[bufnr].modifiable
        or api.nvim_buf_get_name(bufnr) == ''
    then
        return false
    end
    local cursor = api.nvim_win_get_cursor(0)
    local changedtick = api.nvim_buf_get_changedtick(bufnr)
    if
        last_request
        and last_request.bufnr == bufnr
        and last_request.name == api.nvim_buf_get_name(bufnr)
        and last_request.changedtick == changedtick
        and last_request.history_version == require('bilayer.history').version(last_request.root)
        and last_request.row == cursor[1]
        and last_request.col == cursor[2]
        and not last_request.failed
    then
        local identity = require('bilayer.next_edit.policy').check(bufnr, opts)
        if not identity or (identity.root == last_request.root and identity.path == last_request.path) then
            return false
        end
    end
    return last_request == nil or (vim.uv.hrtime() - last_request.at) / 1e6 >= (opts.prefetch_cooldown_ms or 0)
end

---Invalidate any queued or running prediction.
---@param keep_last_request? boolean
---@param keep_idle_job? boolean
function M.cancel(keep_last_request, keep_idle_job)
    generation = generation + 1
    accepted = nil
    if not keep_last_request then
        last_request = nil
    end
    if idle_job and not keep_idle_job then
        pcall(idle_job.cancel, idle_job)
        idle_job = nil
    end
    if timer then
        if not timer:is_closing() then
            timer:stop()
            timer:close()
        end
        timer = nil
    end
    local active = pending
    pending = nil
    if active then
        if active.timeout and not active.timeout:is_closing() then
            active.timeout:stop()
            active.timeout:close()
        end
        if active.cancel_retrieval then
            pcall(active.cancel_retrieval)
        end
        if active.cancel_request then
            pcall(active.cancel_request)
        end
        stats.cancelled = stats.cancelled + 1
    end
end

---@param bufnr integer
---@param cursor_hold? boolean
local function schedule(bufnr, cursor_hold)
    if cursor_hold and not prefetch_allowed(bufnr) then
        return
    end
    local follow_up = accepted
        and accepted.bufnr == bufnr
        and api.nvim_buf_is_loaded(bufnr)
        and accepted.changedtick == api.nvim_buf_get_changedtick(bufnr)
        and accepted
    M.cancel(nil, cursor_hold)
    if not config().enable or not (config().auto_trigger or follow_up or cursor_hold) then
        return
    end
    accepted = follow_up
    local ticket = generation
    timer = vim.defer_fn(function()
        if ticket ~= generation then
            return
        end
        timer = nil
        if bufnr == api.nvim_get_current_buf() then
            M.predict()
        end
    end, config().debounce)
end

---Check the source snapshot and all retrieved evidence.
---@param snapshot table
---@return boolean
function M.current(snapshot)
    if
        not config().enable
        or (snapshot.runtime_generation ~= nil and snapshot.runtime_generation ~= generation)
        or not require('bilayer.next_edit.protocol').current(snapshot, config())
    then
        return false
    end
    local has_history = snapshot.history_events and #snapshot.history_events > 0
    local has_evidence = snapshot.evidence and #snapshot.evidence > 0
    local has_attention = snapshot.attention_context ~= nil
    if has_history then
        local visible = require('bilayer.history').recent(snapshot, config().history)
        local by_seq = {}
        for _, event in ipairs(visible) do
            by_seq[event.seq] = event
        end
        for _, event in ipairs(snapshot.history_events) do
            if not vim.deep_equal(by_seq[event.seq], event) then
                return false
            end
        end
    end
    if has_evidence then
        local ok, retrieval = pcall(require, 'bilayer.next_edit.retrieval')
        if not ok or not retrieval.current(snapshot.evidence, config()) then
            return false
        end
    end
    if has_attention and not require('bilayer.next_edit.attention').current(snapshot.attention_context, snapshot, config()) then
        return false
    end
    -- Recheck the source after validating dependent buffers or files.
    if (has_history or has_evidence or has_attention)
        and not require('bilayer.next_edit.protocol').current(snapshot, config()) then
        return false
    end
    return config().enable and (snapshot.runtime_generation == nil or snapshot.runtime_generation == generation)
end

---Predict a bounded edit for the current file without applying it.
function M.predict()
    M.cancel()
    local opts = config()
    if not opts.enable or require('bilayer.utils').completion_menu_visible() then
        return
    end

    local protocol = require 'bilayer.next_edit.protocol'
    local history = require 'bilayer.history'
    local bufnr = api.nvim_get_current_buf()
    history.attach(bufnr)
    history.flush(bufnr)
    local snapshot, err = protocol.snapshot(bufnr, opts)
    if not snapshot then
        stats.reason = err
        return
    end

    require('bilayer.duet').action.dismiss()
    require('bilayer.duet.backends.common').terminate_all_jobs()
    local ticket = generation
    snapshot.runtime_generation = ticket
    local started = vim.uv.hrtime()
    local events = history.recent(snapshot, opts.history)
    snapshot.history_seq = 0
    for _, event in ipairs(events) do
        snapshot.history_seq = math.max(snapshot.history_seq, event.seq)
    end
    local priority_paths
    if opts.working_set and opts.working_set.enable then
        local ok, selection = pcall(function()
            local attention = require 'bilayer.next_edit.attention'
            local recent = opts.attention and opts.attention.enable and attention.collect(snapshot, opts) or nil
            return require('bilayer.next_edit.working_set').select(snapshot, events, recent, opts)
        end)
        if ok and type(selection) == 'table' and selection.state == 'ready' then
            priority_paths = selection.files
        end
    end
    pending = { snapshot = snapshot }
    local active = pending
    active.timeout = vim.defer_fn(function()
        if pending == active then
            if last_request and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick then
                last_request.failed = true
            end
            M.cancel(true)
            stats.reason = 'prediction timed out'
        end
    end, opts.timeout_ms)

    local function complete(text, request_err, metadata)
        if ticket ~= generation or pending ~= active then
            return
        end
        if active.timeout and not active.timeout:is_closing() then
            active.timeout:stop()
            active.timeout:close()
        end
        pending = nil
        stats.elapsed_ms = (vim.uv.hrtime() - started) / 1e6
        stats.metadata = metadata
        if request_err then
            if last_request and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick then
                last_request.failed = true
            end
            stats.reason = request_err
            return
        end
        if api.nvim_get_current_buf() ~= bufnr or not M.current(snapshot) then
            if last_request and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick then
                last_request.failed = true
            end
            stats.reason = 'stale prediction'
            return
        end
        local prediction, parse_err = protocol.parse(text, snapshot, opts)
        if not prediction then
            if last_request and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick then
                last_request.failed = true
            end
            stats.reason = parse_err
            return
        end
        if prediction.none then
            stats.reason = 'no follow-up edit'
            return
        end
        local shown = require('bilayer.duet').present(snapshot, prediction, function()
            history.flush(bufnr)
            if config().enable then
                accepted = { bufnr = bufnr, changedtick = api.nvim_buf_get_changedtick(bufnr) }
                schedule(bufnr)
            end
        end)
        if not shown then
            if last_request and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick then
                last_request.failed = true
            end
            stats.reason = 'stale prediction'
            return
        end
        stats.reason = 'preview'
    end

    local function send(evidence)
        if ticket ~= generation or pending ~= active then
            return
        end
        -- Keep the original cutoff while rechecking current history policy.
        local visible = history.recent(snapshot, opts.history)
        local by_seq = {}
        for _, event in ipairs(visible) do
            by_seq[event.seq] = event
        end
        local safe_events = {}
        for _, event in ipairs(events) do
            if by_seq[event.seq] and vim.deep_equal(by_seq[event.seq], event) then
                safe_events[#safe_events + 1] = event
            end
        end
        local selected = evidence
        if opts.working_set and opts.working_set.enable then
            local ok, candidates = pcall(function()
                return require('bilayer.next_edit.sites').select(
                    snapshot,
                    safe_events,
                    require 'bilayer.next_edit.workspace_index',
                    opts
                )
            end)
            if ok and type(candidates) == 'table' and #candidates > 0 then
                local max_items = tonumber(opts.retrieval and opts.retrieval.max_items)
                local max_chars = tonumber(opts.retrieval and opts.retrieval.max_chars)
                local max_sites = tonumber(opts.working_set.max_candidates)
                local site_chars = tonumber(opts.working_set.max_chars)
                if not max_items or max_items ~= max_items then
                    max_items = 6
                end
                if not max_chars or max_chars ~= max_chars then
                    max_chars = 6000
                end
                if not max_sites or max_sites ~= max_sites then
                    max_sites = 3
                end
                if not site_chars or site_chars ~= site_chars then
                    site_chars = 3000
                end
                max_items = math.max(0, math.floor(math.min(32, max_items)))
                max_chars = math.max(0, math.floor(math.min(60000, max_chars)))
                local candidate_limit = math.max(0, math.floor(math.min(2, max_sites, max_items)))
                local candidate_bytes = math.max(0, math.floor(math.min(site_chars, max_chars / 3)))
                local count, bytes, seen = 0, 0, {}
                selected = {}
                for _, item in ipairs(candidates) do
                    if count >= candidate_limit then
                        break
                    end
                    if
                        type(item.path) == 'string'
                        and type(item.text) == 'string'
                        and bytes + #item.text <= candidate_bytes
                    then
                        selected[#selected + 1] = item
                        bytes = bytes + #item.text
                        count = count + 1
                        seen[item.path .. '\000' .. item.text] = true
                    end
                end
                for _, item in ipairs(evidence) do
                    if #selected >= max_items then
                        break
                    end
                    if
                        type(item.path) == 'string'
                        and type(item.text) == 'string'
                        and bytes + #item.text <= max_chars
                    then
                        local key = item.path .. '\000' .. item.text
                        if not seen[key] then
                            selected[#selected + 1] = item
                            bytes = bytes + #item.text
                            seen[key] = true
                        end
                    end
                end
            end
        end
        snapshot.history_events = safe_events
        snapshot.evidence = selected
        if not M.current(snapshot) then
            if ticket == generation and pending == active then
                M.cancel()
                stats.reason = 'stale prediction'
            end
            return
        end
        if ticket ~= generation or pending ~= active then
            return
        end
        local request = require 'bilayer.next_edit.request'
        local ok, cancel_or_error = pcall(function()
            local attention = require 'bilayer.next_edit.attention'
            local attention_ctx = opts.attention and opts.attention.enable and attention.collect(snapshot, opts) or nil
            snapshot.attention_context = attention_ctx
            local body = request.build(snapshot, safe_events, selected, opts, attention_ctx)
            if ticket ~= generation or pending ~= active then
                return nil
            end
            stats.requests = stats.requests + 1
            last_request = {
                bufnr = snapshot.bufnr,
                name = api.nvim_buf_get_name(snapshot.bufnr),
                path = snapshot.path,
                root = snapshot.root,
                changedtick = snapshot.changedtick,
                history_version = history.version(snapshot.root),
                row = snapshot.cursor[1],
                col = snapshot.cursor[2],
                at = vim.uv.hrtime(),
            }
            return request.start(body, opts, complete, nil, function()
                return ticket == generation
                    and pending == active
                    and api.nvim_get_current_buf() == bufnr
                    and M.current(snapshot)
            end)
        end)
        if ok then
            if ticket ~= generation or pending ~= active then
                if type(cancel_or_error) == 'function' then
                    pcall(cancel_or_error)
                end
            else
                active.cancel_request = cancel_or_error
            end
        else
            complete(nil, 'could not build request')
        end
    end

    local available, retrieval = pcall(require, 'bilayer.next_edit.retrieval')
    if opts.retrieval.enable and available then
        local ok, cancel_or_error = pcall(retrieval.collect, snapshot, events, opts, send, priority_paths)
        if ok then
            if ticket ~= generation or pending ~= active then
                if type(cancel_or_error) == 'function' then
                    pcall(cancel_or_error)
                end
            else
                active.cancel_retrieval = cancel_or_error
            end
        else
            complete(nil, 'could not collect evidence')
        end
    else
        send {}
    end
end

---@return table
function M.status()
    return vim.tbl_extend('force', vim.deepcopy(stats), { pending = pending ~= nil })
end

function M.setup()
    M.cancel()
    require('bilayer.context.edits').reset()
    api.nvim_clear_autocmds { group = group }
    local history = require 'bilayer.history'
    history.setup(config())
    require('bilayer.next_edit.attention').setup(config())
    local working = config().working_set
    if config().enable and working and working.enable then
        local index = require 'bilayer.next_edit.workspace_index'
        index.setup(config())
        if working.idle_prepare ~= false then
            api.nvim_create_autocmd('CursorHold', {
                group = group,
                callback = function(info)
                    if
                        pending
                        or info.buf ~= api.nvim_get_current_buf()
                        or api.nvim_get_mode().mode ~= 'n'
                        or not config().enable
                    then
                        return
                    end
                    local opts = config()
                    local snapshot = require('bilayer.next_edit.protocol').snapshot(info.buf, opts)
                    if not snapshot then
                        return
                    end
                    history.attach(info.buf)
                    history.flush(info.buf)
                    local events = history.recent(snapshot, opts.history)
                    local attention = require 'bilayer.next_edit.attention'
                    local recent = opts.attention and opts.attention.enable and attention.collect(snapshot, opts) or nil
                    local ok, selection =
                        pcall(require('bilayer.next_edit.working_set').select, snapshot, events, recent, opts)
                    if idle_job then
                        pcall(idle_job.cancel, idle_job)
                        idle_job = nil
                    end
                    if ok and type(selection) == 'table' then
                        local staged, job = pcall(index.stage, snapshot, selection.files or {}, opts)
                        if staged then
                            idle_job = job
                        end
                    end
                end,
            })
        end
    else
        local index = package.loaded['bilayer.next_edit.workspace_index']
        if index then
            index.reset()
        end
    end
    api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, {
        group = group,
        callback = function(info)
            schedule(info.buf)
        end,
    })
    if config().prefetch_on_cursor_hold then
        api.nvim_create_autocmd({ 'CursorHold', 'CursorHoldI' }, {
            group = group,
            callback = function(info)
                schedule(info.buf, true)
            end,
        })
    end
    api.nvim_create_autocmd({ 'BufLeave', 'BufUnload', 'BufWipeout' }, {
        group = group,
        callback = function()
            M.cancel()
        end,
    })
end

M.action = {
    predict = M.predict,
    apply = function()
        require('bilayer.duet').action.apply()
    end,
    dismiss = function()
        require('bilayer.duet').action.dismiss()
    end,
    enable = function()
        config().enable = true
        M.setup()
        require('bilayer.duet.edits').setup()
    end,
    disable = function()
        config().enable = false
        M.cancel()
        require('bilayer.duet').action.dismiss()
        require('bilayer.history').reset()
        require('bilayer.next_edit.attention').disable()
        local index = package.loaded['bilayer.next_edit.workspace_index']
        if index then
            index.reset()
        end
        require('bilayer.context.edits').reset()
        require('bilayer.duet.edits').setup()
    end,
}

return M
