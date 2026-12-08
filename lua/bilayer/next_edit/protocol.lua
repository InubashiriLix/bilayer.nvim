local uv = vim.uv or vim.loop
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
---@field diagnostics? { line: integer, severity: string, message: string }[]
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
    if #table.concat(lines, '\n') > (opts.max_buffer_chars or 262144) then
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
---@param byte integer 1-based byte index
---@return integer 1-based row containing that byte
local function row_of_byte(source, byte)
    local _, newlines = source:sub(1, math.max(0, byte - 1)):gsub('\n', '\n')
    return newlines + 1
end

---Find the single occurrence of `needle`, narrowing an ambiguous match to the
---occurrence nearest `hint_row` or to `window_bounds`.
---@param source string
---@param needle string
---@param window_bounds? { start_byte: integer, end_byte: integer }
---@param hint_row? integer 1-based row the model said the edit belongs to
---@return integer?, integer?, string?
local function unique_match(source, needle, window_bounds, hint_row)
    local first, last = source:find(needle, 1, true)
    if not first then
        return nil, nil, 'missing_match'
    end
    if source:find(needle, first + 1, true) then
        if hint_row then
            -- Keep the occurrence closest to the hinted row, if only one is that close.
            local closest, hits, hit_first, hit_last = math.huge, 0, nil, nil
            local search = 1
            while true do
                local start_at, end_at = source:find(needle, search, true)
                if not start_at then
                    break
                end
                local distance = math.abs(row_of_byte(source, start_at) - hint_row)
                if distance < closest then
                    closest, hits, hit_first, hit_last = distance, 1, start_at, end_at
                elseif distance == closest then
                    hits = hits + 1
                end
                search = end_at + 1
            end
            if hits == 1 and closest <= 6 then
                return hit_first - 1, hit_last
            end
        end
        if window_bounds then
            local win_first, win_last = source:find(needle, window_bounds.start_byte + 1, true)
            if win_first and win_last <= window_bounds.end_byte then
                local next_first, next_last = source:find(needle, win_first + 1, true)
                if not next_first or next_last > window_bounds.end_byte then
                    return win_first - 1, win_last
                end
            end
        end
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

