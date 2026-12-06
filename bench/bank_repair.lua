-- Discovers repair candidates in a Rust project and proves them offline.
--
-- A candidate is one deterministic line edit that breaks the build and whose
-- reverse edit restores it. Proof runs `cargo check --offline --locked` inside
-- a throwaway copy of the project: the broken copy must exit non-zero with an
-- error on the edited file, and the restored copy must exit zero. A group with
-- no proven cases is reported as unavailable and contributes no case.

local M = {}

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
    self = true,
    Self = true,
    Some = true,
    Ok = true,
    Err = true,
}

local GROUPS = { 'R1', 'R2', 'R3', 'R4', 'R5' }

M.GROUPS = GROUPS

---@param path string
---@return string
function M.read_bytes(path)
    local stat = assert(vim.uv.fs_stat(path), 'cannot stat ' .. path)
    local fd = assert(vim.uv.fs_open(path, 'r', 438), 'cannot open ' .. path)
    local data = assert(vim.uv.fs_read(fd, stat.size, 0), 'cannot read ' .. path)
    assert(vim.uv.fs_close(fd))
    return data
end

---@param path string
---@param data string
function M.write_bytes(path, data)
    local fd = assert(vim.uv.fs_open(path, 'w', 438), 'cannot open ' .. path)
    assert(vim.uv.fs_write(fd, data, 0))
    assert(vim.uv.fs_close(fd))
end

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

local BOUNDARY = '[%w_]'

---@param text string
---@param word string
---@return boolean
local function has_word(text, word)
    local init = 1
    while true do
        local first, last = text:find(word, init, true)
        if not first then
            return false
        end
        local before = first > 1 and text:sub(first - 1, first - 1) or ''
        local after = text:sub(last + 1, last + 1)
        if not before:match(BOUNDARY) and not after:match(BOUNDARY) then
            return true
        end
        init = last + 1
    end
end

---@param text string
---@return string
local function trim(text)
    return (text:gsub('^%s+', ''):gsub('%s+$', ''))
end

---@param text string
---@return boolean
local function is_comment(text)
    local trimmed = trim(text)
    return trimmed:sub(1, 2) == '//' or trimmed:sub(1, 2) == '/*' or trimmed:sub(1, 1) == '*'
end

---@param line string
---@return boolean
local function has_literal(line)
    return line:find('"', 1, true) ~= nil or line:find("'", 1, true) ~= nil
end

---@param root string
---@return string[]
local function rust_files(root)
    local files = vim.fn.glob(root .. '/{src,tests,benches,examples}/**/*.rs', true, true)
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

--- Put ordinary constants before enum variants, keeping the rest of the order.
---@param text string
---@param open integer One-based index of `(`.
---@return integer?
local function matching_close(text, open)
    local depth = 0
    for index = open, #text do
        local char = text:sub(index, index)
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

