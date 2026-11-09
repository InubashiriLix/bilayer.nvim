local M = {}

local MAX_CACHE_ENTRIES = 200
local MAX_SYMBOLS = 20
local MAX_MEMBERS = 8
local MAX_HOVER_CHARS = 200
local MAX_DIAGNOSTIC_CHARS = 160
local MAX_SIGNATURE_LINES = 10

--- How long a snapshot stays reusable for the same editor state, in
--- milliseconds.
local CACHE_TTL_MS = 1000

---@class bilayer.context.lsp.Snapshot
---@field key string
---@field text string
---@field time integer

---@class bilayer.context.lsp.Signature
---@field text string
---@field time integer

---@class bilayer.context.lsp.Block
---@field header string?
---@field lines string[]

--- One snapshot per buffer.
---@type table<integer, bilayer.context.lsp.Snapshot>
local cache = {}
---@type integer[]
local cache_order = {}

--- Signatures by buffer uri, called name and cursor line.
---@type table<string, bilayer.context.lsp.Signature>
local signature_cache = {}
---@type string[]
local signature_order = {}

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

--- Return the signature line of a hover result, truncated to MAX_HOVER_CHARS.
--- Rust servers answer with Markdown: a leading blank line, a code fence and a
--- container line come before the signature, so skip them and prefer the line
--- that holds a function signature.
---@param result any
---@return string?
local function hover_text(result)
    local contents = result and result.contents
    if type(contents) == 'table' then
        contents = contents.value or contents[1]
        if type(contents) == 'table' then
            contents = contents.value
        end
    end
    if type(contents) ~= 'string' then
        return nil
    end

    local first_line, signature
    for line in contents:gmatch '[^\n]*' do
        line = vim.trim(line)
        if line ~= '' and line:sub(1, 3) ~= '```' then
            first_line = first_line or line
            if not signature and (line:find('fn ', 1, true) or line:find('fn(', 1, true)) then
                signature = line
            end
        end
    end

    local chosen = signature or first_line
    if not chosen then
        return nil
    end
    return vim.fn.strcharpart(chosen, 0, MAX_HOVER_CHARS)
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

--- Return the definition-site text of a definition result: the `///` comment
--- lines above the definition and its signature, one line each. The signature
--- follows the parameter list across lines when it is split.
---@param result any
---@return string?
local function definition_text(result)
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

    local ok, lines = pcall(function()
        local target_bufnr = vim.uri_to_bufnr(target_uri)
        vim.fn.bufload(target_bufnr)
        return vim.api.nvim_buf_get_lines(target_bufnr, 0, -1, false)
    end)
    if not ok then
        return nil
    end

    local row = range.start.line + 1
    if type(lines[row]) ~= 'string' then
        return nil
    end

    local quoted = {}
    local doc_row = row - 1
    while doc_row >= 1 do
        local line = vim.trim(lines[doc_row] or '')
        if line:sub(1, 3) ~= '///' then
            break
        end
        table.insert(quoted, 1, clean_detail(line))
        doc_row = doc_row - 1
    end

    local signature = vim.trim(lines[row])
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
    table.insert(quoted, clean_detail(signature))
    return table.concat(quoted, '\n')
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
    ['while'] = true,
    ['for'] = true,
    ['switch'] = true,
    ['catch'] = true,
    ['return'] = true,
    ['match'] = true,
    ['when'] = true,
    ['unless'] = true,
    ['sizeof'] = true,
    ['typeof'] = true,
    ['elseif'] = true,
    ['function'] = true,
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
    local nearest_name, nearest_col, nearest_open
    local init = 1
    while true do
        local _, _, name_col, name, open_col = line:find('()([%a_][%w_]*)%s*()%(', init)
        if not name then
            break
        end
        init = open_col + 1
        if not NOT_CALLS[name] and open_col < cursor_col then
            local close_col = closing_paren(line, open_col)
            if close_col and cursor_col <= close_col and (not inside_open or open_col > inside_open) then
                inside_name, inside_col, inside_open = name, name_col, open_col
            end
            if not nearest_open or open_col > nearest_open then
                nearest_name, nearest_col, nearest_open = name, name_col, open_col
            end
        end
    end
    if inside_name then
        return inside_name, inside_col
    end
    return nearest_name, nearest_col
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
        tostring(config.async_workspace),
        tostring(config.max_diagnostics),
        tostring(config.max_chars),
        tostring(config.timeout_ms),
    }, ',')
    return table.concat(revision, ';')
end

