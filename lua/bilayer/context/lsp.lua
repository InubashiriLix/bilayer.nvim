local M = {}

local MAX_CACHE_ENTRIES = 200
local MAX_SYMBOLS = 20
local MAX_MEMBERS = 8
local MAX_HOVER_CHARS = 200
local MAX_DIAGNOSTIC_CHARS = 160
local MAX_SIGNATURE_LINES = 10

---@type table<string, string>
local cache = {}
---@type string[]
local cache_order = {}
---@type table<string, string|false>
local workspace_cache = {}
---@type string[]
local workspace_order = {}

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

--- Collect editor context from the syntax tree and the attached language servers.
---@param bufnr integer
---@param row integer Zero-based cursor line.
---@param col integer Zero-based cursor byte column.
---@param config bilayer.LspContextProvider
---@return string?
local function collect_context(bufnr, row, col, config)
    local uri = vim.uri_from_bufnr(bufnr)

    local parts = { '<editor_context>' }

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
                table.insert(parts, 'enclosing: ' .. vim.trim(first_line))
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
        table.insert(parts, 'symbols:')
        vim.list_extend(parts, symbol_lines)
    end

    if config.hover then
        local text = hover_text(first_result(vim.lsp.buf_request_sync(bufnr, 'textDocument/hover', {
            textDocument = { uri = uri },
            position = { line = row, character = col },
        }, config.timeout_ms)))
        if text then
            table.insert(parts, 'hover: ' .. text)
        end
    end

    if config.call_signature then
        local cursor_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
        local name_start, called_name = cursor_line:match '()([%a_][%w_]*)%s*%('
        if called_name then
            ---@type string|false|nil
            local signature = workspace_cache[called_name]
            if signature == nil then
                signature = false
                -- The cursor sits in the argument list, so ask about the called
                -- name itself. The definition site carries the doc comment and
                -- the full parameter list; the hover text is the fallback when
                -- it cannot be read.
                local position = { line = row, character = name_start - 1 }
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
                signature = signature or false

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
                        signature = hover_text(
                            first_result(vim.lsp.buf_request_sync(target_bufnr, 'textDocument/hover', {
                                textDocument = { uri = location.uri },
                                position = {
                                    line = location.range.start.line,
                                    character = location.range.start.character,
                                },
                            }, config.timeout_ms))
                        ) or false
                    end
                end

                workspace_cache[called_name] = signature
                table.insert(workspace_order, called_name)
                if #workspace_order > MAX_CACHE_ENTRIES then
                    workspace_cache[table.remove(workspace_order, 1)] = nil
                end
            end
            if signature then
                table.insert(parts, 'call_signature: ' .. signature)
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
        table.insert(parts, 'diagnostics:')
        vim.list_extend(parts, diagnostic_lines)
    end

    if #parts == 1 then
        return nil
    end

    table.insert(parts, '</editor_context>')
    local text = table.concat(parts, '\n')
    if vim.fn.strchars(text) > config.max_chars then
        local closing = '\n</editor_context>'
        local budget = math.max(config.max_chars - vim.fn.strchars(closing), 0)
        local truncated = vim.fn.strcharpart(text, 0, budget)
        -- Drop the partial last line so the text never ends in half a symbol.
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

        local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
        local winid = vim.fn.bufwinid(bufnr)
        local cursor = winid ~= -1 and vim.api.nvim_win_get_cursor(winid) or { 1, 0 }
        local cache_key = bufnr .. ':' .. changedtick .. ':' .. cursor[1] .. ':' .. cursor[2]
        if cache[cache_key] then
            return cache[cache_key]
        end

        local config = require('bilayer').config.context_providers.lsp
        local collected = collect_context(bufnr, cursor[1] - 1, cursor[2], config)
        if not collected then
            return nil
        end

        cache[cache_key] = collected
        table.insert(cache_order, cache_key)
        if #cache_order > MAX_CACHE_ENTRIES then
            cache[table.remove(cache_order, 1)] = nil
        end
        return collected
    end)
    if not ok then
        return nil
    end
    return text
end

return M
