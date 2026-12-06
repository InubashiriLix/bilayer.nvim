local M = {}

local edits = require 'bilayer.context.edits'

local MAX_CACHE_ENTRIES = 200
local MAX_SYMBOLS = 20
local MAX_MEMBERS = 8
local MAX_COMPLETION_MEMBERS = 12
local MAX_HOVER_CHARS = 200
local MAX_DIAGNOSTIC_CHARS = 160
local MAX_SIGNATURE_LINES = 10
local MAX_DEFINITION_CHARS = 400

local METHOD_BACKOFF_MS = { 5000, 15000, 60000, 120000 }
local CLIENT_BACKOFF_MS = { 15000, 60000, 120000 }

local BENIGN_ERROR_CODES = {
    [-32800] = true, -- RequestCancelled
    [-32801] = true, -- ContentModified
    [-32802] = true, -- ServerCancelled
}

--- Syntax-tree node types whose first line describes the region the cursor is
--- in across supported languages (Rust, Python, C/C++, JS/TS, Go, Java, Kotlin,
--- Lua, C#, Ruby, Swift, PHP, Zig).
local ENCLOSING_NODE_TYPES = {
    arrow_function = true,
    class = true,
    class_declaration = true,
    class_definition = true,
    class_specifier = true,
    constructor_declaration = true,
    decorated_definition = true,
    enum_declaration = true,
    enum_item = true,
    enum_specifier = true,
    func_literal = true,
    function_declaration = true,
    function_definition = true,
    function_item = true,
    impl_item = true,
    interface_declaration = true,
    method = true,
    method_declaration = true,
    method_definition = true,
    module = true,
    namespace_definition = true,
    object_declaration = true,
    record_declaration = true,
    singleton_method = true,
    struct_declaration = true,
    struct_item = true,
    struct_specifier = true,
    template_declaration = true,
    trait_item = true,
    type_alias_declaration = true,
    type_declaration = true,
    union_item = true,
    union_specifier = true,
}

--- How long a snapshot stays reusable for the same editor state, in
--- milliseconds.
local CACHE_TTL_MS = 1000

---@class bilayer.context.lsp.Snapshot
---@field key string
---@field text string
---@field time integer
---@field sources table<string, bilayer.context.lsp.SourceStats>

---@class bilayer.context.lsp.SourceStats
---@field chars integer Emitted characters, excluding the outer context tags.
---@field dropped_chars integer Characters removed to fit the budget.

---@class bilayer.context.lsp.Stats
---@field elapsed_ms number
---@field request_ms table<string, number> Time spent per request method, in milliseconds.
---@field cache_hit boolean
---@field timed_out boolean
---@field sources table<string, bilayer.context.lsp.SourceStats>

---@class bilayer.context.lsp.Block
---@field header string?
---@field lines string[]
---@field fallback string? Signature without documentation.

--- One snapshot per buffer.
---@type table<integer, bilayer.context.lsp.Snapshot>
local cache = {}
---@type integer[]
local cache_order = {}

---@class bilayer.context.lsp.MethodHealth
---@field failures integer
---@field cooldown_until integer

---@class bilayer.context.lsp.ClientHealth
---@field unsupported table<string, boolean>
---@field methods table<string, bilayer.context.lsp.MethodHealth>
---@field client_failures integer
---@field client_cooldown_until integer

---@type table<integer, bilayer.context.lsp.ClientHealth>
local client_health = {}

local health_group = vim.api.nvim_create_augroup('BilayerLspContextHealth', { clear = true })
vim.api.nvim_create_autocmd('LspDetach', {
    group = health_group,
    callback = function(args)
        local client_id = args.data and args.data.client_id
        if not client_id then
            return
        end
        local client = vim.lsp.get_client_by_id(client_id)
        if not client or (type(client.is_stopped) == 'function' and client:is_stopped()) then
            client_health[client_id] = nil
        end
    end,
})

--- Clear all recorded per-client LSP health and cooldown state.
function M.reset_health()
    client_health = {}
end

--- Return a copy of the recorded per-client LSP health state.
---@return table<integer, bilayer.context.lsp.ClientHealth>
function M.health()
    return vim.deepcopy(client_health)
end

---@param client_id integer
---@return bilayer.context.lsp.ClientHealth
local function get_health(client_id)
    local entry = client_health[client_id]
    if not entry then
        entry = {
            unsupported = {},
            methods = {},
            client_failures = 0,
            client_cooldown_until = 0,
        }
        client_health[client_id] = entry
    end
    return entry
end

---@param client_id integer?
---@param method string
---@param now integer
---@return boolean
local function is_method_blocked(client_id, method, now)
    if not client_id then
        return false
    end
    local entry = client_health[client_id]
    if not entry then
        return false
    end
    if entry.unsupported[method] then
        return true
    end
    if entry.client_cooldown_until > now then
        return true
    end
    local m = entry.methods[method]
    return m ~= nil and m.cooldown_until > now
end

---@param err any
---@return 'benign' | 'unsupported' | 'transient'
local function classify_error(err)
    if type(err) == 'table' then
        if BENIGN_ERROR_CODES[err.code] then
            return 'benign'
        end
        if err.code == -32601 then
            return 'unsupported'
        end
        local msg = type(err.message) == 'string' and err.message:lower() or ''
        if
            msg:find('not supported', 1, true)
            or msg:find('method not found', 1, true)
            or msg:find('unhandled method', 1, true)
            or msg:find('not implemented', 1, true)
        then
            return 'unsupported'
        end
    end
    return 'transient'
end

---@param client_id integer?
---@param method string
---@param now integer
local function record_success(client_id, method, now)
    local _ = now
    if not client_id then
        return
    end
    local entry = client_health[client_id]
    if not entry then
        return
    end
    entry.methods[method] = nil
    entry.client_failures = 0
    entry.client_cooldown_until = 0
end

---@param client_id integer?
---@param method string
---@param kind 'benign' | 'unsupported' | 'transient'
---@param now integer
local function record_failure(client_id, method, kind, now)
    if not client_id or kind == 'benign' then
        return
    end
    local entry = get_health(client_id)
    if kind == 'unsupported' then
        entry.unsupported[method] = true
        entry.methods[method] = nil
        return
    end
    local m = entry.methods[method]
    local failures = (m and m.failures or 0) + 1
    local delay = METHOD_BACKOFF_MS[math.min(failures, #METHOD_BACKOFF_MS)]
    entry.methods[method] = {
        failures = failures,
        cooldown_until = now + delay,
    }
    entry.client_failures = entry.client_failures + 1
    if entry.client_failures >= 3 then
        local client_delay = CLIENT_BACKOFF_MS[math.min(entry.client_failures - 2, #CLIENT_BACKOFF_MS)]
        entry.client_cooldown_until = now + client_delay
    end
end

---@param client table
---@param method string
---@param target_bufnr integer
---@param now integer
---@return boolean
local function is_client_eligible(client, method, target_bufnr, now)
    if client.name == 'bilayer' then
        return false
    end
    if type(client.is_stopped) == 'function' then
        local ok, stopped = pcall(client.is_stopped, client)
        if ok and stopped then
            return false
        end
    end
    if client.initialized == false then
        return false
    end
    if type(client.supports_method) == 'function' then
        local ok, supported = pcall(client.supports_method, client, method, target_bufnr)
        if not ok or not supported then
            return false
        end
    end
    if is_method_blocked(client.id, method, now) then
        return false
    end
    return true
end

local function is_buf_request_sync_mocked()
    local fn = vim.lsp.buf_request_sync
    if type(fn) ~= 'function' then
        return false
    end
    local info = debug.getinfo(fn, 'S')
    local src = info and info.source or ''
    return src:match 'vim[/\\]lsp%.lua$' == nil
end

--- Encode `params.position.character` from 0-based UTF-8 byte column to the
--- client's negotiated `offset_encoding` (defaults to UTF-16).
---@param target_bufnr integer
---@param params table
---@param offset_encoding? string
---@return table
local function encode_position(target_bufnr, params, offset_encoding)
    if type(params) ~= 'table' or type(params.position) ~= 'table' then
        return params
    end
    local row = params.position.line
    local col = params.position.character
    if type(row) ~= 'number' or type(col) ~= 'number' then
        return params
    end
    local line = vim.api.nvim_buf_get_lines(target_bufnr, row, row + 1, false)[1] or ''
    local clamped_col = math.max(0, math.min(col, #line))
    local encoding = (type(offset_encoding) == 'string' and offset_encoding ~= '') and offset_encoding or 'utf-16'
    local ok, encoded_col = pcall(vim.str_utfindex, line, encoding, clamped_col)
    local copy = vim.tbl_extend('force', {}, params)
    copy.position = { line = row, character = ok and encoded_col or clamped_col }
    return copy
end

--- Return the result of the first successful language server response.
---@param response table<integer, table>?
---@return any
local function first_result(response)
    for _, item in pairs(response or {}) do
        if type(item) == 'table' and item.result ~= nil then
            return item.result
        end
    end
end

--- Whether a hover line looks like a callable or type signature across languages.
---@param line string
---@return boolean
local function looks_like_signature(line)
    return line:find('fn ', 1, true) ~= nil
        or line:find('fn(', 1, true) ~= nil
        or line:find('def ', 1, true) ~= nil
        or line:find('func ', 1, true) ~= nil
        or line:find('function ', 1, true) ~= nil
        or line:find('(function)', 1, true) ~= nil
        or line:find('(method)', 1, true) ~= nil
        or line:find('(class)', 1, true) ~= nil
        or line:find('(parameter)', 1, true) ~= nil
        or line:find('(variable)', 1, true) ~= nil
        or line:match '^class%s+' ~= nil
        or line:match '^struct%s+' ~= nil
        or line:match '^enum%s+' ~= nil
        or line:match '^interface%s+' ~= nil
        or line:match '^trait%s+' ~= nil
        or line:match '^type%s+' ~= nil
        or line:match '^[%w_:%*&<>%[%]%s]+%s+[%w_:~]+%s*%(' ~= nil
end

--- Flatten MarkedString / MarkupContent / MarkedString[] hover contents into text.
---@param contents any
---@return string?
local function flatten_hover_contents(contents)
    if type(contents) == 'string' then
        return contents
    end
    if type(contents) ~= 'table' then
        return nil
    end
    if type(contents.value) == 'string' then
        return contents.value
    end
    local parts = {}
    for _, item in ipairs(contents) do
        if type(item) == 'string' then
            parts[#parts + 1] = item
        elseif type(item) == 'table' and type(item.value) == 'string' then
            parts[#parts + 1] = item.value
        end
    end
    return #parts > 0 and table.concat(parts, '\n') or nil
end

--- Return the signature line of a hover result, truncated to MAX_HOVER_CHARS.
--- Prefers lines inside fenced code blocks (so clangd `### function foo`
--- headings and horizontal rules do not hide the actual signature).
---@param result any
---@return string?
local function hover_text(result)
    local contents = flatten_hover_contents(result and result.contents)
    if not contents then
        return nil
    end

    local in_fence = false
    local fence_sig, fence_first, plain_sig, plain_first
    for raw in contents:gmatch '[^\n]*' do
        local line = vim.trim(raw)
        if line:sub(1, 3) == '```' then
            in_fence = not in_fence
        elseif line ~= '' and not line:match '^%-+$' and not line:match '^%*+$' then
            if in_fence then
                fence_first = fence_first or line
                if not fence_sig and looks_like_signature(line) then
                    fence_sig = line
                end
            elseif line:sub(1, 1) ~= '#' then
                plain_first = plain_first or line
                if not plain_sig and looks_like_signature(line) then
                    plain_sig = line
                end
            end
        end
    end

    local chosen = fence_sig or fence_first or plain_sig or plain_first
    if not chosen then
        -- Fall back to any non-empty line if the response only had headings.
        for raw in contents:gmatch '[^\n]*' do
            local line = vim.trim(raw)
            if line ~= '' and line:sub(1, 3) ~= '```' then
                chosen = line
                break
            end
        end
    end
    if not chosen then
        return nil
    end
    return vim.fn.strcharpart(chosen, 0, MAX_HOVER_CHARS)
end

--- Extract the active overload signature from a `textDocument/signatureHelp` result.
---@param result any
---@return string?
local function signature_help_text(result)
    if type(result) ~= 'table' or type(result.signatures) ~= 'table' or #result.signatures == 0 then
        return nil
    end
    local idx = (type(result.activeSignature) == 'number' and result.activeSignature or 0) + 1
    local sig = result.signatures[idx] or result.signatures[1]
    if type(sig) ~= 'table' or type(sig.label) ~= 'string' or vim.trim(sig.label) == '' then
        return nil
    end
    return vim.fn.strcharpart(vim.trim((sig.label:gsub('%s+', ' '))), 0, MAX_HOVER_CHARS)
end

local COMPLETION_MEMBER_KINDS = {
    [2] = true, -- Method
    [3] = true, -- Function
    [5] = true, -- Field
    [6] = true, -- Variable
    [7] = true, -- Class
    [8] = true, -- Interface
    [9] = true, -- Module
    [10] = true, -- Property
    [12] = true, -- Value
    [13] = true, -- Enum
    [20] = true, -- EnumMember
    [21] = true, -- Constant
    [22] = true, -- Struct
}

--- Format top member completion candidates from a `textDocument/completion` response.
---@param result any
---@param typed_prefix string
---@return string? detailed
---@return string? labels_only
local function completion_members_text(result, typed_prefix)
    if type(result) ~= 'table' then
        return nil, nil
    end
    local items = type(result.items) == 'table' and result.items or result
    if type(items) ~= 'table' or #items == 0 then
        return nil, nil
    end

    local want_private = typed_prefix:sub(1, 1) == '_'
    local lower_prefix = typed_prefix:lower()
    local detailed = {}
    local labels = {}
    local seen = {}

    for _, item in ipairs(items) do
        if #labels >= MAX_COMPLETION_MEMBERS then
            break
        end
        if type(item) == 'table' and type(item.label) == 'string' then
            local kind = item.kind
            local label = vim.trim(item.label)
            -- Strip trailing snippet/signature parens from labels when deduplicating.
            local bare = label:match '^([%a_][%w_]*)' or label
            if
                bare ~= ''
                and not seen[bare]
                and (kind == nil or COMPLETION_MEMBER_KINDS[kind])
                and (want_private or bare:sub(1, 2) ~= '__')
                and (lower_prefix == '' or bare:lower():sub(1, #lower_prefix) == lower_prefix)
            then
                seen[bare] = true
                labels[#labels + 1] = label
                local detail = type(item.detail) == 'string' and vim.trim((item.detail:gsub('%s+', ' '))) or ''
                if detail ~= '' and #detail <= 48 and detail ~= label then
                    if detail:sub(1, 1) == '(' then
                        detailed[#detailed + 1] = label .. detail
                    else
                        detailed[#detailed + 1] = label .. ': ' .. detail
                    end
                else
                    detailed[#detailed + 1] = label
                end
            end
        end
    end

    if #labels == 0 then
        return nil, nil
    end
    return table.concat(detailed, ', '), table.concat(labels, ', ')
end

--- Symbol kinds whose names are listed on their parent's line instead of taking
--- a line of their own.
local MEMBER_KINDS = {
    [7] = true, -- Property
    [8] = true, -- Field
    [22] = true, -- EnumMember
}

--- Return the names of `symbol`'s children when every child is a member, and nil
--- otherwise.
---@param symbol table
---@return string[]?
local function member_names(symbol)
    local children = symbol.children
    if type(children) ~= 'table' or #children == 0 then
        return nil
    end

    local names = {}
    for _, child in ipairs(children) do
        if type(child.name) ~= 'string' or not MEMBER_KINDS[child.kind] then
            return nil
        end
        if #names < MAX_MEMBERS then
            table.insert(names, child.name)
        end
    end

    if #children > MAX_MEMBERS then
        names[#names + 1] = '…'
    end
    return names
end

--- Collapse whitespace in a symbol detail so the symbol stays on one line.
---@param detail string
---@return string
local function clean_detail(detail)
    return (detail:gsub('%s+', ' '):gsub('%(%s', '('):gsub('^ ', ''):gsub(' $', ''))
end

local INDENT_SCOPED_FT = {
    python = true,
    yaml = true,
    nim = true,
    coffeescript = true,
}

local END_SCOPED_FT = {
    lua = true,
    ruby = true,
    elixir = true,
    crystal = true,
}

--- Collect leading doc comments directly above `row` across common languages:
--- `///` (Rust/C++/C#), `---` (LuaLS), `/** ... */` (JSDoc/Javadoc/Doxygen),
--- `//` (Go/C++), and `#` (Python/Ruby, excluding preprocessor directives).
---@param lines string[]
---@param row integer One-based declaration row.
---@return string[]
local function collect_doc_comments(lines, row)
    local doc_lines = {}
    local doc_row = row - 1
    local in_block_comment = false
    while doc_row >= 1 and #doc_lines < 12 do
        local line = vim.trim(lines[doc_row] or '')
        if in_block_comment then
            table.insert(doc_lines, 1, clean_detail(line))
            if line:find('/%*', 1) then
                in_block_comment = false
                break
            end
            doc_row = doc_row - 1
        elseif line:sub(1, 3) == '///' or line:sub(1, 3) == '---' then
            table.insert(doc_lines, 1, clean_detail(line))
            doc_row = doc_row - 1
        elseif line:sub(1, 2) == '//' and line:sub(1, 3) ~= '///' then
            table.insert(doc_lines, 1, clean_detail(line))
            doc_row = doc_row - 1
        elseif line:sub(-2) == '*/' then
            table.insert(doc_lines, 1, clean_detail(line))
            if not line:find('/%*', 1) then
                in_block_comment = true
            else
                break
            end
            doc_row = doc_row - 1
        elseif
            line:sub(1, 1) == '#'
            and line:sub(1, 2) ~= '#['
            and not line:match '^#%s*include'
            and not line:match '^#%s*define'
            and not line:match '^#%s*pragma'
            and not line:match '^#%s*if'
            and not line:match '^#%s*end'
        then
            table.insert(doc_lines, 1, clean_detail(line))
            doc_row = doc_row - 1
        else
            break
        end
    end
    return doc_lines
end

--- Return the definition-site text of a definition result: leading doc comments
--- above the definition, its signature (including C/C++ template/return line
--- above or multiline parameter list), and body lines below it.
---@param result any
---@param body_lines integer Maximum body lines below the signature; 0 keeps only the signature.
---@return string? text
---@return string? signature
---@return integer? dropped_doc_chars Documentation lines left out of the fragment.
local function definition_text(result, body_lines)
    local location = type(result) == 'table' and result or nil
    if location and not location.targetUri and not location.uri then
        location = location[1]
    end
    if type(location) ~= 'table' then
        return nil
    end

    local target_uri = location.targetUri or location.uri
    local range = location.targetSelectionRange or location.targetRange or location.range
    if type(target_uri) ~= 'string' or target_uri:sub(1, 8) ~= 'file:///' then
        return nil
    end
    if type(range) ~= 'table' or type(range.start) ~= 'table' or type(range.start.line) ~= 'number' then
        return nil
    end

    local target_end_row
    if
        type(location.targetRange) == 'table'
        and type(location.targetRange['end']) == 'table'
        and type(location.targetRange['end'].line) == 'number'
    then
        target_end_row = location.targetRange['end'].line + 1
    end

    local ok, lines, target_ft = pcall(function()
        local target_bufnr = vim.uri_to_bufnr(target_uri)
        vim.fn.bufload(target_bufnr)
        local ft = vim.bo[target_bufnr].filetype
        if ft == '' then
            ft = vim.filetype.match { buf = target_bufnr } or ''
        end
        return vim.api.nvim_buf_get_lines(target_bufnr, 0, -1, false), ft
    end)
    if not ok then
        return nil
    end

    local row = range.start.line + 1
    if type(lines[row]) ~= 'string' then
        return nil
    end

    -- For C/C++ declarations whose template header sits on the preceding line,
    -- include that header as part of the signature.
    local header_row = row
    if header_row > 1 and vim.trim(lines[header_row - 1] or ''):match '^template%s*<' then
        header_row = header_row - 1
    end

    local doc_lines = collect_doc_comments(lines, header_row)

    local signature_parts = {}
    for r = header_row, row do
        signature_parts[#signature_parts + 1] = vim.trim(lines[r])
    end
    local signature = table.concat(signature_parts, ' ')
    local open_parens = 0
    for char in signature:gmatch '[()]' do
        open_parens = open_parens + (char == '(' and 1 or -1)
    end
    local next_row = row + 1
    while open_parens > 0 and next_row <= #lines and next_row < row + MAX_SIGNATURE_LINES do
        local line = vim.trim(lines[next_row])
        signature = signature .. ' ' .. line
        next_row = next_row + 1
        for char in line:gmatch '[()]' do
            open_parens = open_parens + (char == '(' and 1 or -1)
        end
    end
    signature = clean_detail(signature)

    -- In Python, capture a concise opening docstring immediately below `def`/`class`.
    if target_ft == 'python' and next_row <= #lines then
        local first_body = vim.trim(lines[next_row] or '')
        local quote = first_body:sub(1, 3)
        if quote == '"""' or quote == "'''" then
            doc_lines[#doc_lines + 1] = clean_detail(first_body)
            local dr = next_row + 1
            if not first_body:sub(4):find(quote, 1, true) then
                while dr <= #lines and dr < next_row + 4 do
                    local dl = vim.trim(lines[dr] or '')
                    doc_lines[#doc_lines + 1] = clean_detail(dl)
                    dr = dr + 1
                    if dl:find(quote, 1, true) then
                        break
                    end
                end
            end
            next_row = dr
        end
    end

    -- The signature is never cut. Documentation lines are kept from the top of
    -- the comment while they fit next to it, and body lines fill what is left.
    local fragment = signature
    local doc_chars = 0
    for _, line in ipairs(doc_lines) do
        doc_chars = doc_chars + vim.fn.strchars(line) + 1
    end
    local kept_doc_chars = 0
    local signature_chars = vim.fn.strchars(signature)
    if signature_chars < MAX_DEFINITION_CHARS then
        local budget = MAX_DEFINITION_CHARS - signature_chars
        local kept = {}
        for _, line in ipairs(doc_lines) do
            local cost = vim.fn.strchars(line) + 1
            if cost > budget then
                break
            end
            table.insert(kept, line)
            kept_doc_chars = kept_doc_chars + cost
            budget = budget - cost
        end
        if #kept > 0 then
            fragment = table.concat(kept, '\n') .. '\n' .. signature
        end
    end

    local is_external_stub = target_uri:find('/node_modules/', 1, true) ~= nil
        or target_uri:match '%.d%.ts$' ~= nil
        or target_uri:find('/meta/', 1, true) ~= nil
        or target_uri:find('/typeshed', 1, true) ~= nil
    local effective_body_lines = is_external_stub and 0 or body_lines

    if effective_body_lines > 0 and vim.fn.strchars(fragment) < MAX_DEFINITION_CHARS then
        local definition_indent = #(lines[row]:match '^%s*')
        local body_row = next_row
        local max_body_row = (target_end_row and target_end_row > row) and math.min(#lines, target_end_row) or #lines
        local added = 0
        local is_indent_scoped = INDENT_SCOPED_FT[target_ft] == true
        local is_end_scoped = END_SCOPED_FT[target_ft] == true
        while body_row <= max_body_row and added < effective_body_lines do
            local line = lines[body_row]
            local trimmed = vim.trim(line)
            local indent = #(line:match '^%s*')
            if is_indent_scoped then
                if trimmed ~= '' and trimmed:sub(1, 1) ~= '#' and indent <= definition_indent then
                    break
                end
            elseif is_end_scoped then
                if (trimmed == 'end' or trimmed:match '^end[%s,%)%;]') and indent <= definition_indent then
                    break
                end
            else
                if (trimmed == '}' or trimmed == '};') and indent <= definition_indent then
                    break
                end
            end
            fragment = fragment .. '\n' .. line
            body_row = body_row + 1
            added = added + 1
            if vim.fn.strchars(fragment) >= MAX_DEFINITION_CHARS then
                break
            end
        end
        if added > 0 and vim.fn.strchars(fragment) > MAX_DEFINITION_CHARS then
            fragment = vim.fn.strcharpart(fragment, 0, MAX_DEFINITION_CHARS)
        end
    end
    return fragment, signature, doc_chars - kept_doc_chars
end

--- Append document symbols as lines of the form `kind name(signature)`. A symbol
--- whose children are all members is written on one line as
--- `kind name: member, member`, so a long struct or enum cannot crowd out the
--- other symbols.
---@param symbols table[]
---@param lines string[]
---@param names table<string, boolean>
local function add_symbols(symbols, lines, names)
    for _, symbol in ipairs(symbols) do
        if #lines >= MAX_SYMBOLS then
            return
        end
        local members = member_names(symbol)
        if type(symbol.name) == 'string' then
            local kind = string.lower(vim.lsp.protocol.SymbolKind[symbol.kind] or 'symbol')
            names[symbol.name] = true

            local detail = clean_detail(symbol.detail or '')
            if members then
                for _, member in ipairs(members) do
                    names[member] = true
                end
                table.insert(lines, ('%s %s: %s'):format(kind, symbol.name, table.concat(members, ', ')))
            elseif detail:sub(1, 2) == 'fn' then
                -- Rust servers describe a function as `fn(args) -> type`; the
                -- kind already says it is a function.
                table.insert(lines, ('%s %s%s'):format(kind, symbol.name, detail:sub(3)))
            elseif detail:sub(1, 1) == '(' then
                table.insert(lines, ('%s %s%s'):format(kind, symbol.name, detail))
            elseif detail ~= '' then
                table.insert(lines, ('%s %s(%s)'):format(kind, symbol.name, detail))
            else
                table.insert(lines, ('%s %s'):format(kind, symbol.name))
            end
        end
        if not members and type(symbol.children) == 'table' then
            add_symbols(symbol.children, lines, names)
        end
    end
end

--- Words that are followed by `(` but do not name a call.
local NOT_CALLS = {
    ['if'] = true,
    ['elif'] = true,
    ['while'] = true,
    ['for'] = true,
    ['switch'] = true,
    ['catch'] = true,
    ['except'] = true,
    ['with'] = true,
    ['return'] = true,
    ['match'] = true,
    ['when'] = true,
    ['unless'] = true,
    ['sizeof'] = true,
    ['alignof'] = true,
    ['decltype'] = true,
    ['typeof'] = true,
    ['elseif'] = true,
    ['function'] = true,
    ['assert'] = true,
    ['del'] = true,
    ['yield'] = true,
    ['await'] = true,
    ['throw'] = true,
    ['delete'] = true,
    ['new'] = true,
    ['static_cast'] = true,
    ['dynamic_cast'] = true,
    ['reinterpret_cast'] = true,
    ['const_cast'] = true,
    ['synchronized'] = true,
    ['lock'] = true,
}

--- Return the byte column of the `)` that closes the `(` at `open_col` on the
--- same line, or nil when the line ends first. Quoted text is skipped, so a
--- parenthesis inside a string does not count.
---@param line string
---@param open_col integer One-based byte column of the opening parenthesis.
---@return integer?
local function closing_paren(line, open_col)
    local depth = 0
    local col = open_col
    while col <= #line do
        local char = line:sub(col, col)
        if char == '"' or char == "'" or char == '`' then
            col = col + 1
            local escaped = false
            while col <= #line do
                local inner = line:sub(col, col)
                if escaped then
                    escaped = false
                elseif inner == '\\' then
                    escaped = true
                elseif inner == char then
                    break
                end
                col = col + 1
            end
        elseif char == '(' then
            depth = depth + 1
        elseif char == ')' then
            depth = depth - 1
            if depth == 0 then
                return col
            end
        end
        col = col + 1
    end
end

--- Return the name and byte column of the call whose argument list holds the
--- cursor, or of the call opened just before it while the closing parenthesis
--- has not been typed yet.
---@param line string
---@param col integer Zero-based byte column of the cursor.
---@return string? name
---@return integer? name_col One-based byte column where the name starts.
local function call_at(line, col)
    local cursor_col = col + 1
    local inside_name, inside_col, inside_open
    local init = 1
    while true do
        local _, _, name_col, name, open_col = line:find('()([%a_][%w_]*)%s*()%(', init)
        if not name then
            break
        end
        init = open_col + 1
        if not NOT_CALLS[name] and open_col < cursor_col then
            local close_col = closing_paren(line, open_col)
            if (not close_col or cursor_col <= close_col) and (not inside_open or open_col > inside_open) then
                inside_name, inside_col, inside_open = name, name_col, open_col
            end
        end
    end
    return inside_name, inside_col
end

--- Return the name, zero-based row, and one-based byte column of the call whose
--- argument list holds the cursor, scanning preceding lines for multiline calls.
---@param bufnr integer
---@param row integer Zero-based cursor line.
---@param col integer Zero-based cursor byte column.
---@param multiline boolean
---@return string? name
---@return integer? call_row Zero-based row of the call name.
---@return integer? name_col One-based byte column where the name starts.
local function find_call(bufnr, row, col, multiline)
    local cursor_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
    local name, name_col = call_at(cursor_line, col)
    if name then
        return name, row, name_col
    end
    if not multiline or row <= 0 then
        return nil
    end

    -- Track unmatched closing parens while walking backwards from the cursor.
    local depth = 0
    local start_row = math.max(0, row - 16)
    local lines = vim.api.nvim_buf_get_lines(bufnr, start_row, row + 1, false)
    for idx = #lines, 1, -1 do
        local line = lines[idx]
        local limit = idx == #lines and math.min(col, #line) or #line
        for i = limit, 1, -1 do
            local ch = line:sub(i, i)
            if ch == ')' then
                depth = depth + 1
            elseif ch == '(' then
                if depth == 0 then
                    local before = line:sub(1, i - 1)
                    local found_col, found_name = before:match '()([%a_][%w_]*)%s*$'
                    if found_name and not NOT_CALLS[found_name] then
                        return found_name, start_row + idx - 1, found_col
                    end
                    return nil
                end
                depth = depth - 1
            end
        end
    end
    return nil
end

--- Describe the editor state a snapshot depends on besides the buffer text and
--- the cursor position: diagnostics, attached language servers and settings.
---@param bufnr integer
---@param config bilayer.LspContextProvider
---@return string
local function state_revision(bufnr, config)
    local revision = {}
    for _, diagnostic in ipairs(vim.diagnostic.get(bufnr)) do
        revision[#revision + 1] = ('%d:%d:%s'):format(
            diagnostic.lnum or -1,
            diagnostic.severity or 0,
            diagnostic.message or ''
        )
    end
    for _, client in ipairs(vim.lsp.get_clients { bufnr = bufnr }) do
        revision[#revision + 1] = 'server:' .. client.id
    end
    revision[#revision + 1] = table.concat({
        tostring(config.symbols),
        tostring(config.hover),
        tostring(config.call_signature),
        tostring(config.definition_body_lines),
        tostring(config.async_workspace),
        tostring(config.max_diagnostics),
        tostring(config.skip_cursor_line_diagnostics),
        tostring(config.dedupe_visible),
        tostring(config.multiline_call),
        tostring(config.member_completion),
        tostring(config.format),
        tostring(config.max_chars),
        tostring(config.timeout_ms),
        tostring(config.recent_edits),
        tostring(config.recent_edits_max),
        tostring(config.recent_edits_chars),
        tostring(edits.revision()),
    }, ',')
    return table.concat(revision, ';')
end

--- Collect editor context from the syntax tree and the attached language servers.
---@param bufnr integer
---@param row integer Zero-based cursor line.
---@param col integer Zero-based cursor byte column.
---@param config bilayer.LspContextProvider
---@param deadline number Monotonic deadline in milliseconds.
---@param stats bilayer.context.lsp.Stats
---@param opts? { lines_before?: string, lines_after?: string }
---@return string?
local function collect_context(bufnr, row, col, config, deadline, stats, opts)
    local is_comment_format = config.format == 'comment'
    if not is_comment_format and config.max_chars < vim.fn.strchars '<editor_context>\n</editor_context>' then
        return nil
    end
    if config.max_chars <= 0 then
        return nil
    end

    ---@param target_bufnr integer
    ---@param method string
    ---@param params table
    ---@param req_opts? { encoded?: boolean }
    ---@return table?
    local function request(target_bufnr, method, params, req_opts)
        local remaining = math.floor(deadline - vim.uv.hrtime() / 1e6)
        if remaining <= 0 then
            stats.timed_out = true
            return nil
        end

        local is_mocked = is_buf_request_sync_mocked()

        local now = vim.uv.now()
        local clients = vim.lsp.get_clients { bufnr = target_bufnr }
        if #clients == 0 then
            if not is_mocked then
                return nil
            end
            local request_started = vim.uv.hrtime() / 1e6
            local ok, response = pcall(vim.lsp.buf_request_sync, target_bufnr, method, params, remaining)
            stats.request_ms[method] = (stats.request_ms[method] or 0) + (vim.uv.hrtime() / 1e6 - request_started)
            if vim.uv.hrtime() / 1e6 >= deadline then
                stats.timed_out = true
            end
            return ok and response or nil
        end

        local eligible = {}
        local all_have_request_sync = true
        for _, client in ipairs(clients) do
            if is_client_eligible(client, method, target_bufnr, now) then
                eligible[#eligible + 1] = client
                if type(client.request_sync) ~= 'function' then
                    all_have_request_sync = false
                end
            end
        end
        if #eligible == 0 then
            return nil
        end

        if not is_mocked and all_have_request_sync then
            local results = {}
            local encoded = req_opts and req_opts.encoded
            for _, client in ipairs(eligible) do
                local left = math.floor(deadline - vim.uv.hrtime() / 1e6)
                if left <= 0 then
                    stats.timed_out = true
                    break
                end
                local client_params = encoded and params
                    or encode_position(target_bufnr, params, client.offset_encoding)
                local request_started = vim.uv.hrtime() / 1e6
                local ok, res, err_reason =
                    pcall(client.request_sync, client, method, client_params, left, target_bufnr)
                stats.request_ms[method] = (stats.request_ms[method] or 0) + (vim.uv.hrtime() / 1e6 - request_started)

                local t_now = vim.uv.now()
                if not ok then
                    record_failure(client.id, method, 'transient', t_now)
                elseif type(res) ~= 'table' then
                    if err_reason == 'timeout' then
                        stats.timed_out = true
                    end
                    record_failure(client.id, method, 'transient', t_now)
                elseif res.err ~= nil or res.error ~= nil then
                    local err_obj = res.err or res.error
                    record_failure(client.id, method, classify_error(err_obj), t_now)
                else
                    record_success(client.id, method, t_now)
                    results[client.id] = res
                    if res.result ~= nil then
                        break
                    end
                end
            end
            if vim.uv.hrtime() / 1e6 >= deadline then
                stats.timed_out = true
            end
            return next(results) and results or nil
        end

        local request_started = vim.uv.hrtime() / 1e6
        local ok, response, err_reason = pcall(vim.lsp.buf_request_sync, target_bufnr, method, params, remaining)
        stats.request_ms[method] = (stats.request_ms[method] or 0) + (vim.uv.hrtime() / 1e6 - request_started)
        if vim.uv.hrtime() / 1e6 >= deadline or err_reason == 'timeout' then
            stats.timed_out = true
        end

        local t_now = vim.uv.now()
        if not ok or type(response) ~= 'table' then
            if err_reason ~= nil or not ok then
                for _, client in ipairs(eligible) do
                    record_failure(client.id, method, 'transient', t_now)
                end
            end
            return nil
        end

        local cleaned = {}
        for cid, item in pairs(response) do
            if type(item) == 'table' then
                local err_obj = item.err or item.error
                if err_obj ~= nil then
                    record_failure(cid, method, classify_error(err_obj), t_now)
                else
                    record_success(cid, method, t_now)
                    cleaned[cid] = item
                end
            end
        end
        return next(cleaned) and cleaned or nil
    end

    local uri = vim.uri_from_bufnr(bufnr)

    ---@type bilayer.context.lsp.Block[]
    local blocks = {}
    ---@type table<string, bilayer.context.lsp.Block>
    local named = {}

    ---@param block bilayer.context.lsp.Block
    ---@return string
    local function render_block(block)
        if #block.lines == 0 then
            return ''
        end
        local body = table.concat(block.lines, '\n')
        return block.header and block.header .. '\n' .. body or body
    end

    ---@param name string
    ---@param header string?
    ---@param lines string[]
    local function add_block(name, header, lines)
        local block = { header = header, lines = lines }
        blocks[#blocks + 1] = block
        named[name] = block
        stats.sources[name] = { chars = 0, dropped_chars = vim.fn.strchars(render_block(block)) }
    end

    local lines_before = opts and opts.lines_before or nil
    local visible_text = opts and ((opts.lines_before or '') .. '\n' .. (opts.lines_after or '')) or nil

    local parser = vim.treesitter.get_parser(bufnr, nil, { error = false })
    if parser then
        local trees = parser:parse()
        local root = trees and trees[1] and trees[1]:root()
        local node = root and root:descendant_for_range(row, col, row, col)
        while node do
            local node_type = node:type()
            if
                node:parent() ~= nil
                and (
                    ENCLOSING_NODE_TYPES[node_type]
                    or (
                        (node_type:match 'function' or node_type:match 'method' or node_type:match 'class')
                        and not node_type:match 'call'
                    )
                )
            then
                local start_row = node:range()
                local first_line = vim.trim(vim.api.nvim_buf_get_lines(bufnr, start_row, start_row + 1, false)[1] or '')
                local already_visible = config.dedupe_visible
                    and lines_before
                    and first_line ~= ''
                    and lines_before:find(first_line, 1, true) ~= nil
                if not already_visible then
                    add_block('enclosing', nil, { 'enclosing: ' .. first_line })
                end
                break
            end
            node = node:parent()
        end
    end

    ---@type table<string, boolean>
    local symbol_names = {}
    local symbol_lines = {}
    if config.symbols then
        local symbols = first_result(request(bufnr, 'textDocument/documentSymbol', {
            textDocument = { uri = uri },
        }))
        if type(symbols) == 'table' then
            add_symbols(symbols, symbol_lines, symbol_names)
        end
    end
    if #symbol_lines > 0 then
        add_block('symbols', 'symbols:', symbol_lines)
    end

    local function any_client_supports(method)
        local now = vim.uv.now()
        for _, client in ipairs(vim.lsp.get_clients { bufnr = bufnr }) do
            if is_client_eligible(client, method, bufnr, now) then
                return true
            end
        end
        return false
    end

    if config.call_signature then
        local called_name, call_row, name_col = find_call(bufnr, row, col, config.multiline_call ~= false)
        if called_name and call_row and name_col then
            ---@type string|nil, string|nil, integer|nil
            local signature, signature_line, dropped_doc_chars
            -- The cursor sits in the argument list, so ask about the called
            -- name itself. The definition site carries the doc comment and
            -- the full parameter list; signatureHelp and hover are fallbacks
            -- for overloads, builtins, C extensions, and system headers.
            local position = { line = call_row, character = name_col - 1 }
            signature, signature_line, dropped_doc_chars = definition_text(
                first_result(request(bufnr, 'textDocument/definition', {
                    textDocument = { uri = uri },
                    position = position,
                })),
                config.definition_body_lines
            )
            if not signature and any_client_supports 'textDocument/signatureHelp' then
                signature = signature_help_text(first_result(request(bufnr, 'textDocument/signatureHelp', {
                    textDocument = { uri = uri },
                    position = { line = row, character = col },
                })))
            end
            if not signature then
                signature = hover_text(first_result(request(bufnr, 'textDocument/hover', {
                    textDocument = { uri = uri },
                    position = position,
                })))
            end

            if not signature and config.async_workspace and not symbol_names[called_name] then
                local symbols = first_result(request(bufnr, 'workspace/symbol', {
                    query = called_name,
                }))
                local match
                for _, symbol in ipairs(type(symbols) == 'table' and symbols or {}) do
                    if symbol.name == called_name then
                        match = symbol
                        break
                    end
                end
                if
                    match
                    and match.location
                    and match.location.range
                    and type(match.location.uri) == 'string'
                    and match.location.uri:sub(1, 7) == 'file://'
                then
                    local location = match.location
                    local ok_load, target_bufnr = pcall(function()
                        local tb = vim.uri_to_bufnr(location.uri)
                        vim.fn.bufload(tb)
                        return tb
                    end)
                    if ok_load and target_bufnr then
                        signature = hover_text(first_result(request(target_bufnr, 'textDocument/hover', {
                            textDocument = { uri = location.uri },
                            position = {
                                line = location.range.start.line,
                                character = location.range.start.character,
                            },
                        }, { encoded = true })))
                    end
                end
            end

            local sig_check = signature_line or signature
            local sig_visible = config.dedupe_visible
                and visible_text
                and sig_check
                and visible_text:find(sig_check, 1, true) ~= nil
            if signature and not sig_visible then
                add_block('call_signature', nil, { 'call_signature: ' .. signature })
                stats.sources.call_signature.dropped_chars = stats.sources.call_signature.dropped_chars
                    + (dropped_doc_chars or 0)
                if signature_line and signature_line ~= signature then
                    named.call_signature.fallback = 'call_signature: ' .. signature_line
                end
            end
        end
    end

    local cursor_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
    local before = cursor_line:sub(1, col)
    local recv_col, recv_name, typed_prefix = before:match '()([%a_][%w_]*)%s*%->%s*([%w_]*)$'
    if not recv_col then
        recv_col, recv_name, typed_prefix = before:match '()([%a_][%w_]*)%s*::%s*([%w_]*)$'
    end
    if not recv_col then
        recv_col, recv_name, typed_prefix = before:match '()([%a_][%w_]*)%s*%.%s*([%w_]*)$'
    end
    if not recv_col then
        recv_col, recv_name, typed_prefix = before:match '()([%a_][%w_]*)%s*:%s*([%w_]*)$'
    end
    local expr_member_prefix
    if not recv_col then
        expr_member_prefix = before:match '[%)%]]%s*%->%s*([%w_]*)$'
            or before:match '[%)%]]%s*%.%s*([%w_]*)$'
            or before:match '[%)%]]%s*:%s*([%w_]*)$'
    end

    if config.hover then
        local hover_col = col
        local should_hover = true
        local is_receiver_access = false
        if config.dedupe_visible then
            if recv_col then
                hover_col = recv_col - 1
                is_receiver_access = true
            elseif col == 0 then
                should_hover = false
            else
                local ch_here = cursor_line:sub(col + 1, col + 1)
                local ch_prev = col > 0 and cursor_line:sub(col, col) or ''
                should_hover = ch_here:match '[%w_]' ~= nil or ch_prev:match '[%w_]' ~= nil
            end
        end
        if should_hover then
            local text
            if is_receiver_access and any_client_supports 'textDocument/typeDefinition' then
                text = definition_text(
                    first_result(request(bufnr, 'textDocument/typeDefinition', {
                        textDocument = { uri = uri },
                        position = { line = row, character = hover_col },
                    })),
                    config.definition_body_lines
                )
            end
            if not text then
                text = hover_text(first_result(request(bufnr, 'textDocument/hover', {
                    textDocument = { uri = uri },
                    position = { line = row, character = hover_col },
                })))
            end
            if text and not (config.dedupe_visible and visible_text and visible_text:find(text, 1, true)) then
                add_block('hover', nil, { 'hover: ' .. text })
            end
        end
    end

    if
        config.member_completion ~= false
        and (recv_col ~= nil or expr_member_prefix ~= nil)
        and any_client_supports 'textDocument/completion'
    then
        local detailed, labels_only = completion_members_text(
            first_result(request(bufnr, 'textDocument/completion', {
                textDocument = { uri = uri },
                position = { line = row, character = col },
            })),
            typed_prefix or expr_member_prefix or ''
        )
        if detailed then
            local label = recv_name and ('members of ' .. recv_name .. ': ') or 'members: '
            add_block('members', nil, { label .. detailed })
            if labels_only and labels_only ~= detailed then
                named.members.fallback = label .. labels_only
            end
        end
    end

    if config.recent_edits then
        edits.attach(bufnr)
        local cursor_line = row + 1
        local buffer_path = vim.api.nvim_buf_get_name(bufnr)
        if buffer_path ~= '' then
            buffer_path = vim.fs.normalize(vim.fn.fnamemodify(buffer_path, ':p'))
        end
        local edit_lines = {}
        for _, record in ipairs(edits.recent()) do
            local shown_here = record.path == buffer_path
                and record.first_line <= cursor_line
                and cursor_line <= record.last_line
            if not shown_here then
                local segments = vim.split(record.path, '/', { plain = true, trimempty = true })
                local name = segments[#segments] or record.path
                if #segments > 1 then
                    name = segments[#segments - 1] .. '/' .. name
                end
                edit_lines[#edit_lines + 1] = ('%s:%d: %s'):format(
                    name,
                    record.first_line,
                    (record.text:gsub('\n', ' '))
                )
            end
        end
        if #edit_lines > 0 then
            add_block('recent_edits', 'recent_edits:', edit_lines)
        end
    end

    local diagnostic_lines = {}
    if config.max_diagnostics > 0 then
        for _, diagnostic in ipairs(vim.diagnostic.get(bufnr)) do
            local on_cursor_line = config.skip_cursor_line_diagnostics and diagnostic.lnum == row
            if
                not on_cursor_line
                and (
                    diagnostic.severity == vim.diagnostic.severity.ERROR
                    or diagnostic.severity == vim.diagnostic.severity.WARN
                )
            then
                local message = vim.trim((diagnostic.message or ''):match '^[^\n]*' or '')
                message = vim.fn.strcharpart(message, 0, MAX_DIAGNOSTIC_CHARS)
                table.insert(diagnostic_lines, ('line %d: %s'):format(diagnostic.lnum + 1, message))
                if #diagnostic_lines >= config.max_diagnostics then
                    break
                end
            end
        end
    end
    if #diagnostic_lines > 0 then
        add_block('diagnostics', 'diagnostics:', diagnostic_lines)
    end

    if #blocks == 0 or (config.dedupe_visible and #blocks == 1 and named.enclosing) then
        return nil
    end

    local cmt_prefix, cmt_suffix = '// ', ''
    if is_comment_format then
        local cs = vim.bo[bufnr].commentstring
        if type(cs) == 'string' and cs ~= '' and cs:find('%%s', 1, false) then
            local p, s = cs:match '^(.-)%%s(.*)$'
            if p then
                cmt_prefix = p:match '%s$' and p or (p ~= '' and (p .. ' ') or '')
                cmt_suffix = s or ''
            end
        end
    end

    local function render()
        if is_comment_format then
            local out = {}
            for _, block in ipairs(blocks) do
                local body = render_block(block)
                if body ~= '' then
                    for line in (body .. '\n'):gmatch '(.-)\n' do
                        out[#out + 1] = cmt_prefix .. line .. cmt_suffix
                    end
                end
            end
            return table.concat(out, '\n')
        end
        local lines = { '<editor_context>' }
        for _, block in ipairs(blocks) do
            local body = render_block(block)
            if body ~= '' then
                lines[#lines + 1] = body
            end
        end
        lines[#lines + 1] = '</editor_context>'
        return table.concat(lines, '\n')
    end

    -- Drop whole lines while the text is too long, the least useful block
    -- first. Member completions and diagnostics go last.
    local text = render()
    for _, name in ipairs { 'symbols', 'call_signature', 'recent_edits', 'hover', 'enclosing', 'members', 'diagnostics' } do
        local block = named[name]
        while block and #block.lines > 0 and vim.fn.strchars(text) > config.max_chars do
            if block.fallback then
                block.lines = { block.fallback }
                block.fallback = nil
            else
                table.remove(block.lines)
            end
            text = render()
        end
    end

    if is_comment_format and text == '' then
        return nil
    end

    for name, block in pairs(named) do
        local source = stats.sources[name]
        source.chars = vim.fn.strchars(render_block(block))
        source.dropped_chars = source.dropped_chars - source.chars
    end
    return text
end

--- Collect a short description of the editor state around the cursor.
---@param bufnr integer Buffer to read, 0 for the current buffer.
---@param opts? { lines_before?: string, lines_after?: string }
---@return string? Collected text, or nil when collection fails or finds nothing.
---@return bilayer.context.lsp.Stats stats
function M.collect(bufnr, opts)
    local started = vim.uv.hrtime() / 1e6
    ---@type bilayer.context.lsp.Stats
    local stats = { elapsed_ms = 0, request_ms = {}, cache_hit = false, timed_out = false, sources = {} }
    local ok, text = pcall(function()
        if bufnr == 0 then
            bufnr = vim.api.nvim_get_current_buf()
        end

        local config = require('bilayer').config.context_providers.lsp
        local winid = vim.fn.bufwinid(bufnr)
        local cursor = winid ~= -1 and vim.api.nvim_win_get_cursor(winid) or { 1, 0 }
        local key = ('%d:%d:%d:%d'):format(bufnr, vim.api.nvim_buf_get_changedtick(bufnr), cursor[1], cursor[2])
            .. '|'
            .. state_revision(bufnr, config)

        local now = vim.uv.now()
        local snapshot = cache[bufnr]
        if snapshot and snapshot.key == key and now - snapshot.time <= CACHE_TTL_MS then
            stats.cache_hit = true
            stats.sources = vim.deepcopy(snapshot.sources)
            return snapshot.text
        end

        local deadline = started + math.max(config.timeout_ms, 0)
        local collected = collect_context(bufnr, cursor[1] - 1, cursor[2], config, deadline, stats, opts)
        if not collected then
            cache[bufnr] = nil
            return nil
        end

        if not snapshot then
            table.insert(cache_order, bufnr)
            while #cache_order > MAX_CACHE_ENTRIES do
                cache[table.remove(cache_order, 1)] = nil
            end
        end
        cache[bufnr] = { key = key, text = collected, time = now, sources = vim.deepcopy(stats.sources) }
        return collected
    end)
    stats.elapsed_ms = (vim.uv.hrtime() / 1e6) - started
    if not ok then
        return nil, stats
    end
    return text, stats
end

return M