--- Replace one occurrence of `find` on one line.
---@param data string
---@param line_no integer One-based line.
---@param find string
---@param replace string
---@return string
function M.replace_on_line(data, line_no, find, replace)
    local lines, offsets = split_lines(data)
    local text = lines[line_no]
    assert(text, ('line %d is past the end of the file'):format(line_no))
    local first = text:find(find, 1, true)
    assert(first, ('text not found on line %d: %s'):format(line_no, find))
    assert(count_plain(text, find) == 1, ('text occurs more than once on line %d: %s'):format(line_no, find))
    local broken = text:sub(1, first - 1) .. replace .. text:sub(first + #find)
    local start = offsets[line_no] + 1
    local stop = offsets[line_no + 1] or (#data + 1)
    return data:sub(1, start - 1) .. broken .. data:sub(stop)
end

---@param path string
---@param data string
---@param candidates table
---@param kind string
---@param line integer
---@param find string
---@param replace string
---@param codes string[]
---@param fragments string[]
---@param dependency table
---@param ablation table
local function add(candidates, path, data, kind, line, find, replace, codes, fragments, dependency, ablation)
    if find == '' or find == replace then
        return
    end
    local lines = split_lines(data)
    local text = lines[line]
    if not text then
        return
    end
    if count_plain(text, find) ~= 1 then
        return
    end
    local broken = text:sub(1, text:find(find, 1, true) - 1) .. replace .. text:sub(text:find(find, 1, true) + #find)
    if broken == text or count_plain(broken, replace) < 1 then
        return
    end
    local fix = { find = replace, replace = find }
    if count_plain(broken, fix.find) ~= 1 then
        return
    end
    candidates[#candidates + 1] = {
        group = candidates.group,
        kind = kind,
        path = path,
        line = line,
        find = find,
        replace = replace,
        fix = fix,
        codes = codes,
        fragments = fragments,
        dependency = dependency,
        ablation = ablation,
    }
end

---@param root string
---@param path string
---@param lines string[]
---@param out table
local function scan_mutability(root, path, lines, out)
    for row, line in ipairs(lines) do
        local name = line:match '^%s*let%s+mut%s+([%a_][%w_]*)%s*[:=]'
        if name and not is_comment(line) and not has_literal(line) and count_plain(line, 'let mut ') == 1 then
            local mutated = false
            for other = row + 1, #lines do
                local text = lines[other]
                if not is_comment(text) then
                    -- A plain assignment and a compound assignment such as
                    -- `+=` both need a mutable binding.
                    if
                        text:find('%f[%w_]' .. name .. '%s*[%+%-%*/%%&|<>^]*=[^=]')
                        or text:find('&mut%s+' .. name .. '%f[%W]')
                    then
                        mutated = true
                        break
                    end
                end
            end
            if mutated then
                add(
                    out,
                    path,
                    table.concat(lines, '\n'),
                    'mutability',
                    row,
                    'let mut ',
                    'let ',
                    { 'E0384', 'E0594', 'E0596' },
                    { 'immutable', 'as mutable', 'cannot assign' },
                    {
                        kind = 'diagnostic',
                        note = 'cargo reports the binding is not mutable; the repair prompt carries that diagnostic',
                    },
                    { removed_span = '', after_removal = 'none' }
                )
            end
        end
    end
end

---@param root string
---@param path string
---@param lines string[]
---@param defs table<string, table[]>
---@param out table
local function scan_arity(root, path, lines, defs, out)
    local data = table.concat(lines, '\n')
    for row, line in ipairs(lines) do
        if not is_comment(line) and not has_literal(line) then
            local init = 1
            while true do
                local start, stop, name = line:find('([%a_][%w_]*)%s*%(', init)
                if not start then
                    break
                end
                local before = start > 1 and line:sub(start - 1, start - 1) or ''
                local open = stop
                local close = open and line:sub(open, open) == '(' and matching_close(line, open) or nil
                local definition
                for _, item in ipairs(defs[name] or {}) do
                    if item.path ~= path and #item.params >= 2 then
                        definition = item
                        break
                    end
                end
                if
                    definition
                    and close
                    and before ~= '.'
                    and before ~= ':'
                    and not KEYWORDS[name]
                    and not line:sub(1, start - 1):match 'fn%s+$'
                then
                    ---@cast open integer
                    ---@cast close integer
                    local depth, comma = 0, nil
                    for index = open + 1, close - 1 do
                        local char = line:sub(index, index)
                        if char == '(' or char == '[' or char == '{' then
                            depth = depth + 1
                        elseif char == ')' or char == ']' or char == '}' then
                            depth = depth - 1
                        elseif char == ',' and depth == 0 then
                            comma = index
                        end
                    end
                    if comma and close > comma + 1 then
                        local call = line:sub(start, close)
                        local broken_call = line:sub(start, open) .. line:sub(open + 1, comma - 1) .. ')'
                        if count_plain(line, call) == 1 and count_plain(line, broken_call) == 0 then
                            local candidate = {
                                group = out.group,
                                kind = 'arity',
                                path = path,
                                line = row,
                                find = line:sub(comma, close),
                                replace = ')',
                                fix = { find = broken_call, replace = call },
                                codes = { 'E0061' },
                                fragments = { 'takes', 'argument' },
                                dependency = {
                                    kind = 'diagnostic',
                                    note = 'cargo reports that '
                                        .. name
                                        .. ' takes a different number of arguments; the repair prompt carries that diagnostic',
                                },
                                ablation = {
                                    removed_span = definition.path .. ':' .. (definition.row + 1),
                                    after_removal = 'unverified',
                                },
                            }
                            if count_plain(line, candidate.find) == 1 and count_plain(line, call) == 1 then
                                out[#out + 1] = candidate
                            end
                        end
                    end
                end
                init = open + 1
            end
        end
    end
end

---@param path string
---@param lines string[]
---@param out table
local function scan_traits(path, lines, out, local_traits)
    for row, line in ipairs(lines) do
        if line:match '^%s*impl%s+[%a_][%w_:]*%s+for%s+[%a_][%w_]*' then
            local trait = line:match '^%s*impl%s+([%a_][%w_:]*)%s+for'
            local depth = 0
            for other = row, #lines do
                local text = lines[other]
                if other > row then
                    local name = text:match '^%s*fn%s+([%a_][%w_]*)%s*%('
                    if name and depth == 1 then
                        add(
                            out,
                            path,
                            table.concat(lines, '\n'),
                            'trait_impl',
                            other,
                            'fn ' .. name,
                            'fn ' .. name .. '_x',
                            { 'E0407', 'E0046' },
                            { 'not a member of trait', 'not all trait items implemented' },
                            {
                                kind = 'diagnostic',
                                note = local_traits[trait]
                                        and ('the method name comes from trait ' .. trait .. ', declared in ' .. local_traits[trait] .. '; the repair prompt carries the diagnostic')
                                    or (
                                        'the method name comes from trait '
                                        .. trait
                                        .. ', which the project does not declare (it is a standard-library or dependency trait); the repair prompt carries the diagnostic'
                                    ),
                            },
                            { removed_span = path .. ':' .. row, after_removal = 'unverified' }
                        )
                        break
                    end
                end
                for char in text:gmatch '[{}]' do
                    depth = depth + (char == '{' and 1 or -1)
                end
                if other > row and depth <= 0 then
                    break
                end
            end
        end
    end
end

---@param text string
---@param token string Text containing word characters, such as `Type::NAME`.
---@return boolean
local function has_exact_token(text, token)
    local init = 1
    while true do
        local first, last = text:find(token, init, true)
        if not first then
            return false
        end
        local before = first > 1 and text:sub(first - 1, first - 1) or ''
        local after = text:sub(last + 1, last + 1)
        if not before:match(BOUNDARY) and not after:match(BOUNDARY) then
            return true
        end
        init = last + 1
    end
end

---@param line string
---@return integer
local function brace_delta(line)
    local text = line:gsub('".-"', '""'):gsub("'.-'", "''")
    local delta = 0
    for char in text:gmatch '[{}]' do
        delta = delta + (char == '{' and 1 or -1)
    end
    return delta
end

--- Free constants: `const NAME: …` or `pub const NAME: …` at the file root.
---@param path string
---@param lines string[]
---@param consts table<string, table>
local function collect_consts(path, lines, consts)
    for row, line in ipairs(lines) do
        local name = line:match '^pub const ([A-Z][A-Z0-9_]*)%s*:' or line:match '^const ([A-Z][A-Z0-9_]*)%s*:'
        if name and not consts[name] then
            local col = line:find(name, 1, true)
            consts[name] = { name = name, path = path, row = row, col = col }
        end
    end
end

--- Associated constants and enum variants, keyed by `Type::NAME`.
---@param path string
---@param lines string[]
---@param items table<string, table>
local function collect_type_items(path, lines, items)
    local block, depth
    for row, line in ipairs(lines) do
        if block then
            local name
            if depth == 1 and not is_comment(line) then
                if block.kind == 'impl' then
                    name = line:match '^%s+pub%s+const%s+([A-Z][A-Z0-9_]*)%s*:'
                        or line:match '^%s+const%s+([A-Z][A-Z0-9_]*)%s*:'
                else
                    name = line:match '^%s+([A-Z][%w_]*)%s*[,({=]'
                end
            end
            local key = name and (block.type .. '::' .. name) or nil
            if key and not items[key] then
                items[key] = {
                    kind = block.kind == 'impl' and 'associated_constant' or 'variant',
                    type = block.type,
                    name = name,
                    path = path,
                    row = row,
                    col = line:find(name, 1, true),
                }
            end
            depth = depth + brace_delta(line)
            if depth <= 0 then
                block = nil
            end
        else
            local impl_type = line:match '^%s*impl%s+([%a_][%w_]*)%s*{'
            local enum_type = line:match '^%s*enum%s+([%a_][%w_]*)%s*{'
                or line:match '^%s*pub%s+enum%s+([%a_][%w_]*)%s*{'
            if impl_type or enum_type then
                block = { kind = impl_type and 'impl' or 'enum', type = impl_type or enum_type }
                depth = brace_delta(line)
                if depth <= 0 then
                    block = nil
                end
            end
        end
    end
end

---@param path string
---@param lines string[]
---@param consts table<string, table>
---@param items table<string, table>
---@param out table
local function scan_constants(path, lines, consts, items, out)
    local data = table.concat(lines, '\n')
    local names, tokens = {}, {}
    for name in pairs(consts) do
        names[#names + 1] = name
    end
    for token in pairs(items) do
        tokens[#tokens + 1] = token
    end
    table.sort(names)
    table.sort(tokens)
    for row, line in ipairs(lines) do
        if not is_comment(line) and not line:match '^%s*use%s' then
            local added = false
            for _, name in ipairs(names) do
                local definition = consts[name]
                if definition.path ~= path and has_word(line, name) and count_plain(line, name) == 1 then
                    add(
                        out,
                        path,
                        data,
                        'constant',
                        row,
                        name,
                        name .. '_x',
                        { 'E0425', 'E0433', 'E0412', 'E0432' },
                        { 'cannot find' },
                        {
                            kind = 'diagnostic',
                            note = 'cargo reports that it cannot find the constant; the repair prompt carries that diagnostic',
                        },
                        { removed_span = definition.path .. ':' .. definition.row, after_removal = 'unverified' }
                    )
                    added = true
                    break
                end
            end
            if not added then
                for _, token in ipairs(tokens) do
                    local definition = items[token]
                    -- R5 is about constants only. Enum variants are not constants,
                    -- so they stay in the discovery tables but are never emitted.
                    if
                        definition.kind ~= 'variant'
                        and definition.path ~= path
                        and count_plain(line, token) == 1
                        and has_exact_token(line, token)
                    then
                        add(
                            out,
                            path,
                            data,
                            'constant',
                            row,
                            token,
                            token .. '_x',
                            { 'E0599' },
                            -- The message is "no variant, associated function, or
                            -- constant named ...", all bytes plain ASCII.
                            { 'constant named' },
                            {
                                kind = 'diagnostic',
                                note = 'cargo reports that it cannot find the associated constant; the repair prompt carries that diagnostic',
                            },
                            {
                                removed_span = definition.path .. ':' .. definition.row,
                                after_removal = 'unverified',
                            }
                        )
                        break
                    end
                end
            end
        end
    end
end

---@param lines string[]
---@param defs table<string, table[]>
---@param path string
local function collect_defs(path, lines, defs)
    for row, line in ipairs(lines) do
        local name = line:match '^%s*pub%s+fn%s+([%a_][%w_]*)%s*%(' or line:match '^%s*fn%s+([%a_][%w_]*)%s*%('
        if name and not has_literal(line) then
            local open = line:find('(', line:find(name, 1, true), true)
            local close = open and matching_close(line, open)
            if open and close then
                local params = {}
                for part in line:sub(open + 1, close - 1):gmatch '[^,]+' do
                    local param = part:match '^%s*&?%s*mut%s+([a-z_][%w_]*)%s*:'
                        or part:match '^%s*&?%s*([a-z_][%w_]*)%s*:'
                    if param then
                        params[#params + 1] = param
                    end
                end
                defs[name] = defs[name] or {}
                defs[name][#defs[name] + 1] = {
                    name = name,
                    path = path,
                    row = row,
                    col = line:find(name, 1, true),
                    open = open,
                    close = close,
                    params = params,
                }
            end
        end
    end
end

---@param root string
---@return table<string, table[]>
function M.candidates(root)
    local paths = rust_files(root)
    local lines_by_path, data_by_path = {}, {}
    for _, path in ipairs(paths) do
        data_by_path[path] = M.read_bytes(root .. '/' .. path)
        lines_by_path[path] = split_lines(data_by_path[path])
    end
    local groups = {}
    for _, group in ipairs(GROUPS) do
        groups[group] = {}
        groups[group].group = group
    end
    local defs, consts, items, local_traits = {}, {}, {}, {}
    for _, path in ipairs(paths) do
        collect_defs(path, lines_by_path[path], defs)
        collect_consts(path, lines_by_path[path], consts)
        collect_type_items(path, lines_by_path[path], items)
        for _, line in ipairs(lines_by_path[path]) do
            local name = line:match '^%s*pub%s+trait%s+([%a_][%w_]*)' or line:match '^%s*trait%s+([%a_][%w_]*)'
            if name and not local_traits[name] then
                local_traits[name] = path
            end
        end
    end
    for _, path in ipairs(paths) do
        local lines = lines_by_path[path]
        scan_mutability(root, path, lines, groups.R1)
        scan_arity(root, path, lines, defs, groups.R2)
        scan_traits(path, lines, groups.R4, local_traits)
        scan_constants(path, lines, consts, items, groups.R5)
    end
    local ordered = {}
    for _, group in ipairs(GROUPS) do
        local list = groups[group]
        table.sort(list, function(left, right)
            if left.path ~= right.path then
                return left.path < right.path
            end
            if left.line ~= right.line then
                return left.line < right.line
            end
            return left.find < right.find
        end)
        local per_file = {}
        for _, path in ipairs(paths) do
            local items = {}
            for _, item in ipairs(list) do
                if item.path == path then
                    items[#items + 1] = item
                end
            end
            if #items > 0 then
                per_file[path] = spread(items, 4)
            end
        end
        ordered[group] = interleave(per_file)
    end
    return ordered
end

--- Copy a project tree into a throwaway directory.
---@param source string
---@param destination string
function M.copy_project(source, destination)
    vim.fn.mkdir(destination, 'p')
    vim.fn.system { 'cp', '-a', source .. '/.', destination }
    assert(vim.v.shell_error == 0, 'cannot copy project: ' .. source)
    vim.fn.delete(destination .. '/target', 'rf')
    vim.fn.delete(destination .. '/.git', 'rf')
end

--- Run the offline reference check in `dir`.
---@param dir string
---@return table
function M.cargo_check(dir)
    local ok, result = pcall(vim.system, { 'cargo', 'check', '--offline', '--locked', '--message-format=json' }, {
        cwd = dir,
        text = true,
        env = {
            CARGO_NET_OFFLINE = 'true',
            RUSTUP_AUTO_INSTALL = '0',
            RUSTUP_NO_UPDATE_CHECK = '1',
        },
    })
    if not ok then
        return { code = -1, stdout = '', stderr = tostring(result), unavailable = tostring(result) }
    end
    ---@cast result vim.SystemObj
    local waited = result:wait()
    return {
        code = waited.code or -1,
        stdout = waited.stdout or '',
        stderr = waited.stderr or '',
    }
end

--- Crates cargo reported as missing from the offline cache.
---@param text string
---@return string[]
function M.missing_dependencies(text)
    local seen, out = {}, {}
    for name in text:gmatch 'failed to download `([^`]+)`' do
        if not seen[name] then
            seen[name] = true
            out[#out + 1] = name
        end
    end
    table.sort(out)
    return out
end

--- Cargo.lock registry packages whose crate archive is not in the local cache.
---@param root string Project root.
---@return integer total
---@return integer missing
local function lock_cache_gaps(root)
    local lock = root .. '/Cargo.lock'
    if not vim.uv.fs_stat(lock) then
        return 0, 0
    end
    local cargo_home = vim.env.CARGO_HOME or ((vim.env.HOME or '') .. '/.cargo')
    local cached = {}
    for _, path in ipairs(vim.fn.glob(cargo_home .. '/registry/cache/*/*.crate', false, true)) do
        cached[vim.fs.basename(path)] = true
    end
    local total, missing = 0, 0
    local name, version, registry = nil, nil, false
    local function finish()
        if name and version and registry then
            total = total + 1
            if not cached[name .. '-' .. version .. '.crate'] then
                missing = missing + 1
            end
        end
        name, version, registry = nil, nil, false
    end
    for line in (M.read_bytes(lock) .. '\n'):gmatch '([^\n]*)\n' do
        if line == '[[package]]' or line == '' then
            finish()
        else
            local key, value = line:match '^([%a_]+)%s*=%s*"(.-)"$'
            if key == 'name' then
                name = value
            elseif key == 'version' then
                version = value
            elseif key == 'source' then
                registry = value:find('registry+', 1, true) ~= nil
            end
        end
    end
    finish()
    return total, missing
end

---@param text string
---@return string
local function first_error_line(text)
    for line in text:gmatch '[^\n]+' do
        if line:match '^error' then
            return line
        end
    end
    return ''
end

---@param file_name string
---@param path string
---@return boolean
local function same_file(file_name, path)
    local normalized = file_name:gsub('\\', '/')
    return normalized == path or normalized:sub(-(#path + 1)) == '/' .. path
end

--- Error diagnostics from compiler messages for one project file.
---@param stdout string
---@param path string
---@return table[]
function M.diagnostics(stdout, path)
    local out = {}
    for line in stdout:gmatch '[^\n]+' do
        local ok, value = pcall(vim.json.decode, line)
        if ok and type(value) == 'table' and value.reason == 'compiler-message' and type(value.message) == 'table' then
            local message = value.message
            if message.level == 'error' then
                for _, span in ipairs(message.spans or {}) do
                    if span.is_primary and type(span.file_name) == 'string' and same_file(span.file_name, path) then
                        out[#out + 1] = {
                            code = message.code and message.code.code or '',
                            line = span.line_start,
                            text = message.message or '',
                        }
                        break
                    end
                end
            end
        end
    end
    return out
end

---@param list table[]
---@param candidate table
---@return table?
local function matching_error(list, candidate)
    local function matches(item)
        local code_ok = false
        for _, code in ipairs(candidate.codes) do
            if item.code == code then
                code_ok = true
            end
        end
        if not code_ok then
            return false
        end
        for _, fragment in ipairs(candidate.fragments) do
            if item.text:find(fragment, 1, true) then
                return true
            end
        end
        return false
    end
    for _, item in ipairs(list) do
        if item.line == candidate.line and matches(item) then
            return item
        end
    end
    for _, item in ipairs(list) do
        if matches(item) then
            return item
        end
    end
end

---@param text string
---@param candidate table
---@return string[]
local function matched_fragments(text, candidate)
    local out = {}
    for _, fragment in ipairs(candidate.fragments) do
        if text:find(fragment, 1, true) then
            out[#out + 1] = fragment
        end
    end
    return out
end

---@param record table
---@param work string
---@param candidate table
---@return table? proven
---@return string? reason
local function prove_one(record, work, candidate)
    local target = work .. '/' .. candidate.path
    if not vim.uv.fs_stat(target) then
        return nil, 'candidate file is not in the project copy: ' .. candidate.path
    end
    local pristine = M.read_bytes(target)
    local ok, broken = pcall(M.replace_on_line, pristine, candidate.line, candidate.find, candidate.replace)
    if not ok then
        return nil, tostring(broken)
    end
    M.write_bytes(target, broken)
    local before = M.cargo_check(work)
    M.write_bytes(target, pristine)
    if before.code == 0 then
        return nil,
            'the broken copy still compiles; the line is not compiled by cargo check, as with code behind #[cfg(test)]'
    end
    local error_item = matching_error(M.diagnostics(before.stdout, candidate.path), candidate)
    if not error_item then
        return nil, 'the broken copy has no matching error'
    end
    local after = M.cargo_check(work)
    if after.code ~= 0 then
        return nil, 'the restored copy does not compile'
    end
    record.group = candidate.group
    record.kind = candidate.kind
    record.path = candidate.path
    record.line = candidate.line
    record.find = candidate.find
    record.replace = candidate.replace
    record.fix = candidate.fix
    local pristine_lines = split_lines(pristine)
    local broken_lines = split_lines(broken)
    record.original = pristine_lines[candidate.line]
    record.broken = broken_lines[candidate.line]
    record.error = {
        code = error_item.code,
        line = error_item.line,
        fragments = matched_fragments(error_item.text, candidate),
        check_exit = { before = before.code, after = after.code },
    }
    local first = vim.trim((error_item.text or ''):match '^[^\n]*' or '')
    local probe = vim.fn.strcharpart(first, 0, 160)
    record.dependency = {
        kind = 'diagnostic',
        block = 'diagnostics',
        code = error_item.code,
        probe = probe,
        token = probe,
        note = candidate.dependency.note,
    }
    record.ablation = candidate.ablation
    return record
end

---@param work string
---@param reason string
---@return string
local function clean_reason(work, reason)
    return (reason:gsub(vim.pesc(vim.fs.normalize(work)), '<copy>'))
end

--- Prove candidates for every repair group.
---@param root string Project root.
---@param wanted integer Cases wanted per group.
---@return table<string, table[]> proven
---@return table<string, table> status
function M.prove(root, wanted)
    local candidates = M.candidates(root)
    local status, proven = {}, {}
    for _, group in ipairs(GROUPS) do
        status[group] = {
            status = 'unavailable',
            candidates = #candidates[group],
            proven = 0,
            reason = 'no candidate passed the offline reference check',
        }
        proven[group] = {}
    end
    status.R3 = {
        status = 'unavailable',
        candidates = #candidates.R3,
        proven = 0,
        reason = 'R3 is a test failure; the allowed reference check is cargo check only, which cannot observe it',
    }
    if vim.fn.executable 'cargo' ~= 1 then
        for _, group in ipairs(GROUPS) do
            if group ~= 'R3' then
                status[group].reason = 'cargo is not installed'
            end
        end
        return proven, status
    end
    local work = vim.fn.tempname()
    local ok, groups_proven, groups_status = pcall(function()
        M.copy_project(root, work)
        local baseline = M.cargo_check(work)
        if baseline.code ~= 0 then
            local text = baseline.stderr .. baseline.stdout
            local missing = M.missing_dependencies(text)
            local reason = clean_reason(work, first_error_line(text))
            if reason == '' then
                reason = 'the pristine copy does not pass cargo check'
            end
            local total, uncached = lock_cache_gaps(root)
            if uncached > 0 then
                reason = ('%d of %d Cargo.lock crates have no cached .crate; cargo check --offline --locked exits %d: %s'):format(
                    uncached,
                    total,
                    baseline.code,
                    reason
                )
            end
            for _, group in ipairs(GROUPS) do
                if group ~= 'R3' then
                    status[group].status = 'unavailable'
                    status[group].missing = missing
                    status[group].reason = reason
                end
            end
            return proven, status
        end
        for _, group in ipairs(GROUPS) do
            if group ~= 'R3' then
                local list = candidates[group]
                if #list == 0 then
                    status[group].reason = 'the project has no candidate for this group'
                else
                    local accepted, skipped = {}, {}
                    local failure
                    for _, candidate in ipairs(list) do
                        if #accepted >= wanted then
                            break
                        end
                        local record, why = prove_one({}, work, candidate)
                        if record then
                            accepted[#accepted + 1] = record
                        elseif why == 'the restored copy does not compile' then
                            accepted = {}
                            failure = why
                            skipped = { { path = candidate.path, line = candidate.line, reason = why } }
                            break
                        else
                            skipped[#skipped + 1] = { path = candidate.path, line = candidate.line, reason = why }
                        end
                    end
                    proven[group] = accepted
                    status[group].proven = #accepted
                    status[group].skipped = skipped
                    if #accepted >= wanted then
                        status[group].status = 'proven'
                        status[group].reason = nil
                    else
                        status[group].status = #accepted > 0 and 'partial' or 'unavailable'
                        status[group].reason = failure
                            or ('only %d of %d cases could be proven'):format(#accepted, wanted)
                    end
                end
            end
        end
        return proven, status
    end)
    vim.fn.delete(work, 'rf')
    if not ok then
        error(groups_proven, 0)
    end
    return groups_proven, groups_status
end

return M
