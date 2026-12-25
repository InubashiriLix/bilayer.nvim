local M = {}

local entries = {}
local total_chars = 0
local sequence = 0

local function text_size(value)
    return type(value) == 'string' and vim.fn.strchars(value) or 0
end

local function canonical(value)
    if type(value) == 'table' then
        local keys = {}
        for key in pairs(value) do
            keys[#keys + 1] = tostring(key)
        end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            parts[#parts + 1] = key .. '=' .. canonical(value[key])
        end
        return '{' .. table.concat(parts, '|') .. '}'
    end
    return tostring(value or '')
end

local function hash(value)
    if vim.fn.sha256 then
        return vim.fn.sha256(value)
    end
    return value
end

local function limits()
    local cfg = require('bilayer').config.document_explainer or {}
    return cfg.cache_max_chars or 2 * 1024 * 1024, cfg.cache_max_entries or 16
end

local function evict_one()
    local oldest_key
    local oldest_sequence
    for key, entry in pairs(entries) do
        if not oldest_sequence or entry.sequence < oldest_sequence then
            oldest_key = key
            oldest_sequence = entry.sequence
        end
    end
    if oldest_key then
        total_chars = total_chars - entries[oldest_key].chars
        entries[oldest_key] = nil
    end
end

---@param fields table
---@return string
function M.key(fields)
    return hash(canonical {
        symbol = fields.symbol,
        original = fields.original,
        filetype = fields.filetype,
        language = fields.language,
        style_prompt = fields.style_prompt,
        task_prompt = fields.task_prompt,
        provider = fields.provider,
        model = fields.model,
        effort = fields.effort,
        reference = fields.reference,
        diagnostics = fields.diagnostics,
    })
end

---@param key string
---@return string?
function M.get(key)
    local entry = entries[key]
    if not entry then
        return nil
    end
    sequence = sequence + 1
    entry.sequence = sequence
    return entry.value
end

---@param key string
---@param value string
function M.put(key, value)
    if type(value) ~= 'string' or value == '' then
        return
    end
    local old = entries[key]
    if old then
        total_chars = total_chars - old.chars
    end
    sequence = sequence + 1
    entries[key] = { value = value, chars = text_size(value), sequence = sequence }
    total_chars = total_chars + entries[key].chars
    local max_chars, max_entries = limits()
    while vim.tbl_count(entries) > max_entries or total_chars > max_chars do
        evict_one()
    end
end

function M.clear()
    entries = {}
    total_chars = 0
    sequence = 0
end

---@return table
function M.stats()
    return { entries = vim.tbl_count(entries), chars = total_chars }
end

return M