--- Collect editor context from the syntax tree and the attached language servers.
---@param bufnr integer
---@param row integer Zero-based cursor line.
---@param col integer Zero-based cursor byte column.
---@param config bilayer.LspContextProvider
---@return string?
local function collect_context(bufnr, row, col, config)
    local uri = vim.uri_from_bufnr(bufnr)

    ---@type bilayer.context.lsp.Block[]
    local blocks = {}
    ---@type table<string, bilayer.context.lsp.Block>
    local named = {}

    ---@param name string
    ---@param header string?
    ---@param lines string[]
    local function add_block(name, header, lines)
        local block = { header = header, lines = lines }
        blocks[#blocks + 1] = block
        named[name] = block
    end

    local parser = vim.treesitter.get_parser(bufnr, nil, { error = false })
    if parser then
        local trees = parser:parse()
        local root = trees and trees[1] and trees[1]:root()
        local node = root and root:descendant_for_range(row, col, row, col)
        while node do
            local node_type = node:type()
            if
                (node_type:match 'function' and not node_type:match 'call')
                or node_type:match 'method'
                or node_type:match 'class'
            then
                local start_row = node:range()
                local first_line = vim.api.nvim_buf_get_lines(bufnr, start_row, start_row + 1, false)[1] or ''
                add_block('enclosing', nil, { 'enclosing: ' .. vim.trim(first_line) })
                break
            end
            node = node:parent()
        end
    end

    ---@type table<string, boolean>
    local symbol_names = {}
    local symbol_lines = {}
    if config.symbols then
        local symbols = first_result(vim.lsp.buf_request_sync(bufnr, 'textDocument/documentSymbol', {
            textDocument = { uri = uri },
        }, config.timeout_ms))
        if type(symbols) == 'table' then
            add_symbols(symbols, symbol_lines, symbol_names)
        end
    end
    if #symbol_lines > 0 then
        add_block('symbols', 'symbols:', symbol_lines)
    end

    if config.hover then
        local text = hover_text(first_result(vim.lsp.buf_request_sync(bufnr, 'textDocument/hover', {
            textDocument = { uri = uri },
            position = { line = row, character = col },
        }, config.timeout_ms)))
        if text then
            add_block('hover', nil, { 'hover: ' .. text })
        end
    end

    if config.call_signature then
        local cursor_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
        local called_name, name_col = call_at(cursor_line, col)
        if called_name then
            local key = ('%d|%s|%d'):format(bufnr, called_name, row)
            local cached = signature_cache[key]
            local now = vim.uv.now()
            ---@type string|nil
            local signature
            if cached and now - cached.time <= CACHE_TTL_MS then
                signature = cached.text
            else
                -- The cursor sits in the argument list, so ask about the called
                -- name itself. The definition site carries the doc comment and
                -- the full parameter list; the hover text is the fallback when
                -- it cannot be read.
                local position = { line = row, character = name_col - 1 }
                signature = definition_text(first_result(vim.lsp.buf_request_sync(bufnr, 'textDocument/definition', {
                    textDocument = { uri = uri },
                    position = position,
                }, config.timeout_ms)))
                if not signature then
                    signature = hover_text(first_result(vim.lsp.buf_request_sync(bufnr, 'textDocument/hover', {
                        textDocument = { uri = uri },
                        position = position,
                    }, config.timeout_ms)))
                end

                if not signature and config.async_workspace and not symbol_names[called_name] then
                    local symbols = first_result(vim.lsp.buf_request_sync(bufnr, 'workspace/symbol', {
                        query = called_name,
                    }, config.timeout_ms))
                    local match
                    for _, symbol in ipairs(type(symbols) == 'table' and symbols or {}) do
                        if symbol.name == called_name then
                            match = symbol
                            break
                        end
                    end
                    if match and match.location and match.location.range then
                        local location = match.location
                        local target_bufnr = vim.uri_to_bufnr(location.uri)
                        vim.fn.bufload(target_bufnr)
                        signature =
                            hover_text(first_result(vim.lsp.buf_request_sync(target_bufnr, 'textDocument/hover', {
                                textDocument = { uri = location.uri },
                                position = {
                                    line = location.range.start.line,
                                    character = location.range.start.character,
                                },
                            }, config.timeout_ms)))
                    end
                end

                -- Only successful lookups are cached: a name that has no
                -- definition yet may gain one as soon as the files around it
                -- change.
                if signature then
                    if not cached then
                        table.insert(signature_order, key)
                        while #signature_order > MAX_CACHE_ENTRIES do
                            signature_cache[table.remove(signature_order, 1)] = nil
                        end
                    end
                    signature_cache[key] = { text = signature, time = now }
                end
            end
            if signature then
                add_block('call_signature', nil, { 'call_signature: ' .. signature })
            end
        end
    end

    local diagnostic_lines = {}
    if config.max_diagnostics > 0 then
        for _, diagnostic in ipairs(vim.diagnostic.get(bufnr)) do
            if
                diagnostic.severity == vim.diagnostic.severity.ERROR
                or diagnostic.severity == vim.diagnostic.severity.WARN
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

    if #blocks == 0 then
        return nil
    end

    local function render()
        local lines = { '<editor_context>' }
        for _, block in ipairs(blocks) do
            if block.header and #block.lines > 0 then
                lines[#lines + 1] = block.header
            end
            vim.list_extend(lines, block.lines)
        end
        lines[#lines + 1] = '</editor_context>'
        return table.concat(lines, '\n')
    end

    -- Drop whole lines while the text is too long, the least useful block
    -- first. Diagnostics go last: they are what the edit has to satisfy.
    local text = render()
    for _, name in ipairs { 'symbols', 'call_signature', 'hover', 'enclosing', 'diagnostics' } do
        local block = named[name]
        while block and #block.lines > 0 and vim.fn.strchars(text) > config.max_chars do
            table.remove(block.lines)
            text = render()
        end
    end

    if vim.fn.strchars(text) > config.max_chars then
        local closing = '\n</editor_context>'
        local budget = math.max(config.max_chars - vim.fn.strchars(closing), 0)
        local truncated = vim.fn.strcharpart(text, 0, budget)
        text = (truncated:match '^(.*)\n[^\n]*$' or truncated) .. closing
    end
    return text
end

--- Collect a short description of the editor state around the cursor.
---@param bufnr integer Buffer to read, 0 for the current buffer.
---@return string? Collected text, or nil when collection fails or finds nothing.
function M.collect(bufnr)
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
            return snapshot.text
        end

        local collected = collect_context(bufnr, cursor[1] - 1, cursor[2], config)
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
        cache[bufnr] = { key = key, text = collected, time = now }
        return collected
    end)
    if not ok then
        return nil
    end
    return text
end

return M
