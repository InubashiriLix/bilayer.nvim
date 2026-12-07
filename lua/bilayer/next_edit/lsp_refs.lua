---Async LSP `textDocument/references` collector for cross-file Next Edit grounding.
local M = {}

local api = vim.api
local uv = vim.uv or vim.loop
local policy = require 'bilayer.next_edit.policy'

---@param path string
---@return string?
local function canonical(path)
    if type(path) ~= 'string' or path:sub(1, 1) ~= '/' or path:find '[%z\r\n]' then
        return nil
    end
    local real = uv.fs_realpath(path)
    if not real then
        local parent = uv.fs_realpath(vim.fs.dirname(path))
        real = parent and (parent .. '/' .. vim.fs.basename(path))
    end
    return real and vim.fs.normalize(real)
end

---@param abs_path string
---@param root string
---@return string[]?, table?
local function read_target(abs_path, root)
    local bufnr = vim.fn.bufnr(abs_path)
    if bufnr > 0 and api.nvim_buf_is_loaded(bufnr) then
        local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
        return lines,
            {
                kind = 'buffer',
                root = root,
                bufnr = bufnr,
                changedtick = api.nvim_buf_get_changedtick(bufnr),
            }
    end
    local stat = uv.fs_stat(abs_path)
    if not stat or stat.type ~= 'file' then
        return nil, nil
    end
    local ok, lines = pcall(vim.fn.readfile, abs_path)
    if not ok or type(lines) ~= 'table' then
        return nil, nil
    end
    return lines,
        {
            kind = 'disk',
            root = root,
            size = stat.size,
            ino = stat.ino,
            dev = stat.dev,
            mtime_sec = stat.mtime.sec,
            mtime_nsec = stat.mtime.nsec,
            ctime_sec = stat.ctime.sec,
            ctime_nsec = stat.ctime.nsec,
        }
end

---@param snapshot bilayer.NextEditSnapshot
---@param opts table
---@param callback fun(items: table[])
---@return fun() cancel
function M.collect(snapshot, opts, callback)
    local done = false
    local timer
    local cancels = {}

    local function finish(items)
        if done then
            return
        end
        done = true
        if timer and not timer:is_closing() then
            timer:stop()
            timer:close()
        end
        for _, fn in ipairs(cancels) do
            pcall(fn)
        end
        callback(items or {})
    end

    local cf = opts.cross_file or {}
    local want_refs = cf.lsp_references ~= false
    local want_defs = cf.lsp_definitions ~= false
    local ref_clients = want_refs and vim.lsp.get_clients { bufnr = snapshot.bufnr, method = 'textDocument/references' }
        or {}
    local def_clients = want_defs and vim.lsp.get_clients { bufnr = snapshot.bufnr, method = 'textDocument/definition' }
        or {}
    if #ref_clients == 0 and #def_clients == 0 then
        finish {}
        return function() end
    end

    local win = vim.fn.bufwinid(snapshot.bufnr)
    if win == -1 then
        win = 0
    end
    local timeout_ms = cf.lsp_timeout_ms or 180
    local max_items = cf.lsp_max_items or 3
    local max_chars = cf.lsp_max_chars or 2400
    local canon_root = canonical(snapshot.root) or snapshot.root

    local pending_reqs = #ref_clients + #def_clients
    local collected = {}
    local seen_files = {}
    local used_chars = 0

    timer = vim.defer_fn(function()
        finish(collected)
    end, timeout_ms)

    local function add_location(loc, reason)
        if #collected >= max_items or used_chars >= max_chars then
            return
        end
        local uri = type(loc) == 'table' and (loc.uri or loc.targetUri) or nil
        local range = type(loc) == 'table' and (loc.range or loc.targetSelectionRange or loc.targetRange) or nil
        if type(uri) ~= 'string' or type(range) ~= 'table' or type(range.start) ~= 'table' then
            return
        end
        local ok_path, raw_path = pcall(vim.uri_to_fname, uri)
        if not ok_path or type(raw_path) ~= 'string' then
            return
        end
        local abs_path = canonical(raw_path)
        if not abs_path or abs_path == snapshot.path or seen_files[abs_path] then
            return
        end
        local ok_allow, is_allowed = pcall(policy.allowed, abs_path, canon_root, opts)
        if not ok_allow or not is_allowed then
            return
        end
        local lines, version = read_target(abs_path, canon_root)
        if not lines or #lines == 0 or not version then
            return
        end
        local line_idx = math.max(0, math.min((range.start.line or 0), #lines - 1))
        local start_row = math.max(0, line_idx - 6)
        local end_row = math.min(#lines, line_idx + 7)
        local slice = vim.list_slice(lines, start_row + 1, end_row)
        local text = table.concat(slice, '\n')
        if text == '' or text:find '%z' then
            return
        end
        if used_chars + #text > max_chars and #collected > 0 then
            return
        end
        seen_files[abs_path] = true
        used_chars = used_chars + #text
        collected[#collected + 1] = {
            path = abs_path,
            range = { start_row = start_row, end_row = end_row },
            version = version,
            reason = reason or 'lsp_reference',
            source = 'lsp_references',
            text = text,
            length = #text,
        }
    end

    local function dispatch(client, method, extra_params, reason)
        local ok_params, params = pcall(vim.lsp.util.make_position_params, win, client.offset_encoding or 'utf-16')
        if not ok_params or type(params) ~= 'table' then
            pending_reqs = pending_reqs - 1
            return
        end
        if extra_params then
            for k, v in pairs(extra_params) do
                params[k] = v
            end
        end
        local ok_req, req_ok, req_id = pcall(function()
            return client:request(method, params, function(err, result)
                if not err and type(result) == 'table' then
                    local list = vim.islist(result) and result or { result }
                    for _, loc in ipairs(list) do
                        add_location(loc, reason)
                    end
                end
                pending_reqs = pending_reqs - 1
                if pending_reqs <= 0 or #collected >= max_items then
                    finish(collected)
                end
            end, snapshot.bufnr)
        end)
        if ok_req and req_ok and req_id then
            cancels[#cancels + 1] = function()
                pcall(function()
                    client:cancel_request(req_id)
                end)
            end
        else
            pending_reqs = pending_reqs - 1
        end
    end

    for _, client in ipairs(def_clients) do
        dispatch(client, 'textDocument/definition', nil, 'lsp_definition')
    end
    for _, client in ipairs(ref_clients) do
        dispatch(client, 'textDocument/references', { context = { includeDeclaration = false } }, 'lsp_reference')
    end

    if pending_reqs <= 0 then
        finish(collected)
    end

    return function()
        done = true
        if timer and not timer:is_closing() then
            timer:stop()
            timer:close()
        end
        for _, fn in ipairs(cancels) do
            pcall(fn)
        end
    end
end

return M
