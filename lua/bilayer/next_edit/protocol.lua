local M = {}
local policy = require 'bilayer.next_edit.policy'

---@class bilayer.NextEditSnapshot
---@field bufnr integer
---@field path string
---@field root string
---@field changedtick integer
---@field lines string[]
---@field cursor integer[]
---@field filetype string
---@field history_seq? integer
---@field history_events? bilayer.HistoryEvent[]
---@field attention_context? {recent_buffers:bilayer.AttentionBuffer[], recent_cursor:bilayer.AttentionCursor[]}
---@field evidence? table[]
---@field overlays? table<string, {lines:string[], version:any}>
---@field replay? boolean
---@field runtime_generation? integer

---@param value any
---@return boolean
local function integer(value)
    return type(value) == 'number' and value == math.floor(value) and value >= 0 and value < math.huge
end

---@param snapshot any
---@return boolean
local function valid_snapshot(snapshot)
    if
        type(snapshot) ~= 'table'
        or not integer(snapshot.bufnr)
        or snapshot.bufnr == 0
        or not integer(snapshot.changedtick)
        or type(snapshot.filetype) ~= 'string'
        or type(snapshot.lines) ~= 'table'
        or not vim.islist(snapshot.lines)
        or #snapshot.lines == 0
        or type(snapshot.cursor) ~= 'table'
        or not vim.islist(snapshot.cursor)
        or #snapshot.cursor ~= 2
        or not integer(snapshot.cursor[1])
        or not integer(snapshot.cursor[2])
    then
        return false
    end
    for _, line in ipairs(snapshot.lines) do
        if type(line) ~= 'string' or line:find '[%z\n]' then
            return false
        end
    end
    return true
end

