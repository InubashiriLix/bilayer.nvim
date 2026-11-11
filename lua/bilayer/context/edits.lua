-- Records the text of recent buffer changes so the collector can show them.
-- The module never handles old text: only the new text of a changed range is
-- kept.

local M = {}

---@class bilayer.context.edits.Record
---@field path string Absolute path of the edited file.
---@field first_line integer First changed line, 1-based.
---@field last_line integer Last changed line, 1-based.
---@field text string Trimmed new text of the changed lines.
---@field seq integer Sequence number of the change.

--- Buffer types that have no file content to record.
local NO_FILE_BUFTYPES = {
    nofile = true,
    acwrite = true,
    prompt = true,
    terminal = true,
}

---@type bilayer.context.edits.Record[]
local records = {}
---@type table<integer, boolean>
local attached = {}
local seq = 0

---@return bilayer.LspContextProvider
local function settings()
    return require('bilayer').config.context_providers.lsp
end

---@param path string
---@return string
local function absolute_path(path)
    return vim.fs.normalize(vim.fn.fnamemodify(path, ':p'))
end

--- The absolute path of a buffer that can be recorded, or nil.
---@param bufnr integer
---@return string?
local function recordable_path(bufnr)
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return nil
    end
    if NO_FILE_BUFTYPES[vim.bo[bufnr].buftype] then
        return nil
    end
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name == '' then
        return nil
    end
    return absolute_path(name)
end

---@param text string
---@return string
local function cap_text(text)
    local limit = settings().recent_edits_chars
    if type(limit) ~= 'number' then
        return text
    end
    return vim.fn.strcharpart(text, 0, math.max(limit, 0))
end

--- Add one change, merging it into the previous record when the two touch the
--- same lines of the same file.
---@param path string
---@param first_line integer First changed line, 1-based.
---@param last_line integer Last changed line, 1-based.
---@param text string
local function append(path, first_line, last_line, text)
    text = cap_text(vim.trim(text))
    if text == '' then
        return
    end

    seq = seq + 1
    local previous = records[#records]
    if
        previous
        and previous.path == path
        and first_line <= previous.last_line + 1
        and last_line >= previous.first_line - 1
    then
        previous.first_line = math.min(previous.first_line, first_line)
        previous.last_line = math.max(previous.last_line, last_line)
        previous.text = cap_text(previous.text .. '\n' .. text)
        previous.seq = seq
    else
        records[#records + 1] = {
            path = path,
            first_line = first_line,
            last_line = last_line,
            text = text,
            seq = seq,
        }
    end

    local limit = settings().recent_edits_max
    if type(limit) == 'number' then
        while #records > math.max(limit, 0) do
            table.remove(records, 1)
        end
    end
end

--- Attach to a buffer once so its changes are recorded. Buffers without a file
--- path are skipped.
---@param bufnr integer Buffer to attach, 0 for the current buffer.
---@return boolean attached Whether the buffer records changes.
function M.attach(bufnr)
    if bufnr == 0 then
        bufnr = vim.api.nvim_get_current_buf()
    end
    if attached[bufnr] then
        return true
    end
    if not recordable_path(bufnr) then
        return false
    end

    local ok = vim.api.nvim_buf_attach(bufnr, false, {
        on_lines = function(_, changed_bufnr, _, firstline, _, new_lastline)
            local path = recordable_path(changed_bufnr)
            if not path or new_lastline <= firstline then
                return
            end
            local read_ok, lines = pcall(vim.api.nvim_buf_get_lines, changed_bufnr, firstline, new_lastline, false)
            if not read_ok then
                return
            end
            append(path, firstline + 1, new_lastline, table.concat(lines, '\n'))
        end,
        on_detach = function(_, detached_bufnr)
            attached[detached_bufnr] = nil
        end,
    })
    if ok then
        attached[bufnr] = true
    end
    return ok
end

--- The recorded changes, most recent first.
---@return bilayer.context.edits.Record[]
function M.recent()
    M.attach(vim.api.nvim_get_current_buf())
    local out = {}
    for index = #records, 1, -1 do
        local record = records[index]
        out[#out + 1] = {
            path = record.path,
            first_line = record.first_line,
            last_line = record.last_line,
            text = record.text,
            seq = record.seq,
        }
    end
    return out
end

--- A counter that grows with every recorded change.
---@return integer
function M.revision()
    return seq
end

--- Record one change from arbitrary text.
---@param path string File the change belongs to.
---@param first_line integer First changed line, 1-based.
---@param text string New text of the changed lines.
function M.seed(path, first_line, text)
    if type(path) ~= 'string' or path == '' or type(text) ~= 'string' then
        return
    end
    first_line = math.max(math.floor(tonumber(first_line) or 1), 1)
    local line_count = 0
    for _ in text:gmatch '[^\n]*' do
        line_count = line_count + 1
    end
    append(absolute_path(path), first_line, first_line + line_count - 1, text)
end

--- Drop every recorded change.
function M.reset()
    records = {}
end

return M
