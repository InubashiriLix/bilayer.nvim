local M = {}

local MAX_CACHE_ENTRIES = 200
local MAX_SYMBOLS = 20
local MAX_HOVER_CHARS = 200
local MAX_DIAGNOSTIC_CHARS = 160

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

--- Return the first line of a hover result, truncated to MAX_HOVER_CHARS.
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

    local first_line = vim.trim(contents:match '^[^\n]*' or '')
    if first_line == '' then
        return nil
    end
    return vim.fn.strcharpart(first_line, 0, MAX_HOVER_CHARS)
end

--- Append document symbols and their children as `kind name(signature)` lines.
---@param symbols table[]
---@param lines string[]
---@param names table<string, boolean>
local function add_symbols(symbols, lines, names)
    for _, symbol in ipairs(symbols) do
        if #lines >= MAX_SYMBOLS then
            return
        end
        if type(symbol.name) == 'string' then
            local kind = vim.lsp.protocol.SymbolKind[symbol.kind] or 'symbol'
            table.insert(lines, ('%s %s(%s)'):format(string.lower(kind), symbol.name, symbol.detail or ''))
            names[symbol.name] = true
        end
        if type(symbol.children) == 'table' then
            add_symbols(symbol.children, lines, names)
        end
    end
end

--- Collect editor context from the syntax tree and the attached language servers.
---@param bufnr integer
---@param row integer Zero-based cursor line.
---@param col integer Zero-based cursor byte column.
---@param config minuet.LspContextProvider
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

    if config.call_signature and config.async_workspace then
        local cursor_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
        local called_name = cursor_line:match '([%a_][%w_]*)%s*%('
        if called_name and not symbol_names[called_name] then
            local signature = workspace_cache[called_name]
            if signature == nil then
                signature = false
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
                    signature = hover_text(first_result(vim.lsp.buf_request_sync(target_bufnr, 'textDocument/hover', {
                        textDocument = { uri = location.uri },
                        position = {
                            line = location.range.start.line,
                            character = location.range.start.character,
                        },
                    }, config.timeout_ms))) or false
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
        text = vim.fn.strcharpart(text, 0, budget) .. closing
    end
    return text
end

--- Collect a short description of the editor state around the cursor.
---@param bufnr integer Buffer to read, 0 for the current buffer.
---@param opts table? Options returned by `utils.get_context`.
---@return string? Collected text, or nil when collection fails or finds nothing.
function M.collect(bufnr, opts)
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

        local config = require('minuet').config.context_providers.lsp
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