---@param snapshot bilayer.NextEditSnapshot
---@return string?
local function snapshot_path_error(snapshot)
    for _, path in ipairs { snapshot.path, snapshot.root } do
        if
            type(path) ~= 'string'
            or path:sub(1, 1) ~= '/'
            or path:find '[%z\r\n]'
            or path:find('://', 1, true)
            or vim.fs.normalize(path) ~= path
        then
            return 'invalid_path'
        end
    end
    if type(snapshot.path) ~= 'string' or type(snapshot.root) ~= 'string' then
        return 'invalid_path'
    end
    local prefix = snapshot.root == '/' and '/' or snapshot.root .. '/'
    if snapshot.path == snapshot.root or snapshot.path:sub(1, #prefix) ~= prefix then
        return 'invalid_path'
    end
    for component in snapshot.path:lower():gmatch '[^/]+' do
        if component == '.env' or component:match '^%.env%.' or component == '.git' then
            return 'privacy_denied'
        end
    end
end

---@param opts table
---@param name string
---@param default integer
---@return integer
local function limit(opts, name, default)
    local value = opts[name]
    return integer(value) and math.min(value, default) or default
end

---@param bufnr integer
---@param opts? table
---@return bilayer.NextEditSnapshot?, string?
function M.snapshot(bufnr, opts)
    opts = opts or {}
    local identity, err = policy.check(bufnr, opts)
    if not identity then
        return nil, err
    end
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    if #table.concat(lines, '\n') > (opts.max_buffer_chars or 40000) then
        return nil, 'size_limit'
    end
    for _, line in ipairs(lines) do
        if line:find '%z' then
            return nil, 'privacy_denied'
        end
    end
    local cursor = { 1, 0 }
    for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
        if vim.api.nvim_win_is_valid(win) then
            cursor = vim.api.nvim_win_get_cursor(win)
            break
        end
    end
    cursor[1] = math.max(1, math.min(cursor[1], #lines))
    cursor[2] = math.max(0, math.min(cursor[2], #lines[cursor[1]]))
    return {
        bufnr = bufnr,
        path = identity.path,
        root = identity.root,
        changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
        lines = lines,
        cursor = cursor,
        filetype = vim.bo[bufnr].filetype,
    }
end

---@param snapshot bilayer.NextEditSnapshot
---@param opts? table
---@return boolean, string?
function M.current(snapshot, opts)
    if not valid_snapshot(snapshot) then
        return false, 'invalid_snapshot'
    end
    local path_error = snapshot_path_error(snapshot)
    if path_error then
        return false, path_error
    end
    local identity, err = policy.check(snapshot.bufnr, opts)
    if not identity then
        return false, err == 'invalid_snapshot' and 'stale_snapshot' or err
    end
    if
        identity.path ~= snapshot.path
        or identity.root ~= snapshot.root
        or vim.api.nvim_buf_get_changedtick(snapshot.bufnr) ~= snapshot.changedtick
        or not vim.deep_equal(vim.api.nvim_buf_get_lines(snapshot.bufnr, 0, -1, false), snapshot.lines)
    then
        return false, 'stale_snapshot'
    end
    return true
end

---@param value any
---@param keys table<string, boolean>
---@return boolean
local function object_fields(value, keys)
    if type(value) ~= 'table' or vim.islist(value) then
        return false
    end
    for key in pairs(value) do
        if not keys[key] then
            return false
        end
    end
    return true
end

---@param text string
---@return boolean
local function unique_keys(text)
    local stack = {}
    local index = 1
    while index <= #text do
        local character = text:sub(index, index)
        if character == '"' then
            local last = index + 1
            while last <= #text do
                local next_character = text:sub(last, last)
                if next_character == '\\' then
                    last = last + 2
                elseif next_character == '"' then
                    break
                else
                    last = last + 1
                end
            end
            local object = stack[#stack]
            if object and object.key then
                local key = vim.json.decode(text:sub(index, last))
                if object.seen[key] then
                    return false
                end
                object.seen[key] = true
            end
            index = last
        elseif character == '{' then
            stack[#stack + 1] = { key = true, seen = {} }
        elseif character == '[' then
            stack[#stack + 1] = { key = false }
        elseif character == '}' or character == ']' then
            stack[#stack] = nil
        elseif character == ':' and stack[#stack] then
            stack[#stack].key = false
        elseif character == ',' and stack[#stack] and stack[#stack].seen then
            stack[#stack].key = true
        end
        index = index + 1
    end
    return true
end

---@param source string
---@param needle string
---@return integer?, integer?, string?
local function unique_match(source, needle)
    local first, last = source:find(needle, 1, true)
    if not first then
        return nil, nil, 'missing_match'
    end
    if source:find(needle, first + 1, true) then
        return nil, nil, 'ambiguous_match'
    end
    return first - 1, last
end

---@param source string
---@param start_offset integer
---@param end_offset integer
---@param replacement string
---@return integer
local function changed_lines(source, start_offset, end_offset, replacement)
    local proposed = source:sub(1, start_offset) .. replacement .. source:sub(end_offset + 1)
    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    local hunks = diff(source .. '\n', proposed .. '\n', { result_type = 'indices' })
    ---@cast hunks integer[][]
    local count = 0
    for _, hunk in ipairs(hunks) do
        count = count + hunk[2] + hunk[4]
    end
    return count
end

---@param text string
---@param snapshot bilayer.NextEditSnapshot
---@param opts? table
---@return table?, string?
function M.parse(text, snapshot, opts)
    opts = opts or {}
    if not valid_snapshot(snapshot) then
        return nil, 'invalid_snapshot'
    end
    local path_error = snapshot_path_error(snapshot)
    if path_error then
        return nil, path_error
    end
    if type(text) ~= 'string' or text:find '%z' then
        return nil, 'invalid_json'
    end
    if #text > (opts.max_response_chars or 64000) then
        return nil, 'size_limit'
    end
    local source = table.concat(snapshot.lines, '\n')
    if #source > (opts.max_buffer_chars or 40000) then
        return nil, 'size_limit'
    end
    local ok, response = pcall(vim.json.decode, text, { luanil = { object = false, array = false } })
    if not ok then
        return nil, 'invalid_json'
    end
    if not unique_keys(text) or not object_fields(response, { none = true, edits = true }) then
        return nil, 'invalid_schema'
    end
    if response.none ~= nil then
        if response.none == true and response.edits == nil then
            return { none = true }
        end
        return nil, 'invalid_schema'
    end
    if type(response.edits) ~= 'table' or not vim.islist(response.edits) or #response.edits == 0 then
        return nil, 'invalid_schema'
    end
    if #response.edits > limit(opts, 'max_edits', 3) then
        return nil, 'edit_limit'
    end
    local edits, changed = {}, 0
    for _, operation in ipairs(response.edits) do
        if type(operation) ~= 'table' then
            return nil, 'invalid_schema'
        end
        local old, new, needle
        if operation.op == 'replace' and object_fields(operation, { op = true, old = true, new = true }) then
            old, new, needle = operation.old, operation.new, operation.old
        elseif operation.op == 'delete' and object_fields(operation, { op = true, old = true }) then
            old, new, needle = operation.old, '', operation.old
        elseif
            operation.op == 'insert'
            and object_fields(operation, { op = true, anchor = true, text = true, position = true })
            and (operation.position == 'before' or operation.position == 'after')
        then
            old, new, needle = '', operation.text, operation.anchor
        else
            return nil, 'invalid_schema'
        end
        if
            type(old) ~= 'string'
            or type(new) ~= 'string'
            or type(needle) ~= 'string'
            or needle == ''
            or old:find '%z'
            or new:find '%z'
            or needle:find '%z'
        then
            return nil, 'invalid_schema'
        end
        if old == new then
            return nil, 'no_change'
        end
        local start_offset, end_offset, err = unique_match(source, needle)
        if not start_offset or not end_offset then
            return nil, err
        end
        if operation.op == 'insert' then
            start_offset = operation.position == 'before' and start_offset or end_offset
            end_offset = start_offset
        end
        for _, previous in ipairs(edits) do
            if
                start_offset == previous.start_offset
                or (start_offset < previous.end_offset and end_offset > previous.start_offset)
                or (start_offset == end_offset and start_offset > previous.start_offset and start_offset < previous.end_offset)
                or (
                    previous.start_offset == previous.end_offset
                    and previous.start_offset > start_offset
                    and previous.start_offset < end_offset
                )
            then
                return nil, 'overlapping_edits'
            end
        end
        local resolved = vim.deepcopy(operation)
        resolved.start_offset, resolved.end_offset, resolved.replacement = start_offset, end_offset, new
        edits[#edits + 1] = resolved
        changed = changed + changed_lines(source, start_offset, end_offset, new)
    end
    if changed > limit(opts, 'max_changed_lines', 80) then
        return nil, 'line_limit'
    end
    table.sort(edits, function(a, b)
        return a.start_offset > b.start_offset
    end)
    local row = math.max(1, math.min(snapshot.cursor[1], #snapshot.lines))
    local cursor_offset = math.min(snapshot.cursor[2], #snapshot.lines[row])
    for index = 1, row - 1 do
        cursor_offset = cursor_offset + #snapshot.lines[index] + 1
    end
    local proposed = source
    for _, edit in ipairs(edits) do
        proposed = proposed:sub(1, edit.start_offset) .. edit.replacement .. proposed:sub(edit.end_offset + 1)
        if cursor_offset >= edit.end_offset then
            cursor_offset = cursor_offset + #edit.replacement - (edit.end_offset - edit.start_offset)
        elseif cursor_offset >= edit.start_offset then
            cursor_offset = edit.start_offset + math.min(cursor_offset - edit.start_offset, #edit.replacement)
        end
    end
    if proposed == source then
        return nil, 'no_change'
    end
    if #proposed > (opts.max_buffer_chars or 40000) then
        return nil, 'size_limit'
    end
    local lines = vim.split(proposed, '\n', { plain = true })
    local cursor_row, cursor_col = 0, math.max(0, math.min(cursor_offset, #proposed))
    while cursor_row < #lines - 1 and cursor_col > #lines[cursor_row + 1] do
        cursor_col = cursor_col - #lines[cursor_row + 1] - 1
        cursor_row = cursor_row + 1
    end
    cursor_col = math.min(cursor_col, #lines[cursor_row + 1])
    local byte = lines[cursor_row + 1]:byte(cursor_col + 1)
    while cursor_col > 0 and byte and byte >= 128 and byte < 192 do
        cursor_col = cursor_col - 1
        byte = lines[cursor_row + 1]:byte(cursor_col + 1)
    end
    return {
        range = { start_row = 0, end_row = #snapshot.lines },
        original_lines = vim.deepcopy(snapshot.lines),
        lines = lines,
        cursor = { row_offset = cursor_row, col = cursor_col },
        edits = edits,
    }
end

return M
