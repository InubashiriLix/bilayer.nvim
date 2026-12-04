---Rank a small set of files that likely relate to the current edit.
---
---Actual recent edits come first, newest first. Optional attention buffers come
---next, in their recorded order. Every path is checked against the snapshot
---root and the policy, duplicates and the current file are dropped, and the
---result is deterministic.
local M = {}
local policy = require 'bilayer.next_edit.policy'

---@class bilayer.next_edit.WorkingSet
---@field state 'ready'|'disabled'|'empty'|'invalid_snapshot'
---@field root string
---@field files string[] Absolute paths, ranked.
---@field paths string[] Root-relative paths in the same order.
---@field reasons ('edit'|'attention')[]

---@param opts table?
---@return {enable: boolean, max_files: integer}
local function settings(opts)
    local source = type(opts) == 'table' and opts.working_set or nil
    source = type(source) == 'table' and source or {}
    local value = tonumber(source.max_files)
    if not value or value ~= value then
        value = 6
    end
    return {
        enable = source.enable == true,
        max_files = math.max(0, math.min(32, math.floor(value))),
    }
end

---@param root string
---@return string?
local function root_prefix(root)
    if type(root) ~= 'string' or root:sub(1, 1) ~= '/' or root:find '[%z\r\n]' then
        return nil
    end
    return root == '/' and '/' or root:gsub('/+$', '') .. '/'
end

---@param root string
---@param path string
---@return string?
local function relative(root, path)
    local prefix = root_prefix(root)
    if not prefix then
        return nil
    end
    local normalized = path
    local ok, value = pcall(vim.fs.normalize, path)
    if ok and type(value) == 'string' then
        normalized = value
    end
    if normalized == root then
        return nil
    end
    if normalized:sub(1, #prefix) ~= prefix then
        return nil
    end
    return normalized:sub(#prefix + 1)
end

---@param root string
---@param value any
---@return string?
local function absolute(root, value)
    if type(value) ~= 'string' or value == '' or #value > 4096 or value:find '[%z\r\n]' then
        return nil
    end
    if value:sub(1, 1) ~= '/' then
        if value:sub(1, 1) == '-' then
            return nil
        end
        value = root .. '/' .. value
    end
    local ok, normalized = pcall(vim.fs.normalize, value)
    if not ok or type(normalized) ~= 'string' then
        return nil
    end
    if not relative(root, normalized) then
        return nil
    end
    return normalized
end

---@param root string
---@param path string
---@param opts table
---@return boolean
local function allowed(root, path, opts)
    local ok, value = pcall(policy.allowed, path, root, opts)
    return ok and value == true
end

---@param snapshot table
---@param root string
---@param event table
---@param max_seq number?
---@param changedtick number?
---@return boolean
local function usable_event(snapshot, root, event, max_seq, changedtick)
    if type(event) ~= 'table' then
        return false
    end
    if type(event.seq) ~= 'number' or event.seq ~= event.seq then
        return false
    end
    if max_seq and event.seq > max_seq then
        return false
    end
    if type(event.path) ~= 'string' or event.root ~= root then
        return false
    end
    if
        event.path == snapshot.path
        and type(event.changedtick_after) == 'number'
        and changedtick
        and event.changedtick_after > changedtick
    then
        return false
    end
    return true
end

---@return bilayer.next_edit.WorkingSet
local function empty(state, root)
    return { state = state, root = root or '', files = {}, paths = {}, reasons = {} }
end

---Select a bounded, ordered working set for a snapshot.
---
---@param snapshot bilayer.NextEditSnapshot
---@param events table[]? Newest-first actual edit events.
---@param attention table? Result of `bilayer.next_edit.attention.collect`.
---@param opts table? Whole next-edit configuration; reads `working_set`.
---@return bilayer.next_edit.WorkingSet
function M.select(snapshot, events, attention, opts)
    if type(snapshot) ~= 'table' or type(snapshot.root) ~= 'string' then
        return empty 'invalid_snapshot'
    end
    local root = snapshot.root
    if not root_prefix(root) or type(snapshot.path) ~= 'string' then
        return empty('invalid_snapshot', root)
    end
    opts = type(opts) == 'table' and opts or {}
    local active = settings(opts)
    if not active.enable then
        return empty('disabled', root)
    end
    if active.max_files == 0 then
        return empty('empty', root)
    end

    local max_seq = type(snapshot.history_seq) == 'number' and snapshot.history_seq or nil
    local changedtick = type(snapshot.changedtick) == 'number' and snapshot.changedtick or nil
    local current = absolute(root, snapshot.path) or snapshot.path
    local seen, edited, edited_order = {}, {}, {}
    for _, event in ipairs(type(events) == 'table' and events or {}) do
        if usable_event(snapshot, root, event, max_seq, changedtick) then
            local path = absolute(root, event.path)
            local rel = path and relative(root, path)
            if path and rel then
                local previous = seen[path]
                if previous then
                    if event.seq > previous.seq then
                        previous.seq = event.seq
                    end
                elseif path ~= current then
                    seen[path] = { path = path, rel = rel, seq = event.seq }
                    edited[#edited + 1] = seen[path]
                end
            end
        end
    end
    table.sort(edited, function(a, b)
        if a.seq ~= b.seq then
            return a.seq > b.seq
        end
        return a.rel < b.rel
    end)

    local attention_order = type(attention) == 'table' and attention.recent_buffers or {}
    local buffers, buffer_seen = {}, {}
    for index, item in ipairs(type(attention_order) == 'table' and attention_order or {}) do
        if type(item) == 'table' then
            local path = absolute(root, item.path)
            local rel = path and relative(root, path)
            local rank = tonumber(item.rank)
            if not rank or rank ~= rank then
                rank = index
            end
            if path and rel and not buffer_seen[path] then
                buffer_seen[path] = true
                buffers[#buffers + 1] = { path = path, rel = rel, seq = rank }
            end
        end
    end
    table.sort(buffers, function(a, b)
        if a.seq ~= b.seq then
            return a.seq < b.seq
        end
        return a.rel < b.rel
    end)

    local result = { state = 'ready', root = root, files = {}, paths = {}, reasons = {} }
    local selected = {}
    local checked = 0
    local function add(candidate, reason)
        if #result.files >= active.max_files or checked >= 64 then
            return
        end
        if candidate.path == current or selected[candidate.path] then
            return
        end
        checked = checked + 1
        if not allowed(root, candidate.path, opts) then
            return
        end
        selected[candidate.path] = true
        result.files[#result.files + 1] = candidate.path
        result.paths[#result.paths + 1] = candidate.rel
        result.reasons[#result.reasons + 1] = reason
    end

    for _, candidate in ipairs(edited) do
        add(candidate, 'edit')
    end
    for _, candidate in ipairs(buffers) do
        add(candidate, 'attention')
    end
    if #result.files == 0 then
        result.state = 'empty'
    end
    return result
end

return M
