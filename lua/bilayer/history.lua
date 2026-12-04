local api = vim.api
local M = {}

---@class bilayer.HistoryRange
---@field before_start_row integer Zero-based, inclusive.
---@field before_end_row integer Zero-based, exclusive.
---@field after_start_row integer Zero-based, inclusive.
---@field after_end_row integer Zero-based, exclusive.
---@field before_lines string[]
---@field after_lines string[]
---@field context_before string[]
---@field context_after string[]

---@class bilayer.HistoryEvent
---@field seq integer
---@field root string
---@field path string
---@field bufnr integer
---@field changedtick_before integer
---@field changedtick_after integer
---@field before_line_count integer
---@field after_line_count integer
---@field representation 'full'|'ranges'
---@field before_lines string[]?
---@field after_lines string[]?
---@field ranges bilayer.HistoryRange[]?

---@class bilayer.HistoryBuffer
---@field token integer
---@field name string
---@field path string
---@field root string
---@field before string[]
---@field latest string[]
---@field changedtick_before integer
---@field changedtick_after integer
---@field seq integer?

---@class bilayer.HistoryEntry
---@field event bilayer.HistoryEvent
---@field chars integer
---@field before_hash string
---@field after_hash string

---@type table
local config = {}
---@type table<integer, bilayer.HistoryBuffer>
local buffers = {}
---@type bilayer.HistoryEntry[]
local events = {}
local sequence, token, total_chars = 0, 0, 0
local root_versions = {} ---@type table<string, integer>
local active_buffer = nil ---@type integer?
local group_name = 'BilayerHistory'

---@param lines string[]
---@return integer
local function text_size(lines)
    local size = 0
    for _, line in ipairs(lines) do
        size = size + #line + 1
    end
    return size
end

---@param opts table?
---@return integer, integer, integer, integer
local function limits(opts)
    opts = opts or config.history or {}
    return math.max(0, opts.max_events or 15),
        math.max(0, opts.max_total_chars or 8000),
        math.max(0, opts.max_event_chars or 2000),
        math.max(0, opts.max_buffer_chars or 1000000)
end

---@param index integer
local function remove_event(index)
    total_chars = total_chars - events[index].chars
    table.remove(events, index)
end

---@param bufnr integer
---@param invalidate boolean?
local function forget(bufnr, invalidate)
    buffers[bufnr] = nil
    if active_buffer == bufnr then
        active_buffer = nil
    end
    if invalidate then
        for index = #events, 1, -1 do
            if events[index].event.bufnr == bufnr then
                remove_event(index)
            end
        end
    end
end

---@param bufnr integer
---@return boolean
local function eligible(bufnr)
    if not config.enable or not api.nvim_buf_is_loaded(bufnr) then
        return false
    end
    if vim.bo[bufnr].buftype ~= '' or not vim.bo[bufnr].modifiable then
        return false
    end
    local _, _, _, max_buffer = limits()
    return api.nvim_buf_get_offset(bufnr, api.nvim_buf_line_count(bufnr)) <= max_buffer
end

---@param bufnr integer
---@return table?
local function identity(bufnr)
    if not eligible(bufnr) then
        return nil
    end
    local loaded, policy = pcall(require, 'bilayer.next_edit.policy')
    if not loaded then
        return nil
    end
    local ok, value = pcall(policy.check, bufnr, config)
    if ok and type(value) == 'table' and type(value.path) == 'string' and type(value.root) == 'string' then
        return value
    end
    return nil
end