---@param original_lines string[]
---@param proposed_lines string[]
---@return integer
local function first_hunk_row(original_lines, proposed_lines)
    local original = #original_lines > 0 and (table.concat(original_lines, '\n') .. '\n') or ''
    local proposed = #proposed_lines > 0 and (table.concat(proposed_lines, '\n') .. '\n') or ''
    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    local hunks = diff(original, proposed, { result_type = 'indices', algorithm = 'histogram', linematch = true })
    if type(hunks) == 'table' and #hunks > 0 then
        local start_row = hunks[1][1]
        if start_row and start_row > 0 then
            return math.min(start_row, math.max(1, #original_lines))
        end
    end
    return 1
end

---@param original_lines string[]
---@param proposed_lines string[]
---@param max_lines? integer
---@return { text: string, kind: 'del' | 'add' }[]
local function compact_diff_lines(original_lines, proposed_lines, max_lines)
    local original = #original_lines > 0 and (table.concat(original_lines, '\n') .. '\n') or ''
    local proposed = #proposed_lines > 0 and (table.concat(proposed_lines, '\n') .. '\n') or ''
    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    local hunks = diff(original, proposed, { result_type = 'indices', algorithm = 'histogram', linematch = true })
    if type(hunks) ~= 'table' then
        return {}
    end
    local cap = max_lines or 8
    local out = {}
    for _, hunk in ipairs(hunks) do
        local os, oc, ps, pc = unpack(hunk)
        for i = 0, oc - 1 do
            out[#out + 1] = { text = '- ' .. (original_lines[os + i] or ''), kind = 'del' }
            if #out >= cap then
                return out
            end
        end
        for i = 0, pc - 1 do
            out[#out + 1] = { text = '+ ' .. (proposed_lines[ps + i] or ''), kind = 'add' }
            if #out >= cap then
                return out
            end
        end
    end
    return out
end

---@param target_lines string[]
---@param cursor integer[]
---@param response_edits table[]
---@param opts table
---@return table?, string?
local function resolve_edits(target_lines, cursor, response_edits, opts)
    local source = table.concat(target_lines, '\n')
    if #source > (opts.max_buffer_chars or 262144) then
        return nil, 'size_limit'
    end
    local window_bounds
    local cw = opts.context_window
    if cw and cw.enable and #target_lines > (cw.min_file_lines or 160) then
        local cur_row = math.max(1, math.min(cursor[1], #target_lines))
        local start_line = math.max(1, cur_row - (cw.lines_before or 60))
        local end_line = math.min(#target_lines, cur_row + (cw.lines_after or 60))
        local start_byte, end_byte = 0, 0
        for i = 1, end_line do
            local line_bytes = #target_lines[i] + (i < #target_lines and 1 or 0)
            if i < start_line then
                start_byte = start_byte + line_bytes
            end
            end_byte = end_byte + line_bytes
        end
        window_bounds = { start_byte = start_byte, end_byte = end_byte }
    end
    local edits, changed = {}, 0
    for _, operation in ipairs(response_edits) do
        if type(operation) ~= 'table' then
            return nil, 'invalid_schema'
        end
        local old, new, needle
        local hint_row
        if
            operation.op == 'replace'
            and object_fields(operation, { op = true, old = true, new = true, line = true })
        then
            old, new, needle = operation.old, operation.new, operation.old
        elseif operation.op == 'delete' and object_fields(operation, { op = true, old = true, line = true }) then
            old, new, needle = operation.old, '', operation.old
        elseif
            operation.op == 'insert'
            and object_fields(operation, {
                op = true,
                anchor = true,
                text = true,
                position = true,
                line = true,
            })
            and (operation.position == 'before' or operation.position == 'after')
        then
            old, new, needle = '', operation.text, operation.anchor
        else
            return nil, 'invalid_schema'
        end
        -- A malformed hint is ignored rather than failing the whole prediction.
        local hint = operation.line
        if type(hint) == 'string' then
            hint = tonumber(hint)
        end
        if integer(hint) and hint >= 1 then
            hint_row = hint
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
        local start_offset, end_offset, err = unique_match(source, needle, window_bounds, hint_row)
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
    local ordered_edits = {}
    for index = #edits, 1, -1 do
        local e = edits[index]
        ordered_edits[#ordered_edits + 1] = {
            op = e.op,
            old = e.old,
            new = e.new,
            anchor = e.anchor,
            position = e.position,
            -- Keeping the resolved row lets a queued hunk resolve on its own later.
            line = row_of_byte(source, e.start_offset + 1),
        }
    end
    local row = math.max(1, math.min(cursor[1], #target_lines))
    local cursor_offset = math.min(cursor[2], #target_lines[row])
    for index = 1, row - 1 do
        cursor_offset = cursor_offset + #target_lines[index] + 1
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
    if #proposed > (opts.max_buffer_chars or 262144) then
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
        range = { start_row = 0, end_row = #target_lines },
        original_lines = vim.deepcopy(target_lines),
        lines = lines,
        cursor = { row_offset = cursor_row, col = cursor_col },
        edits = edits,
        ordered_edits = ordered_edits,
        first_row = first_hunk_row(target_lines, lines),
        preview_diff = compact_diff_lines(target_lines, lines, 8),
    }
end

---Resolve a single raw edit operation against `lines` for hunk-by-hunk queueing.
---@param lines string[]
---@param cursor integer[]
---@param edit table
---@param opts? table
---@return table?, string?
function M.build_single_edit(lines, cursor, edit, opts)
    local res, err = resolve_edits(lines, cursor, { edit }, opts or {})
    if not res then
        return nil, err
    end
    res.cross_file = false
    return res
end

---Resolve a list of raw edit operations against `lines` for atomic batch apply.
---@param lines string[]
---@param cursor integer[]
---@param edits table[]
---@param opts? table
---@return table?, string?
function M.build_edits(lines, cursor, edits, opts)
    local res, err = resolve_edits(lines, cursor, edits, opts or {})
    if not res then
        return nil, err
    end
    res.cross_file = false
    return res
end

---Words that carry no meaning for "does this edit relate to that signal".
local STOPWORDS = {
    ['and'] = true,
    ['as'] = true,
    ['async'] = true,
    ['await'] = true,
    ['begin'] = true,
    ['break'] = true,
    ['case'] = true,
    ['catch'] = true,
    ['class'] = true,
    ['const'] = true,
    ['continue'] = true,
    ['def'] = true,
    ['else'] = true,
    ['elseif'] = true,
    ['end'] = true,
    ['export'] = true,
    ['false'] = true,
    ['for'] = true,
    ['from'] = true,
    ['func'] = true,
    ['function'] = true,
    ['if'] = true,
    ['impl'] = true,
    ['import'] = true,
    ['in'] = true,
    ['let'] = true,
    ['local'] = true,
    ['mod'] = true,
    ['nil'] = true,
    ['not'] = true,
    ['null'] = true,
    ['override'] = true,
    ['return'] = true,
    ['self'] = true,
    ['static'] = true,
    ['struct'] = true,
    ['then'] = true,
    ['this'] = true,
    ['true'] = true,
    ['type'] = true,
    ['use'] = true,
    ['var'] = true,
    ['void'] = true,
    ['while'] = true,
    ['with'] = true,
}

---Lines that may legitimately appear twice in a row.
local REPEATABLE_LINES = {
    ['...'] = true,
    ['break'] = true,
    ['continue'] = true,
    ['done'] = true,
    ['else'] = true,
    ['end'] = true,
    ['endif'] = true,
    ['esac'] = true,
    ['fi'] = true,
    ['pass'] = true,
    ['}'] = true,
    [')'] = true,
    [']'] = true,
}

---@type string[]
local PLACEHOLDER_PATTERNS = {
    '%.%.%.%s*[Ee]xisting',
    '[Ee]xisting%s+[Cc]ode',
    '[Rr]est of%s+[Tt]he%s+[Cc]ode',
    '[Uu]nchanged%s+(code|lines|part)',
    '<%s*%.%.%.%s*>',
    '%[%.%.%.%]',
}

---Whether `line` is a "the rest is unchanged" placeholder instead of real code.
---@param line string
---@return boolean
local function is_placeholder_line(line)
    local trimmed = vim.trim(line)
    if trimmed == '' then
        return false
    end
    if trimmed == '...' or trimmed:match '^[/#%-*]+%s*%.%.%.%s*$' then
        return true
    end
    for _, pattern in ipairs(PLACEHOLDER_PATTERNS) do
        if trimmed:find(pattern) then
            return true
        end
    end
    return false
end

---@param line string
---@return boolean
local function is_import_line(line)
    local trimmed = vim.trim(line)
    return trimmed:match '^#%s*include%f[^%w_]' ~= nil
        or trimmed:match '^import%f[^%w_]' ~= nil
        or trimmed:match '^use%f[^%w_]' ~= nil
        or trimmed:match '^from%s' ~= nil
        or trimmed:match '^using%f[^%w_]' ~= nil
        or trimmed:match '^extern%s' ~= nil
        or trimmed:match '^local%s+[%w_]+%s*=%s*require%f[^%w_]' ~= nil
end

---Count `ERROR` and `MISSING` nodes, or nil when Tree-sitter cannot parse `lang`.
---@param lines string[]
---@param lang string
---@return integer?, integer?
local function treesitter_defects(lines, lang)
    local ok_parser, parser = pcall(vim.treesitter.get_string_parser, table.concat(lines, '\n') .. '\n', lang)
    if not ok_parser or not parser then
        return nil
    end
    local ok_parse, trees = pcall(function()
        return parser:parse()
    end)
    if not ok_parse or type(trees) ~= 'table' or not trees[1] then
        return nil
    end
    local ok_root, root = pcall(function()
        return trees[1]:root()
    end)
    if not ok_root or not root then
        return nil
    end
    local errors, missing = 0, 0
    local function walk(node)
        if node:type() == 'ERROR' then
            errors = errors + 1
        end
        if node:missing() then
            missing = missing + 1
        end
        for child in node:iter_children() do
            walk(child)
        end
    end
    walk(root)
    return errors, missing
end

---Count unclosed `(`, `[`, and `{` while ignoring strings and comments. Returns
---nil when an unbalanced quote or comment makes the count unreliable.
---@param lines string[]
---@return integer?
local function unmatched_delimiters(lines)
    local openers = { ['('] = true, ['['] = true, ['{'] = true }
    local closers = { [')'] = '(', [']'] = '[', ['}'] = '{' }
    local stack = {}
    local block = nil
    for _, line in ipairs(lines) do
        local quote = nil
        local i = 1
        while i <= #line do
            local ch = line:sub(i, i)
            local two = line:sub(i, i + 1)
            if block == '/*' then
                local close = line:find('*/', i, true)
                if not close then
                    i = #line + 1
                else
                    block = nil
                    i = close + 2
                end
            elseif block == '--[[' then
                local close = line:find(']]', i, true)
                if not close then
                    i = #line + 1
                else
                    block = nil
                    i = close + 2
                end
            elseif quote then
                if ch == '\\' then
                    i = i + 2
                elseif ch == quote then
                    quote = nil
                    i = i + 1
                else
                    i = i + 1
                end
            elseif two == '/*' then
                block = '/*'
                i = i + 2
            elseif two == '--[[' then
                block = '--[['
                i = i + 2
            elseif two == '--' or two == '//' then
                i = #line + 1
            elseif ch == '"' or ch == "'" or ch == '`' then
                quote = ch
                i = i + 1
            elseif openers[ch] then
                stack[#stack + 1] = ch
                i = i + 1
            elseif closers[ch] then
                if stack[#stack] ~= closers[ch] then
                    return nil
                end
                stack[#stack] = nil
                i = i + 1
            else
                i = i + 1
            end
        end
        if quote then
            return nil
        end
    end
    if block then
        return nil
    end
    return #stack
end

---Reject a proposal that adds parse errors the original file did not have.
---@param original_lines string[]
---@param proposed_lines string[]
---@param snapshot? table Snapshot-like table; only the fields the check reads.
---@return string? error
function M.validate_syntax(original_lines, proposed_lines, snapshot)
    local filetype = type(snapshot) == 'table' and snapshot.filetype or nil
    if
        type(filetype) == 'string'
        and filetype ~= ''
        and vim.treesitter
        and vim.treesitter.get_string_parser
        and vim.treesitter.language
    then
        local ok_lang, lang = pcall(vim.treesitter.language.get_lang, filetype)
        if not ok_lang or type(lang) ~= 'string' then
            lang = filetype
        end
        local original_errors, original_missing = treesitter_defects(original_lines, lang)
        if original_errors then
            local proposed_errors, proposed_missing = treesitter_defects(proposed_lines, lang)
            if proposed_errors then
                if proposed_errors > original_errors then
                    return 'syntax_regression'
                end
                if proposed_errors == original_errors and proposed_missing > original_missing then
                    return 'syntax_regression'
                end
                return nil
            end
        end
    end
    local original_unclosed = unmatched_delimiters(original_lines)
    if original_unclosed == 0 then
        local proposed_unclosed = unmatched_delimiters(proposed_lines)
        if proposed_unclosed and proposed_unclosed > 0 then
            return 'unbalanced_delimiters'
        end
    end
end

---Rows the user recently touched plus rows carrying diagnostics.
---@param snapshot bilayer.NextEditSnapshot
---@return integer[]
local function signal_rows(snapshot)
    local rows = {}
    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    ---@param row any
    local function push(row)
        if type(row) == 'number' and row >= 1 then
            rows[#rows + 1] = row
        end
    end
    if type(snapshot.cursor) == 'table' then
        push(snapshot.cursor[1])
    end
    for _, diagnostic in ipairs(snapshot.diagnostics or {}) do
        push(diagnostic.line)
    end
    for _, event in ipairs(snapshot.history_events or {}) do
        if type(event) == 'table' and event.path == snapshot.path then
            if event.representation == 'ranges' and type(event.ranges) == 'table' then
                for _, range in ipairs(event.ranges) do
                    push((range.after_start_row or 0) + 1)
                    push((range.after_end_row or 0) + 1)
                end
            elseif
                event.representation == 'full'
                and type(event.before_lines) == 'table'
                and type(event.after_lines) == 'table'
            then
                local before = table.concat(event.before_lines, '\n') .. '\n'
                local after = table.concat(event.after_lines, '\n') .. '\n'
                local hunks = diff(before, after, { result_type = 'indices' })
                if type(hunks) == 'table' then
                    for _, hunk in ipairs(hunks) do
                        push(hunk[1])
                        push(hunk[3])
                    end
                end
            end
        end
    end
    return rows
end

---@param text string
---@return table<string, boolean>
local function identifiers(text)
    local out = {}
    for word in text:gmatch '[%a_][%w_]*' do
        if #word >= 3 and not STOPWORDS[word] then
            out[word] = true
        end
    end
    return out
end

---Whether an edit far from every recent edit or diagnostic shares no identifier
---with the code around those signals.
---@param snapshot bilayer.NextEditSnapshot
---@param orig string[]
---@param prop string[]
---@param hunks integer[][]
---@return boolean
local function is_ungrounded_edit(snapshot, orig, prop, hunks)
    if #orig <= 15 then
        return false
    end
    local has_history = type(snapshot.history_events) == 'table' and #snapshot.history_events > 0
    local has_diagnostics = type(snapshot.diagnostics) == 'table' and #snapshot.diagnostics > 0
    if not has_history and not has_diagnostics then
        return false
    end
    local rows = signal_rows(snapshot)
    if #rows == 0 then
        return false
    end

    local nearest = math.huge
    local changed_text = {}
    for _, hunk in ipairs(hunks) do
        local os, oc, ps, pc = unpack(hunk)
        for row = os, os + math.max(oc, 1) - 1 do
            for _, signal in ipairs(rows) do
                nearest = math.min(nearest, math.abs(row - signal))
            end
        end
        for row = ps, ps + math.max(pc, 1) - 1 do
            for _, signal in ipairs(rows) do
                nearest = math.min(nearest, math.abs(row - signal))
            end
        end
        for i = 0, oc - 1 do
            changed_text[#changed_text + 1] = orig[os + i] or ''
        end
        for i = 0, pc - 1 do
            changed_text[#changed_text + 1] = prop[ps + i] or ''
        end
    end
    if nearest <= 12 then
        return false
    end

    local changed = identifiers(table.concat(changed_text, '\n'))
    if next(changed) == nil then
        return false
    end
    local nearby = {}
    for _, signal in ipairs(rows) do
        for row = math.max(1, signal - 3), math.min(#orig, signal + 3) do
            nearby[#nearby + 1] = orig[row]
        end
    end
    local signal_ids = identifiers(table.concat(nearby, '\n'))
    for word in pairs(changed) do
        if signal_ids[word] then
            return false
        end
    end
    return true
end

---@param original_lines string[]
---@param proposed_lines string[]
---@return integer[][]?
local function diff_hunks(original_lines, proposed_lines)
    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    local original = #original_lines > 0 and (table.concat(original_lines, '\n') .. '\n') or ''
    local proposed = #proposed_lines > 0 and (table.concat(proposed_lines, '\n') .. '\n') or ''
    local hunks = diff(original, proposed, { result_type = 'indices', algorithm = 'histogram', linematch = true })
    if type(hunks) ~= 'table' then
        return nil
    end
    return hunks
end

---Split a `"123| code"` line into its code and the leaked line number.
---@param line string
---@return string?, integer?
local function strip_line_number_prefix(line)
    local digits, body = line:match '^%s*(%d+)%s*|%s?(.*)$'
    if not digits then
        return nil
    end
    local number = tonumber(digits)
    if not number then
        return nil
    end
    return body, number
end

---Heal trailing-whitespace-only drift inside a resolved prediction and reject
---edits that are empty, whitespace-only, corrupt, duplicated, or break the file's
---syntax, plus edits unrelated to any recent edit or diagnostic.
---@param prediction table?
---@param snapshot? table Snapshot-like table; only the fields the check reads.
---@return table?, string?
function M.sanitize_prediction(prediction, snapshot)
    if not prediction or prediction.none then
        return prediction
    end
    local orig = prediction.original_lines
    local raw_prop = prediction.lines
    if type(orig) ~= 'table' or type(raw_prop) ~= 'table' then
        return prediction
    end

    local prop = vim.deepcopy(raw_prop)

    -- Shield A: the model sometimes copies the numbered excerpt verbatim.
    local raw_hunks = diff_hunks(orig, prop)
    if not raw_hunks then
        return prediction
    end
    local prefixed_added, added_total = 0, 0
    local prefixed_rows = {}
    for _, hunk in ipairs(raw_hunks) do
        local _, _, ps, pc = unpack(hunk)
        for i = 0, pc - 1 do
            added_total = added_total + 1
            local _, number = strip_line_number_prefix(prop[ps + i] or '')
            if number and number <= #orig + 50 then
                prefixed_added = prefixed_added + 1
                prefixed_rows[#prefixed_rows + 1] = ps + i
            end
        end
    end
    local original_prefixed = 0
    for _, line in ipairs(orig) do
        if strip_line_number_prefix(line) then
            original_prefixed = original_prefixed + 1
        end
    end
    if original_prefixed == 0 and prefixed_added > 0 and prefixed_added * 2 >= added_total then
        for _, row in ipairs(prefixed_rows) do
            prop[row] = strip_line_number_prefix(prop[row])
        end
    end

    local hunks = diff_hunks(orig, prop)
    if not hunks or #hunks == 0 then
        return nil, 'trivial_edit'
    end

    for _, hunk in ipairs(hunks) do
        local os, oc, ps, pc = unpack(hunk)
        for offset = 0, math.min(oc, pc) - 1 do
            local o_line = orig[os + offset]
            local p_line = prop[ps + offset]
            if o_line and p_line and o_line ~= p_line and o_line:gsub('%s+$', '') == p_line:gsub('%s+$', '') then
                prop[ps + offset] = o_line
            end
        end
    end

    hunks = diff_hunks(orig, prop)
    if not hunks or #hunks == 0 then
        return nil, 'trivial_edit'
    end

    local del_parts, add_parts = {}, {}
    for _, hunk in ipairs(hunks) do
        local os, oc, ps, pc = unpack(hunk)
        for i = 0, oc - 1 do
            del_parts[#del_parts + 1] = orig[os + i] or ''
        end
        for i = 0, pc - 1 do
            add_parts[#add_parts + 1] = prop[ps + i] or ''
        end
    end
    local del_compact = table.concat(del_parts, ''):gsub('%s+', '')
    local add_compact = table.concat(add_parts, ''):gsub('%s+', '')
    if del_compact == add_compact then
        return nil, 'trivial_edit'
    end

    -- Shields C and D: added lines that are placeholders or already present.
    local existing, existing_adjacent = {}, {}
    for index, line in ipairs(orig) do
        existing[vim.trim(line)] = true
        if index < #orig then
            existing_adjacent[vim.trim(line) .. '\n' .. vim.trim(orig[index + 1])] = true
        end
    end
    ---@param line string
    ---@param neighbour string?
    ---@return boolean
    local function repeats_neighbour(line, neighbour)
        if not neighbour then
            return false
        end
        local trimmed = vim.trim(line)
        local other = vim.trim(neighbour)
        return #trimmed >= 3
            and trimmed == other
            and not REPEATABLE_LINES[trimmed]
            and not existing_adjacent[other .. '\n' .. trimmed]
    end
    for _, hunk in ipairs(hunks) do
        local _, _, ps, pc = unpack(hunk)
        for i = 0, pc - 1 do
            local line = prop[ps + i] or ''
            if is_placeholder_line(line) then
                return nil, 'placeholder_corruption'
            end
            if is_import_line(line) and existing[vim.trim(line)] then
                return nil, 'duplicate_insertion'
            end
            if repeats_neighbour(line, prop[ps + i - 1]) or repeats_neighbour(line, prop[ps + i + 1]) then
                return nil, 'duplicate_insertion'
            end
        end
    end

    -- Shield E: never hand back a suggestion that breaks the parser. The syntax
    -- and grounding checks only apply to the file this snapshot belongs to.
    if prediction.cross_file ~= true then
        local syntax_err = M.validate_syntax(orig, prop, snapshot)
        if syntax_err then
            return nil, syntax_err
        end

        -- Shield F: a distant edit that shares nothing with any recent edit or diagnostic.
        if type(snapshot) == 'table' and is_ungrounded_edit(snapshot, orig, prop, hunks) then
            return nil, 'ungrounded_edit'
        end
    end

    prediction.lines = prop
    prediction.first_row = first_hunk_row(orig, prop)
    prediction.preview_diff = compact_diff_lines(orig, prop, 8)

    if type(prediction.queued_targets) == 'table' then
        local kept = {}
        for _, target in ipairs(prediction.queued_targets) do
            local clean_target = M.sanitize_prediction(target, snapshot)
            if clean_target then
                kept[#kept + 1] = clean_target
            end
        end
        prediction.queued_targets = #kept > 0 and kept or nil
    end

    return prediction
end

---Whether `events` contains at least one non-whitespace edit.
---@param events table[]?
---@return boolean
function M.has_meaningful_history(events)
    if type(events) ~= 'table' then
        return false
    end
    for _, ev in ipairs(events) do
        if type(ev) == 'table' then
            if ev.representation == 'full' and type(ev.before_lines) == 'table' and type(ev.after_lines) == 'table' then
                local before_compact = table.concat(ev.before_lines, ''):gsub('%s+', '')
                local after_compact = table.concat(ev.after_lines, ''):gsub('%s+', '')
                if before_compact ~= after_compact then
                    return true
                end
            elseif ev.representation == 'ranges' and type(ev.ranges) == 'table' then
                for _, r in ipairs(ev.ranges) do
                    if type(r) == 'table' and type(r.before_lines) == 'table' and type(r.after_lines) == 'table' then
                        local before_compact = table.concat(r.before_lines, ''):gsub('%s+', '')
                        local after_compact = table.concat(r.after_lines, ''):gsub('%s+', '')
                        if before_compact ~= after_compact then
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

---@param snapshot bilayer.NextEditSnapshot
---@param rel_path string
---@param abs_path string
---@return boolean
local function path_in_evidence(snapshot, rel_path, abs_path)
    if type(snapshot.evidence) ~= 'table' then
        return false
    end
    for _, item in ipairs(snapshot.evidence) do
        if type(item) == 'table' and type(item.path) == 'string' then
            if item.path == rel_path or item.path == abs_path then
                return true
            end
        end
    end
    return false
end

---@class bilayer.TargetFile
---@field lines string[]
---@field bufnr? integer
---@field changedtick? integer
---@field mtime? number

---Read the current lines of a companion file, preferring a loaded buffer.
---@param abs_path string
---@return bilayer.TargetFile?, string?
local function read_target_file(abs_path)
    local loaded_bufnr = vim.fn.bufnr(abs_path)
    if loaded_bufnr > 0 and vim.api.nvim_buf_is_loaded(loaded_bufnr) then
        return {
            lines = vim.api.nvim_buf_get_lines(loaded_bufnr, 0, -1, false),
            bufnr = loaded_bufnr,
            changedtick = vim.api.nvim_buf_get_changedtick(loaded_bufnr),
        }
    end
    local stat = uv.fs_stat(abs_path)
    if not stat or stat.type ~= 'file' then
        return nil, 'missing_target'
    end
    local ok_read, file_lines = pcall(vim.fn.readfile, abs_path)
    if not ok_read or type(file_lines) ~= 'table' or #file_lines == 0 then
        return nil, 'missing_target'
    end
    return {
        lines = file_lines,
        mtime = stat.mtime and (stat.mtime.sec * 1e9 + (stat.mtime.nsec or 0)) or nil,
    }
end

---Resolve `target_edits` against one evidence file when they match nothing in the
---current file and exactly one evidence file accepts them.
---@param target_edits table[]
---@param snapshot bilayer.NextEditSnapshot
---@param opts table
---@param prefix string
---@return table?, string?
local function rescue_from_evidence(target_edits, snapshot, opts, prefix)
    if not (opts.cross_file and opts.cross_file.enable) then
        return nil
    end
    if type(snapshot.evidence) ~= 'table' or #snapshot.evidence == 0 then
        return nil
    end
    local matches = {}
    local seen, scanned = {}, 0
    for _, item in ipairs(snapshot.evidence) do
        if scanned >= 12 then
            break
        end
        local path = type(item) == 'table' and item.path or nil
        if type(path) == 'string' and path ~= '' and not seen[path] then
            seen[path] = true
            scanned = scanned + 1
            local abs_path = vim.fs.normalize(path:sub(1, 1) == '/' and path or prefix .. path)
            if abs_path:sub(1, #prefix) == prefix and policy.allowed(abs_path, snapshot.root, opts) then
                local target_file = read_target_file(abs_path)
                if target_file then
                    local readable = true
                    for _, line in ipairs(target_file.lines) do
                        if type(line) ~= 'string' or line:find '%z' then
                            readable = false
                            break
                        end
                    end
                    if readable then
                        local result = resolve_edits(target_file.lines, { 1, 0 }, target_edits, opts)
                        if result then
                            result.cross_file = true
                            result.target_path = abs_path
                            result.rel_path = abs_path:sub(#prefix + 1)
                            result.target_bufnr = target_file.bufnr
                            result.target_changedtick = target_file.changedtick
                            result.target_mtime = target_file.mtime
                            matches[#matches + 1] = result
                            if #matches > 1 then
                                return nil, 'ambiguous_match'
                            end
                        end
                    end
                end
            end
        end
    end
    return matches[1]
end

---@param target_rel string?
---@param target_edits table[]
---@param snapshot bilayer.NextEditSnapshot
---@param opts table
---@param current_rel string
---@param prefix string
---@return table?, string?
local function resolve_target(target_rel, target_edits, snapshot, opts, current_rel, prefix)
    if type(target_edits) ~= 'table' or not vim.islist(target_edits) or #target_edits == 0 then
        return nil, 'invalid_schema'
    end
    local max_edits = (opts.ui and opts.ui.hunk_queue ~= false)
            and (integer(opts.max_edits) and math.min(opts.max_edits, 8) or 6)
        or limit(opts, 'max_edits', 3)
    if #target_edits > max_edits then
        return nil, 'edit_limit'
    end

    if target_rel ~= nil then
        if
            type(target_rel) ~= 'string'
            or target_rel == ''
            or target_rel:sub(1, 1) == '/'
            or target_rel:find '[%z\r\n]'
            or target_rel:find('://', 1, true)
            or ('/' .. target_rel .. '/'):find('/../', 1, true)
        then
            return nil, 'invalid_path'
        end
    end

    if target_rel == nil or target_rel == current_rel then
        local result, err = resolve_edits(snapshot.lines, snapshot.cursor, target_edits, opts)
        if result then
            result.cross_file = false
            return result
        end
        if target_rel == nil and err == 'missing_match' then
            local rescued, rescue_err = rescue_from_evidence(target_edits, snapshot, opts, prefix)
            if rescued then
                return rescued
            end
            if rescue_err then
                return nil, rescue_err
            end
        end
        return nil, err
    end

    if not (opts.cross_file and opts.cross_file.enable) then
        return nil, 'cross_file_disabled'
    end

    local abs_path = vim.fs.normalize(prefix .. target_rel)
    if abs_path:sub(1, #prefix) ~= prefix then
        return nil, 'invalid_path'
    end
    if not path_in_evidence(snapshot, target_rel, abs_path) then
        return nil, 'ungrounded_path'
    end
    local allowed, policy_err = policy.allowed(abs_path, snapshot.root, opts)
    if not allowed then
        return nil, policy_err or 'privacy_denied'
    end

    local target_file, read_err = read_target_file(abs_path)
    if not target_file then
        return nil, read_err
    end
    local target_lines = target_file.lines
    for _, line in ipairs(target_lines) do
        if type(line) ~= 'string' or line:find '%z' then
            return nil, 'privacy_denied'
        end
    end

    local result, err = resolve_edits(target_lines, { 1, 0 }, target_edits, opts)
    if not result then
        return nil, err
    end
    result.cross_file = true
    result.target_path = abs_path
    result.rel_path = target_rel
    result.target_bufnr = target_file.bufnr
    result.target_changedtick = target_file.changedtick
    result.target_mtime = target_file.mtime
    return result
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
    if #source > (opts.max_buffer_chars or 262144) then
        return nil, 'size_limit'
    end
    local ok, response = pcall(vim.json.decode, text, { luanil = { object = false, array = false } })
    if not ok then
        return nil, 'invalid_json'
    end
    if
        not unique_keys(text) or not object_fields(response, { none = true, path = true, edits = true, targets = true })
    then
        return nil, 'invalid_schema'
    end
    if response.none ~= nil then
        if response.none == true and response.edits == nil and response.path == nil and response.targets == nil then
            return { none = true }
        end
        return nil, 'invalid_schema'
    end

    local prefix = snapshot.root == '/' and '/' or snapshot.root:gsub('/+$', '') .. '/'
    local current_rel = snapshot.path:sub(1, #prefix) == prefix and snapshot.path:sub(#prefix + 1) or snapshot.path

    -- An empty edit list means "nothing pending", not a broken response.
    if response.edits ~= nil then
        if type(response.edits) ~= 'table' or not vim.islist(response.edits) then
            return nil, 'invalid_schema'
        end
        if #response.edits == 0 then
            if response.path ~= nil then
                return nil, 'invalid_schema'
            end
            return { none = true }
        end
        -- A path repeated inside every edit is the same as the top-level path.
        local edit_path, conflicted
        for _, operation in ipairs(response.edits) do
            local path = type(operation) == 'table' and operation.path or nil
            if path ~= nil then
                if type(path) ~= 'string' then
                    conflicted = true
                    break
                end
                if edit_path == nil then
                    edit_path = path
                elseif edit_path ~= path then
                    conflicted = true
                    break
                end
            end
        end
        if conflicted or (edit_path ~= nil and response.path ~= nil and response.path ~= edit_path) then
            return nil, 'invalid_schema'
        end
        if edit_path ~= nil then
            response.path = edit_path
            for _, operation in ipairs(response.edits) do
                if type(operation) == 'table' then
                    operation.path = nil
                end
            end
        end
    end

    if response.targets ~= nil then
        if response.edits ~= nil or response.path ~= nil then
            return nil, 'invalid_schema'
        end
        if type(response.targets) ~= 'table' or not vim.islist(response.targets) then
            return nil, 'invalid_schema'
        end
        if #response.targets == 0 then
            return { none = true }
        end
        if #response.targets > 4 then
            return nil, 'edit_limit'
        end
        local resolved_list = {}
        for _, t in ipairs(response.targets) do
            if type(t) ~= 'table' or not object_fields(t, { path = true, edits = true }) then
                return nil, 'invalid_schema'
            end
            local res, err = resolve_target(t.path, t.edits, snapshot, opts, current_rel, prefix)
            if not res then
                return nil, err
            end
            resolved_list[#resolved_list + 1] = res
        end
        local primary = resolved_list[1]
        if #resolved_list > 1 then
            primary.queued_targets = {}
            for i = 2, #resolved_list do
                primary.queued_targets[#primary.queued_targets + 1] = resolved_list[i]
            end
        end
        return primary
    end

    return resolve_target(response.path, response.edits, snapshot, opts, current_rel, prefix)
end

---@param before_lines string[]?
---@param after_lines string[]?
---@param added_lines table<string, boolean>
---@param reversals { after: string, before: string }[]
local function record_recent_changes(before_lines, after_lines, added_lines, reversals)
    if type(after_lines) ~= 'table' then
        return
    end
    local before_set = {}
    if type(before_lines) == 'table' then
        for _, line in ipairs(before_lines) do
            local trimmed = vim.trim(line)
            if trimmed ~= '' then
                before_set[trimmed] = true
            end
        end
    end
    for _, line in ipairs(after_lines) do
        local trimmed = vim.trim(line)
        if trimmed ~= '' and not before_set[trimmed] then
            added_lines[trimmed] = true
        end
    end
    if type(before_lines) ~= 'table' then
        return
    end

    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    local hunks = diff(
        table.concat(before_lines, '\n') .. '\n',
        table.concat(after_lines, '\n') .. '\n',
        { result_type = 'indices' }
    )
    if type(hunks) ~= 'table' then
        return
    end
    for _, hunk in ipairs(hunks) do
        local os, oc, ps, pc = unpack(hunk)
        local removed, added = {}, {}
        for i = 0, oc - 1 do
            removed[#removed + 1] = before_lines[os + i] or ''
        end
        for i = 0, pc - 1 do
            added[#added + 1] = after_lines[ps + i] or ''
        end
        local before_text = vim.trim(table.concat(removed, '\n'))
        local after_text = vim.trim(table.concat(added, '\n'))
        if before_text ~= '' and after_text ~= '' and before_text ~= after_text then
            reversals[#reversals + 1] = { after = after_text, before = before_text }
        end
        -- A prediction usually touches one line, so record each changed line too.
        for offset = 0, math.min(oc, pc) - 1 do
            local removed_line = vim.trim(before_lines[os + offset] or '')
            local added_line = vim.trim(after_lines[ps + offset] or '')
            if removed_line ~= '' and added_line ~= '' and removed_line ~= added_line then
                reversals[#reversals + 1] = { after = added_line, before = removed_line }
            end
        end
    end
end

---Whether a single-line replace near a reported diagnostic only touches a few
---characters, as in a spelling or type fix.
---@param prediction table
---@param snapshot bilayer.NextEditSnapshot
---@return boolean
local function is_diagnosed_fix(prediction, snapshot)
    if type(snapshot.diagnostics) ~= 'table' or #snapshot.diagnostics == 0 then
        return false
    end
    if type(prediction.edits) ~= 'table' or #prediction.edits == 0 then
        return false
    end
    local row = prediction.first_row or (snapshot.cursor and snapshot.cursor[1]) or 0
    local diagnosed = false
    for _, diagnostic in ipairs(snapshot.diagnostics) do
        if type(diagnostic.line) == 'number' and math.abs(diagnostic.line - row) <= 1 then
            diagnosed = true
            break
        end
    end
    if not diagnosed then
        return false
    end
    for _, edit in ipairs(prediction.edits) do
        local old, new = edit.old, edit.new
        if edit.op == 'delete' or type(old) ~= 'string' or type(new) ~= 'string' then
            return false
        end
        if old:find '\n' or new:find '\n' then
            return false
        end
        local limit = math.min(#old, #new)
        local prefix = 0
        while prefix < limit and old:byte(prefix + 1) == new:byte(prefix + 1) do
            prefix = prefix + 1
        end
        local suffix = 0
        while suffix < limit - prefix and old:byte(#old - suffix) == new:byte(#new - suffix) do
            suffix = suffix + 1
        end
        if prefix + suffix < limit - 4 then
            return false
        end
    end
    return true
end

---Whether `prediction` merely deletes or reverts edits the user just made in `snapshot.history_events`.
---@param prediction table?
---@param snapshot bilayer.NextEditSnapshot?
---@return boolean
function M.reverts_recent_history(prediction, snapshot)
    if
        not prediction
        or prediction.none
        or prediction.cross_file
        or type(snapshot) ~= 'table'
        or type(snapshot.history_events) ~= 'table'
        or #snapshot.history_events == 0
        or type(prediction.edits) ~= 'table'
        or #prediction.edits == 0
    then
        return false
    end

    local added_lines = {}
    local reversals = {}
    for _, event in ipairs(snapshot.history_events) do
        if type(event) == 'table' and event.path == snapshot.path then
            if event.representation == 'full' then
                if type(event.before_lines) == 'table' and vim.deep_equal(prediction.lines, event.before_lines) then
                    return true
                end
                record_recent_changes(event.before_lines, event.after_lines, added_lines, reversals)
            elseif event.representation == 'ranges' and type(event.ranges) == 'table' then
                for _, range in ipairs(event.ranges) do
                    record_recent_changes(range.before_lines, range.after_lines, added_lines, reversals)
                end
            end
        end
    end

    for _, edit in ipairs(prediction.edits) do
        local is_deletion = edit.op == 'delete' or (edit.op == 'replace' and vim.trim(edit.new or '') == '')
        local matched = false
        if is_deletion and type(edit.old) == 'string' then
            local has_nonempty = false
            local all_recent = true
            for _, line in ipairs(vim.split(edit.old, '\n', { plain = true })) do
                local trimmed = vim.trim(line)
                if trimmed ~= '' then
                    has_nonempty = true
                    if not added_lines[trimmed] then
                        all_recent = false
                        break
                    end
                end
            end
            matched = has_nonempty and all_recent
        elseif edit.op == 'replace' and type(edit.old) == 'string' and type(edit.new) == 'string' then
            local old_trimmed = vim.trim(edit.old)
            local new_trimmed = vim.trim(edit.new)
            for _, pair in ipairs(reversals) do
                if old_trimmed == pair.after and new_trimmed == pair.before then
                    matched = true
                    break
                end
            end
        end
        if not matched then
            return false
        end
    end

    return not is_diagnosed_fix(prediction, snapshot)
end

return M
