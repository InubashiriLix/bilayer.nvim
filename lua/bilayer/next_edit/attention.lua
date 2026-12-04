local api = vim.api
local M = {}

---@class bilayer.AttentionBuffer
---@field path string Root-relative path.
---@field rank integer One-based recency+frequency rank.

---@class bilayer.AttentionCursor
---@field path string Root-relative path.
---@field line integer One-based line number.
---@field text string Line text at the recorded position.
---@field age integer Zero-based recency index; 0 is the most recent.

local config = {} ---@type table
local positions = {} ---@type {bufnr: integer, name: string, row: integer, col: integer, ts: integer}[]
local buffers = {} ---@type string[]
local buffer_last = {} ---@type table<string, integer>
local buffer_count = {} ---@type table<string, integer>
local sequence = 0
local group_name = 'BilayerAttention'

---@param path string
---@param root string
---@return string?
local function relative(path, root)
    local prefix = root == '/' and '/' or root:gsub('/+$', '') .. '/'
    if path:sub(1, #prefix) == prefix then
        return path:sub(#prefix + 1)
    end
    return nil
end

---@return integer
local function max_positions()
    local value = tonumber(config.attention and config.attention.max_positions)
    if not value then
        value = 16
    end
    return math.max(0, math.floor(value))
end

---@return integer
local function max_buffers()
    local value = tonumber(config.attention and config.attention.max_buffers)
    if not value then
        value = 8
    end
    return math.max(0, math.floor(value))
end

---@param bufnr integer
---@param row integer
---@param col integer
local function record_position(bufnr, row, col)
    sequence = sequence + 1
    positions[#positions + 1] = { bufnr = bufnr, name = api.nvim_buf_get_name(bufnr), row = row, col = col, ts = sequence }
    while #positions > max_positions() do
        table.remove(positions, 1)
    end
end

---@param path string
local function record_buffer(path)
    sequence = sequence + 1
    if not buffer_last[path] then
        buffers[#buffers + 1] = path
    end
    buffer_last[path] = sequence
    buffer_count[path] = (buffer_count[path] or 0) + 1
    while #buffers > max_buffers() do
        local worst = 1
        for index = 2, #buffers do
            local candidate = buffers[index]
            local current = buffers[worst]
            if
                buffer_last[candidate] < buffer_last[current]
                or (buffer_last[candidate] == buffer_last[current] and buffer_count[candidate] < buffer_count[current])
            then
                worst = index
            end
        end
        local removed = table.remove(buffers, worst)
        buffer_last[removed] = nil
        buffer_count[removed] = nil
    end
end

---@return integer[]?
local function current_position()
    local ok, cursor = pcall(api.nvim_win_get_cursor, 0)
    if not ok or type(cursor) ~= 'table' or #cursor < 2 then
        return nil
    end
    return cursor
end

---Configure opt-in, memory-only attention capture.
---@param opts table Whole next-edit configuration.
function M.setup(opts)
    M.reset()
    config = opts or {}
    if not config.attention or not config.attention.enable then
        return
    end
    local group = api.nvim_create_augroup(group_name, { clear = true })
    api.nvim_create_autocmd('CursorMoved', {
        group = group,
        callback = function()
            if api.nvim_get_mode().mode ~= 'n' then
                return
            end
            local bufnr = api.nvim_get_current_buf()
            if bufnr == 0 then
                return
            end
            local cursor = current_position()
            if cursor then
                record_position(bufnr, cursor[1], cursor[2])
            end
        end,
    })
    api.nvim_create_autocmd('CursorHold', {
        group = group,
        callback = function()
            local bufnr = api.nvim_get_current_buf()
            if bufnr == 0 then
                return
            end
            local cursor = current_position()
            if cursor then
                record_position(bufnr, cursor[1], cursor[2])
            end
        end,
    })
    api.nvim_create_autocmd('BufEnter', {
        group = group,
        callback = function(args)
            local bufnr = args and args.buf
            if not bufnr or bufnr == 0 or not api.nvim_buf_is_valid(bufnr) then
                return
            end
            if vim.bo[bufnr].buftype ~= '' or not vim.bo[bufnr].modifiable then
                return
            end
            local name = api.nvim_buf_get_name(bufnr)
            if name == '' then
                return
            end
            record_buffer(name)
        end,
    })
end

---Read recent buffers and cursor positions scoped to the snapshot root.
---@param snapshot table
---@param opts table Whole next-edit configuration.
---@return {recent_buffers: bilayer.AttentionBuffer[], recent_cursor: bilayer.AttentionCursor[]}
function M.collect(snapshot, opts)
    local empty = { recent_buffers = {}, recent_cursor = {} }
    opts = opts or config
    if
        not opts.attention
        or not opts.attention.enable
        or type(snapshot) ~= 'table'
        or type(snapshot.root) ~= 'string'
    then
        return empty
    end
    local loaded, policy = pcall(require, 'bilayer.next_edit.policy')
    if not loaded then
        return empty
    end
    local root = snapshot.root

    local ranked = {}
    for _, path in ipairs(buffers) do
        local rel = relative(path, root)
        if rel and rel ~= '' then
            local ok, allowed = pcall(policy.allowed, path, root, opts)
            if ok and allowed then
                ranked[#ranked + 1] = { path = path, rel = rel, ts = buffer_last[path], count = buffer_count[path] }
            end
        end
    end
    table.sort(ranked, function(a, b)
        if a.ts ~= b.ts then
            return a.ts > b.ts
        end
        if a.count ~= b.count then
            return a.count > b.count
        end
        return a.rel < b.rel
    end)
    local recent_buffers = {}
    for index = 1, math.min(max_buffers(), #ranked) do
        recent_buffers[#recent_buffers + 1] = { path = ranked[index].rel, rank = index }
    end

    local recent_cursor = {}
    for index = #positions, 1, -1 do
        if #recent_cursor >= max_positions() then
            break
        end
        local pos = positions[index]
        local bufnr = pos.bufnr
        local identity
        if
            type(bufnr) == 'number'
            and api.nvim_buf_is_valid(bufnr)
            and api.nvim_buf_is_loaded(bufnr)
            and pos.name == api.nvim_buf_get_name(bufnr)
        then
            local ok, value = pcall(policy.check, bufnr, opts)
            if ok and type(value) == 'table' and type(value.path) == 'string' then
                identity = value
            end
        end
        if identity then
            local rel = relative(identity.path, root)
            local line = pos.row
            local count = api.nvim_buf_line_count(bufnr)
            if rel and rel ~= '' and line >= 1 and line <= count then
                local text = api.nvim_buf_get_lines(bufnr, line - 1, line, false)[1] or ''
                recent_cursor[#recent_cursor + 1] = {
                    path = rel,
                    line = line,
                    text = text,
                    age = #recent_cursor,
                }
            end
        end
    end

    return { recent_buffers = recent_buffers, recent_cursor = recent_cursor }
end

---Check that the attention inputs remain available and unchanged.
---@param expected {recent_buffers:bilayer.AttentionBuffer[], recent_cursor:bilayer.AttentionCursor[]}
---@param snapshot table
---@param opts table
---@return boolean
function M.current(expected, snapshot, opts)
    if type(expected) ~= 'table' or type(expected.recent_buffers) ~= 'table'
        or type(expected.recent_cursor) ~= 'table' then
        return false
    end
    local live = M.collect(snapshot, opts)
    local paths = {}
    for _, item in ipairs(live.recent_buffers) do
        paths[item.path] = true
    end
    for _, item in ipairs(expected.recent_buffers) do
        if type(item) ~= 'table' or type(item.path) ~= 'string' or not paths[item.path] then
            return false
        end
    end
    local positions = {}
    for _, item in ipairs(live.recent_cursor) do
        positions[item.path .. '\0' .. item.line .. '\0' .. item.text] = true
    end
    for _, item in ipairs(expected.recent_cursor) do
        if type(item) ~= 'table' or type(item.path) ~= 'string' or type(item.line) ~= 'number'
            or type(item.text) ~= 'string' or not positions[item.path .. '\0' .. item.line .. '\0' .. item.text] then
            return false
        end
    end
    return true
end

---Clear session state and stop capture.
function M.reset()
    config = {}
    positions = {}
    buffers = {}
    buffer_last = {}
    buffer_count = {}
    sequence = 0
    pcall(api.nvim_del_augroup_by_name, group_name)
end

---Stop capture and clear session state.
function M.disable()
    M.reset()
end

return M