---@param state bilayer.HistoryBuffer
---@param bufnr integer
---@param budget integer
---@return bilayer.HistoryEvent?, integer
local function make_event(state, bufnr, budget)
    if vim.deep_equal(state.before, state.latest) then
        return nil, 0
    end
    ---@type bilayer.HistoryEvent
    local event = {
        seq = assert(state.seq),
        root = state.root,
        path = state.path,
        bufnr = bufnr,
        changedtick_before = state.changedtick_before,
        changedtick_after = state.changedtick_after,
        before_line_count = #state.before,
        after_line_count = #state.latest,
        representation = 'full',
    }
    local size = text_size(state.before) + text_size(state.latest)
    if size <= budget then
        event.before_lines = vim.deepcopy(state.before)
        event.after_lines = vim.deepcopy(state.latest)
        return event, size
    end

    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    local ok, hunks = pcall(diff, table.concat(state.before, '\n') .. '\n', table.concat(state.latest, '\n') .. '\n', {
        result_type = 'indices',
        algorithm = 'minimal',
    })
    if not ok or type(hunks) ~= 'table' then
        return nil, 0
    end
    event.representation = 'ranges'
    event.ranges = {}
    size = 0
    for _, hunk in ipairs(hunks) do
        local before_start = hunk[1] - (hunk[2] > 0 and 1 or 0)
        local after_start = hunk[3] - (hunk[4] > 0 and 1 or 0)
        ---@type bilayer.HistoryRange
        local range = {
            before_start_row = before_start,
            before_end_row = before_start + hunk[2],
            after_start_row = after_start,
            after_end_row = after_start + hunk[4],
            before_lines = vim.list_slice(state.before, before_start + 1, before_start + hunk[2]),
            after_lines = vim.list_slice(state.latest, after_start + 1, after_start + hunk[4]),
            context_before = {},
            context_after = {},
        }
        size = size + text_size(range.before_lines) + text_size(range.after_lines)
        if size > budget then
            return nil, 0
        end
        table.insert(event.ranges, range)
    end
    if #event.ranges == 0 then
        return nil, 0
    end
    for _, range in ipairs(event.ranges) do
        local preceding = state.before[range.before_start_row]
        local following = state.before[range.before_end_row + 1]
        if preceding and size + #preceding + 1 <= budget then
            range.context_before = { preceding }
            size = size + #preceding + 1
        end
        if following and size + #following + 1 <= budget then
            range.context_after = { following }
            size = size + #following + 1
        end
    end
    return event, size
end

---@param bufnr integer
local function finalize(bufnr)
    local state = buffers[bufnr]
    if not state then
        return
    end
    local current = identity(bufnr)
    if not current or current.path ~= state.path or current.root ~= state.root then
        forget(bufnr, true)
        return
    end
    if not state.seq then
        return
    end
    local max_events, max_total, max_event = limits()
    local before_hash = vim.fn.sha256(table.concat(state.before, '\n'))
    local after_hash = vim.fn.sha256(table.concat(state.latest, '\n'))
    local cancelled = false
    if before_hash ~= after_hash then
        for index = #events, 1, -1 do
            local prior = events[index]
            if
                prior.event.bufnr == bufnr
                and prior.event.path == state.path
                and prior.event.root == state.root
                and prior.before_hash == after_hash
            then
                for newer = #events, index, -1 do
                    local entry = events[newer].event
                    if entry.bufnr == bufnr and entry.path == state.path and entry.root == state.root then
                        remove_event(newer)
                    end
                end
                cancelled = true
                break
            end
        end
    end
    if not cancelled and max_events > 0 then
        local event, chars = make_event(state, bufnr, math.min(max_event, max_total))
        if event then
            table.insert(events, { event = event, chars = chars, before_hash = before_hash, after_hash = after_hash })
            total_chars = total_chars + chars
        end
    end
    while #events > 0 and (#events > max_events or total_chars > max_total) do
        remove_event(1)
    end
    state.before = state.latest
    state.changedtick_before = state.changedtick_after
    state.seq = nil
    if active_buffer == bufnr then
        active_buffer = nil
    end
end

---Flush pending actual changes in capture order.
---@param bufnr integer?
function M.flush(bufnr)
    if not config.enable then
        return
    end
    if bufnr then
        finalize(bufnr)
        return
    end
    local pending = {} ---@type integer[]
    for buffer, state in pairs(buffers) do
        if state.seq then
            table.insert(pending, buffer)
        end
    end
    table.sort(pending, function(a, b)
        return buffers[a].seq < buffers[b].seq
    end)
    for _, buffer in ipairs(pending) do
        finalize(buffer)
    end
end

