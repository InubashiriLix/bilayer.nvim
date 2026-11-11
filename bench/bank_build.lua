-- Builds the offline completion case bank from a Rust project.
--
-- Run with BENCH_BANK_PROJECT set to the project root and BENCH_BANK_OUT set
-- to the output directory. The builder writes one JSON file per case, a
-- manifest for the development split, a manifest for the held-out split, and
-- a frozen identity file. Output is deterministic except for the creation time
-- recorded in the frozen file.

local M = {}

local bank_c4 = require 'bank_c4'
local repair = require 'bank_repair'

local KEYWORDS = {
    ['if'] = true,
    ['while'] = true,
    ['for'] = true,
    match = true,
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
    Some = true,
    Ok = true,
    Err = true,
    Self = true,
    self = true,
}

local BOUNDARY = '[%w_]'

---@param value any
---@return string
local function canonical(value)
    local kind = type(value)
    if kind == 'string' then
        return vim.json.encode(value)
    end
    if kind == 'boolean' then
        return value and 'true' or 'false'
    end
    if kind == 'number' then
        assert(value == math.floor(value), 'case numbers are integers')
        return string.format('%d', value)
    end
    if kind ~= 'table' then
        error('unsupported case value: ' .. kind)
    end
    local count = 0
    for _ in pairs(value) do
        count = count + 1
    end
    if count == #value and count > 0 then
        local parts = {}
        for index = 1, #value do
            parts[#parts + 1] = canonical(value[index])
        end
        return '[' .. table.concat(parts, ',') .. ']'
    end
    local keys = {}
    for key in pairs(value) do
        assert(type(key) == 'string', 'case keys are strings')
        keys[#keys + 1] = key
    end
    table.sort(keys)
    local parts = {}
    for _, key in ipairs(keys) do
        parts[#parts + 1] = vim.json.encode(key) .. ':' .. canonical(value[key])
    end
    return '{' .. table.concat(parts, ',') .. '}'
end

M.canonical = canonical

---@param path string
---@return string
local function read_bytes(path)
    local stat = assert(vim.uv.fs_stat(path), 'cannot stat ' .. path)
    local fd = assert(vim.uv.fs_open(path, 'r', 438), 'cannot open ' .. path)
    local data = assert(vim.uv.fs_read(fd, stat.size, 0), 'cannot read ' .. path)
    assert(vim.uv.fs_close(fd))
    return data
end

M.read_bytes = read_bytes

---@param text string
---@param word string
---@return integer
local function word_count(text, word)
    local count, pos = 0, 1
    while true do
        local first, last = text:find(word, pos, true)
        if not first then
            return count
        end
        local before = first > 1 and text:sub(first - 1, first - 1) or ''
        local after = text:sub(last + 1, last + 1)
        if not before:match(BOUNDARY) and not after:match(BOUNDARY) then
            count = count + 1
        end
        pos = last + 1
    end
end

M.word_count = word_count

---@param text string
---@param word string
---@return boolean
local function has_word(text, word)
    return word_count(text, word) > 0
end

--- Collapse whitespace the way the collector renders a definition line.
---@param text string
---@return string
local function clean_detail(text)
    return (text:gsub('%s+', ' '):gsub('%(%s', '('):gsub('^ ', ''):gsub(' $', ''))
end

M.clean_detail = clean_detail

--- The first non-empty line of a doc comment, without its marker.
---@param text string
---@return string
local function first_doc_line(text)
    for line in text:gmatch '[^\n]+' do
        local stripped = vim.trim(line):gsub('^//[/!]%s?', '')
        stripped = clean_detail(stripped)
        if stripped ~= '' then
            return stripped
        end
    end
    return ''
end

M.first_doc_line = first_doc_line

---@param data string
---@return string[] lines
---@return integer[] offsets Byte offset of each line start.
local function split_lines(data)
    local lines, offsets, start = {}, {}, 0
    while true do
        local newline = data:find('\n', start + 1, true)
        if not newline then
            lines[#lines + 1] = data:sub(start + 1)
            offsets[#offsets + 1] = start
            return lines, offsets
        end
        lines[#lines + 1] = data:sub(start + 1, newline - 1)
        offsets[#offsets + 1] = start
        start = newline
    end
end

M.split_lines = split_lines

---@param list table[]
---@param count integer
---@return table[]
local function spread(list, count)
    if #list <= count then
        return vim.deepcopy(list)
    end
    if count <= 1 then
        return { list[1] }
    end
    local out = {}
    for index = 1, count do
        local item = math.floor((index - 1) * (#list - 1) / (count - 1) + 0.5) + 1
        out[#out + 1] = list[item]
    end
    return out
end

---@param per_file table<string, table[]>
---@return table[]
local function interleave(per_file)
    local paths = {}
    for path in pairs(per_file) do
        paths[#paths + 1] = path
    end
    table.sort(paths)
    local out = {}
    for round = 1, 1000 do
        local added = false
        for _, path in ipairs(paths) do
            local item = per_file[path][round]
            if item then
                out[#out + 1] = item
                added = true
            end
        end
        if not added then
            return out
        end
    end
    error 'interleave did not finish'
end

---@param root string
---@return string[] paths Relative paths of the project source files, sorted.
local function source_paths(root)
    local files = vim.fn.glob(root .. '/src/**/*.rs', true, true)
    local out = {}
    local prefix = vim.fs.normalize(root) .. '/'
    for _, path in ipairs(files) do
        if not path:find('/target/', 1, true) then
            out[#out + 1] = vim.fs.normalize(path):sub(#prefix + 1)
        end
    end
    table.sort(out)
    return out
end

---@class bench.bank.Line
---@field path string
---@field row integer Zero-based row.
---@field text string Raw line text.
---@field data string Whole source file.

---@class bench.bank.Def
---@field path string
---@field row integer Zero-based row of the definition.
---@field open integer One-based byte index of `(`.
---@field close integer One-based byte index of `)`.
---@field params string[] Parameter names.
---@field doc? { first: integer, last: integer, text: string }

---@class bench.bank.Call
---@field path string
---@field row integer Zero-based row.
---@field col integer Zero-based byte column of the cut point.
---@field close_col integer One-based byte index of `)`.
---@field name string
---@field args string Argument text.

---@class bench.bank.Field
---@field path string
---@field row integer Zero-based row.
---@field col integer Zero-based byte column of the field name.
---@field name string

---@param path string
---@param data string
---@param defs table<string, bench.bank.Def[]>
---@param calls bench.bank.Call[]
---@param fields bench.bank.Field[]
---@param docs table<string, { first: integer, last: integer, text: string }[]>
local function scan_file(path, data, defs, calls, fields, docs)
    local lines = split_lines(data)
    local current_struct
    local doc_start
    for index, line in ipairs(lines) do
        local row = index - 1
        if vim.trim(line):sub(1, 3) == '///' then
            doc_start = doc_start or index
        elseif doc_start then
            docs[path] = docs[path] or {}
            docs[path][#docs[path] + 1] = {
                first = doc_start - 1,
                last = index - 2,
                text = table.concat(lines, '\n', doc_start, index - 1),
            }
            doc_start = nil
        end
        local name = line:match 'fn%s+([%a_][%w_]*)%s*%('
        if
            name
            and vim.trim(line):sub(1, 2) ~= '//'
            and not line:find('"', 1, true)
            and not line:find("'", 1, true)
        then
            local open = line:find('(', line:find('fn', 1, true) + 2, true)
            local close
            if open then
                local depth = 0
                for column = open, #line do
                    local char = line:sub(column, column)
                    if char == '(' then
                        depth = depth + 1
                    elseif char == ')' then
                        depth = depth - 1
                        if depth == 0 then
                            close = column
                            break
                        end
                    end
                end
            end
            if close then
                local params = {}
                for part in line:sub(open + 1, close - 1):gmatch '[^,]+' do
                    local param = part:match '^%s*&?%s*([a-z_][%w_]*)%s*:'
                    if param then
                        params[#params + 1] = param
                    end
                end
                local doc
                local above = index - 1
                while above >= 1 and vim.trim(lines[above]):sub(1, 3) == '///' do
                    above = above - 1
                end
                if above < index - 1 then
                    local doc_lines = {}
                    for doc_row = above + 1, index - 1 do
                        doc_lines[#doc_lines + 1] = lines[doc_row]
                    end
                    doc = {
                        first = above,
                        last = index - 2,
                        text = table.concat(doc_lines, '\n'),
                    }
                end
                defs[name] = defs[name] or {}
                table.insert(defs[name], {
                    path = path,
                    row = row,
                    open = open,
                    close = close,
                    params = params,
                    doc = doc,
                })
            end
        end

        local struct_name = vim.trim(line):match '^struct%s+([%a_][%w_]*)%s*{%s*$'
            or vim.trim(line):match '^pub%s+struct%s+([%a_][%w_]*)%s*{%s*$'
        if struct_name then
            current_struct = true
        elseif current_struct and vim.trim(line):match '^}' then
            current_struct = nil
        elseif current_struct then
            local field_name = vim.trim(line):match '^pub%s+([a-z_][%w_]*)%s*:'
                or vim.trim(line):match '^([a-z_][%w_]*)%s*:'
            if field_name then
                local column = line:find(field_name, 1, true)
                local before = column and column > 1 and line:sub(column - 1, column - 1) or ''
                local after = column and line:sub(column + #field_name, column + #field_name) or ''
                if column and not before:match(BOUNDARY) and not after:match(BOUNDARY) then
                    fields[#fields + 1] = {
                        path = path,
                        row = row,
                        col = column - 1,
                        name = field_name,
                    }
                end
            end
        end

        local trimmed = vim.trim(line)
        if
            trimmed ~= ''
            and trimmed:sub(1, 2) ~= '//'
            and not line:find('"', 1, true)
            and not line:find("'", 1, true)
        then
            local pos = 1
            while true do
                local open = line:find('(', pos, true)
                if not open then
                    break
                end
                local last = open - 1
                while last >= 1 and line:sub(last, last):match '%s' do
                    last = last - 1
                end
                local first = last
                while first >= 1 and line:sub(first, first):match '[%w_]' do
                    first = first - 1
                end
                local call_name = line:sub(first + 1, last)
                local before = first >= 1 and line:sub(first, first) or ''
                local is_definition = line:sub(1, first):match 'fn%s*$' ~= nil
                if
                    call_name:match '^[%a_][%w_]*$'
                    and not KEYWORDS[call_name]
                    and not is_definition
                    and before ~= '.'
                    and before ~= ':'
                then
                    local depth, close = 0, nil
                    for column = open, #line do
                        local char = line:sub(column, column)
                        if char == '(' then
                            depth = depth + 1
                        elseif char == ')' then
                            depth = depth - 1
                            if depth == 0 then
                                close = column
                                break
                            end
                        end
                    end
                    if close then
                        local args = vim.trim(line:sub(open + 1, close - 1))
                        if args ~= '' and #args <= 120 then
                            calls[#calls + 1] = {
                                path = path,
                                row = row,
                                col = open,
                                close_col = close,
                                name = call_name,
                                args = args,
                            }
                        end
                    end
                end
                pos = open + 1
            end
        end
    end
end

---@param path string
---@param line string
---@param row integer
---@return boolean
local function is_line_candidate(path, line, row)
    if row <= 20 then
        return false
    end
    local text = vim.trim(line)
    if #text < 10 or #text > 120 then
        return false
    end
    if line:find('"', 1, true) or line:find("'", 1, true) then
        return false
    end
    local prefix = text:match '^[%w_]+'
    if
        prefix == 'fn'
        or prefix == 'impl'
        or prefix == 'struct'
        or prefix == 'enum'
        or prefix == 'trait'
        or prefix == 'use'
        or prefix == 'mod'
        or prefix == 'const'
        or prefix == 'static'
        or prefix == 'type'
    then
        return false
    end
    if text:sub(1, 1) == '#' or text:sub(1, 3) == '///' or text:sub(1, 2) == '//' then
        return false
    end
    if text:match '^[%]%})]+[;,]?$' then
        return false
    end
    return true
end

---@param lines string[]
---@param row integer Zero-based row.
---@return string Cut buffer line.
local function cut_line(lines, row, col, close_col)
    return lines[row + 1]:sub(1, col) .. lines[row + 1]:sub(close_col + 1)
end

---@class bench.bank.Candidate
---@field group string
---@field experiment string
---@field path string
---@field row integer
---@field col integer
---@field close_col? integer
---@field expected string
---@field reference_suffix string
---@field dependency table
---@field ablation table
---@field source_project? string
---@field diagnostic? table

---@param project string
---@return table<string, bench.bank.Candidate[]>
local function candidates(project)
    local paths = source_paths(project)
    assert(#paths > 0, 'project has no Rust source files: ' .. project)
    local defs, calls, fields, docs = {}, {}, {}, {}
    for _, path in ipairs(paths) do
        scan_file(path, read_bytes(project .. '/' .. path), defs, calls, fields, docs)
    end

    local c1, c2, c3, c5 = {}, {}, {}, {}
    for _, path in ipairs(paths) do
        c1[path] = {}
        c2[path] = {}
        c3[path] = {}
        c5[path] = {}
    end

    local data_cache = {}
    for _, path in ipairs(paths) do
        data_cache[path] = read_bytes(project .. '/' .. path)
        local lines = split_lines(data_cache[path])
        for _, call in ipairs(calls) do
            if call.path == path then
                local row = call.row + 1

                -- C2: the callee is defined in another file.
                local token
                local definition
                local function_names = {}
                for name in pairs(defs) do
                    function_names[#function_names + 1] = name
                end
                table.sort(function_names)
                for _, other_name in ipairs(function_names) do
                    for _, item in ipairs(defs[other_name]) do
                        if other_name == call.name and item.path ~= path and #item.params >= 2 then
                            for _, param in ipairs(item.params) do
                                if has_word(call.args, param) then
                                    token = param
                                    definition = item
                                    break
                                end
                            end
                            if definition then
                                break
                            end
                        end
                    end
                    if definition then
                        break
                    end
                end
                if definition and #call.args <= 120 then
                    local definition_lines = split_lines(read_bytes(project .. '/' .. definition.path))
                    local declaration = definition_lines[definition.row + 1] or ''
                    local fn_at = declaration:find('fn%s')
                    local probe = fn_at
                            and clean_detail(declaration:sub(fn_at, definition.close))
                        or ''
                    if probe ~= '' then
                        c2[path][#c2[path] + 1] = {
                            group = 'C2',
                            experiment = 'args',
                            path = path,
                            row = call.row,
                            col = call.col,
                            close_col = call.close_col,
                            expected = call.args,
                            reference_suffix = call.args .. ')',
                            dependency = {
                                kind = 'definition',
                                block = 'call_signature',
                                file = definition.path,
                                span = { definition.row + 1, fn_at - 1, definition.row + 1, definition.close },
                                token = token,
                                probe = probe,
                                note = 'the parameter names and their order arrive through call_signature, which carries '
                                    .. call.name
                                    .. "'s signature from another file",
                            },
                            ablation = {
                                removed_span = definition.path .. ':' .. (definition.row + 1),
                                after_removal = 'unverified',
                            },
                        }
                    end
                end

                -- C3: the answer names a value that only the doc comment above
                -- the callee explains. call_signature carries that doc.
                local doc_token, doc_definition
                for _, item in ipairs(defs[call.name] or {}) do
                    if item.doc then
                        local seen = {}
                        for doc_word in item.doc.text:gmatch '[%a_][%w_]+' do
                            if
                                not seen[doc_word]
                                and #doc_word >= 3
                                and has_word(call.args, doc_word)
                            then
                                seen[doc_word] = true
                                doc_token, doc_definition = doc_word, item
                                break
                            end
                        end
                    end
                    if doc_token then
                        break
                    end
                end
                local probe = doc_definition and first_doc_line(doc_definition.doc.text) or ''
                if doc_token and probe ~= '' then
                    local doc_first = doc_definition.doc.first
                    local doc_last = doc_definition.doc.last
                    local dependency_lines = split_lines(
                        read_bytes(project .. '/' .. doc_definition.path)
                    )
                    c3[path][#c3[path] + 1] = {
                        group = 'C3',
                        experiment = 'args',
                        path = path,
                        row = call.row,
                        col = call.col,
                        close_col = call.close_col,
                        expected = call.args,
                        reference_suffix = call.args .. ')',
                        dependency = {
                            kind = 'doc',
                            block = 'call_signature',
                            file = doc_definition.path,
                            span = { doc_first + 1, 0, doc_last + 1, #dependency_lines[doc_last + 1] },
                            token = doc_token,
                            probe = probe,
                            note = 'the doc comment above '
                                .. call.name
                                .. ' arrives through call_signature and names '
                                .. doc_token,
                        },
                        ablation = {
                            removed_span = doc_definition.path .. ':' .. (doc_first + 1),
                            after_removal = 'unverified',
                        },
                    }
                end

                -- C5: the answer names a field declared by a struct in the
                -- same file.
                local field
                for _, item in ipairs(fields) do
                    if item.path == path and #item.name >= 4 and has_word(call.args, item.name) then
                        field = item
                        break
                    end
                end
                if field then
                    local lines_copy = vim.deepcopy(lines)
                    lines_copy[row] = cut_line(lines, call.row, call.col, call.close_col)
                    local visible = table.concat(lines_copy, '\n')
                    local count = word_count(visible, field.name)
                    local field_line = lines[field.row + 1]
                    local inside = field_line:sub(field.col + 1, field.col + #field.name) == field.name
                    if count >= 1 and inside then
                        c5[path][#c5[path] + 1] = {
                            group = 'C5',
                            experiment = 'args',
                            path = path,
                            row = call.row,
                            col = call.col,
                            close_col = call.close_col,
                            expected = call.args,
                            reference_suffix = call.args .. ')',
                            dependency = {
                                kind = 'none',
                                note = 'the field name is declared in the same file, but the symbols block that would show it is disabled by default, so the case measures behaviour without it',
                            },
                            ablation = { removed_span = '', after_removal = 'none' },
                        }
                    end
                end
            end
        end
    end

    for _, path in ipairs(paths) do
        local lines = split_lines(read_bytes(project .. '/' .. path))
        for row, line in ipairs(lines) do
            if is_line_candidate(path, line, row - 1) then
                c1[path][#c1[path] + 1] = {
                    group = 'C1',
                    experiment = 'line',
                    path = path,
                    row = row - 1,
                    col = 0,
                    expected = line,
                    reference_suffix = line .. '\n',
                    dependency = { kind = 'none', note = '答案不依赖另一个文件或声明' },
                    ablation = { removed_span = '', after_removal = 'none' },
                }
            end
        end
    end

    local out = {}
    local maps = { { 'C1', c1 }, { 'C2', c2 }, { 'C3', c3 }, { 'C5', c5 } }
    for _, entry in ipairs(maps) do
        local group_name, item = entry[1], entry[2]
        for _, list in pairs(item) do
            table.sort(list, function(left, right)
                if left.path ~= right.path then
                    return left.path < right.path
                end
                if left.row ~= right.row then
                    return left.row < right.row
                end
                return left.col < right.col
            end)
        end
        local per_file = {}
        for _, path in ipairs(paths) do
            local list = item[path]
            if #list > 0 then
                per_file[path] = spread(list, group_name == 'C3' and 8 or 4)
            end
        end
        out[group_name] = interleave(per_file)
    end
    return out
end

---@param candidate bench.bank.Candidate
---@param id string
---@param split string
---@param project string
---@param pristine string
---@return table
local function make_case(candidate, id, split, project, pristine)
    local case = {
        schema = 'bilayer.case/2',
        id = id,
        group = candidate.group,
        split = split,
        experiment = candidate.experiment,
        project = project,
        path = candidate.path,
        row = candidate.row,
        col = candidate.col,
        pristine_sha256 = pristine,
        expected = candidate.expected,
        reference_suffix = candidate.reference_suffix,
        dependency = candidate.dependency,
        ablation = candidate.ablation,
    }
    if candidate.experiment == 'line' then
        case.nrows = 1
    elseif candidate.close_col then
        case.close_col = candidate.close_col
    end
    if candidate.source_project then
        case.source_project = candidate.source_project
    end
    if candidate.diagnostic then
        case.diagnostic = candidate.diagnostic
    end
    case.case_hash = vim.fn.sha256(canonical(case))
    return case
end

---@param record table
---@param id string
---@param split string
---@param project string
---@param pristine string
---@return table
local function make_repair_case(record, id, split, project, pristine)
    local case = {
        schema = 'bilayer.case/2',
        id = id,
        group = record.group,
        split = split,
        experiment = 'repair',
        project = project,
        path = record.path,
        kind = record.kind,
        pristine_sha256 = pristine,
        original = record.original,
        broken = record.broken,
        edit = { line = record.line, find = record.find, replace = record.replace },
        fix = { find = record.fix.find, replace = record.fix.replace },
        error = record.error,
        dependency = record.dependency,
        ablation = record.ablation,
    }
    case.case_hash = vim.fn.sha256(canonical(case))
    return case
end

---@param cases table[]
---@param split string
---@return table[]
local function manifest_rows(cases, split)
    local rows = {}
    for _, case in ipairs(cases) do
        if case.split == split then
            rows[#rows + 1] = { id = case.id, group = case.group, case_hash = case.case_hash }
        end
    end
    table.sort(rows, function(left, right)
        return left.id < right.id
    end)
    return rows
end

---@param rows table[]
---@return string
local function rows_hash(rows)
    local lines = {}
    for _, row in ipairs(rows) do
        lines[#lines + 1] = row.id .. '\t' .. row.case_hash
    end
    table.sort(lines)
    return vim.fn.sha256(table.concat(lines, '\n'))
end

M.rows_hash = rows_hash

---@param args string[]
---@return string
local function run_command(args)
    local ok, result = pcall(vim.system, args, { text = true })
    if not ok then
        return 'unavailable'
    end
    local waited = result:wait()
    if waited.code ~= 0 then
        return 'unavailable'
    end
    return vim.trim(waited.stdout or '')
end

---@param repo string
---@return string
local function git_commit(repo)
    local ok, result = pcall(vim.system, { 'git', '-C', repo, 'rev-parse', 'HEAD' }, { text = true })
    if not ok then
        return 'unavailable'
    end
    local waited = result:wait()
    if waited.code ~= 0 or not waited.stdout then
        return 'unavailable'
    end
    return vim.trim(waited.stdout)
end

---@return string
local function bench_dir()
    return vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2)))
end

---@class bench.bank.BuildOptions
---@field project string Project root.
---@field out string Output root.
---@field per_split? integer Cases per split in each group, default 6.
---@field cargo? boolean Run the offline cargo proof for repair groups, default true.
---@field c4? boolean Build the diagnostic-dependent fixture cases, default false.

--- Build the bank and write every file below `out`.
---@param options bench.bank.BuildOptions
---@return table
function M.build(options)
    local project_root = assert(vim.uv.fs_realpath(options.project), 'project does not exist: ' .. options.project)
    local out = vim.fs.normalize(options.out)
    local per_split = options.per_split or 6
    assert(per_split >= 1, 'per_split must be positive')
    assert(out ~= '/' and out ~= vim.fs.normalize(project_root), 'refusing to write the bank into the project')
    local project = vim.fs.basename(project_root)

    local groups = candidates(project_root)
    local cases = {}
    local group_names = {}
    for group in pairs(groups) do
        group_names[#group_names + 1] = group
    end
    table.sort(group_names)
    local group_summary = {}
    for _, group in ipairs(group_names) do
        local list = groups[group]
        local wanted = per_split * 2
        -- A group that cannot fill its split is emitted short and recorded,
        -- never padded with cases that do not satisfy its rule.
        local count = math.min(#list, wanted)
        local dev_total = math.ceil(count / 2)
        local dev, heldout = {}, {}
        for index = 1, count do
            if index % 2 == 1 then
                dev[#dev + 1] = list[index]
            else
                heldout[#heldout + 1] = list[index]
            end
        end
        local function sort_candidates(items)
            table.sort(items, function(left, right)
                if left.path ~= right.path then
                    return left.path < right.path
                end
                if left.row ~= right.row then
                    return left.row < right.row
                end
                return left.col < right.col
            end)
        end
        sort_candidates(dev)
        sort_candidates(heldout)
        local hashes = {}
        for _, path in ipairs(source_paths(project_root)) do
            hashes[path] = vim.fn.sha256(read_bytes(project_root .. '/' .. path))
        end
        for index, candidate in ipairs(dev) do
            cases[#cases + 1] =
                make_case(candidate, ('%s-%03d'):format(group, index), 'dev', project, hashes[candidate.path])
        end
        for index, candidate in ipairs(heldout) do
            cases[#cases + 1] = make_case(
                candidate,
                ('%s-%03d'):format(group, dev_total + index),
                'heldout',
                project,
                hashes[candidate.path]
            )
        end
        group_summary[group] = {
            wanted = wanted,
            candidates = #list,
            cases = #dev + #heldout,
        }
        if #list < wanted then
            group_summary[group].shortfall = { wanted = wanted, candidates = #list }
        end
    end

    local proven, repair_status = {}, {}
    if options.cargo ~= false then
        proven, repair_status = repair.prove(project_root, per_split * 2)
    else
        for _, group in ipairs(repair.GROUPS) do
            repair_status[group] = {
                status = 'unavailable',
                candidates = 0,
                proven = 0,
                reason = 'cargo proof is disabled for this build',
            }
        end
    end
    local repair_cases = {}
    for _, group in ipairs(repair.GROUPS) do
        local list = proven[group] or {}
        local wanted = per_split * 2
        local count = math.min(#list, wanted)
        if count > 0 then
            -- Number the development cases first and the held-out cases after
            -- them, so a group that is short still has contiguous ids.
            local dev_total = math.ceil(count / 2)
            local dev_seen, heldout_seen = 0, 0
            for index = 1, count do
                local split = index % 2 == 1 and 'dev' or 'heldout'
                local number
                if split == 'dev' then
                    dev_seen = dev_seen + 1
                    number = dev_seen
                else
                    heldout_seen = heldout_seen + 1
                    number = dev_total + heldout_seen
                end
                local record = list[index]
                repair_cases[#repair_cases + 1] = make_repair_case(
                    record,
                    ('%s-%03d'):format(group, number),
                    split,
                    project,
                    vim.fn.sha256(read_bytes(project_root .. '/' .. record.path))
                )
            end
        end
    end

    local repair_summary = { wanted_per_group = per_split * 2, proven = #repair_cases, groups = {} }
    for _, group in ipairs(repair.GROUPS) do
        local state = repair_status[group] or {}
        local emitted = 0
        for _, case in ipairs(repair_cases) do
            if case.group == group then
                emitted = emitted + 1
            end
        end
        local complete = emitted == per_split * 2
        local shortfall
        if not complete then
            shortfall = {
                wanted = per_split * 2,
                cases = emitted,
                skipped = state.skipped or {},
            }
        end
        repair_summary.groups[group] = {
            status = complete and 'proven' or (emitted > 0 and 'partial' or 'unavailable'),
            candidates = state.candidates or 0,
            proven = state.proven or 0,
            cases = emitted,
            reason = complete and nil or state.reason,
            shortfall = shortfall,
            missing = state.missing or {},
        }
    end
    vim.list_extend(cases, repair_cases)

    local c4_cases, c4_summary = {}, nil
    if options.c4 then
        local fixture_root = out .. '/c4_fixture'
        local manifest = bank_c4.materialize(fixture_root)
        local candidates_c4 = bank_c4.candidates()
        local proven_c4, c4_failures, c4_reason, paths = bank_c4.prove(fixture_root, candidates_c4)
        local rejected_c4 = 0
        for _, failure in ipairs(c4_failures) do
            if failure.rejected then
                rejected_c4 = rejected_c4 + 1
            end
        end
        local half = math.floor(#proven_c4 / 2 + 0.5)
        for index, candidate in ipairs(proven_c4) do
            local split = index <= half and 'dev' or 'heldout'
            local number = split == 'dev' and index or (per_split + index - half)
            local case =
                make_case(candidate, ('C4-%03d'):format(number), split, candidate.project, manifest[candidate.path])
            c4_cases[#c4_cases + 1] = case
        end
        table.sort(c4_cases, function(left, right)
            return left.id < right.id
        end)
        local dev, heldout = 0, 0
        for _, case in ipairs(c4_cases) do
            if case.split == 'dev' then
                dev = dev + 1
            else
                heldout = heldout + 1
            end
        end
        local c4_reason_final
        if #c4_cases == 0 then
            c4_reason_final = c4_reason
                or (
                    rejected_c4 > 0 and ('%d candidates settled on a diagnostic that carries no field name'):format(
                        rejected_c4
                    )
                )
                or 'no candidate produced an observed diagnostic'
        end
        c4_summary = {
            source_project = 'fixture',
            wanted = per_split * 2,
            candidates = #candidates_c4,
            emitted = #c4_cases,
            observed = #c4_cases,
            dev = dev,
            heldout = heldout,
            status = #c4_cases > 0 and 'proven' or 'unavailable',
            reason = c4_reason_final,
            rejected = rejected_c4,
            failures = c4_failures,
            fixture = { hash = bank_c4.manifest_hash(manifest), files = vim.tbl_count(manifest) },
            toolchain = { rust_analyzer = paths.rust_analyzer, parser = paths.parser },
        }
        vim.list_extend(cases, c4_cases)
    end

    local cases_dir = out .. '/cases'
    vim.fn.mkdir(cases_dir, 'p')
    for _, case in ipairs(cases) do
        local path = cases_dir .. '/' .. case.id .. '.json'
        vim.fn.writefile({ canonical(case) }, path)
    end

    local dev_rows = manifest_rows(cases, 'dev')
    local heldout_rows = manifest_rows(cases, 'heldout')
    local dev_manifest = { schema = 'bilayer.manifest/1', split = 'dev', cases = dev_rows }
    local heldout_manifest = { schema = 'bilayer.manifest/1', split = 'heldout', cases = heldout_rows }
    vim.fn.writefile({ canonical(dev_manifest) }, out .. '/manifest.json')
    vim.fn.writefile({ canonical(heldout_manifest) }, out .. '/heldout.manifest.json')

    local frozen = {
        schema = 'bilayer.frozen/2',
        bank_hash = rows_hash(vim.list_extend(vim.deepcopy(dev_rows), vim.deepcopy(heldout_rows))),
        dev_manifest_hash = rows_hash(dev_rows),
        heldout_manifest_hash = rows_hash(heldout_rows),
        manifest_sha256 = vim.fn.sha256(read_bytes(out .. '/manifest.json')),
        case_count = { dev = #dev_rows, heldout = #heldout_rows, total = #cases },
        git_commit = git_commit(vim.fs.dirname(bench_dir())),
        toolchain = {
            nvim = table.concat({ vim.version().major, vim.version().minor, vim.version().patch }, '.'),
            rustc = run_command { 'rustc', '--version' },
        },
        repair = repair_summary,
        groups = group_summary,
        c4 = c4_summary,
        created_at = os.date '!%Y-%m-%dT%H:%M:%SZ',
    }
    vim.fn.writefile({ canonical(frozen) }, out .. '/FROZEN.json')

    return {
        out = out,
        project = project,
        cases = #cases,
        dev = #dev_rows,
        heldout = #heldout_rows,
        groups = group_names,
        repair = #repair_cases,
        c4 = #c4_cases,
        repair_groups = vim.deepcopy(repair.GROUPS),
        group_summary = group_summary,
        bank_hash = frozen.bank_hash,
    }
end

---@return table
local function env_options()
    local repo = vim.fs.dirname(bench_dir())
    local project = vim.env.BENCH_BANK_PROJECT or vim.env.BENCH_PROJECT
    assert(project and project ~= '', 'BENCH_BANK_PROJECT or BENCH_PROJECT is required')
    local out = vim.env.BENCH_BANK_OUT
    if not out or out == '' then
        out = repo .. '/bench/bank/stage1'
    end
    return {
        project = project,
        out = out,
        per_split = tonumber(vim.env.BENCH_BANK_PER_SPLIT or '') or 6,
        c4 = vim.env.BENCH_BANK_C4 ~= '0',
    }
end

--- Write the bank and print a one-line summary.
function M.main()
    local summary = M.build(env_options())
    print(
        ('bank: %d cases (%d dev, %d heldout, %d repair, %d c4) from %s in %s, bank_hash %s'):format(
            summary.cases,
            summary.dev,
            summary.heldout,
            summary.repair,
            summary.c4,
            summary.project,
            summary.out,
            summary.bank_hash
        )
    )
end

return M
