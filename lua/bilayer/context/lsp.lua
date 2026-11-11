local M = {}

local edits = require 'bilayer.context.edits'

local MAX_CACHE_ENTRIES = 200
local MAX_SYMBOLS = 20
local MAX_MEMBERS = 8
local MAX_HOVER_CHARS = 200
local MAX_DIAGNOSTIC_CHARS = 160
local MAX_SIGNATURE_LINES = 10
local MAX_DEFINITION_CHARS = 400

--- Syntax-tree node types whose first line describes the region the cursor is
--- in. Rust has no `class`, so its types are listed by their own names.
local ENCLOSING_NODE_TYPES = {
    class_declaration = true,
    class_definition = true,
    enum_item = true,
    function_declaration = true,
    function_definition = true,
    function_item = true,
    impl_item = true,
    method_declaration = true,
    method_definition = true,
    struct_item = true,
    trait_item = true,
    union_item = true,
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
--- lines above the definition, its signature, and body lines below it, one
--- line each. The signature follows the parameter list across lines when it is
--- split. The whole text stops at 400 characters.
---@param result any
---@param body_lines integer Maximum body lines below the signature; 0 keeps only the signature.
---@return string? text
---@return string? signature
---@return integer dropped_doc_chars Documentation lines left out of the fragment.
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

    local doc_lines = {}
    local doc_row = row - 1
    while doc_row >= 1 do
        local line = vim.trim(lines[doc_row] or '')
        if line:sub(1, 3) ~= '///' then
            break
        end
        table.insert(doc_lines, 1, clean_detail(line))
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
    signature = clean_detail(signature)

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

    if body_lines > 0 and vim.fn.strchars(fragment) < MAX_DEFINITION_CHARS then
        local definition_indent = #(lines[row]:match '^%s*')
        local body_row = next_row
        local added = 0
        while body_row <= #lines and added < body_lines do
            local line = lines[body_row]
            if vim.trim(line) == '}' and #(line:match '^%s*') <= definition_indent then
                break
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
---@return string?
local function collect_context(bufnr, row, col, config, deadline, stats)
    if config.max_chars < vim.fn.strchars '<editor_context>\n</editor_context>' then
        return nil
    end

    ---@param target_bufnr integer
    ---@param method string
    ---@param params table
    ---@return table?
    local function request(target_bufnr, method, params)
        local remaining = math.floor(deadline - vim.uv.hrtime() / 1e6)
        if remaining <= 0 then
            stats.timed_out = true
            return nil
        end
        local request_started = vim.uv.hrtime() / 1e6
        local response = vim.lsp.buf_request_sync(target_bufnr, method, params, remaining)
        stats.request_ms[method] = (stats.request_ms[method] or 0) + (vim.uv.hrtime() / 1e6 - request_started)
        if vim.uv.hrtime() / 1e6 >= deadline then
            stats.timed_out = true
        end
        return response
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

    local parser = vim.treesitter.get_parser(bufnr, nil, { error = false })
    if parser then
        local trees = parser:parse()
        local root = trees and trees[1] and trees[1]:root()
        local node = root and root:descendant_for_range(row, col, row, col)
        while node do
            local node_type = node:type()
            if
                ENCLOSING_NODE_TYPES[node_type]
                or (
                    (node_type:match 'function' or node_type:match 'method' or node_type:match 'class')
                    and not node_type:match 'call'
                )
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

    if config.call_signature then
        local cursor_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
        local called_name, name_col = call_at(cursor_line, col)
        if called_name then
            ---@type string|nil, string|nil, integer|nil
            local signature, signature_line, dropped_doc_chars
            -- The cursor sits in the argument list, so ask about the called
            -- name itself. The definition site carries the doc comment and
            -- the full parameter list; the hover text is the fallback when
            -- it cannot be read.
            local position = { line = row, character = name_col - 1 }
            signature, signature_line, dropped_doc_chars = definition_text(
                first_result(request(bufnr, 'textDocument/definition', {
                    textDocument = { uri = uri },
                    position = position,
                })),
                config.definition_body_lines
            )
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
                if match and match.location and match.location.range then
                    local location = match.location
                    local target_bufnr = vim.uri_to_bufnr(location.uri)
                    vim.fn.bufload(target_bufnr)
                    signature = hover_text(first_result(request(target_bufnr, 'textDocument/hover', {
                        textDocument = { uri = location.uri },
                        position = {
                            line = location.range.start.line,
                            character = location.range.start.character,
                        },
                    })))
                end
            end

            if signature then
                add_block('call_signature', nil, { 'call_signature: ' .. signature })
                stats.sources.call_signature.dropped_chars = stats.sources.call_signature.dropped_chars
                    + (dropped_doc_chars or 0)
                if signature_line and signature_line ~= signature then
                    named.call_signature.fallback = 'call_signature: ' .. signature_line
                end
            end
        end
    end

    if config.hover then
        local text = hover_text(first_result(request(bufnr, 'textDocument/hover', {
            textDocument = { uri = uri },
            position = { line = row, character = col },
        })))
        if text then
            add_block('hover', nil, { 'hover: ' .. text })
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
            local body = render_block(block)
            if body ~= '' then
                lines[#lines + 1] = body
            end
        end
        lines[#lines + 1] = '</editor_context>'
        return table.concat(lines, '\n')
    end

    -- Drop whole lines while the text is too long, the least useful block
    -- first. Diagnostics go last: they are what the edit has to satisfy.
    local text = render()
    for _, name in ipairs { 'symbols', 'call_signature', 'recent_edits', 'hover', 'enclosing', 'diagnostics' } do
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

    for name, block in pairs(named) do
        local source = stats.sources[name]
        source.chars = vim.fn.strchars(render_block(block))
        source.dropped_chars = source.dropped_chars - source.chars
    end
    return text
end

--- Collect a short description of the editor state around the cursor.
---@param bufnr integer Buffer to read, 0 for the current buffer.
---@return string? Collected text, or nil when collection fails or finds nothing.
---@return bilayer.context.lsp.Stats stats
function M.collect(bufnr)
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
        local collected = collect_context(bufnr, cursor[1] - 1, cursor[2], config, deadline, stats)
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