---Attach an eligible buffer without recording its initial contents.
---@param bufnr integer
function M.attach(bufnr)
    if bufnr == 0 then
        bufnr = api.nvim_get_current_buf()
    end
    local current = identity(bufnr)
    if not current then
        forget(bufnr, true)
        return
    end
    local prior = buffers[bufnr]
    if prior and prior.path == current.path and prior.root == current.root then
        return
    end
    local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
    for index = #events, 1, -1 do
        local entry = events[index]
        if entry.event.bufnr == bufnr then
            if
                entry.event.path ~= current.path
                or entry.event.root ~= current.root
                or entry.after_hash ~= vim.fn.sha256(table.concat(lines, '\n'))
            then
                forget(bufnr, true)
            end
            break
        end
    end
    token = token + 1
    local attached_token = token
    local tick = api.nvim_buf_get_changedtick(bufnr)
    buffers[bufnr] = {
        token = attached_token,
        name = api.nvim_buf_get_name(bufnr),
        path = current.path,
        root = current.root,
        before = lines,
        latest = lines,
        changedtick_before = tick,
        changedtick_after = tick,
    }
    local attached = api.nvim_buf_attach(bufnr, false, {
        on_lines = function(_, buffer, changedtick)
            local state = buffers[buffer]
            if not state or state.token ~= attached_token then
                return true
            end
            local current_identity = identity(buffer)
            if
                not current_identity
                or current_identity.path ~= state.path
                or current_identity.root ~= state.root
                or api.nvim_buf_get_name(buffer) ~= state.name
            then
                forget(buffer, true)
                return true
            end
            if active_buffer and active_buffer ~= buffer then
                finalize(active_buffer)
            end
            sequence = sequence + 1
            root_versions[state.root] = sequence
            state.seq = sequence
            state.latest = api.nvim_buf_get_lines(buffer, 0, -1, false)
            state.changedtick_after = changedtick
            active_buffer = buffer
        end,
        on_reload = function(_, buffer)
            local state = buffers[buffer]
            if state and state.token == attached_token then
                forget(buffer)
            end
        end,
        on_detach = function(_, buffer)
            local state = buffers[buffer]
            if state and state.token == attached_token then
                local invalidate = api.nvim_buf_is_valid(buffer) and api.nvim_buf_get_name(buffer) ~= state.name
                if api.nvim_buf_is_loaded(buffer) then
                    local current = identity(buffer)
                    invalidate = invalidate or not current or current.path ~= state.path or current.root ~= state.root
                    if not invalidate then
                        finalize(buffer)
                    end
                end
                forget(buffer, invalidate)
            end
        end,
    })
    if not attached then
        forget(bufnr)
    end
end

---Read independent, newest-first events from the snapshot's safe root.
---@param snapshot table
---@param opts table?
---@return bilayer.HistoryEvent[]
function M.recent(snapshot, opts)
    if not config.enable or type(snapshot) ~= 'table' or type(snapshot.root) ~= 'string' then
        return {}
    end
    M.flush()
    local loaded, policy = pcall(require, 'bilayer.next_edit.policy')
    if not loaded then
        return {}
    end
    local max_events, max_total, max_event = limits(opts)
    local result, chars = {}, 0
    local origins = {} ---@type table<integer, table|boolean>
    for index = #events, 1, -1 do
        local entry = events[index]
        local event = entry.event
        local origin = origins[event.bufnr]
        if origin == nil then
            if api.nvim_buf_is_loaded(event.bufnr) then
                origin = identity(event.bufnr) or false
            else
                origin = true
            end
            origins[event.bufnr] = origin
        end
        local stale = origin == false
            or (type(origin) == 'table' and (origin.path ~= event.path or origin.root ~= event.root))
        if stale then
            remove_event(index)
        elseif
            event.root == snapshot.root
            and (snapshot.history_seq == nil or event.seq <= snapshot.history_seq)
            and entry.chars <= max_event
        then
            local ok, allowed = pcall(policy.allowed, event.path, snapshot.root, config)
            if ok and allowed then
                if #result >= max_events or chars + entry.chars > max_total then
                    break
                end
                table.insert(result, vim.deepcopy(event))
                chars = chars + entry.chars
            end
        end
    end
    return result
end

---Return the latest captured edit sequence for a root.
---@param root string
---@return integer
function M.version(root)
    return root_versions[root] or 0
end

---Clear session history and stop capture.
function M.reset()
    config = {}
    buffers = {}
    events = {}
    root_versions = {}
    total_chars = 0
    active_buffer = nil
    pcall(api.nvim_del_augroup_by_name, group_name)
end

---Configure opt-in, memory-only history capture.
---@param opts table Whole next-edit configuration.
function M.setup(opts)
    M.reset()
    config = opts or {}
    if not config.enable then
        return
    end
    local group = api.nvim_create_augroup(group_name, { clear = true })
    api.nvim_create_autocmd({ 'BufEnter', 'BufReadPost', 'BufNewFile', 'BufFilePost' }, {
        group = group,
        callback = function(args)
            M.attach(args.buf)
        end,
    })
    api.nvim_create_autocmd({ 'InsertLeave', 'BufLeave' }, {
        group = group,
        callback = function(args)
            M.flush(args.buf)
        end,
    })
    api.nvim_create_autocmd({ 'BufUnload', 'BufWipeout', 'BufReadPre', 'BufFilePre' }, {
        group = group,
        callback = function(args)
            local invalidate = args.event == 'BufFilePre'
            local state = buffers[args.buf]
            if state and (args.event == 'BufUnload' or args.event == 'BufWipeout') then
                local current = identity(args.buf)
                invalidate = not current or current.path ~= state.path or current.root ~= state.root
                if not invalidate then
                    M.flush(args.buf)
                end
            end
            forget(args.buf, invalidate)
        end,
    })
    for _, buffer in ipairs(api.nvim_list_bufs()) do
        M.attach(buffer)
    end
end

return M
