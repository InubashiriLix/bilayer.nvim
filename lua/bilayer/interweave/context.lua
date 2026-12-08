local M = {}

local MAX_DIAGNOSTIC_CHARS = 600
local MAX_DIAGNOSTIC_LINES = 6

---@class bilayer.InterweaveContextRange
---@field start_row integer
---@field end_row integer

---@class bilayer.InterweaveContext
---@field bufnr integer
---@field changedtick integer
---@field non_editable_region_before string
---@field editable_region_before_cursor string
---@field editable_region_after_cursor string
---@field non_editable_region_after string
---@field recent_edits string
---@field diagnostics string
---@field original_lines string[]
---@field range bilayer.InterweaveContextRange

--- Render the block of problems a repair prompt asks the model to fix.
---@param bufnr integer
---@param diagnostic vim.Diagnostic
---@param config bilayer.InterweaveConfig
---@return string
local function render_diagnostics(bufnr, diagnostic, config)
    local max_diagnostics = math.max(config.repair.max_diagnostics or 0, 0)
    if max_diagnostics == 0 then
        return ''
    end

    ---@type vim.Diagnostic[]
    local diagnostics = { diagnostic }
    for _, item in
        ipairs(vim.diagnostic.get(bufnr, {
            severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
        }))
    do
        if item.lnum ~= diagnostic.lnum or item.col ~= diagnostic.col or item.message ~= diagnostic.message then
            table.insert(diagnostics, item)
        end
    end

    table.sort(diagnostics, function(a, b)
        if a.lnum == b.lnum then
            return a.col < b.col
        end
        return a.lnum < b.lnum
    end)

    local lines = { 'The language server reports these problems in the code below:' }
    for index = 1, math.min(#diagnostics, max_diagnostics) do
        local diag = diagnostics[index]
        local raw_lines = vim.split(diag.message or '', '\n', { plain = true })
        local kept = {}
        for _, raw in ipairs(raw_lines) do
            local trimmed = vim.trim(raw)
            if trimmed ~= '' then
                kept[#kept + 1] = trimmed
                if #kept >= MAX_DIAGNOSTIC_LINES then
                    break
                end
            end
        end
        local message = vim.fn.strcharpart(table.concat(kept, ' | '), 0, MAX_DIAGNOSTIC_CHARS)
        table.insert(lines, ('- line %d: %s'):format(diag.lnum + 1, message))

        local rel_info = diag.user_data and diag.user_data.lsp and diag.user_data.lsp.relatedInformation
        if type(rel_info) == 'table' then
            for r_idx = 1, math.min(#rel_info, 3) do
                local rel = rel_info[r_idx]
                local loc = rel and rel.location
                local r_msg = rel and vim.trim((rel.message or ''):match '^[^\n]*' or '')
                if loc and type(loc.uri) == 'string' and r_msg ~= '' then
                    local ok_fname, fname = pcall(vim.uri_to_fname, loc.uri)
                    local base = ok_fname and vim.fs.basename(fname) or loc.uri
                    local r_line = loc.range and loc.range.start and (loc.range.start.line + 1) or 1
                    table.insert(lines, ('  note (%s:%d): %s'):format(base, r_line, vim.fn.strcharpart(r_msg, 0, 160)))
                end
            end
        end
    end

    local ok_lsp, lsp_ctx = pcall(function()
        return require('bilayer.context.lsp').collect(bufnr, {
            max_chars = 800,
            definition_body_lines = 8,
        })
    end)
    if ok_lsp and type(lsp_ctx) == 'string' and vim.trim(lsp_ctx) ~= '' then
        table.insert(lines, '')
        table.insert(lines, 'Related symbol definitions:')
        table.insert(lines, lsp_ctx)
    end

    table.insert(lines, 'Fix them. Keep everything else unchanged.')

    return table.concat(lines, '\n')
end

---@param context_before string
---@param context_after string
---@param config bilayer.InterweaveConfig
---@return string, string
local function truncate_non_editable_regions(context_before, context_after, config)
    local non_editable_region = config.non_editable_region or {}
    local context_window = math.max(non_editable_region.context_window or 0, 0)
    local context_ratio = non_editable_region.context_ratio or 0.75
    local n_chars_before = vim.fn.strchars(context_before)
    local n_chars_after = vim.fn.strchars(context_after)
    local is_incomplete_before = false
    local is_incomplete_after = false

    if n_chars_before + n_chars_after > context_window then
        if n_chars_before < context_window * context_ratio then
            -- Before context fits its budget; spend the remaining window after the editable region.
            context_after = vim.fn.strcharpart(context_after, 0, context_window - n_chars_before)
            is_incomplete_after = true
        elseif n_chars_after < context_window * (1 - context_ratio) then
            -- After context fits its budget; spend the remaining window before the editable region.
            context_before = vim.fn.strcharpart(context_before, n_chars_before + n_chars_after - context_window)
            is_incomplete_before = true
        else
            -- Both sides exceed their budgets; split the window by context_ratio.
            context_after = vim.fn.strcharpart(context_after, 0, math.floor(context_window * (1 - context_ratio)))
            context_before =
                vim.fn.strcharpart(context_before, n_chars_before - math.floor(context_window * context_ratio))
            is_incomplete_before = true
            is_incomplete_after = true
        end
    end

    if is_incomplete_before then
        -- Drop the first line because suffix truncation may start in the middle of a line.
        local _, rest = context_before:match '([^\n]*)\n(.*)'
        context_before = rest or context_before
    end

    if is_incomplete_after then
        -- Drop the last line because prefix truncation may end in the middle of a line.
        local content = context_after:match '(.*)[\n][^\n]*$'
        context_after = content or context_after
    end

    return context_before, context_after
end

---@param bufnr integer
---@param opts? { context_lines?: integer, diagnostic?: vim.Diagnostic } context_lines sets how many lines around the diagnostic become editable; the diagnostic anchors the region when it is given
---@return bilayer.InterweaveContext
function M.build(bufnr, opts)
    opts = opts or {}

    local config = require('bilayer').config.interweave
    local cursor = vim.api.nvim_win_get_cursor(0)
    local all_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local line_count = math.max(#all_lines, 1)
    local cursor_line = cursor[1] - 1
    local cursor_col = cursor[2]
    local diagnostics = ''

    if #all_lines == 0 then
        all_lines = { '' }
    end

    local start_row
    local end_row_inclusive
    if opts.diagnostic then
        local context_lines = math.max(opts.context_lines or config.repair.context_lines or 0, 0)
        start_row = math.max(0, opts.diagnostic.lnum - context_lines)
        end_row_inclusive = math.min(line_count - 1, opts.diagnostic.end_lnum + context_lines)
        cursor_line = opts.diagnostic.lnum
        cursor_col = 0
        diagnostics = render_diagnostics(bufnr, opts.diagnostic, config)
    else
        local region_before = math.max(config.editable_region.lines_before or 0, 0)
        local region_after = math.max(config.editable_region.lines_after or 0, 0)
        start_row = math.max(0, cursor_line - region_before)
        end_row_inclusive = math.min(line_count - 1, cursor_line + region_after)
    end

    local non_editable_region_before = vim.list_slice(all_lines, 1, start_row)
    local editable_region_lines = vim.list_slice(all_lines, start_row + 1, end_row_inclusive + 1)
    local non_editable_region_after = vim.list_slice(all_lines, end_row_inclusive + 2, #all_lines)

    local cursor_index = cursor_line - start_row + 1
    local current_line = editable_region_lines[cursor_index] or ''

    local editable_region_before_cursor = vim.list_slice(editable_region_lines, 1, cursor_index - 1)
    table.insert(editable_region_before_cursor, current_line:sub(1, cursor_col))

    local editable_region_after_cursor = { current_line:sub(cursor_col + 1) }
    for index = cursor_index + 1, #editable_region_lines do
        table.insert(editable_region_after_cursor, editable_region_lines[index])
    end

    local non_editable_region_before_text = table.concat(non_editable_region_before, '\n')
    local non_editable_region_after_text = table.concat(non_editable_region_after, '\n')
    non_editable_region_before_text, non_editable_region_after_text =
        truncate_non_editable_regions(non_editable_region_before_text, non_editable_region_after_text, config)

    return {
        bufnr = bufnr,
        changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
        non_editable_region_before = non_editable_region_before_text,
        editable_region_before_cursor = table.concat(editable_region_before_cursor, '\n'),
        editable_region_after_cursor = table.concat(editable_region_after_cursor, '\n'),
        non_editable_region_after = non_editable_region_after_text,
        recent_edits = require('bilayer.interweave.edits').render(),
        diagnostics = diagnostics,
        original_lines = editable_region_lines,
        range = {
            start_row = start_row,
            end_row = end_row_inclusive + 1,
        },
    }
end

return M
