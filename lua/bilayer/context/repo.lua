--- Fast local repository context retriever for code completion.
--- Collects manifest/module structure, imported and referenced symbol skeletons,
--- and IDF-weighted similar code chunks from other files in the workspace.
local M = {}

local uv = vim.uv

local FILE_LIST_TTL_MS = 30000
local DISK_STAT_TTL_MS = 5000
local MAX_DEF_LINES = 18
local MAX_DEF_CHARS = 700
local MAX_MANIFEST_DEPS = 32
local MAX_MANIFEST_MODULES = 24
local MAX_QUERY_BEFORE_LINES = 48
local MAX_QUERY_AFTER_LINES = 12
local MAX_SYMBOL_WINDOW_BEFORE = 14
local MAX_SYMBOL_WINDOW_AFTER = 6
local MAX_SCOPE_SCAN_LINES = 80
local MAX_CALLSITE_SNIPPETS = 2
local MAX_ROOTS = 8

local SKIP_DIRS = {
    ['.git'] = true,
    ['.hg'] = true,
    ['.svn'] = true,
    ['target'] = true,
    ['node_modules'] = true,
    ['dist'] = true,
    ['build'] = true,
    ['vendor'] = true,
    ['.venv'] = true,
    ['venv'] = true,
    ['__pycache__'] = true,
    ['.next'] = true,
    ['.cache'] = true,
}

--- Cross-filetype groups whose source/header files belong to the same project graph.
---@type table<string, string>
local FILETYPE_FAMILIES = {
    c = 'c_family',
    cpp = 'c_family',
    cuda = 'c_family',
    objc = 'c_family',
    objcpp = 'c_family',
    javascript = 'js_family',
    javascriptreact = 'js_family',
    typescript = 'js_family',
    typescriptreact = 'js_family',
    vue = 'js_family',
    svelte = 'js_family',
    astro = 'js_family',
    java = 'jvm_family',
    kotlin = 'jvm_family',
    sh = 'sh_family',
    bash = 'sh_family',
    zsh = 'sh_family',
}

---@type table<string, string>
local ft_by_ext_cache = {}

--- Detect the Neovim filetype of a path, caching by extension for speed.
---@param path string
---@return string
local function detect_filetype(path)
    local ext = (path:match '%.([^/%.]+)$' or ''):lower()
    if ext ~= '' then
        local cached = ft_by_ext_cache[ext]
        if cached ~= nil then
            return cached
        end
        local ft = vim.filetype.match { filename = 'file.' .. ext } or ''
        ft_by_ext_cache[ext] = ft
        return ft
    end
    return vim.filetype.match { filename = path } or ''
end

-- Prefer the repository root (.git) so monorepos and multi-crate workspaces
-- index sibling packages; fall back to language build/package manifests outside git.
local ROOT_MARKERS = {
    '.git',
    'Cargo.toml',
    'pyproject.toml',
    'setup.py',
    'requirements.txt',
    'package.json',
    'tsconfig.json',
    'CMakeLists.txt',
    'compile_commands.json',
    'meson.build',
    'Makefile',
    'go.mod',
    'pom.xml',
    'build.gradle',
    'build.gradle.kts',
    'Package.swift',
    'build.zig',
    'Gemfile',
    'composer.json',
}

local STOPWORDS = {}
for word in
    (
        'and as async await break case catch class const continue crate def default do dyn else elseif enum '
        .. 'export extern false fn for from func function goto if impl import in interface is let local loop '
        .. 'match mod move mut new nil none not null of or pub private protected public ref return self Self '
        .. 'static struct super switch then this throw trait true try type typeof unsafe use var void where '
        .. 'while with yield Some None Ok Err Result Option String str Vec Box Arc Rc Clone Copy Debug Default '
        .. 'PartialEq Eq Hash Send Sync Sized usize isize u8 u16 u32 u64 i8 i16 i32 i64 f32 f64 bool char '
        .. 'unwrap expect clone to_string to_owned into from iter into_iter map filter collect len is_empty '
        .. 'push insert get format println eprintln todo unimplemented assert assert_eq'
    ):gmatch '[%a_][%w_]*'
do
    STOPWORDS[word] = true
end

---@class bilayer.context.repo.Definition
---@field name string
---@field kind string
---@field rel_path string
---@field start_row integer One-based inclusive.
---@field end_row integer One-based inclusive.
---@field first_line string Trimmed first non-comment declaration line.
---@field text string Compact definition skeleton.

---@class bilayer.context.repo.Chunk
---@field rel_path string
---@field start_row integer One-based inclusive.
---@field end_row integer One-based inclusive.
---@field text string
---@field tokens table<string, boolean>
---@field weight number Precomputed sum of token IDF weights.

---@class bilayer.context.repo.FileEntry
---@field path string
---@field rel_path string
---@field dir string
---@field stamp string
---@field lines string[]
---@field imported_stems table<string, boolean>
---@field chunks bilayer.context.repo.Chunk[]
---@field definitions bilayer.context.repo.Definition[]

---@class bilayer.context.repo.RootIndex
---@field root string
---@field files_checked_at integer
---@field disk_checked_at integer
---@field idf_built_at integer
---@field files_anchor_dir string?
---@field truncated boolean
---@field candidate_paths string[]
---@field entries table<string, bilayer.context.repo.FileEntry>
---@field idf table<string, number>
---@field defs_by_name table<string, bilayer.context.repo.Definition[]>
---@field manifest_stamp string?
---@field manifest_deps string[]
---@field dirty boolean

---@class bilayer.context.repo.Stats
---@field elapsed_ms number
---@field cache_hit boolean
---@field files_indexed integer
---@field manifest_chars integer
---@field definitions_chars integer
---@field similar_chars integer
---@field definitions_count integer
---@field chunks_count integer

---@type table<string, bilayer.context.repo.RootIndex>
local root_cache = {}
---@type string[]
local root_order = {}

--- Clear all cached workspace indices.
function M.reset()
    root_cache = {}
    root_order = {}
end

---@param text string
---@return table<string, boolean>
local function extract_tokens(text)
    local tokens = {}
    for word in text:gmatch '[%a_][%w_]*' do
        if #word >= 3 and not STOPWORDS[word] then
            tokens[word] = true
            -- Split snake_case and CamelCase into sub-tokens so related names match.
            if word:find('_', 1, true) then
                for part in word:gmatch '[^_]+' do
                    if #part >= 3 and not STOPWORDS[part] then
                        tokens[part:lower()] = true
                    end
                end
            elseif word:find '%u' and word:find '%l' then
                local lowered = word:gsub('(%l)(%u)', '%1_%2'):lower()
                for part in lowered:gmatch '[^_]+' do
                    if #part >= 3 and not STOPWORDS[part] then
                        tokens[part] = true
                    end
                end
            end
        end
    end
    return tokens
end

---@param path string
---@return string
local function file_ext(path)
    return (path:match '%.([^/%.]+)$' or ''):lower()
end

---@param bufnr integer
---@return (fun(path: string): boolean)? matcher
---@return string family_key
local function language_matcher(bufnr)
    local buf_name = vim.api.nvim_buf_get_name(bufnr)
    local ft = vim.bo[bufnr].filetype
    if ft == nil or ft == '' then
        ft = detect_filetype(buf_name)
    end
    local buf_ext = file_ext(buf_name)
    local family = ft ~= '' and FILETYPE_FAMILIES[ft] or nil
    if family then
        return function(path)
            local pft = detect_filetype(path)
            if pft ~= '' and FILETYPE_FAMILIES[pft] == family then
                return true
            end
            return buf_ext ~= '' and file_ext(path) == buf_ext
        end,
            family
    end
    if ft ~= '' then
        return function(path)
            local pft = detect_filetype(path)
            if pft == ft then
                return true
            end
            return buf_ext ~= '' and file_ext(path) == buf_ext
        end,
            ft
    end
    if buf_ext ~= '' then
        return function(path)
            return file_ext(path) == buf_ext
        end, 'ext:' .. buf_ext
    end
    return nil, 'any'
end

