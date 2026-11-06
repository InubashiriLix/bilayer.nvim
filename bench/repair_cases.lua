-- Builds repair cases by breaking real Rust code in one small, deterministic
-- edit per case. A candidate names the file, the line, the text to replace on
-- that line, its replacement, and the kind of break. The harness applies the
-- edit, checks that rustc reports an error on that line, and only then uses the
-- case.
local M = {}

---@class bench.RepairCandidate
---@field file string Absolute path of the source file.
---@field relative string Path relative to the project root.
---@field kind string One of field, method, arity, await, path, str.
---@field line integer One-based line of the edit.
---@field find string Text replaced on that line.
---@field replace string Replacement text.
---@field expected string[] Message fragments expected from the break.
---@field note string What the edit does.

local KEYWORDS = {
    ['if'] = true,
    ['while'] = true,
    ['for'] = true,
    ['match'] = true,
    ['return'] = true,
    fn = true,
    struct = true,
    enum = true,
    trait = true,
    impl = true,
    where = true,
    let = true,
    const = true,
    unsafe = true,
    async = true,
    move = true,
    type = true,
    use = true,
    mod = true,
    pub = true,
    self = true,
    super = true,
    crate = true,
    await = true,
    ['in'] = true,
    as = true,
    ref = true,
    mut = true,
    extern = true,
    dyn = true,
}

---@param text string
---@return string
local function trim(text)
    return (text:gsub('^%s+', ''):gsub('%s+$', ''))
end

---@param text string
---@return boolean
local function is_comment(text)
    return text:sub(1, 2) == '//' or text:sub(1, 2) == '/*' or text:sub(1, 1) == '*'
end

--- Lines with a string or char literal are left out of the generated breaks,
--- because a parenthesis or comma inside a literal would confuse the scan.
---@param line string
---@return boolean
local function has_literal(line)
    return line:find('"', 1, true) ~= nil or line:find("'", 1, true) ~= nil
end

---@param text string
---@param needle string
---@return integer
local function count_plain(text, needle)
    local count, init = 0, 1
    while true do
        local start = text:find(needle, init, true)
        if not start then
            return count
        end
        count = count + 1
        init = start + 1
    end
end