---@param bufnr integer
---@return string? root
---@return string? buf_path
---@return string? rel_path
local function resolve_root(bufnr)
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name == '' then
        return nil, nil, nil
    end
    local full = vim.fs.normalize(vim.fn.fnamemodify(name, ':p'))
    local root = vim.fs.root(full, ROOT_MARKERS) or vim.fs.dirname(full)
    if not root or root == '' then
        return nil, full, nil
    end
    root = vim.fs.normalize(root)
    local prefix = root == '/' and '/' or (root .. '/')
    local rel = full:sub(1, #prefix) == prefix and full:sub(#prefix + 1) or vim.fs.basename(full)
    return root, full, rel
end

--- Return the workspace-relative path of `bufnr`, or its basename when no root is found.
---@param bufnr integer
---@return string?
function M.relative_path(bufnr)
    if bufnr == 0 then
        bufnr = vim.api.nvim_get_current_buf()
    end
    local _, _, rel = resolve_root(bufnr)
    return rel
end

--- Count leading shared directory segments between two slash-separated relative paths.
---@param a string
---@param b string
---@return integer
local function shared_dir_prefix(a, b)
    local a_parts = vim.split(a, '/', { plain = true, trimempty = true })
    local b_parts = vim.split(b, '/', { plain = true, trimempty = true })
    local n = math.min(#a_parts - 1, #b_parts - 1)
    local shared = 0
    for i = 1, n do
        if a_parts[i] == b_parts[i] then
            shared = shared + 1
        else
            break
        end
    end
    return shared
end

---@param root string
---@param matches_lang (fun(path: string): boolean)?
---@param max_files integer
---@param anchor_rel string?
---@return string[] files
---@return boolean truncated
local function list_workspace_files(root, matches_lang, max_files, anchor_rel)
    local all_rels = {}
    local git_dir = uv.fs_stat(root .. '/.git')
    local used_git = false
    if git_dir then
        local res = vim.system(
            { 'git', '-C', root, 'ls-files', '--cached', '--others', '--exclude-standard' },
            { text = true, timeout = 1500 }
        ):wait()
        if res.code == 0 and type(res.stdout) == 'string' then
            used_git = true
            for rel in res.stdout:gmatch '[^\r\n]+' do
                if rel ~= '' and (not matches_lang or matches_lang(rel)) then
                    all_rels[#all_rels + 1] = rel
                end
            end
        end
    end

    if not used_git then
        local scan_cap = math.max(max_files * 8, 2048)
        local prefix = root == '/' and '/' or (root .. '/')
        local function walk(dir)
            if #all_rels >= scan_cap then
                return
            end
            local handle = uv.fs_scandir(dir)
            if not handle then
                return
            end
            local subdirs = {}
            while true do
                local entry, kind = uv.fs_scandir_next(handle)
                if not entry then
                    break
                end
                if kind == 'directory' then
                    if not SKIP_DIRS[entry] then
                        subdirs[#subdirs + 1] = dir .. '/' .. entry
                    end
                elseif kind == 'file' then
                    if not matches_lang or matches_lang(entry) then
                        local full = dir .. '/' .. entry
                        local rel = full:sub(1, #prefix) == prefix and full:sub(#prefix + 1) or entry
                        all_rels[#all_rels + 1] = rel
                        if #all_rels >= scan_cap then
                            return
                        end
                    end
                end
            end
            table.sort(subdirs)
            for _, sub in ipairs(subdirs) do
                walk(sub)
                if #all_rels >= scan_cap then
                    return
                end
            end
        end
        walk(root)
    end

    local truncated = #all_rels > max_files
    if truncated and anchor_rel and anchor_rel ~= '' then
        table.sort(all_rels, function(a, b)
            local sa = shared_dir_prefix(a, anchor_rel)
            local sb = shared_dir_prefix(b, anchor_rel)
            if sa ~= sb then
                return sa > sb
            end
            local _, da = a:gsub('/', '')
            local _, db = b:gsub('/', '')
            if da ~= db then
                return da < db
            end
            return a < b
        end)
    else
        table.sort(all_rels)
    end

    local files = {}
    local limit = math.min(#all_rels, max_files)
    for i = 1, limit do
        files[i] = root .. '/' .. all_rels[i]
    end
    return files, truncated
end

--- Build a map of normalized path -> loaded bufnr for open editor buffers.
---@return table<string, integer>
local function open_buffers_by_path()
    local map = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
            local name = vim.api.nvim_buf_get_name(buf)
            if name ~= '' then
                map[vim.fs.normalize(vim.fn.fnamemodify(name, ':p'))] = buf
            end
        end
    end
    return map
end

---@param path string
---@param max_bytes integer
---@param open_bufnr integer?
---@return string[]? lines
---@return string? stamp
local function read_source(path, max_bytes, open_bufnr)
    if open_bufnr and vim.api.nvim_buf_is_valid(open_bufnr) then
        local tick = vim.api.nvim_buf_get_changedtick(open_bufnr)
        local line_count = vim.api.nvim_buf_line_count(open_bufnr)
        if vim.api.nvim_buf_get_offset(open_bufnr, line_count) > max_bytes then
            return nil, nil
        end
        return vim.api.nvim_buf_get_lines(open_bufnr, 0, -1, false), ('buf:%d:%d'):format(open_bufnr, tick)
    end

    local stat = uv.fs_stat(path)
    if not stat or stat.type ~= 'file' or stat.size == 0 or stat.size > max_bytes then
        return nil, nil
    end
    local stamp = ('disk:%d:%d:%d'):format(stat.size, stat.mtime.sec, stat.mtime.nsec)
    local fd = uv.fs_open(path, 'r', 438)
    if not fd then
        return nil, nil
    end
    local data = uv.fs_read(fd, stat.size, 0)
    uv.fs_close(fd)
    if type(data) ~= 'string' or data:find('\0', 1, true) then
        return nil, nil
    end
    return vim.split(data, '\r?\n', { plain = false }), stamp
end

--- Collect up to 3 leading doc-comment or decorator lines directly above `row`.
---@param lines string[]
---@param row integer
---@return string[]
local function leading_doc_lines(lines, row)
    local docs = {}
    local r = row - 1
    while r >= 1 and #docs < 3 do
        local trimmed = vim.trim(lines[r] or '')
        if
            trimmed:sub(1, 3) == '///'
            or trimmed:sub(1, 3) == '---'
            or trimmed:sub(1, 2) == '//'
            or trimmed:sub(1, 2) == '/*'
            or trimmed:sub(-2) == '*/'
            or trimmed:sub(1, 1) == '*'
            or (trimmed:sub(1, 2) == '# ' and not trimmed:match '^#%s*include')
            or trimmed:sub(1, 2) == '#['
            or trimmed:sub(1, 1) == '@'
            or trimmed:match '^template%s*<' ~= nil
        then
            table.insert(docs, 1, lines[r])
            r = r - 1
        else
            break
        end
    end
    return docs
end

local CPP_NOT_FUNCTIONS = {
    ['if'] = true,
    ['for'] = true,
    ['while'] = true,
    ['switch'] = true,
    ['catch'] = true,
    ['return'] = true,
    ['else'] = true,
    ['delete'] = true,
    ['sizeof'] = true,
    ['typeof'] = true,
    ['decltype'] = true,
    ['alignof'] = true,
    ['namespace'] = true,
}

local GENERIC_METHOD_NAMES = {
    new = true,
    main = true,
    default = true,
    fmt = true,
    from = true,
    into = true,
    clone = true,
    drop = true,
    __init__ = true,
    __str__ = true,
    __repr__ = true,
    __len__ = true,
    constructor = true,
    toString = true,
    equals = true,
    hashCode = true,
}

local TS_CONTAINER_KINDS = {
    class_definition = 'class',
    class_declaration = 'class',
    abstract_class_declaration = 'class',
    class_specifier = 'class',
    class = 'class',
    struct_item = 'struct',
    struct_specifier = 'struct',
    struct_declaration = 'struct',
    enum_item = 'enum',
    enum_declaration = 'enum',
    enum_specifier = 'enum',
    trait_item = 'trait',
    interface_declaration = 'interface',
    record_declaration = 'record',
    object_declaration = 'class',
    module = 'class',
    type_alias_declaration = 'type',
    type_item = 'type',
}

local TS_CALLABLE_KINDS = {
    function_definition = 'fn',
    function_declaration = 'fn',
    function_item = 'fn',
    method_definition = 'fn',
    method_declaration = 'fn',
    constructor_declaration = 'fn',
    singleton_method = 'fn',
    method = 'fn',
    const_item = 'const',
    macro_definition = 'macro',
}

local TS_TRANSPARENT_WRAPPERS = {
    program = true,
    source_file = true,
    translation_unit = true,
    chunk = true,
    block = true,
    class_body = true,
    declaration_list = true,
    field_declaration_list = true,
    statement_block = true,
    namespace_definition = true,
    linkage_specification = true,
    export_statement = true,
    decorated_definition = true,
    template_declaration = true,
    mod_item = true,
    type_declaration = true,
    companion_object = true,
    body_statement = true,
    compound_statement = true,
}

--- Extract identifier text (and optional explicit owner) from a Tree-sitter name/declarator node.
---@param node TSNode?
---@param source string
---@return string? name
---@return string? owner
local function ts_unwrap_name(node, source)
    if not node then
        return nil, nil
    end
    local ntype = node:type()
    if
        ntype == 'identifier'
        or ntype == 'type_identifier'
        or ntype == 'field_identifier'
        or ntype == 'property_identifier'
        or ntype == 'simple_identifier'
        or ntype == 'word'
        or ntype == 'constant'
    then
        return vim.treesitter.get_node_text(node, source), nil
    end
    if ntype == 'qualified_identifier' or ntype == 'scoped_identifier' or ntype == 'scoped_type_identifier' then
        local scope = node:field('scope')[1] or node:field('path')[1]
        local name = node:field('name')[1]
        if name then
            local nm = ts_unwrap_name(name, source)
            local ow = scope and vim.treesitter.get_node_text(scope, source):match '([%a_][%w_]*)$' or nil
            return nm, ow
        end
    end
    if ntype == 'dot_index_expression' or ntype == 'method_index_expression' then
        local field_node = node:field('field')[1] or node:field('method')[1]
        local tbl_node = node:field('table')[1]
        if field_node then
            local nm = vim.treesitter.get_node_text(field_node, source)
            local ow = tbl_node and vim.treesitter.get_node_text(tbl_node, source):match '([%a_][%w_]*)$' or nil
            return nm, ow
        end
    end
    if ntype == 'generic_type' then
        local inner = node:field('type')[1] or node:named_child(0)
        return ts_unwrap_name(inner, source)
    end
    local decl = node:field('declarator')[1]
    if decl then
        return ts_unwrap_name(decl, source)
    end
    local name_field = node:field('name')[1]
    if name_field then
        return ts_unwrap_name(name_field, source)
    end
    for child in node:iter_children() do
        if child:named() then
            local ct = child:type()
            if ct:find('identifier', 1, true) or ct == 'word' then
                return vim.treesitter.get_node_text(child, source), nil
            end
        end
    end
    return nil, nil
end

--- Build a compact definition entry from an AST node's exact row range.
---@param lines string[]
---@param rel_path string
---@param ft string
---@param kind string
---@param name string
---@param owner string?
---@param explicit_owner string?
---@param start_row integer One-based inclusive.
---@param end_row integer One-based inclusive.
---@param is_container boolean
---@param defs bilayer.context.repo.Definition[]
local function emit_ast_def(
    lines,
    rel_path,
    ft,
    kind,
    name,
    owner,
    explicit_owner,
    start_row,
    end_row,
    is_container,
    defs
)
    local is_method = kind == 'fn'
    local keep_plain = #name >= 2 and not GENERIC_METHOD_NAMES[name]
    local keep_qualified = is_method and #name >= 2 and owner ~= nil
    if not keep_plain and not keep_qualified then
        return
    end

    local out = leading_doc_lines(lines, start_row)
    local is_python = ft == 'python'
    if keep_qualified and owner and not explicit_owner then
        local prefix_cmt = is_python and ('# class %s'):format(owner) or ('// impl %s'):format(owner)
        table.insert(out, 1, prefix_cmt)
    end

    local kept_end = start_row
    if is_container then
        local limit = math.min(end_row, start_row + MAX_DEF_LINES - 1)
        for r = start_row, limit do
            if #out >= MAX_DEF_LINES then
                break
            end
            out[#out + 1] = lines[r]
            kept_end = r
        end
    else
        local limit = math.min(end_row, start_row + 7)
        local parens = 0
        for r = start_row, limit do
            local l = lines[r]
            out[#out + 1] = l
            kept_end = r
            for ch in l:gmatch '[()]' do
                parens = parens + (ch == '(' and 1 or -1)
            end
            local tr = vim.trim(l)
            if
                parens <= 0
                and (
                    tr:sub(-1) == '{'
                    or tr:sub(-1) == ';'
                    or (is_python and tr:sub(-1) == ':')
                    or (ft == 'lua' and tr:find(')', 1, true))
                    or r == end_row
                )
            then
                break
            end
        end
        if is_python and kept_end + 1 <= end_row then
            local dl = vim.trim(lines[kept_end + 1] or '')
            if dl:sub(1, 3) == '"""' or dl:sub(1, 3) == "'''" then
                out[#out + 1] = lines[kept_end + 1]
                kept_end = kept_end + 1
            end
        end
    end

    local kept = {}
    local kept_bytes = 0
    for _, l in ipairs(out) do
        if #kept > 0 and kept_bytes + #l + 1 > MAX_DEF_CHARS then
            break
        end
        kept[#kept + 1] = l
        kept_bytes = kept_bytes + #l + 1
    end
    local text = table.concat(kept, '\n')
    if vim.fn.strchars(text) > MAX_DEF_CHARS then
        text = vim.fn.strcharpart(text, 0, MAX_DEF_CHARS)
    end
    local first_line = vim.trim(lines[start_row] or '')
    if keep_plain then
        defs[#defs + 1] = {
            name = name,
            kind = kind,
            rel_path = rel_path,
            start_row = start_row,
            end_row = kept_end,
            first_line = first_line,
            text = text,
        }
    end
    if keep_qualified and owner then
        defs[#defs + 1] = {
            name = owner .. '::' .. name,
            kind = kind,
            rel_path = rel_path,
            start_row = start_row,
            end_row = kept_end,
            first_line = first_line,
            text = text,
        }
    end
end

--- Extract definitions and imported module stems via Tree-sitter for any language
--- with an installed grammar. Returns nil when no Tree-sitter parser is available.
---@param lines string[]
---@param rel_path string
---@param ft string
---@return bilayer.context.repo.Definition[]? defs
---@return table<string, boolean>? imported_stems
local function extract_file_ast_info(lines, rel_path, ft)
    if ft == '' then
        return nil, nil
    end
    local ok_lang, ts_lang = pcall(vim.treesitter.language.get_lang, ft)
    ts_lang = (ok_lang and ts_lang) or ft
    local source = table.concat(lines, '\n')
    local ok, parser = pcall(vim.treesitter.get_string_parser, source, ts_lang)
    if not ok or not parser then
        return nil, nil
    end
    local ok_parse, trees = pcall(parser.parse, parser)
    if not ok_parse or not trees or not trees[1] then
        return nil, nil
    end
    local root = trees[1]:root()
    if not root then
        return nil, nil
    end

    local defs = {}
    local imported_stems = {}

    local function collect_import_tokens(node)
        local text = vim.treesitter.get_node_text(node, source)
        for tok in text:gmatch '[%a_][%w_]+' do
            if #tok >= 3 and not STOPWORDS[tok] then
                imported_stems[tok] = true
            end
        end
    end

    ---@param node TSNode
    ---@param owner string?
    ---@param depth integer
    ---@param outer_start_row integer?
    local function walk(node, owner, depth, outer_start_row)
        if depth > 5 then
            return
        end
        local ntype = node:type()
        local sr, _, er, _ = node:range()
        local start_row = outer_start_row or (sr + 1)
        local end_row = er + 1

        -- Imports, includes, use declarations, and module references.
        if
            ntype:find('import', 1, true)
            or ntype:find('include', 1, true)
            or ntype == 'use_declaration'
            or ntype == 'using_directive'
            or ntype == 'require_statement'
        then
            collect_import_tokens(node)
            return
        end

        -- Rust `impl Type` / `impl Trait for Type`: propagate owner to methods.
        if ntype == 'impl_item' then
            local type_node = node:field('type')[1]
            local impl_owner = ts_unwrap_name(type_node, source)
            local body = node:field('body')[1]
            if body then
                for child in body:iter_children() do
                    if child:named() then
                        walk(child, impl_owner or owner, depth + 1, nil)
                    end
                end
            end
            return
        end

        -- Decorated definitions (Python `@dataclass`, etc.): preserve decorator start row.
        if ntype == 'decorated_definition' or ntype == 'template_declaration' or ntype == 'export_statement' then
            for child in node:iter_children() do
                if child:named() then
                    walk(child, owner, depth + 1, start_row)
                end
            end
            return
        end

        -- Container definitions (class, struct, enum, trait, interface, record).
        local container_kind = TS_CONTAINER_KINDS[ntype]
        if container_kind then
            -- Skip C/C++ forward declarations (`class Foo;`) that have no body.
            local body = node:field('body')[1]
            local is_forward = (ntype == 'class_specifier' or ntype == 'struct_specifier' or ntype == 'enum_specifier')
                and body == nil
            if not is_forward then
                local nm = ts_unwrap_name(node:field('name')[1] or node, source)
                if nm and nm ~= '' then
                    emit_ast_def(lines, rel_path, ft, container_kind, nm, owner, nil, start_row, end_row, true, defs)
                    if body then
                        for child in body:iter_children() do
                            if child:named() then
                                walk(child, nm, depth + 1, nil)
                            end
                        end
                    else
                        for child in node:iter_children() do
                            if child:named() and child:type() ~= 'identifier' and child:type() ~= 'type_identifier' then
                                walk(child, nm, depth + 1, nil)
                            end
                        end
                    end
                    return
                end
            end
        end

        -- Go `type Foo struct { ... }` / `type Bar interface { ... }`.
        if ntype == 'type_spec' then
            local nm = ts_unwrap_name(node:field('name')[1], source)
            local tnode = node:field('type')[1]
            if nm and tnode then
                local tt = tnode:type()
                local kind = tt == 'struct_type' and 'struct' or (tt == 'interface_type' and 'interface' or 'type')
                emit_ast_def(lines, rel_path, ft, kind, nm, owner, nil, start_row, end_row, kind ~= 'type', defs)
            end
            return
        end

        -- Callables, type aliases, constants, macros.
        local call_kind = TS_CALLABLE_KINDS[ntype]
        if call_kind then
            local name_node = node:field('name')[1] or node:field('declarator')[1]
            local nm, explicit_owner = ts_unwrap_name(name_node, source)
            if not explicit_owner and ntype == 'method_declaration' then
                local recv = node:field('receiver')[1]
                if recv then
                    local rtext = vim.treesitter.get_node_text(recv, source)
                    explicit_owner = rtext:match '([%u][%w_]*)%s*%)?$'
                end
            end
            if nm and nm ~= '' then
                emit_ast_def(
                    lines,
                    rel_path,
                    ft,
                    call_kind,
                    nm,
                    explicit_owner or owner,
                    explicit_owner,
                    start_row,
                    end_row,
                    false,
                    defs
                )
            end
            return
        end

        -- C/C++ header function prototypes (`declaration` / `field_declaration` with `function_declarator`).
        if ntype == 'declaration' or ntype == 'field_declaration' then
            local decl = node:field('declarator')[1]
            local cur = decl
            local has_fn_decl = false
            while cur do
                local ct = cur:type()
                if ct == 'function_declarator' then
                    has_fn_decl = true
                    break
                end
                cur = cur:field('declarator')[1]
            end
            if has_fn_decl and decl then
                local nm, explicit_owner = ts_unwrap_name(decl, source)
                if nm and nm ~= '' and not CPP_NOT_FUNCTIONS[nm] then
                    emit_ast_def(
                        lines,
                        rel_path,
                        ft,
                        'fn',
                        nm,
                        explicit_owner or owner,
                        explicit_owner,
                        start_row,
                        end_row,
                        false,
                        defs
                    )
                end
            end
            return
        end

        -- JS/TS `const foo = (...) => ...` and Lua `M.foo = function(...)` / `local x = require(...)`.
        if ntype == 'lexical_declaration' or ntype == 'variable_declaration' then
            for child in node:iter_children() do
                if child:type() == 'variable_declarator' then
                    local val = child:field('value')[1]
                    if val then
                        local vt = val:type()
                        if vt == 'arrow_function' or vt == 'function_expression' or vt == 'function' then
                            local nm = ts_unwrap_name(child:field('name')[1], source)
                            if nm and nm ~= '' then
                                emit_ast_def(lines, rel_path, ft, 'fn', nm, owner, nil, start_row, end_row, false, defs)
                            end
                        elseif vim.treesitter.get_node_text(val, source):find('require', 1, true) then
                            collect_import_tokens(child)
                        end
                    end
                end
            end
            return
        end

        if ntype == 'assignment_statement' then
            local text = vim.treesitter.get_node_text(node, source)
            if sr < 80 and text:find('require', 1, true) then
                collect_import_tokens(node)
            end
            local lhs, rhs
            for child in node:iter_children() do
                if child:type() == 'variable_list' then
                    lhs = child:named_child(0)
                elseif child:type() == 'expression_list' then
                    rhs = child:named_child(0)
                end
            end
            if lhs and rhs and rhs:type() == 'function_definition' then
                local nm, explicit_owner = ts_unwrap_name(lhs, source)
                if nm and nm ~= '' then
                    emit_ast_def(
                        lines,
                        rel_path,
                        ft,
                        'fn',
                        nm,
                        explicit_owner or owner,
                        explicit_owner,
                        start_row,
                        end_row,
                        false,
                        defs
                    )
                end
            end
            return
        end

        -- Transparent containers: recurse into named children.
        if TS_TRANSPARENT_WRAPPERS[ntype] or depth == 0 then
            if ntype == 'mod_item' and not node:field('body')[1] then
                collect_import_tokens(node)
                return
            end
            for child in node:iter_children() do
                if child:named() then
                    walk(child, owner, depth + 1, nil)
                end
            end
        end
    end

    walk(root, nil, 0, nil)
    return defs, imported_stems
end

--- Fallback lexical definition extractor used when no Tree-sitter parser is installed.
---@param lines string[]
---@param rel_path string
---@return bilayer.context.repo.Definition[]
local function extract_definitions(lines, rel_path)
    local defs = {}
    local n = #lines
    local i = 1
    local ext = file_ext(rel_path)
    local is_python = ext == 'py' or ext == 'pyi'
    local is_cpp_like = ext == 'c'
        or ext == 'h'
        or ext == 'cc'
        or ext == 'cpp'
        or ext == 'cxx'
        or ext == 'hh'
        or ext == 'hpp'
        or ext == 'hxx'
        or ext == 'cu'
        or ext == 'cuh'
    local is_lua = ext == 'lua'
    local is_go = ext == 'go'
    local is_jvm_cs = ext == 'java' or ext == 'kt' or ext == 'kts' or ext == 'cs'

    local current_owner ---@type string?
    local owner_depth = 0
    local owner_indent = -1

    local GENERIC_METHOD_NAMES = {
        new = true,
        main = true,
        default = true,
        fmt = true,
        from = true,
        into = true,
        clone = true,
        drop = true,
        __init__ = true,
        __str__ = true,
        __repr__ = true,
        __len__ = true,
        constructor = true,
        toString = true,
        equals = true,
        hashCode = true,
    }

    while i <= n do
        local line = lines[i]
        local trimmed = vim.trim(line)
        local line_indent = #(line:match '^%s*')

        -- Track enclosing owner (Rust impl, Python class, C++/TS/Java/C# class/struct).
        if is_python then
            if current_owner and trimmed ~= '' and trimmed:sub(1, 1) ~= '#' and line_indent <= owner_indent then
                current_owner = nil
                owner_indent = -1
            end
            local py_cls = trimmed:match '^class%s+([%a_][%w_]*)'
            if py_cls then
                current_owner = py_cls
                owner_indent = line_indent
            end
        else
            if trimmed:match '^impl[%s<]' then
                local for_type = trimmed:match '%s+for%s+([%u][%w_]*)'
                local direct_type = trimmed:match '^impl%s*%b<>%s*([%u][%w_]*)' or trimmed:match '^impl%s+([%u][%w_]*)'
                current_owner = for_type or direct_type
                owner_depth = 0
            elseif
                trimmed:match '^pub%s+class%s+'
                or trimmed:match '^export%s+default%s+class%s+'
                or trimmed:match '^export%s+class%s+'
                or trimmed:match '^public%s+.-class%s+'
                or trimmed:match '^private%s+.-class%s+'
                or trimmed:match '^protected%s+.-class%s+'
                or trimmed:match '^internal%s+.-class%s+'
                or trimmed:match '^data%s+class%s+'
                or trimmed:match '^abstract%s+class%s+'
                or trimmed:match '^class%s+'
                or (is_cpp_like and trimmed:match '^struct%s+[%u][%w_]*')
            then
                local cls = trimmed:match 'class%s+([%u][%w_]*)' or trimmed:match 'struct%s+([%u][%w_]*)'
                if cls and not trimmed:match ';$' then
                    current_owner = cls
                    owner_depth = 0
                end
            end
            if current_owner then
                for ch in line:gmatch '[{}]' do
                    owner_depth = owner_depth + (ch == '{' and 1 or -1)
                end
                if owner_depth <= 0 and line:find('}', 1, true) then
                    current_owner = nil
                    owner_depth = 0
                end
            end
        end

        local kind, name, explicit_owner
        local k, nm
        if is_python then
            k, nm = trimmed:match '^(class)%s+([%a_][%w_]*)'
            if not nm then
                k, nm = trimmed:match '^async%s+(def)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(def)%s+([%a_][%w_]*)'
            end
        elseif is_go then
            local recv, fn_nm = trimmed:match '^func%s+%([^%)]*%*?([%u][%w_]*)%)%s+([%a_][%w_]*)%s*%('
            if recv and fn_nm then
                k, nm, explicit_owner = 'func', fn_nm, recv
            end
            if not nm then
                k, nm = trimmed:match '^(func)%s+([%a_][%w_]*)%s*%('
            end
            if not nm then
                local tnm, tkind = trimmed:match '^type%s+([%a_][%w_]*)%s+(struct)'
                if not tnm then
                    tnm, tkind = trimmed:match '^type%s+([%a_][%w_]*)%s+(interface)'
                end
                if tnm then
                    k, nm = tkind, tnm
                end
            end
            if not nm then
                k, nm = trimmed:match '^(type)%s+([%a_][%w_]*)'
            end
        elseif is_cpp_like then
            k, nm = trimmed:match '^enum%s+(class)%s+([%a_][%w_]*)'
            if nm then
                k = 'enum'
            end
            if not nm then
                k, nm = trimmed:match '^(struct)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(class)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(enum)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(using)%s+([%a_][%w_]*)%s*='
                if nm then
                    k = 'type'
                end
            end
            if not nm and not trimmed:match '^#' and not trimmed:match '^//' and trimmed:find('(', 1, true) then
                local before_paren = trimmed:match '^(.-)%('
                if
                    before_paren
                    and not before_paren:find('=', 1, true)
                    and not before_paren:find(';', 1, true)
                    and not before_paren:find('return ', 1, true)
                then
                    local own, mth = before_paren:match '([%u][%w_]*)::([%a_~][%w_]*)%s*$'
                    if own and mth and not CPP_NOT_FUNCTIONS[mth] then
                        k, nm, explicit_owner = 'fn', mth, own
                    else
                        local fn_nm = before_paren:match '^.-%s+[%*&]*([%a_][%w_]*)%s*$'
                        if fn_nm and not CPP_NOT_FUNCTIONS[fn_nm] and not trimmed:match '^else%s+' then
                            k, nm = 'fn', fn_nm
                        end
                    end
                end
            end
        elseif is_lua then
            local mod_nm, fn_nm = trimmed:match '^function%s+([%a_][%w_%.]*)[:%.]([%a_][%w_]*)%s*%('
            if mod_nm and fn_nm then
                k, nm = 'function', fn_nm
            end
            if not nm then
                k, nm = trimmed:match '^local%s+(function)%s+([%a_][%w_]*)%s*%('
            end
            if not nm then
                k, nm = trimmed:match '^(function)%s+([%a_][%w_]*)%s*%('
            end
            if not nm then
                local m2 = trimmed:match '^[%a_][%w_]*%.([%a_][%w_]*)%s*=%s*function%s*%('
                if m2 then
                    k, nm = 'function', m2
                end
            end
        elseif is_jvm_cs then
            k, nm = trimmed:match '(class)%s+([%a_][%w_]*)'
            if not nm then
                k, nm = trimmed:match '(interface)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '(enum)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '(record)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '(struct)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '(fun)%s+([%a_][%w_]*)%s*%('
            end
            if
                not nm
                and (
                    trimmed:match '^public%s+'
                    or trimmed:match '^protected%s+'
                    or trimmed:match '^private%s+'
                    or trimmed:match '^internal%s+'
                )
            then
                local before_paren = trimmed:match '^(.-)%('
                local mth = before_paren and before_paren:match '%s+([%a_][%w_]*)%s*$'
                if mth and not CPP_NOT_FUNCTIONS[mth] then
                    k, nm = 'fn', mth
                end
            end
        else
            k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*(struct)%s+([%a_][%w_]*)'
            if not nm then
                k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*(enum)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*(trait)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*(type)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*(const)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*async%s+(fn)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*unsafe%s+(fn)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^pub%s*%(?[^%)]*%)?%s*(fn)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(struct)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(enum)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(trait)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^async%s+(fn)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(fn)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(macro_rules!)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^export%s+default%s+(class)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^export%s+(interface)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^export%s+(type)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^export%s+(enum)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^export%s+(class)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^export%s+async%s+(function)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^export%s+(function)%s+([%a_][%w_]*)'
            end
            if not nm then
                local cnm = trimmed:match '^export%s+const%s+([%a_][%w_]*)%s*='
                    or trimmed:match '^const%s+([%a_][%w_]*)%s*=%s*async%s*%('
                    or trimmed:match '^const%s+([%a_][%w_]*)%s*=%s*%('
                if cnm and (trimmed:find('=>', 1, true) or trimmed:find('function', 1, true)) then
                    k, nm = 'function', cnm
                end
            end
            if not nm then
                k, nm = trimmed:match '^(interface)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(type)%s+([%a_][%w_]*)%s*='
            end
            if not nm then
                k, nm = trimmed:match '^(class)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^async%s+(function)%s+([%a_][%w_]*)'
            end
            if not nm then
                k, nm = trimmed:match '^(function)%s+([%a_][%w_]*)'
            end
            if not nm and current_owner then
                local mth = trimmed:match '^public%s+async%s+([%a_][%w_]*)%s*%('
                    or trimmed:match '^private%s+async%s+([%a_][%w_]*)%s*%('
                    or trimmed:match '^public%s+([%a_][%w_]*)%s*%('
                    or trimmed:match '^private%s+([%a_][%w_]*)%s*%('
                    or trimmed:match '^async%s+([%a_][%w_]*)%s*%('
                    or trimmed:match '^([%a_][%w_]*)%s*%('
                if mth and not CPP_NOT_FUNCTIONS[mth] then
                    k, nm = 'function', mth
                end
            end
        end

        local owner = explicit_owner or current_owner
        local is_method = k == 'fn' or k == 'def' or k == 'function' or k == 'func' or k == 'fun'
        local keep_plain = k and nm and #nm >= 2 and not GENERIC_METHOD_NAMES[nm]
        local keep_qualified = is_method and nm and #nm >= 2 and owner ~= nil

        if keep_plain or keep_qualified then
            kind, name = k, nm
            local start_row = i
            local out = leading_doc_lines(lines, i)
            if keep_qualified and owner and not explicit_owner and (kind == 'fn' or kind == 'def') then
                local prefix_cmt = is_python and ('# class %s'):format(owner) or ('// impl %s'):format(owner)
                table.insert(out, 1, prefix_cmt)
            end
            out[#out + 1] = line

            local end_row = i
            local is_container = kind == 'struct'
                or kind == 'enum'
                or kind == 'trait'
                or kind == 'interface'
                or kind == 'class'
                or kind == 'record'
            if is_python and kind == 'class' then
                local j = i + 1
                while j <= n and #out < MAX_DEF_LINES do
                    local nl = lines[j]
                    local nt = vim.trim(nl)
                    local ni = #(nl:match '^%s*')
                    if nt ~= '' and nt:sub(1, 1) ~= '#' and ni <= line_indent then
                        break
                    end
                    out[#out + 1] = nl
                    end_row = j
                    j = j + 1
                end
            elseif is_container and not is_python then
                local brace_depth = 0
                local seen_brace = false
                for ch in line:gmatch '[{}]' do
                    seen_brace = true
                    brace_depth = brace_depth + (ch == '{' and 1 or -1)
                end
                local j = i + 1
                while j <= n and #out < MAX_DEF_LINES do
                    local next_line = lines[j]
                    if not seen_brace and trimmed:sub(-1) == ';' then
                        break
                    end
                    if seen_brace and brace_depth <= 0 then
                        break
                    end
                    out[#out + 1] = next_line
                    end_row = j
                    for ch in next_line:gmatch '[{}]' do
                        seen_brace = true
                        brace_depth = brace_depth + (ch == '{' and 1 or -1)
                    end
                    if seen_brace and brace_depth <= 0 then
                        break
                    end
                    j = j + 1
                end
            else
                local parens = 0
                for ch in line:gmatch '[()]' do
                    parens = parens + (ch == '(' and 1 or -1)
                end
                local j = i + 1
                while j <= n and #out < 8 do
                    local prev_trimmed = vim.trim(lines[j - 1])
                    if
                        parens <= 0
                        and (
                            prev_trimmed:sub(-1) == '{'
                            or prev_trimmed:sub(-1) == ';'
                            or (is_python and prev_trimmed:sub(-1) == ':')
                        )
                    then
                        break
                    end
                    if
                        parens <= 0
                        and not prev_trimmed:match 'where%s*$'
                        and not prev_trimmed:match '->%s*$'
                        and not prev_trimmed:match ',$'
                    then
                        break
                    end
                    local next_line = lines[j]
                    out[#out + 1] = next_line
                    end_row = j
                    for ch in next_line:gmatch '[()]' do
                        parens = parens + (ch == '(' and 1 or -1)
                    end
                    j = j + 1
                end
                if is_python and end_row + 1 <= n then
                    local dl = vim.trim(lines[end_row + 1] or '')
                    if dl:sub(1, 3) == '"""' or dl:sub(1, 3) == "'''" then
                        out[#out + 1] = lines[end_row + 1]
                        end_row = end_row + 1
                    end
                end
            end

            local kept = {}
            local kept_bytes = 0
            for _, l in ipairs(out) do
                if #kept > 0 and kept_bytes + #l + 1 > MAX_DEF_CHARS then
                    break
                end
                kept[#kept + 1] = l
                kept_bytes = kept_bytes + #l + 1
            end
            local text = table.concat(kept, '\n')
            if vim.fn.strchars(text) > MAX_DEF_CHARS then
                text = vim.fn.strcharpart(text, 0, MAX_DEF_CHARS)
            end
            if keep_plain then
                defs[#defs + 1] = {
                    name = name,
                    kind = kind,
                    rel_path = rel_path,
                    start_row = start_row,
                    end_row = end_row,
                    first_line = trimmed,
                    text = text,
                }
            end
            if keep_qualified and owner then
                defs[#defs + 1] = {
                    name = owner .. '::' .. name,
                    kind = kind,
                    rel_path = rel_path,
                    start_row = start_row,
                    end_row = end_row,
                    first_line = trimmed,
                    text = text,
                }
            end
            if is_container then
                i = i + 1
            else
                if not is_python and current_owner then
                    for r = i + 1, end_row do
                        for ch in (lines[r] or ''):gmatch '[{}]' do
                            owner_depth = owner_depth + (ch == '{' and 1 or -1)
                        end
                    end
                    if owner_depth <= 0 then
                        current_owner = nil
                        owner_depth = 0
                    end
                end
                i = end_row + 1
            end
        else
            i = i + 1
        end
    end
    return defs
end

---@param line string
---@return boolean
local function is_comment_only_line(line)
    local t = vim.trim(line)
    return t == ''
        or t:sub(1, 2) == '//'
        or t:sub(1, 2) == '--'
        or t:sub(1, 2) == '/*'
        or t:sub(1, 1) == '*'
        or (t:sub(1, 1) == '#' and not t:match '^#%s*include' and not t:match '^#%s*define')
end

--- Split a file into overlapping sliding-window chunks with precomputed token sets.
---@param lines string[]
---@param rel_path string
---@param chunk_lines integer
---@param chunk_stride integer
---@return bilayer.context.repo.Chunk[]
local function build_chunks(lines, rel_path, chunk_lines, chunk_stride)
    local chunks = {}
    local n = #lines
    if n == 0 then
        return chunks
    end
    local start_row = 1
    while start_row <= n do
        local end_row = math.min(n, start_row + chunk_lines - 1)
        local slice = {}
        local code_slice = {}
        for r = start_row, end_row do
            local l = lines[r]
            slice[#slice + 1] = l
            if not is_comment_only_line(l) then
                code_slice[#code_slice + 1] = l
            end
        end
        if #code_slice >= 2 then
            local text = table.concat(slice, '\n')
            local tokens = extract_tokens(table.concat(code_slice, '\n'))
            if next(tokens) ~= nil then
                chunks[#chunks + 1] = {
                    rel_path = rel_path,
                    start_row = start_row,
                    end_row = end_row,
                    text = text,
                    tokens = tokens,
                    weight = 0,
                }
            end
        end
        if end_row >= n then
            break
        end
        start_row = start_row + chunk_stride
    end
    return chunks
end

--- Parse direct dependency names from Cargo.toml, package.json, or go.mod.
---@param root string
---@return string[] deps
---@return string? stamp
local function read_manifest_deps(root)
    local cargo = root .. '/Cargo.toml'
    local stat = uv.fs_stat(cargo)
    if stat and stat.type == 'file' and stat.size <= 65536 then
        local stamp = ('cargo:%d:%d'):format(stat.size, stat.mtime.sec)
        local ok, lines = pcall(vim.fn.readfile, cargo)
        if ok and type(lines) == 'table' then
            local deps = {}
            local seen = {}
            local in_deps = false
            for _, line in ipairs(lines) do
                local section = line:match '^%s*%[([^%]]+)%]'
                if section then
                    in_deps = section == 'dependencies'
                        or section == 'workspace.dependencies'
                        or section:match '%.dependencies$' ~= nil
                elseif in_deps then
                    local dep = line:match '^%s*([%a_][%w_%-]*)%s*='
                    if dep and not seen[dep] then
                        seen[dep] = true
                        -- Rust imports use underscores rather than hyphens.
                        deps[#deps + 1] = dep:gsub('%-', '_')
                        if #deps >= MAX_MANIFEST_DEPS then
                            break
                        end
                    end
                end
            end
            return deps, stamp
        end
    end

    local pkg = root .. '/package.json'
    stat = uv.fs_stat(pkg)
    if stat and stat.type == 'file' and stat.size <= 65536 then
        local stamp = ('pkg:%d:%d'):format(stat.size, stat.mtime.sec)
        local ok, lines = pcall(vim.fn.readfile, pkg)
        if ok and type(lines) == 'table' then
            local decoded_ok, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
            if decoded_ok and type(decoded) == 'table' then
                local deps = {}
                for _, key in ipairs { 'dependencies', 'devDependencies' } do
                    if type(decoded[key]) == 'table' then
                        for name in pairs(decoded[key]) do
                            deps[#deps + 1] = name
                        end
                    end
                end
                table.sort(deps)
                while #deps > MAX_MANIFEST_DEPS do
                    table.remove(deps)
                end
                return deps, stamp
            end
        end
    end

    local pyproject = root .. '/pyproject.toml'
    stat = uv.fs_stat(pyproject)
    if stat and stat.type == 'file' and stat.size <= 65536 then
        local stamp = ('pyproject:%d:%d'):format(stat.size, stat.mtime.sec)
        local ok, lines = pcall(vim.fn.readfile, pyproject)
        if ok and type(lines) == 'table' then
            local deps, seen = {}, {}
            local in_deps = false
            for _, line in ipairs(lines) do
                if line:match '^%s*dependencies%s*=%s*%[' then
                    in_deps = true
                elseif in_deps and line:match '^%s*%]' then
                    in_deps = false
                end
                if in_deps then
                    for quoted in line:gmatch '[\'"]([%a_][%w_%-]*)[^\'"]*[\'"]' do
                        if not seen[quoted] then
                            seen[quoted] = true
                            deps[#deps + 1] = quoted
                            if #deps >= MAX_MANIFEST_DEPS then
                                break
                            end
                        end
                    end
                end
            end
            if #deps > 0 then
                return deps, stamp
            end
        end
    end

    local reqs = root .. '/requirements.txt'
    stat = uv.fs_stat(reqs)
    if stat and stat.type == 'file' and stat.size <= 65536 then
        local stamp = ('reqs:%d:%d'):format(stat.size, stat.mtime.sec)
        local ok, lines = pcall(vim.fn.readfile, reqs)
        if ok and type(lines) == 'table' then
            local deps, seen = {}, {}
            for _, line in ipairs(lines) do
                local dep = line:match '^%s*([%a_][%w_%-]*)'
                if dep and not line:match '^%s*[#%-]' and not seen[dep] then
                    seen[dep] = true
                    deps[#deps + 1] = dep
                    if #deps >= MAX_MANIFEST_DEPS then
                        break
                    end
                end
            end
            if #deps > 0 then
                return deps, stamp
            end
        end
    end

    local gomod = root .. '/go.mod'
    stat = uv.fs_stat(gomod)
    if stat and stat.type == 'file' and stat.size <= 65536 then
        local stamp = ('gomod:%d:%d'):format(stat.size, stat.mtime.sec)
        local ok, lines = pcall(vim.fn.readfile, gomod)
        if ok and type(lines) == 'table' then
            local deps, seen = {}, {}
            local in_req = false
            for _, line in ipairs(lines) do
                if line:match '^%s*require%s*%(' then
                    in_req = true
                elseif in_req and line:match '^%s*%)' then
                    in_req = false
                else
                    local mod = line:match '^%s*require%s+([^%s]+)' or (in_req and line:match '^%s*([^%s/]+/[^%s]+)')
                    if mod and not mod:match '^//' and not seen[mod] then
                        seen[mod] = true
                        deps[#deps + 1] = mod
                        if #deps >= MAX_MANIFEST_DEPS then
                            break
                        end
                    end
                end
            end
            if #deps > 0 then
                return deps, stamp
            end
        end
    end

    local cmake = root .. '/CMakeLists.txt'
    stat = uv.fs_stat(cmake)
    if stat and stat.type == 'file' and stat.size <= 65536 then
        local stamp = ('cmake:%d:%d'):format(stat.size, stat.mtime.sec)
        local ok, lines = pcall(vim.fn.readfile, cmake)
        if ok and type(lines) == 'table' then
            local deps, seen = {}, {}
            for _, line in ipairs(lines) do
                local pkg_name = line:match 'find_package%s*%(%s*([%a_][%w_%-]*)'
                if pkg_name and not seen[pkg_name] then
                    seen[pkg_name] = true
                    deps[#deps + 1] = pkg_name
                    if #deps >= MAX_MANIFEST_DEPS then
                        break
                    end
                end
            end
            if #deps > 0 then
                return deps, stamp
            end
        end
    end

    return {}, nil
end

--- Refresh or build the cached workspace index for `root`.
---@param root string
---@param bufnr integer
---@param config bilayer.RepoContextProvider
---@param cur_rel string?
---@param skip_buf_path string?
---@return bilayer.context.repo.RootIndex
---@return boolean cache_hit
local function get_or_update_index(root, bufnr, config, cur_rel, skip_buf_path)
    local now = vim.uv.now()
    local matches_lang, family_key = language_matcher(bufnr)
    local cache_key = root .. '|' .. family_key
    local idx = root_cache[cache_key]
    local cache_hit = idx ~= nil
    if not idx then
        idx = {
            root = root,
            files_checked_at = 0,
            disk_checked_at = 0,
            idf_built_at = 0,
            files_anchor_dir = nil,
            truncated = false,
            candidate_paths = {},
            entries = {},
            idf = {},
            defs_by_name = {},
            manifest_stamp = nil,
            manifest_deps = {},
            dirty = true,
        }
        root_cache[cache_key] = idx
        root_order[#root_order + 1] = cache_key
        while #root_order > MAX_ROOTS do
            local evicted = table.remove(root_order, 1)
            root_cache[evicted] = nil
        end
    end

    local anchor_dir = cur_rel and vim.fs.dirname(cur_rel) or nil
    local cur_full = cur_rel and vim.fs.normalize(root .. '/' .. cur_rel) or nil
    local anchor_moved = idx.truncated
        and anchor_dir ~= nil
        and anchor_dir ~= idx.files_anchor_dir
        and (cur_full == nil or idx.entries[cur_full] == nil)
    if now - idx.files_checked_at > FILE_LIST_TTL_MS or #idx.candidate_paths == 0 or anchor_moved then
        idx.candidate_paths, idx.truncated = list_workspace_files(root, matches_lang, config.max_files, cur_rel)
        idx.files_checked_at = now
        idx.files_anchor_dir = anchor_dir
    end

    local open_bufs = open_buffers_by_path()
    local prefix = root == '/' and '/' or (root .. '/')
    local present = {}
    local any_changed = false

    local check_disk = (now - idx.disk_checked_at > DISK_STAT_TTL_MS) or idx.dirty
    if check_disk then
        idx.disk_checked_at = now
    end

    for _, full_path in ipairs(idx.candidate_paths) do
        local norm = vim.fs.normalize(full_path)
        present[norm] = true
        local open_bufnr = open_bufs[norm]
        local existing = idx.entries[norm]

        -- Fast path: check stamp before reading file contents. Skip re-indexing the
        -- actively edited buffer while typing so keystrokes do not rebuild the whole
        -- repository IDF table; cross-file retrieval excludes the current file anyway.
        local quick_stamp
        if skip_buf_path and norm == skip_buf_path and existing then
            quick_stamp = existing.stamp
        elseif open_bufnr and vim.api.nvim_buf_is_valid(open_bufnr) then
            quick_stamp = ('buf:%d:%d'):format(open_bufnr, vim.api.nvim_buf_get_changedtick(open_bufnr))
        elseif existing and not check_disk and existing.stamp:sub(1, 5) == 'disk:' then
            quick_stamp = existing.stamp
        else
            local stat = uv.fs_stat(norm)
            if stat and stat.type == 'file' and stat.size > 0 and stat.size <= config.max_file_bytes then
                quick_stamp = ('disk:%d:%d:%d'):format(stat.size, stat.mtime.sec, stat.mtime.nsec)
            end
        end

        if not quick_stamp then
            if existing then
                idx.entries[norm] = nil
                any_changed = true
            end
        elseif not existing or existing.stamp ~= quick_stamp then
            local lines, stamp = read_source(norm, config.max_file_bytes, open_bufnr)
            if lines and stamp then
                local rel = norm:sub(1, #prefix) == prefix and norm:sub(#prefix + 1) or vim.fs.basename(norm)
                local file_ft = detect_filetype(rel)
                local definitions, imported_stems = extract_file_ast_info(lines, rel, file_ft)
                if not definitions then
                    definitions = extract_definitions(lines, rel)
                end
                if not imported_stems then
                    imported_stems = {}
                    for r = 1, math.min(#lines, 80) do
                        local l = lines[r]
                        if
                            l:find('use ', 1, true)
                            or l:find('mod ', 1, true)
                            or l:find('import ', 1, true)
                            or l:find('from ', 1, true)
                            or l:find('#include', 1, true)
                            or l:find('require', 1, true)
                        then
                            for tok in l:gmatch '[%a_][%w_]+' do
                                if #tok >= 3 and not STOPWORDS[tok] then
                                    imported_stems[tok] = true
                                end
                            end
                        end
                    end
                end
                idx.entries[norm] = {
                    path = norm,
                    rel_path = rel,
                    dir = vim.fs.dirname(rel),
                    stamp = stamp,
                    lines = lines,
                    imported_stems = imported_stems,
                    chunks = build_chunks(lines, rel, config.chunk_lines, config.chunk_stride),
                    definitions = definitions,
                }
                any_changed = true
            elseif existing then
                idx.entries[norm] = nil
                any_changed = true
            end
        end
    end

    if not idx.truncated then
        for path in pairs(idx.entries) do
            if not present[path] then
                idx.entries[path] = nil
                any_changed = true
            end
        end
    end

    if config.include_manifest then
        local deps, mstamp = read_manifest_deps(root)
        if mstamp ~= idx.manifest_stamp then
            idx.manifest_stamp = mstamp
            idx.manifest_deps = deps
        end
    end

    if any_changed or idx.dirty then
        local rebuild_idf = idx.idf_built_at == 0 or (now - idx.idf_built_at > FILE_LIST_TTL_MS) or idx.dirty
        local defs_by_name = {}
        if rebuild_idf then
            local df = {}
            local total_chunks = 0
            for _, entry in pairs(idx.entries) do
                for _, chunk in ipairs(entry.chunks) do
                    total_chunks = total_chunks + 1
                    for tok in pairs(chunk.tokens) do
                        df[tok] = (df[tok] or 0) + 1
                    end
                end
                for _, def in ipairs(entry.definitions) do
                    local list = defs_by_name[def.name]
                    if not list then
                        list = {}
                        defs_by_name[def.name] = list
                    end
                    list[#list + 1] = def
                end
            end
            local idf = {}
            for tok, count in pairs(df) do
                idf[tok] = math.log((total_chunks + 1) / (count + 1)) + 1.0
            end
            for _, entry in pairs(idx.entries) do
                for _, chunk in ipairs(entry.chunks) do
                    local wsum = 0
                    for tok in pairs(chunk.tokens) do
                        wsum = wsum + (idf[tok] or 1.0)
                    end
                    chunk.weight = wsum
                end
            end
            idx.idf = idf
            idx.idf_built_at = now
        else
            local idf = idx.idf
            for _, entry in pairs(idx.entries) do
                for _, chunk in ipairs(entry.chunks) do
                    if chunk.weight <= 0 then
                        local wsum = 0
                        for tok in pairs(chunk.tokens) do
                            wsum = wsum + (idf[tok] or 1.0)
                        end
                        chunk.weight = wsum
                    end
                end
                for _, def in ipairs(entry.definitions) do
                    local list = defs_by_name[def.name]
                    if not list then
                        list = {}
                        defs_by_name[def.name] = list
                    end
                    list[#list + 1] = def
                end
            end
        end
        idx.defs_by_name = defs_by_name
        idx.dirty = false
        cache_hit = false
    end

    return idx, cache_hit
end

--- Parse imported module hints and explicitly imported symbol names from the current buffer.
---@param buf_lines string[]
---@param cur_dir string
---@return table<string, boolean> imported_modules Module path substrings / stems.
---@return table<string, boolean> imported_symbols Symbol names explicitly imported.
local function parse_imports(buf_lines, cur_dir)
    local imported_modules = {}
    local imported_symbols = {}
    local scan_limit = math.min(#buf_lines, 120)
    local in_use = false
    local use_buf = ''

    local function process_use(stmt)
        -- Extract crate::foo::bar or super::foo paths.
        local crate_path = stmt:match 'use%s+crate::([%w_:]+)'
        if crate_path then
            local parts = vim.split(crate_path, '::', { plain = true, trimempty = true })
            if parts[1] then
                imported_modules[parts[1]] = true
            end
            if parts[1] and parts[2] then
                imported_modules[parts[1] .. '/' .. parts[2]] = true
            end
            local last = parts[#parts]
            if last and last:match '^[%a_][%w_]*$' then
                imported_symbols[last] = true
            end
        end
        local super_mod = stmt:match 'use%s+super::([%a_][%w_]*)'
        if super_mod then
            imported_modules[super_mod] = true
        end
        -- Extract braced symbols: use crate::foo::{Bar, Baz};
        for group in stmt:gmatch '{([^}]+)}' do
            for item in group:gmatch '[%a_][%w_]*' do
                if not STOPWORDS[item] then
                    imported_symbols[item] = true
                    if item:match '^[a-z]' then
                        imported_modules[item] = true
                    end
                end
            end
        end
    end

    for i = 1, scan_limit do
        local line = buf_lines[i]
        local trimmed = vim.trim(line)
        if in_use then
            use_buf = use_buf .. ' ' .. trimmed
            if trimmed:find(';', 1, true) then
                process_use(use_buf)
                in_use = false
                use_buf = ''
            end
        elseif trimmed:match '^use%s+' or trimmed:match '^pub%s+use%s+' then
            if trimmed:find(';', 1, true) then
                process_use(trimmed)
            else
                in_use = true
                use_buf = trimmed
            end
        else
            -- `mod foo;`
            local mod_name = trimmed:match '^pub%s+mod%s+([%a_][%w_]*)%s*;' or trimmed:match '^mod%s+([%a_][%w_]*)%s*;'
            if mod_name then
                imported_modules[mod_name] = true
                if cur_dir and cur_dir ~= '.' then
                    imported_modules[cur_dir .. '/' .. mod_name] = true
                end
            end
            -- C / C++ `#include "foo/bar.hpp"`
            local inc_path = trimmed:match '^#%s*include%s*"([^"]+)"'
            if inc_path then
                local stem = inc_path:gsub('%.[^/%.]+$', '')
                imported_modules[stem] = true
                local base = vim.fs.basename(stem)
                if base ~= '' then
                    imported_modules[base] = true
                end
            end
            -- JS/TS/Lua imports
            local from_path = trimmed:match 'from%s+[\'"]([^\'"]+)[\'"]'
                or trimmed:match 'require%s*%(?%s*[\'"]([^\'"]+)[\'"]'
            if from_path then
                local stem = from_path:gsub('^%./', ''):gsub('^%.%./', ''):gsub('%.', '/')
                imported_modules[stem] = true
                local base = vim.fs.basename(stem)
                if base ~= '' then
                    imported_modules[base] = true
                end
            end
            -- Python `from pkg.mod import Foo, Bar` and `import pkg.mod`
            local py_from, py_syms = trimmed:match '^from%s+(%.?[%w_%.]*)%s+import%s+(.+)'
            if py_from then
                local clean = py_from:gsub('^%.+', ''):gsub('%.', '/')
                if clean ~= '' then
                    imported_modules[clean] = true
                    imported_modules[vim.fs.basename(clean)] = true
                end
                for sym in py_syms:gmatch '[%a_][%w_]*' do
                    if not STOPWORDS[sym] then
                        imported_symbols[sym] = true
                        if sym:match '^[a-z]' then
                            imported_modules[sym] = true
                        end
                    end
                end
            else
                local py_imp = trimmed:match '^import%s+([%w_%.]+)'
                if py_imp then
                    local clean = py_imp:gsub('%.', '/')
                    imported_modules[clean] = true
                    imported_modules[vim.fs.basename(clean)] = true
                end
            end
            -- Go / Java / Kotlin / C# imports
            local go_imp = trimmed:match '^import%s+"([^"]+)"' or trimmed:match '^"([%w_%-%.]+/[^"]+)"$'
            if go_imp then
                imported_modules[go_imp] = true
                imported_modules[vim.fs.basename(go_imp)] = true
            end
            local java_imp = trimmed:match '^import%s+[%w_%.]+%.([%u][%w_]*);?$'
            if java_imp then
                imported_symbols[java_imp] = true
                imported_modules[java_imp] = true
            end
        end
    end
    return imported_modules, imported_symbols
end

---@param rel_path string
---@param imported_modules table<string, boolean>
---@return boolean
local function matches_imported_module(rel_path, imported_modules)
    local no_ext = rel_path:gsub('%.[^/%.]+$', '')
    local stem = vim.fs.basename(no_ext)
    if stem == 'mod' or stem == 'lib' or stem == 'index' or stem == 'init' then
        stem = vim.fs.basename(vim.fs.dirname(no_ext))
    end
    if imported_modules[stem] then
        return true
    end
    for mod in pairs(imported_modules) do
        if no_ext:find(mod, 1, true) then
            return true
        end
    end
    return false
end

--- Map local variable names in the enclosing function to their declared type names.
---@param buf_lines string[]
---@param cursor_row integer Zero-based cursor row.
---@return table<string, string[]> var_types Variable name -> list of referenced CamelCase type names.
local function local_var_types(buf_lines, cursor_row)
    local var_types = {}
    local function add_binding(var, type_expr)
        if not var or #var < 2 or STOPWORDS[var] or not type_expr then
            return
        end
        for tname in type_expr:gmatch '%u[%w_]*' do
            if not STOPWORDS[tname] then
                var_types[var] = var_types[var] or {}
                var_types[var][#var_types[var] + 1] = tname
            end
        end
    end

    local start_r = math.max(1, cursor_row + 1 - MAX_SCOPE_SCAN_LINES)
    local fn_row = start_r
    -- Locate the nearest enclosing function declaration above the cursor.
    for r = cursor_row + 1, start_r, -1 do
        local line = buf_lines[r] or ''
        if
            line:match '^%s*pub%s*%(?[^%)]*%)?%s*async%s+fn%s+'
            or line:match '^%s*pub%s*%(?[^%)]*%)?%s*fn%s+'
            or line:match '^%s*async%s+fn%s+'
            or line:match '^%s*fn%s+'
            or line:match '^%s*def%s+'
            or line:match '^%s*func%s+'
            or line:match '^%s*export%s+.-function%s+'
            or line:match '^%s*function%s+'
        then
            fn_row = r
            break
        end
    end

    -- Parse parameter type annotations across the function signature (up to 6 lines).
    local sig_parts = {}
    for r = fn_row, math.min(cursor_row + 1, fn_row + 6) do
        local line = buf_lines[r] or ''
        sig_parts[#sig_parts + 1] = line
        if line:find('{', 1, true) then
            break
        end
    end
    local sig = table.concat(sig_parts, ' ')
    local params = sig:match '%((.-)%)'
    if params then
        -- Rust / TypeScript / Python / Kotlin: `var: Type`
        for var, texpr in params:gmatch '([%a_][%w_]*)%s*:%s*([^,=]+)' do
            add_binding(var, texpr)
        end
        -- C / C++ / Java / C#: `const Type& var`, `Type* var`, `std::shared_ptr<Type> var`
        for texpr, var in params:gmatch '([%u][%w_:<>%s%*&]+)%s+([%a_][%w_]*)%s*[,%)%s]*' do
            add_binding(var, texpr)
        end
        -- Go: `var *Type`, `var Type`
        for var, texpr in params:gmatch '([%a_][%w_]*)%s+(%*?[%u][%w_%.]*)' do
            add_binding(var, texpr)
        end
    end

    -- Parse local typed bindings across Rust, Python, C/C++, TypeScript, Go, Java/Kotlin.
    for r = fn_row, math.min(#buf_lines, cursor_row + 1) do
        local line = buf_lines[r] or ''
        local v1, t1 = line:match 'let%s+mut%s+([%a_][%w_]*)%s*:%s*([^=;]+)'
        if not v1 then
            v1, t1 = line:match 'let%s+([%a_][%w_]*)%s*:%s*([^=;]+)'
        end
        if not v1 then
            v1, t1 = line:match 'const%s+([%a_][%w_]*)%s*:%s*([^=;]+)'
        end
        if not v1 then
            v1, t1 = line:match '^%s*([%a_][%w_]*)%s*:%s*([^=;]+)%s*='
        end
        if v1 and t1 then
            add_binding(v1, t1)
        else
            local v2, t2 = line:match 'let%s+mut%s+([%a_][%w_]*)%s*=%s*([%u][%w_]*)::'
            if not v2 then
                v2, t2 = line:match 'let%s+([%a_][%w_]*)%s*=%s*([%u][%w_]*)::'
            end
            if not v2 then
                v2, t2 = line:match '([%a_][%w_]*)%s*=%s*new%s+([%u][%w_]*)'
            end
            if not v2 then
                v2, t2 = line:match '^%s*([%a_][%w_]*)%s*=%s*([%u][%w_]*)%s*%('
            end
            if not v2 then
                v2, t2 = line:match '([%a_][%w_]*)%s*:=%s*&?([%u][%w_]*)'
            end
            if v2 and t2 then
                add_binding(v2, t2)
            else
                -- C++ / Java / C#: `const Foo& bar = ...` or `Foo bar(...);`
                local t3, v3 = line:match '^%s*const%s+([%u][%w_:<>]+)[%*&%s]+([%a_][%w_]*)%s*[=;%(]'
                if not t3 then
                    t3, v3 = line:match '^%s*([%u][%w_:<>]+)[%*&%s]+([%a_][%w_]*)%s*[=;%(]'
                end
                if t3 and v3 then
                    add_binding(v3, t3)
                end
            end
        end
    end

    return var_types
end

--- Extract the function name (and optional `Type::method` qualifier) currently being called.
---@param buf_lines string[]
---@param cursor_row integer Zero-based cursor row.
---@param cursor_col integer Zero-based cursor byte column.
---@return string? name
---@return string? qualified_name
local function active_call_name(buf_lines, cursor_row, cursor_col)
    local line = buf_lines[cursor_row + 1] or ''
    local before = line:sub(1, math.min(#line, cursor_col + 1))
    local called, qualified
    for lhs, rhs in before:gmatch '([%u][%w_]*)::([%a_][%w_]*)%s*%(' do
        qualified = lhs .. '::' .. rhs
        called = rhs
    end
    if qualified then
        return called, qualified
    end
    for name in before:gmatch '([%a_][%w_]*)%s*%(' do
        if not STOPWORDS[name] and #name >= 2 then
            called = name
        end
    end
    if called then
        return called, nil
    end
    -- Check up to 4 preceding lines for an open call.
    local depth = 0
    for r = cursor_row + 1, math.max(1, cursor_row - 3), -1 do
        local l = buf_lines[r] or ''
        local lim = r == cursor_row + 1 and math.min(#l, cursor_col) or #l
        for i = lim, 1, -1 do
            local ch = l:sub(i, i)
            if ch == ')' then
                depth = depth + 1
            elseif ch == '(' then
                if depth == 0 then
                    local prefix = l:sub(1, i - 1)
                    local lhs, rhs = prefix:match '([%u][%w_]*)::([%a_][%w_]*)%s*$'
                    if lhs and rhs then
                        return rhs, lhs .. '::' .. rhs
                    end
                    local nm = prefix:match '([%a_][%w_]*)%s*$'
                    if nm and not STOPWORDS[nm] and #nm >= 2 then
                        return nm, nil
                    end
                    return nil, nil
                end
                depth = depth - 1
            end
        end
    end
    return nil, nil
end

--- Extract weighted symbol references near the cursor for definition lookup.
---@param buf_lines string[]
---@param cursor_row integer Zero-based cursor row.
---@return table<string, number> weights Symbol name -> priority weight.
local function cursor_symbol_weights(buf_lines, cursor_row)
    local weights = {}
    local var_types = local_var_types(buf_lines, cursor_row)

    local function bump(name, w)
        if #name >= 2 and not STOPWORDS[name] then
            weights[name] = (weights[name] or 0) + w
            local mapped = var_types[name]
            if mapped then
                for _, tname in ipairs(mapped) do
                    weights[tname] = (weights[tname] or 0) + w * 1.4
                end
            end
        end
    end

    local start_r = math.max(1, cursor_row + 1 - MAX_SYMBOL_WINDOW_BEFORE)
    local end_r = math.min(#buf_lines, cursor_row + 1 + MAX_SYMBOL_WINDOW_AFTER)
    for r = start_r, end_r do
        local line = buf_lines[r] or ''
        local dist = math.abs(r - (cursor_row + 1))
        local proximity = dist == 0 and 4.0 or (dist <= 3 and 2.5 or 1.0)

        -- Qualified calls / paths across Rust (`::`), C++ (`::`, `->`), Python/TS/Go/Java (`.`), Lua (`:`, `.`).
        for lhs, rhs in line:gmatch '([%a_][%w_]*)::([%a_][%w_]*)' do
            if lhs:match '^%u' then
                weights[lhs .. '::' .. rhs] = (weights[lhs .. '::' .. rhs] or 0) + 6.0 * proximity
            end
            bump(lhs, 2.0 * proximity)
            bump(rhs, 3.5 * proximity)
        end
        for lhs, rhs in line:gmatch '([%a_][%w_]*)%->([%a_][%w_]*)' do
            local mapped = var_types[lhs]
            if mapped then
                for _, tname in ipairs(mapped) do
                    weights[tname .. '::' .. rhs] = (weights[tname .. '::' .. rhs] or 0) + 6.0 * proximity
                end
            end
            bump(lhs, 2.0 * proximity)
            bump(rhs, 3.0 * proximity)
        end
        for lhs, rhs in line:gmatch '([%a_][%w_]*)%.([%a_][%w_]*)' do
            if lhs:match '^%u' then
                weights[lhs .. '::' .. rhs] = (weights[lhs .. '::' .. rhs] or 0) + 5.0 * proximity
            else
                local mapped = var_types[lhs]
                if mapped then
                    for _, tname in ipairs(mapped) do
                        weights[tname .. '::' .. rhs] = (weights[tname .. '::' .. rhs] or 0) + 5.5 * proximity
                    end
                end
            end
            bump(lhs, 1.5 * proximity)
            bump(rhs, 2.5 * proximity)
        end
        for lhs, rhs in line:gmatch '([%a_][%w_]*):([%a_][%w_]*)' do
            local mapped = var_types[lhs]
            if mapped then
                for _, tname in ipairs(mapped) do
                    weights[tname .. '::' .. rhs] = (weights[tname .. '::' .. rhs] or 0) + 5.5 * proximity
                end
            end
            bump(lhs, 1.5 * proximity)
            bump(rhs, 2.5 * proximity)
        end
        -- Active receiver immediately before `.`, `->`, `::`, `:` on the cursor line:
        -- heavily boost its type so the receiver's class/struct definition is retrieved.
        if dist == 0 then
            local recv = line:match '([%a_][%w_]*)%s*%->%s*[%w_]*$'
                or line:match '([%a_][%w_]*)%s*::%s*[%w_]*$'
                or line:match '([%a_][%w_]*)%s*%.%s*[%w_]*$'
                or line:match '([%a_][%w_]*)%s*:%s*[%w_]*$'
            if recv then
                bump(recv, 16.0)
            end
        end
        -- Direct function calls: bar(
        for fn_name in line:gmatch '([%a_][%w_]*)%s*%(' do
            bump(fn_name, 3.0 * proximity)
        end
        -- General identifiers, giving CamelCase types extra priority.
        for word in line:gmatch '[%a_][%w_]*' do
            if word:match '^%u[%w_]*%l' then
                bump(word, 3.0 * proximity)
            else
                bump(word, 1.0 * proximity)
            end
        end
    end
    return weights
end

--- Prefix every line of `text` with the buffer's comment delimiters.
---@param text string
---@param commentstring string
---@return string
local function comment_lines(text, commentstring)
    local leader, trailer = (commentstring or ''):match '^(.-)%%s(.*)$'
    leader = leader and leader:gsub('%s+$', '') or '//'
    if leader == '' then
        leader = '//'
    end
    trailer = trailer and vim.trim(trailer) or ''
    local suffix = trailer ~= '' and (' ' .. trailer) or ''
    local out = {}
    for line in (text .. '\n'):gmatch '([^\n]*)\n' do
        out[#out + 1] = line == '' and (leader .. suffix) or (leader .. ' ' .. line .. suffix)
    end
    return table.concat(out, '\n')
end

---@param rel_path string
---@param body string
---@param format 'comment'|'raw'
---@param commentstring string
---@return string
local function format_snippet(rel_path, body, format, commentstring)
    local leader, trailer = (commentstring or ''):match '^(.-)%%s(.*)$'
    leader = leader and leader:gsub('%s+$', '') or '//'
    if leader == '' then
        leader = '//'
    end
    trailer = trailer and vim.trim(trailer) or ''
    local suffix = trailer ~= '' and (' ' .. trailer) or ''
    if format == 'raw' then
        return ('%s Snippet from %s:%s\n%s'):format(leader, rel_path, suffix, body)
    end
    return comment_lines(('Compare this snippet from %s:\n%s'):format(rel_path, body), commentstring)
end

---@class bilayer.context.repo.CollectOpts
---@field lines_before? string Visible prefix already sent to the model.
---@field lines_after? string Visible suffix already sent to the model.
---@field cursor_line? integer Zero-based cursor row.
---@field cursor_col? integer Zero-based cursor byte column.

--- Collect repository-wide context for completion at the current cursor.
---@param bufnr integer Buffer to inspect, 0 for current buffer.
---@param opts? bilayer.context.repo.CollectOpts
---@return string? context
---@return bilayer.context.repo.Stats stats
function M.collect(bufnr, opts)
    local started = uv.hrtime() / 1e6
    ---@type bilayer.context.repo.Stats
    local stats = {
        elapsed_ms = 0,
        cache_hit = false,
        files_indexed = 0,
        manifest_chars = 0,
        definitions_chars = 0,
        similar_chars = 0,
        definitions_count = 0,
        chunks_count = 0,
    }

    local ok, result = pcall(function()
        if bufnr == 0 then
            bufnr = vim.api.nvim_get_current_buf()
        end
        local config = require('bilayer').config.context_providers.repo
        if not config or config.max_chars <= 0 then
            return nil
        end

        local root, buf_path, cur_rel = resolve_root(bufnr)
        if not root or not buf_path or not cur_rel then
            return nil
        end

        local idx, cache_hit = get_or_update_index(root, bufnr, config, cur_rel, buf_path)
        stats.cache_hit = cache_hit
        local n_files = 0
        for _ in pairs(idx.entries) do
            n_files = n_files + 1
        end
        stats.files_indexed = n_files

        local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        local winid = vim.fn.bufwinid(bufnr)
        local cursor_row = opts and opts.cursor_line
        if cursor_row == nil then
            local cursor = winid ~= -1 and vim.api.nvim_win_get_cursor(winid) or { 1, 0 }
            cursor_row = cursor[1] - 1
        end

        local cur_dir = vim.fs.dirname(cur_rel)
        local cur_no_ext = cur_rel:gsub('%.[^/%.]+$', '')
        local cur_stem = vim.fs.basename(cur_no_ext)
        if cur_stem == 'mod' or cur_stem == 'lib' or cur_stem == 'index' or cur_stem == 'init' then
            cur_stem = vim.fs.basename(vim.fs.dirname(cur_no_ext))
        end
        local imported_modules, imported_symbols = parse_imports(buf_lines, cur_dir)
        local open_bufs = open_buffers_by_path()
        local visible_text = ((opts and opts.lines_before) or '') .. '\n' .. ((opts and opts.lines_after) or '')
        local commentstring = vim.bo[bufnr].commentstring or '// %s'
        -- Near the top of a file (imports/module declarations), always comment
        -- out cross-file snippets so their `use`/`import` lines never bleed into
        -- the current file's own import block.
        local format = (config.format == 'raw' and cursor_row >= 15) and 'raw' or 'comment'

        local remaining = config.max_chars
        ---@type { score: number, text: string, kind: string }[]
        local selected = {}
        local used_ranges = {} ---@type table<string, { start_row: integer, end_row: integer }[]>

        local function mark_used(rel_path, s, e)
            used_ranges[rel_path] = used_ranges[rel_path] or {}
            table.insert(used_ranges[rel_path], { start_row = s, end_row = e })
        end

        local function overlaps_used(rel_path, s, e)
            for _, r in ipairs(used_ranges[rel_path] or {}) do
                if s <= r.end_row and e >= r.start_row then
                    return true
                end
            end
            return false
        end

        -- 1. Compact workspace manifest & sibling module map when editing imports/top of file.
        local manifest_block
        local cursor_line_text = buf_lines[cursor_row + 1] or ''
        local prev_line_text = buf_lines[cursor_row] or ''
        local next_line_text = buf_lines[cursor_row + 2] or ''
        local function is_import_line(s)
            return s:match '^%s*pub%s+use%s' ~= nil
                or s:match '^%s*use%s' ~= nil
                or s:match '^%s*pub%s+mod%s' ~= nil
                or s:match '^%s*mod%s' ~= nil
                or s:match '^%s*import%s' ~= nil
                or s:match '^%s*from%s' ~= nil
                or s:match '^%s*#%s*include%s' ~= nil
                or s:match '^%s*using%s' ~= nil
                or s:match '^%s*local%s+.-=%s*require' ~= nil
        end
        local near_imports = cursor_row < 8
            or is_import_line(cursor_line_text)
            or is_import_line(prev_line_text)
            or is_import_line(next_line_text)
        if config.include_manifest and near_imports then
            local parts = {}
            if #idx.manifest_deps > 0 then
                parts[#parts + 1] = 'Dependencies: ' .. table.concat(idx.manifest_deps, ', ')
            end
            local modules = {}
            for _, entry in pairs(idx.entries) do
                if entry.rel_path ~= cur_rel then
                    modules[#modules + 1] = entry.rel_path
                end
            end
            table.sort(modules)
            if #modules > MAX_MANIFEST_MODULES then
                local prioritized = {}
                local rest = {}
                for _, rel in ipairs(modules) do
                    if vim.fs.dirname(rel) == cur_dir then
                        prioritized[#prioritized + 1] = rel
                    else
                        rest[#rest + 1] = rel
                    end
                end
                modules = prioritized
                for _, rel in ipairs(rest) do
                    if #modules >= MAX_MANIFEST_MODULES then
                        break
                    end
                    modules[#modules + 1] = rel
                end
            end
            if #modules > 0 then
                -- Fit sibling/project files inside a compact line budget rather than dropping the manifest.
                local kept_mods = {}
                local mod_chars = 16
                for _, rel in ipairs(modules) do
                    if mod_chars + #rel + 2 > 360 then
                        break
                    end
                    kept_mods[#kept_mods + 1] = rel
                    mod_chars = mod_chars + #rel + 2
                end
                if #kept_mods > 0 then
                    parts[#parts + 1] = 'Project files: ' .. table.concat(kept_mods, ', ')
                end
            end
            if #parts > 0 then
                local rendered = comment_lines(table.concat(parts, '\n'), commentstring)
                if #rendered <= math.min(remaining, 700) then
                    manifest_block = rendered
                    remaining = remaining - #rendered - 2
                    stats.manifest_chars = #rendered
                end
            end
        end

        local cursor_col = (opts and opts.cursor_col) or 0
        local called_fn, called_qualified = active_call_name(buf_lines, cursor_row, cursor_col)

        -- Pre-score similar chunks so definition budget adapts when a near-mirror sibling file exists.
        ---@type { score: number, chunk: bilayer.context.repo.Chunk }[]
        local scored_chunks = {}
        if config.include_similar and config.max_chunks > 0 then
            local q_start = math.max(1, cursor_row + 1 - MAX_QUERY_BEFORE_LINES)
            local q_end = math.min(#buf_lines, cursor_row + 1 + MAX_QUERY_AFTER_LINES)
            local query_lines = {}
            for r = q_start, q_end do
                local l = buf_lines[r] or ''
                if not is_comment_only_line(l) then
                    query_lines[#query_lines + 1] = l
                end
            end
            local query_tokens = extract_tokens(table.concat(query_lines, '\n'))
            local query_weights = {}
            local query_weight = 0
            for tok in pairs(query_tokens) do
                local w = idx.idf[tok] or 1.0
                query_weights[tok] = w
                query_weight = query_weight + w
            end

            if query_weight > 0 then
                for _, entry in pairs(idx.entries) do
                    if entry.rel_path ~= cur_rel then
                        local boost = 1.0
                        if matches_imported_module(entry.rel_path, imported_modules) then
                            boost = boost * 1.35
                        end
                        -- Reverse-import boost: files that import or call the current module.
                        if cur_stem ~= '' and entry.imported_stems and entry.imported_stems[cur_stem] then
                            boost = boost * 1.35
                        end
                        if open_bufs[entry.path] then
                            boost = boost * 1.2
                        end
                        if entry.dir == cur_dir then
                            boost = boost * 1.15
                        end

                        for _, chunk in ipairs(entry.chunks) do
                            local ctoks = chunk.tokens
                            local inter = 0
                            for tok, w in pairs(query_weights) do
                                if ctoks[tok] then
                                    inter = inter + w
                                end
                            end
                            if inter > 0 then
                                local chunk_weight = chunk.weight
                                if chunk_weight <= 0 then
                                    for tok in pairs(ctoks) do
                                        chunk_weight = chunk_weight + (idx.idf[tok] or 1.0)
                                    end
                                end
                                local union = query_weight + chunk_weight - inter
                                local score = (inter / union) * boost
                                if score >= config.min_score then
                                    scored_chunks[#scored_chunks + 1] = { score = score, chunk = chunk }
                                end
                            end
                        end
                    end
                end

                table.sort(scored_chunks, function(a, b)
                    if a.score ~= b.score then
                        return a.score > b.score
                    end
                    if a.chunk.rel_path ~= b.chunk.rel_path then
                        return a.chunk.rel_path < b.chunk.rel_path
                    end
                    return a.chunk.start_row < b.chunk.start_row
                end)
            end
        end

        local top_chunk_score = scored_chunks[1] and scored_chunks[1].score or 0
        local high_sim_sibling = top_chunk_score >= 0.35 and called_fn == nil

        -- 2. Referenced & imported symbol definitions (high-precision only).
        if config.include_definitions and config.max_definitions > 0 and remaining > 120 then
            local sym_weights = cursor_symbol_weights(buf_lines, cursor_row)
            for sym in pairs(imported_symbols) do
                sym_weights[sym] = (sym_weights[sym] or 0) + 1.5
            end
            if called_qualified then
                sym_weights[called_qualified] = (sym_weights[called_qualified] or 0) + 60.0
            end
            if called_fn then
                sym_weights[called_fn] = (sym_weights[called_fn] or 0) + 40.0
            end

            local candidates = {}
            local seen_def = {}
            for name, base_weight in pairs(sym_weights) do
                local is_type_or_qual = name:find('::', 1, true) ~= nil or name:match '^%u' ~= nil
                local min_weight = is_type_or_qual and 3.0 or 5.0
                if base_weight >= min_weight then
                    local defs = idx.defs_by_name[name]
                    if defs then
                        local n_defs = #defs
                        local ambiguity_penalty = n_defs > 1 and (1.0 / math.sqrt(n_defs)) or 1.0
                        for _, def in ipairs(defs) do
                            local key = def.rel_path .. ':' .. def.start_row
                            local in_imported = imported_symbols[name] == true
                                or matches_imported_module(def.rel_path, imported_modules)
                            local in_same_dir = vim.fs.dirname(def.rel_path) == cur_dir
                            local is_active_call = name == called_fn or name == called_qualified
                            -- Skip ambiguous plain method names (e.g. `device`, `forward`) defined in
                            -- many unrelated files unless directly linked by import, directory, or call.
                            local skip_ambiguous = n_defs > 3
                                and not is_type_or_qual
                                and not in_imported
                                and not in_same_dir
                                and not is_active_call
                            if
                                not skip_ambiguous
                                and not seen_def[key]
                                and not visible_text:find(def.first_line, 1, true)
                            then
                                seen_def[key] = true
                                local score = base_weight * ambiguity_penalty
                                if def.rel_path == cur_rel then
                                    score = score * 1.8
                                end
                                if imported_symbols[name] then
                                    score = score * 1.6
                                end
                                if matches_imported_module(def.rel_path, imported_modules) then
                                    score = score * 1.5
                                end
                                if in_same_dir then
                                    score = score * 1.2
                                end
                                if
                                    def.kind == 'struct'
                                    or def.kind == 'enum'
                                    or def.kind == 'trait'
                                    or def.kind == 'class'
                                    or def.kind == 'interface'
                                then
                                    score = score * 1.3
                                end
                                candidates[#candidates + 1] = { score = score, def = def }
                            end
                        end
                    end
                end
            end
            table.sort(candidates, function(a, b)
                if a.score ~= b.score then
                    return a.score > b.score
                end
                return a.def.rel_path < b.def.rel_path
            end)

            local def_budget = math.floor(remaining * (high_sim_sibling and 0.25 or 0.55))
            local max_defs = high_sim_sibling and math.min(config.max_definitions, 1) or config.max_definitions
            local def_used = 0
            local used_def_names = {}
            for _, cand in ipairs(candidates) do
                if stats.definitions_count >= max_defs or def_used >= def_budget then
                    break
                end
                local def = cand.def
                if not used_def_names[def.name] and not overlaps_used(def.rel_path, def.start_row, def.end_row) then
                    local snippet = format_snippet(def.rel_path, def.text, format, commentstring)
                    if #snippet + 2 <= remaining and def_used + #snippet <= def_budget + 200 then
                        used_def_names[def.name] = true
                        selected[#selected + 1] = { score = cand.score + 10.0, text = snippet, kind = 'def' }
                        mark_used(def.rel_path, def.start_row, def.end_row)
                        def_used = def_used + #snippet + 2
                        remaining = remaining - #snippet - 2
                        stats.definitions_count = stats.definitions_count + 1
                        stats.definitions_chars = stats.definitions_chars + #snippet
                    end
                end
            end
        end

        -- 2b. Call-site examples for the function currently being called at the cursor.
        local call_pattern = called_qualified and (called_qualified .. '(')
            or (called_fn and #called_fn >= 3 and (called_fn .. '('))
            or nil
        if config.include_definitions and call_pattern and remaining > 160 then
            local pattern = call_pattern
            local callsites = {}
            for _, entry in pairs(idx.entries) do
                if entry.rel_path ~= cur_rel then
                    for r, line in ipairs(entry.lines) do
                        if
                            line:find(pattern, 1, true)
                            and not line:match '^%s*pub%s*%(?[^%)]*%)?%s*async%s+fn%s+'
                            and not line:match '^%s*pub%s*%(?[^%)]*%)?%s*fn%s+'
                            and not line:match '^%s*async%s+fn%s+'
                            and not line:match '^%s*fn%s+'
                            and not line:match '^%s*async%s+def%s+'
                            and not line:match '^%s*def%s+'
                            and not line:match '^%s*func%s+'
                            and not line:match '^%s*local%s+function%s+'
                            and not line:match '^%s*export%s+.-function%s+'
                            and not line:match '^%s*function%s+'
                            and not line:match '^%s*fun%s+'
                        then
                            local s = math.max(1, r - 1)
                            local e = math.min(#entry.lines, r + 3)
                            if not overlaps_used(entry.rel_path, s, e) then
                                local slice = {}
                                for k = s, e do
                                    slice[#slice + 1] = entry.lines[k]
                                end
                                local body = table.concat(slice, '\n')
                                if not visible_text:find(vim.trim(line), 1, true) then
                                    local prio = (matches_imported_module(entry.rel_path, imported_modules) and 2 or 1)
                                        + (entry.dir == cur_dir and 1 or 0)
                                    callsites[#callsites + 1] = {
                                        prio = prio,
                                        rel_path = entry.rel_path,
                                        s = s,
                                        e = e,
                                        body = body,
                                    }
                                    break
                                end
                            end
                        end
                    end
                end
            end
            table.sort(callsites, function(a, b)
                if a.prio ~= b.prio then
                    return a.prio > b.prio
                end
                return a.rel_path < b.rel_path
            end)
            local added_cs = 0
            for _, cs in ipairs(callsites) do
                if added_cs >= MAX_CALLSITE_SNIPPETS or remaining < 120 then
                    break
                end
                local snippet = format_snippet(cs.rel_path, cs.body, format, commentstring)
                if #snippet + 2 <= remaining then
                    selected[#selected + 1] = { score = 25.0 + cs.prio, text = snippet, kind = 'callsite' }
                    mark_used(cs.rel_path, cs.s, cs.e)
                    remaining = remaining - #snippet - 2
                    added_cs = added_cs + 1
                    stats.definitions_chars = stats.definitions_chars + #snippet
                end
            end
        end

        -- 3. IDF-weighted Jaccard similar chunks from sibling, imported, and open files.
        if #scored_chunks > 0 and remaining > 120 then
            local function chunk_heavily_covered(rel_path, s, e)
                local span = math.max(1, e - s + 1)
                local covered = 0
                for _, r in ipairs(used_ranges[rel_path] or {}) do
                    local lo = math.max(s, r.start_row)
                    local hi = math.min(e, r.end_row)
                    if hi >= lo then
                        covered = covered + (hi - lo + 1)
                    end
                end
                return covered / span > 0.4
            end

            for _, item in ipairs(scored_chunks) do
                if stats.chunks_count >= config.max_chunks or remaining < 200 then
                    break
                end
                local chunk = item.chunk
                if not chunk_heavily_covered(chunk.rel_path, chunk.start_row, chunk.end_row) then
                    local snippet = format_snippet(chunk.rel_path, chunk.text, format, commentstring)
                    if #snippet + 2 > remaining and remaining >= 260 then
                        local trimmed = snippet:sub(1, remaining - 2)
                        local last_nl = trimmed:match '.*()\n'
                        if last_nl and last_nl > 80 then
                            snippet = trimmed:sub(1, last_nl - 1)
                        end
                    end
                    if #snippet + 2 <= remaining and #snippet > 60 then
                        local placement_score = (high_sim_sibling and item.score >= 0.35) and (item.score + 20.0)
                            or item.score
                        selected[#selected + 1] = { score = placement_score, text = snippet, kind = 'chunk' }
                        mark_used(chunk.rel_path, chunk.start_row, chunk.end_row)
                        remaining = remaining - #snippet - 2
                        stats.chunks_count = stats.chunks_count + 1
                        stats.similar_chars = stats.similar_chars + #snippet
                    end
                end
            end
        end

        if not manifest_block and #selected == 0 then
            return nil
        end

        -- Place the manifest first (most stable for KV cache), then snippets in
        -- ascending relevance order so the strongest context sits nearest the current file.
        table.sort(selected, function(a, b)
            return a.score < b.score
        end)

        local blocks = {}
        if manifest_block then
            blocks[#blocks + 1] = manifest_block
        end
        for _, item in ipairs(selected) do
            blocks[#blocks + 1] = item.text
        end
        return table.concat(blocks, '\n\n')
    end)

    stats.elapsed_ms = (uv.hrtime() / 1e6) - started
    if not ok then
        return nil, stats
    end
    return result, stats
end

--- Pre-warm the workspace index for `bufnr` so the first completion hits cache.
---@param bufnr? integer
function M.warm(bufnr)
    bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= '' then
        return
    end
    local config = require('bilayer').config.context_providers and require('bilayer').config.context_providers.repo
    if not config or not config.enable then
        return
    end
    local root, _, cur_rel = resolve_root(bufnr)
    if root then
        pcall(get_or_update_index, root, bufnr, config, cur_rel)
    end
end

return M