--- Add a candidate when the text to replace occurs exactly once on the line.
---@param out bench.RepairCandidate[]
---@param base { file: string, relative: string, kind: string, line_no: integer, line_text: string, find: string, replace: string, expected: string[], note: string }
local function add(out, base)
    if base.find == '' or base.find == base.replace then
        return
    end
    if count_plain(base.line_text, base.find) ~= 1 then
        return
    end
    local candidate = {
        file = base.file,
        relative = base.relative,
        kind = base.kind,
        line = base.line_no,
        find = base.find,
        replace = base.replace,
        expected = base.expected,
        note = base.note,
    }
    out[#out + 1] = candidate
end

--- Byte offset of the `)` matching `open` on one line, ignoring brackets of
--- other kinds.
---@param line string
---@param open integer One-based byte index of `(`.
---@return integer?
local function matching_paren(line, open)
    local depth = 0
    for index = open, #line do
        local char = line:sub(index, index)
        if char == '(' then
            depth = depth + 1
        elseif char == ')' then
            depth = depth - 1
            if depth == 0 then
                return index
            end
        end
    end
end

--- Top-level comma positions and argument spans between the parentheses.
---@param line string
---@param open integer One-based byte index of `(`.
---@param close integer One-based byte index of `)`.
---@return integer[] commas
---@return integer[] starts
---@return integer[] ends
local function split_arguments(line, open, close)
    local commas, starts, ends = {}, { open + 1 }, {}
    local depth = 0
    for index = open + 1, close - 1 do
        local char = line:sub(index, index)
        if char == '(' or char == '[' or char == '{' then
            depth = depth + 1
        elseif char == ')' or char == ']' or char == '}' then
            depth = depth - 1
        elseif char == ',' and depth == 0 then
            commas[#commas + 1] = index
            ends[#ends + 1] = index - 1
            starts[#starts + 1] = index + 1
        end
    end
    ends[#ends + 1] = close - 1
    return commas, starts, ends
end

--- Break the last argument out of a call on this line.
---@param out bench.RepairCandidate[]
---@param file string
---@param relative string
---@param line_no integer
---@param line string
local function scan_arity(out, file, relative, line_no, line)
    if has_literal(line) or is_comment(trim(line)) then
        return
    end
    local init = 1
    while true do
        local start, _, name = line:find('([%a_][%w_]*)%s*%(', init)
        if not start then
            return
        end
        local open = line:find('(', start, true)
        local close = open and matching_paren(line, open)
        if close and not KEYWORDS[name] and name ~= 'await' then
            ---@cast open integer
            ---@cast close integer
            local commas, starts, ends = split_arguments(line, open, close)
            if #commas >= 1 then
                local last_argument = trim(line:sub(starts[#starts], ends[#ends]))
                if last_argument ~= '' then
                    local comma = commas[#commas]
                    add(out, {
                        file = file,
                        relative = relative,
                        kind = 'arity',
                        line_no = line_no,
                        line_text = line,
                        find = line:sub(comma, close - 1),
                        replace = '',
                        expected = { 'arguments but', 'argument', 'expected' },
                        note = ('removes the last argument of `%s(...)`'):format(name),
                    })
                    return
                end
            end
        end
        init = start + 1
        if init > #line then
            return
        end
    end
end

---@param out bench.RepairCandidate[]
---@param file string
---@param relative string
---@param line_no integer
---@param line string
local function scan_field(out, file, relative, line_no, line)
    if has_literal(line) or is_comment(trim(line)) then
        return
    end
    local init = 1
    while true do
        local start, stop, receiver, field = line:find('([%a_][%w_]*)%.([%l_][%w_]*)', init)
        if not start then
            return
        end
        local after = line:sub(stop + 1, stop + 1)
        local before = start > 1 and line:sub(start - 1, start - 1) or ''
        local is_field = after == '' or after:find '^[%s%);,}]' ~= nil
        if is_field and before ~= ':' and before ~= '.' and not KEYWORDS[field] then
            add(out, {
                file = file,
                relative = relative,
                kind = 'field',
                line_no = line_no,
                line_text = line,
                find = receiver .. '.' .. field,
                replace = receiver .. '.' .. field .. '_x',
                expected = { 'no field' },
                note = ('renames the field `%s` at its use'):format(field),
            })
            return
        end
        init = stop + 1
    end
end

---@param out bench.RepairCandidate[]
---@param file string
---@param relative string
---@param line_no integer
---@param line string
local function scan_method(out, file, relative, line_no, line)
    if has_literal(line) or is_comment(trim(line)) then
        return
    end
    local init = 1
    while true do
        local start, stop, receiver, method = line:find('([%a_][%w_]*)%.(%l[%w_]*)%s*%(', init)
        if not start then
            return
        end
        if not KEYWORDS[method] and method ~= 'await' then
            add(out, {
                file = file,
                relative = relative,
                kind = 'method',
                line_no = line_no,
                line_text = line,
                find = receiver .. '.' .. method,
                replace = receiver .. '.' .. method .. '_x',
                expected = { 'no method named' },
                note = ('renames the method call `%s.%s(...)`'):format(receiver, method),
            })
            return
        end
        init = stop + 1
    end
end

---@param out bench.RepairCandidate[]
---@param file string
---@param relative string
---@param line_no integer
---@param line string
local function scan_await(out, file, relative, line_no, line)
    if has_literal(line) or is_comment(trim(line)) then
        return
    end
    if count_plain(line, '.await?') ~= 1 then
        return
    end
    add(out, {
        file = file,
        relative = relative,
        kind = 'await',
        line_no = line_no,
        line_text = line,
        find = '.await',
        replace = '',
        expected = { '`?` operator', 'Try' },
        note = 'deletes the `.await` before a `?`',
    })
end

---@param out bench.RepairCandidate[]
---@param file string
---@param relative string
---@param line_no integer
---@param line string
local function scan_str(out, file, relative, line_no, line)
    if is_comment(trim(line)) then
        return
    end
    local start, stop, literal = line:find '"([^"]*)"%.into%(%)'
    if not start then
        start, stop, literal = line:find '"([^"]*)"%.to_string%(%)'
    end
    if start and count_plain(line, line:sub(start, stop)) == 1 then
        add(out, {
            file = file,
            relative = relative,
            kind = 'str',
            line_no = line_no,
            line_text = line,
            find = line:sub(start, stop),
            replace = '"' .. literal .. '"',
            expected = { 'mismatched types', 'expected `String`', 'expected String' },
            note = 'passes a string literal where a `String` is expected',
        })
    end
end

--- Find calls to functions defined in the same file and rename one of them.
---@param out bench.RepairCandidate[]
---@param file string
---@param relative string
---@param lines string[]
local function scan_function_calls(out, file, relative, lines)
    local names = {}
    for _, line in ipairs(lines) do
        local name = line:match '^%s*[%w_%s]-fn%s+([%a_][%w_]*)%s*%('
        if name then
            names[name] = true
        end
    end
    local definitions = vim.tbl_keys(names)
    table.sort(definitions)
    for index, line in ipairs(lines) do
        if not has_literal(line) and not is_comment(trim(line)) and not line:match '%f[%w_]fn%s' then
            for _, name in ipairs(definitions) do
                if line:find('%f[%w_]' .. name .. '%s*%(', 1) and not line:match('%f[%w_]fn%s+' .. name .. '%s*%(') then
                    add(out, {
                        file = file,
                        relative = relative,
                        kind = 'path',
                        line_no = index,
                        line_text = line,
                        find = name,
                        replace = name .. '_x',
                        expected = { 'cannot find', 'no method named' },
                        note = ('renames a call to the function `%s`'):format(name),
                    })
                end
            end
        end
    end
end

--- Every Rust file under the project, sorted, excluding `target/`.
---@param root string
---@return string[]
local function rust_files(root)
    local files = vim.fn.glob(root .. '/{src,tests,benches,examples}/**/*.rs', true, true)
    if #files == 0 then
        files = vim.fn.glob(root .. '/**/*.rs', true, true)
    end
    local out = {}
    for _, path in ipairs(files) do
        if not path:find('/target/', 1, true) then
            out[#out + 1] = path
        end
    end
    table.sort(out)
    return out
end

---@param candidates bench.RepairCandidate[]
---@return bench.RepairCandidate[]
local function round_robin(candidates)
    local by_kind = {}
    for _, candidate in ipairs(candidates) do
        by_kind[candidate.kind] = by_kind[candidate.kind] or {}
        table.insert(by_kind[candidate.kind], candidate)
    end
    local kinds = {}
    for kind in pairs(by_kind) do
        table.insert(kinds, kind)
    end
    table.sort(kinds)
    local out = {}
    local index = 1
    while true do
        local added = false
        for _, kind in ipairs(kinds) do
            local candidate = by_kind[kind][index]
            if candidate then
                out[#out + 1] = candidate
                added = true
            end
        end
        if not added then
            return out
        end
        index = index + 1
    end
end

--- Build every break candidate, ordered so the kinds take turns.
---@param root string
---@return bench.RepairCandidate[]
function M.candidates(root)
    local candidates = {}
    local prefix = root:gsub('/$', '')
    for _, file in ipairs(rust_files(root)) do
        local relative = file:sub(#prefix + 2)
        local lines = vim.fn.readfile(file)
        for index, line in ipairs(lines) do
            scan_field(candidates, file, relative, index, line)
            scan_method(candidates, file, relative, index, line)
            scan_arity(candidates, file, relative, index, line)
            scan_await(candidates, file, relative, index, line)
            scan_str(candidates, file, relative, index, line)
        end
        scan_function_calls(candidates, file, relative, lines)
    end
    return round_robin(candidates)
end

--- The source text of a candidate's file after its one edit.
---@param lines string[]
---@param candidate bench.RepairCandidate
---@return string[]
function M.broken_lines(lines, candidate)
    local out = vim.list_extend({}, lines)
    local line = out[candidate.line]
    local start, stop = line:find(candidate.find, 1, true)
    if not start then
        error('candidate text not found on line ' .. candidate.line .. ': ' .. candidate.find)
    end
    out[candidate.line] = line:sub(1, start - 1) .. candidate.replace .. line:sub(stop + 1)
    return out
end

return M
