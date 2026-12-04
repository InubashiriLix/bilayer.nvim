local M = {}
local api = vim.api
local uv = vim.uv or vim.loop
local policy = require 'bilayer.next_edit.policy'

local function allowed(path, root, config)
    local ok, result = pcall(policy.allowed, path, root, config)
    return ok and result == true
end

---@class bilayer.next_edit.Evidence
---@field path string
---@field range table Zero-based, end-exclusive rows.
---@field version table
---@field reason string
---@field source string
---@field text string
---@field length integer

local cache, cache_order = {}, {}
local keywords = {}
for word in
    (
        'and or not if else elseif then end local function return true false nil null const let var function class '
        .. 'public private protected static async await import from export def self this new for while do in of '
        .. 'break continue match case switch try catch throw throws type interface extends implements void string number boolean'
    ):gmatch '%w+'
do
    keywords[word] = true
end

---@param lines string[]
---@return boolean, integer
local function valid_lines(lines, limit)
    if type(lines) ~= 'table' then
        return false, 0
    end
    local size = 0
    for _, line in ipairs(lines) do
        if type(line) ~= 'string' or line:find '%z' then
            return false, 0
        end
        size = size + #line + 1
        if size > limit then
            return false, size
        end
    end
    return true, size
end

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

local function disk_version(stat, root)
    return {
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

local function same_stat(version, stat)
    return stat
        and stat.type == 'file'
        and version.size == stat.size
        and version.ino == stat.ino
        and version.dev == stat.dev
        and version.mtime_sec == stat.mtime.sec
        and version.mtime_nsec == stat.mtime.nsec
        and version.ctime_sec == stat.ctime.sec
        and version.ctime_nsec == stat.ctime.nsec
end

local function version_current(path, version)
    if type(version) ~= 'table' then
        return false
    end
    if version.kind == 'overlay' then
        return true
    end
    if version.kind == 'buffer' then
        local buf = version.bufnr
        return type(buf) == 'number'
            and api.nvim_buf_is_valid(buf)
            and api.nvim_buf_is_loaded(buf)
            and vim.bo[buf].buftype == ''
            and vim.bo[buf].modifiable
            and canonical(api.nvim_buf_get_name(buf)) == path
            and (not version.exists or (uv.fs_stat(path) or {}).type == 'file')
            and api.nvim_buf_get_changedtick(buf) == version.changedtick
    end
    if version.kind ~= 'disk' or not same_stat(version, uv.fs_stat(path)) then
        return false
    end
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_loaded(buf) and canonical(api.nvim_buf_get_name(buf)) == path then
            if vim.bo[buf].buftype ~= '' or not vim.bo[buf].modifiable then
                return false
            end
            local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
            local ok = valid_lines(lines, version.size + 1)
            return ok and vim.fn.sha256(table.concat(lines, '\n')) == version.hash
        end
    end
    return true
end

---@param items bilayer.next_edit.Evidence[]
---@param config table Whole next-edit configuration.
---@return boolean
function M.current(items, config)
    if type(items) ~= 'table' then
        return false
    end
    config = config or {}
    for _, item in ipairs(items) do
        if type(item) ~= 'table' then
            return false
        end
        local version = item.version
        if
            type(version) ~= 'table'
            or type(version.root) ~= 'string'
            or (config.root and canonical(config.root) ~= version.root)
            or not allowed(item.path, version.root, config)
            or (version.access_path and version.access_path ~= item.path and not allowed(
                version.access_path,
                version.root,
                config
            ))
            or not version_current(item.path, version)
        then
            return false
        end
    end
    return true
end

local function index_source(source)
    local key = source.path .. '\000' .. vim.fn.sha256(table.concat(source.lines, '\n'))
    local cached = cache[key]
    if cached then
        source.index = cached
        return
    end
    local index = {}
    for row, line in ipairs(source.lines) do
        for word in line:gmatch '[%a_][%w_]*' do
            if #word > 1 and not keywords[word] then
                local rows = index[word] or {}
                if #rows < 32 and rows[#rows] ~= row then
                    rows[#rows + 1] = row
                end
                index[word] = rows
            end
        end
    end
    if #cache_order >= 96 then
        cache[table.remove(cache_order, 1)] = nil
    end
    cache[key] = index
    cache_order[#cache_order + 1] = key
    source.index = index
end

local function utf_character(line, column, encoding)
    if encoding == 'utf-8' then
        return column
    end
    local ok, result = pcall(vim.str_utfindex, line, encoding or 'utf-16', column, false)
    if ok then
        return result
    end
    local legacy_ok, utf32, utf16 = pcall(vim.str_utfindex, line, column)
    return legacy_ok and (encoding == 'utf-32' and utf32 or utf16) or nil
end

---Collect actual identifiers around the cursor, including multiline calls and aliases.
local function positions(snapshot)
    local found, seen = {}, {}
    local cursor = snapshot.cursor or { 1, 0 }
    local row = math.max(0, cursor[1] - 1)
    local function add(r, c, name, priority)
        local key = r .. ':' .. c
        if seen[key] then
            seen[key].priority = math.max(seen[key].priority, priority)
        elseif not keywords[name] then
            local position = { row = r, col = c, name = name, priority = priority }
            seen[key] = position
            found[#found + 1] = position
        end
    end
    if
        not snapshot.replay
        and snapshot.bufnr
        and api.nvim_buf_is_loaded(snapshot.bufnr)
        and api.nvim_buf_get_changedtick(snapshot.bufnr) == snapshot.changedtick
    then
        pcall(function()
            local parser = vim.treesitter.get_parser(snapshot.bufnr)
            if not parser then
                return
            end
            local tree = parser:parse()[1]
            if not tree then
                return
            end
            local function walk(node)
                local sr, sc, er = node:range()
                if er < row - 12 or sr > row + 12 then
                    return
                end
                local kind = node:type()
                if kind:find('identifier', 1, true) and node:named_child_count() == 0 then
                    local line = snapshot.lines[sr + 1] or ''
                    local _, _, _, ec = node:range()
                    local name = line:sub(sc + 1, ec)
                    if sr == er and name:match '^[%a_][%w_]*$' then
                        add(sr, sc, name, 40 - math.abs(sr - row))
                    end
                else
                    for child in node:iter_children() do
                        walk(child)
                    end
                end
            end
            walk(tree:root())
        end)
    end
    for r = math.max(0, row - 12), math.min(#snapshot.lines - 1, row + 12) do
        local line = snapshot.lines[r + 1]
        local offset = 1
        while offset <= #line do
            local first, last, name = line:find('([%a_][%w_]*)', offset)
            if not first then
                break
            end
            local priority = 20 - math.abs(r - row)
            local tail = line:sub(last + 1)
            if tail:match '^%s*%(' or (tail:match '^%s*$' and (snapshot.lines[r + 2] or ''):match '^%s*%(') then
                priority = priority + 30
            end
            if r == row and first - 1 <= cursor[2] and last >= cursor[2] then
                priority = priority + 100
            end
            add(r, first - 1, name, priority)
            offset = last + 1
        end
    end
    table.sort(found, function(a, b)
        if a.priority ~= b.priority then
            return a.priority > b.priority
        end
        if a.row ~= b.row then
            return a.row < b.row
        end
        return a.col < b.col
    end)
    return found
end

---Return a declaration header and bounded type members, without function bodies.
local function skeleton(lines, row)
    local result, balance, started, is_type = {}, 0, false, false
    local last = row
    for index = row + 1, math.min(#lines, row + 16) do
        local line = lines[index]
        is_type = is_type
            or line:match '%f[%w]class%s'
            or line:match '%f[%w]struct%s'
            or line:match '%f[%w]interface%s'
            or line:match '%f[%w]enum%s'
            or line:match '^%s*[%w_ ]*type%s'
        local open = select(2, line:gsub('%(', '')) + select(2, line:gsub('%[', ''))
        local close = select(2, line:gsub('%)', '')) + select(2, line:gsub('%]', ''))
        balance = balance + open - close
        started = started or open > 0
        local brace = line:find('{', 1, true)
        if brace and balance <= 0 then
            local inline_end = is_type and line:find('}', brace + 1, true)
            result[#result + 1] = line:sub(1, inline_end or brace)
            last = index
            if is_type and not inline_end then
                for member = index + 1, math.min(#lines, index + 8) do
                    local text = lines[member]
                    if text:match '^%s*}' then
                        result[#result + 1] = text:match '^%s*}'
                        last = member
                        break
                    end
                    if text:find('{', 1, true) then
                        break
                    end
                    result[#result + 1] = text
                    last = member
                end
            end
            break
        end
        result[#result + 1] = line
        last = index
        if balance <= 0 and (started or not line:match '[,=]%s*$') then
            break
        end
    end
    return table.concat(result, '\n'), last
end

---@param snapshot table
---@param events table[] Newest-first actual events.
---@param config table Whole next-edit configuration.
---@param callback fun(items: bilayer.next_edit.Evidence[])
---@param priority_paths? string[] Root-relative or absolute paths to consider before broad discovery.
---@return fun() cancel
function M.collect(snapshot, events, config, callback, priority_paths)
    config = config or {}
    local opts = config.retrieval or {}
    local function bound(name, default, maximum)
        local value = tonumber(opts[name]) or default
        if value ~= value then
            value = default
        end
        return math.max(0, math.min(maximum, math.floor(value)))
    end
    local max_chars = bound('max_chars', 6000, 60000)
    local max_files = bound('max_files', 64, 256)
    local max_file_chars = bound('max_file_chars', 40000, 1000000)
    local max_items = bound('max_items', 6, 32)
    local timeout = bound('timeout_ms', 250, 2000)
    local deadline = uv.hrtime() / 1e6 + timeout
    local work_deadline = deadline - math.min(25, timeout / 5)
    local stopped, cancelled = false, false
    local timer = assert(uv.new_timer())
    local candidates, requests, sources, waiting, queue = {}, {}, {}, {}, {}
    local loaded, overlays, query, access_paths = {}, {}, {}, {}
    local pending_lsp, source_count, reading = 0, 0, false
    local ignore_process
    local discovery_done, scanned = false, 0
    local scan_dirs, scan_pending = {}, false
    local focus, focus_paths = {}, {}
    if
        type(snapshot) == 'table'
        and type(snapshot.root) == 'string'
        and type(priority_paths) == 'table'
        and config.working_set
        and config.working_set.enable
    then
        local requested = tonumber(config.working_set.max_files)
        if not requested or requested ~= requested then
            requested = 6
        end
        local limit = math.max(0, math.min(max_files, 24, math.floor(requested)))
        local checked = 0
        for _, path in ipairs(priority_paths) do
            if #focus_paths >= limit or checked >= 32 then
                break
            end
            checked = checked + 1
            if type(path) == 'string' and path ~= '' then
                local full = path:sub(1, 1) == '/' and path or snapshot.root .. '/' .. path
                local real = canonical(full)
                if real and not focus[real] and allowed(full, snapshot.root, config) then
                    focus_paths[#focus_paths + 1] = full
                    focus[real] = math.max(1, 8 - #focus_paths)
                end
            end
        end
    end
    local finish, pump, discover

    local function active()
        return not stopped and not cancelled and uv.hrtime() / 1e6 < work_deadline
    end
    local function close_timer()
        if timer and not timer:is_closing() then
            timer:stop()
            timer:close()
        end
    end
    local function cancel_requests()
        for _, request in ipairs(requests) do
            pcall(request.client.cancel_request, request.client, request.id)
        end
        if ignore_process and ignore_process.kill then
            pcall(ignore_process.kill, ignore_process, 15)
        end
        ignore_process = nil
    end
    local function add(source, first, last, text, kind, reason, score)
        if not active() or type(text) ~= 'string' or text == '' or text:find '%z' then
            return
        end
        candidates[#candidates + 1] = {
            path = source.path,
            range = { start_row = first, end_row = last },
            version = source.version,
            reason = reason,
            source = kind,
            text = text,
            length = #text,
            score = score,
        }
    end
    finish = function()
        if stopped or cancelled then
            return
        end
        stopped = true
        close_timer()
        cancel_requests()
        local snapshot_target = canonical(snapshot.path)
        local cursor_row = (snapshot.cursor and snapshot.cursor[1] or 1) - 1
        table.sort(candidates, function(a, b)
            local a_same_file = a.path == snapshot_target
            local b_same_file = b.path == snapshot_target
            if a_same_file ~= b_same_file then
                return a_same_file
            end
            if a.score ~= b.score then
                return a.score > b.score
            end
            local a_distance = math.abs(a.range.start_row - cursor_row)
            local b_distance = math.abs(b.range.start_row - cursor_row)
            if a_distance ~= b_distance then
                return a_distance < b_distance
            end
            if a.path ~= b.path then
                return a.path < b.path
            end
            if a.range.start_row ~= b.range.start_row then
                return a.range.start_row < b.range.start_row
            end
            return a.source < b.source
        end)
        local result, total, seen_text, per_path, checked = {}, 0, {}, {}, {}
        for _, item in ipairs(candidates) do
            if #result >= max_items or total >= max_chars then
                break
            end
            local valid = checked[item.path]
            if valid == nil then
                if uv.hrtime() / 1e6 >= deadline then
                    break
                end
                local ok, value = pcall(M.current, { item }, config)
                valid = ok and value
                checked[item.path] = valid
            end
            if valid and not seen_text[item.text] and (per_path[item.path] or 0) < 2 then
                local remaining = max_chars - total
                if item.length <= remaining then
                    local copy = vim.deepcopy(item)
                    copy.score = nil
                    result[#result + 1] = copy
                    total = total + item.length
                    seen_text[item.text] = true
                    per_path[item.path] = (per_path[item.path] or 0) + 1
                end
            end
        end
        callback(result)
    end
    local function maybe_finish()
        if not active() then
            finish()
            return
        end
        if discovery_done and not reading and #queue == 0 and pending_lsp == 0 then
            finish()
        end
    end
    local function lexical(source)
        if source.path == snapshot.path then
            return
        end
        if focus[source.path] then
            local ok, staged = pcall(function()
                return require('bilayer.next_edit.workspace_index').lookup(snapshot.root, source.path, config)
            end)
            if
                ok
                and staged
                and staged.complete == true
                and type(staged.index) == 'table'
                and vim.deep_equal(staged.lines, source.lines)
            then
                source.index = staged.index
            end
        end
        if not source.index then
            index_source(source)
        end
        local rows = {}
        for word, weight in pairs(query) do
            for _, row in ipairs(source.index[word] or {}) do
                rows[row] = (rows[row] or 0) + weight
            end
        end
        local matches = {}
        for row, score in pairs(rows) do
            matches[#matches + 1] = { row = row, score = score }
        end
        table.sort(matches, function(a, b)
            if a.score ~= b.score then
                return a.score > b.score
            end
            return a.row < b.row
        end)
        for i = 1, math.min(3, #matches) do
            local match = matches[i]
            local first, last = math.max(1, match.row - 1), math.min(#source.lines, match.row + 2)
            local text = table.concat(source.lines, '\n', first, last)
            if #text <= 1200 then
                add(
                    source,
                    first - 1,
                    last,
                    text,
                    'lexical',
                    'Related identifier use site',
                    20 + match.score + (focus[source.path] or 0)
                )
            end
        end
    end
    local function resolved(path, source)
        sources[path] = source or false
        local callbacks = waiting[path] or {}
        waiting[path] = nil
        if source and active() then
            source.version.access_path = access_paths[path] or path
            lexical(source)
            for _, handler in ipairs(callbacks) do
                handler(source)
            end
        end
        reading = false
        vim.schedule(pump)
    end
    local function enqueue(path, handler)
        if not active() then
            return
        end
        local original = path
        path = canonical(path)
        if not path or (snapshot.replay and not overlays[path]) then
            return
        end
        if sources[path] ~= nil then
            if sources[path] and handler then
                handler(sources[path])
            end
            return
        end
        if waiting[path] then
            if handler then
                waiting[path][#waiting[path] + 1] = handler
            end
            return
        end
        if source_count >= max_files then
            return
        end
        local access_path = access_paths[path] or original
        if
            not allowed(access_path, snapshot.root, config)
            or not active()
            or (access_path ~= path and not allowed(path, snapshot.root, config))
            or not active()
        then
            return
        end
        source_count = source_count + 1
        access_paths[path] = access_path
        waiting[path] = handler and { handler } or {}
        queue[#queue + 1] = path
        vim.schedule(pump)
    end
    pump = function()
        if not active() then
            finish()
            return
        end
        if reading then
            return
        end
        local path = table.remove(queue, 1)
        if not path then
            if not discovery_done then
                discover()
            end
            maybe_finish()
            return
        end
        reading = true
        local access_path = access_paths[path] or path
        if
            not allowed(access_path, snapshot.root, config)
            or not active()
            or (access_path ~= path and not allowed(path, snapshot.root, config))
            or not active()
        then
            resolved(path)
            return
        end
        local overlay, buf = overlays[path], loaded[path]
        if overlay then
            local ok = valid_lines(overlay.lines, max_file_chars)
            if ok then
                resolved(path, { path = path, lines = vim.deepcopy(overlay.lines), version = overlay.version })
            else
                resolved(path)
            end
            return
        end
        if buf and api.nvim_buf_is_loaded(buf) then
            if vim.bo[buf].buftype ~= '' or not vim.bo[buf].modifiable then
                resolved(path)
                return
            end
            local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
            local ok = valid_lines(lines, max_file_chars)
            if ok then
                resolved(path, {
                    path = path,
                    lines = lines,
                    version = {
                        kind = 'buffer',
                        root = snapshot.root,
                        bufnr = buf,
                        exists = uv.fs_stat(path) ~= nil,
                        changedtick = api.nvim_buf_get_changedtick(buf),
                    },
                })
            else
                resolved(path)
            end
            return
        end
        uv.fs_open(path, 'r', 438, function(open_err, fd)
            if open_err or not fd then
                vim.schedule(function()
                    resolved(path)
                end)
                return
            end
            uv.fs_fstat(fd, function(stat_err, stat)
                if stat_err or not stat or stat.type ~= 'file' or stat.size > max_file_chars or not active() then
                    uv.fs_close(fd)
                    vim.schedule(function()
                        resolved(path)
                    end)
                    return
                end
                uv.fs_read(fd, max_file_chars + 1, 0, function(read_err, text)
                    uv.fs_close(fd)
                    vim.schedule(function()
                        if
                            read_err
                            or not text
                            or text:find '%z'
                            or #text > max_file_chars
                            or not active()
                            or not same_stat(disk_version(stat, snapshot.root), uv.fs_stat(path))
                        then
                            resolved(path)
                            return
                        end
                        local version = disk_version(stat, snapshot.root)
                        text = text:gsub('\r\n', '\n')
                        version.hash = vim.fn.sha256((text:gsub('\n$', '')))
                        local lines = vim.split(text, '\n', { plain = true })
                        if lines[#lines] == '' and #lines > 1 then
                            table.remove(lines)
                        end
                        resolved(path, { path = path, lines = lines, version = version })
                    end)
                end)
            end)
        end)
    end
    local ignored_dirs = {
        ['.git'] = true,
        ['.ssh'] = true,
        ['.aws'] = true,
        ['.gnupg'] = true,
        node_modules = true,
        vendor = true,
        target = true,
        dist = true,
        build = true,
        ['.cache'] = true,
    }
    discover = function()
        if scan_pending or discovery_done or not active() then
            return
        end
        if source_count >= max_files or scanned >= max_files * 12 then
            discovery_done = true
            maybe_finish()
            return
        end
        local dir = table.remove(scan_dirs, 1)
        if not dir then
            discovery_done = true
            maybe_finish()
            return
        end
        scan_pending = true
        uv.fs_scandir(dir, function(err, handle)
            vim.schedule(function()
                if not active() then
                    scan_pending = false
                    finish()
                    return
                end
                local entries, files = {}, {}
                if not err and handle then
                    while scanned < max_files * 12 do
                        local name, kind = uv.fs_scandir_next(handle)
                        if not name then
                            break
                        end
                        scanned = scanned + 1
                        entries[#entries + 1] = { name = name, kind = kind }
                        if kind == 'file' and dir .. '/' .. name ~= snapshot.path then
                            files[#files + 1] = dir .. '/' .. name
                        end
                    end
                end
                table.sort(entries, function(a, b)
                    return a.name < b.name
                end)
                local function resume(ignored)
                    scan_pending = false
                    if not active() then
                        finish()
                        return
                    end
                    for _, entry in ipairs(entries) do
                        local path = dir .. '/' .. entry.name
                        if
                            entry.kind == 'directory'
                            and not ignored_dirs[entry.name]
                            and entry.name:sub(1, 1) ~= '.'
                            and #scan_dirs < 32
                        then
                            scan_dirs[#scan_dirs + 1] = path
                        elseif entry.kind == 'file' and path ~= snapshot.path and not ignored[path] then
                            enqueue(path)
                        end
                    end
                    vim.schedule(pump)
                end
                if #files < 16 or not vim.fs.root(dir, '.git') then
                    resume({})
                    return
                end
                local probe = dir .. '/.minuet-ignore-probe'
                local version_ok, version = pcall(policy.ignore_version, probe, snapshot.root)
                if not version_ok or not version then
                    resume({})
                    return
                end
                local remaining = math.floor(work_deadline - uv.hrtime() / 1e6)
                if remaining < 1 then
                    resume({})
                    return
                end
                local ok, process = pcall(vim.system,
                    { 'git', '-C', dir, 'check-ignore', '--no-index', '-z', '--stdin' },
                    { stdin = table.concat(files, '\0') .. '\0', timeout = remaining },
                    function(result)
                        vim.schedule(function()
                            ignore_process = nil
                            local current_ok, current_version = pcall(policy.ignore_version, probe, snapshot.root)
                            local ignored = {}
                            if current_ok and current_version == version and type(result) == 'table'
                                and (result.code == 0 or result.code == 1) and type(result.stdout) == 'string' then
                                for path in result.stdout:gmatch('([^%z]+)%z') do
                                    ignored[path] = true
                                end
                            end
                            resume(ignored)
                        end)
                    end)
                if ok then
                    ignore_process = process
                    if not active() then
                        cancel_requests()
                    end
                else
                    resume({})
                end
            end)
        end)
    end
    local function lsp()
        if snapshot.replay or not snapshot.bufnr or not api.nvim_buf_is_loaded(snapshot.bufnr) then
            return
        end
        local clients = vim.lsp.get_clients { bufnr = snapshot.bufnr }
        table.sort(clients, function(a, b)
            return (a.id or 0) < (b.id or 0)
        end)
        local request_count = 0
        for _, position in ipairs(positions(snapshot)) do
            if request_count >= 24 then
                break
            end
            for client_index = 1, math.min(2, #clients) do
                local client = clients[client_index]
                local character =
                    utf_character(snapshot.lines[position.row + 1] or '', position.col, client.offset_encoding)
                for _, method in ipairs { 'textDocument/definition', 'textDocument/typeDefinition' } do
                    if request_count >= 24 or not active() then
                        return
                    end
                    local supported_ok, supported = pcall(client.supports_method, client, method, snapshot.bufnr)
                    if character and supported_ok and supported then
                        request_count = request_count + 1
                        pending_lsp = pending_lsp + 1
                        local answered = false
                        local ok, sent, id = pcall(client.request, client, method, {
                            textDocument = { uri = vim.uri_from_fname(snapshot.path) },
                            position = { line = position.row, character = character },
                        }, function(err, result)
                            vim.schedule(function()
                                if answered then
                                    return
                                end
                                answered = true
                                pending_lsp = pending_lsp - 1
                                if active() and not err and type(result) == 'table' then
                                    local locations = (result.uri or result.targetUri) and { result } or result
                                    for i = 1, math.min(4, #locations) do
                                        local location = type(locations[i]) == 'table' and locations[i] or {}
                                        local uri = location.targetUri or location.uri
                                        local range = location.targetSelectionRange
                                            or location.targetRange
                                            or location.range
                                        if
                                            type(uri) == 'string'
                                            and uri:sub(1, 7) == 'file://'
                                            and type(range) == 'table'
                                            and type(range.start) == 'table'
                                            and type(range.start.line) == 'number'
                                            and range.start.line >= 0
                                        then
                                            local uri_ok, path = pcall(vim.uri_to_fname, uri)
                                            enqueue(uri_ok and path or nil, function(source)
                                                local row = range.start.line
                                                if source.lines[row + 1] then
                                                    local text, last = skeleton(source.lines, row)
                                                    if #text <= 1800 then
                                                        add(
                                                            source,
                                                            row,
                                                            last,
                                                            text,
                                                            method == 'textDocument/definition' and 'lsp_definition'
                                                                or 'lsp_type',
                                                            'One-hop declaration for ' .. position.name:sub(1, 80),
                                                            100 + (query[position.name] or 0)
                                                        )
                                                    end
                                                end
                                            end)
                                        end
                                    end
                                end
                                maybe_finish()
                            end)
                        end, snapshot.bufnr)
                        if ok and sent then
                            requests[#requests + 1] = { client = client, id = id }
                        elseif not answered then
                            answered = true
                            pending_lsp = pending_lsp - 1
                        end
                    end
                end
            end
        end
    end
    vim.schedule(function()
        if cancelled then
            return
        end
        if
            opts.enable == false
            or max_chars == 0
            or max_items == 0
            or max_files == 0
            or timeout == 0
            or type(snapshot) ~= 'table'
            or type(snapshot.lines) ~= 'table'
            or type(snapshot.root) ~= 'string'
            or not allowed(snapshot.path, snapshot.root, config)
        then
            finish()
            return
        end
        if not active() then
            finish()
            return
        end
        local target = canonical(snapshot.path)
        if not target then
            finish()
            return
        end
        local target_version = snapshot.replay
                and { kind = 'overlay', root = snapshot.root, revision = snapshot.changedtick }
            or {
                kind = 'buffer',
                root = snapshot.root,
                bufnr = snapshot.bufnr,
                changedtick = snapshot.changedtick,
                exists = uv.fs_stat(target) ~= nil,
            }
        overlays[target] = { lines = snapshot.lines, version = target_version }
        for path, overlay in pairs(snapshot.replay and snapshot.overlays or {}) do
            local real = canonical(path)
            if real and real ~= target and type(overlay) == 'table' then
                access_paths[real] = path
                overlays[real] = {
                    lines = overlay.lines,
                    version = {
                        kind = 'overlay',
                        root = snapshot.root,
                        revision = type(overlay.version) == 'number' and overlay.version
                            or type(overlay.version) == 'string' and overlay.version:sub(1, 128)
                            or nil,
                    },
                }
            end
        end
        if not snapshot.replay then
            for _, buf in ipairs(api.nvim_list_bufs()) do
                if api.nvim_buf_is_loaded(buf) then
                    local name = api.nvim_buf_get_name(buf)
                    local path = canonical(name)
                    if path then
                        loaded[path] = buf
                        access_paths[path] = name
                    end
                end
            end
        end
        for index, position in ipairs(positions(snapshot)) do
            if index > 48 then
                break
            end
            query[position.name] = math.max(query[position.name] or 0, position.priority >= 50 and 8 or 2)
        end
        local recent = {}
        for _, event in ipairs(events or {}) do
            if
                type(event) == 'table'
                and type(event.seq) == 'number'
                and (not snapshot.history_seq or event.seq <= snapshot.history_seq)
                and (event.path ~= snapshot.path or not event.changedtick_after or event.changedtick_after <= snapshot.changedtick)
                and type(event.path) == 'string'
                and event.root == snapshot.root
                and #recent < 16
            then
                recent[#recent + 1] = event
            end
        end
        table.sort(recent, function(a, b)
            return a.seq > b.seq
        end)
        for rank, event in ipairs(recent) do
            enqueue(event.path, function(source)
                local hunks = event.representation == 'ranges' and event.ranges or { event }
                for hunk_index, hunk in ipairs(type(hunks) == 'table' and hunks or {}) do
                    if hunk_index > 8 then
                        break
                    end
                    local before, after = hunk.before_lines, hunk.after_lines
                    if valid_lines(before, max_file_chars) and valid_lines(after, max_file_chars) then
                        local first, before_last, after_last = 1, #before, #after
                        if event.representation ~= 'ranges' then
                            while first <= before_last and first <= after_last and before[first] == after[first] do
                                first = first + 1
                            end
                            while
                                before_last >= first
                                and after_last >= first
                                and before[before_last] == after[after_last]
                            do
                                before_last = before_last - 1
                                after_last = after_last - 1
                            end
                        end
                        local old = table.concat(before, '\n', first, before_last)
                        local new = table.concat(after, '\n', first, after_last)
                        local relevance = 0
                        for word in (old .. '\n' .. new):gmatch '[%a_][%w_]*' do
                            relevance = relevance + (query[word] or 0)
                        end
                        local text = 'Before:\n' .. old .. '\nAfter:\n' .. new
                        if (relevance > 0 or source.path == target) and #text <= 1800 and (old ~= '' or new ~= '') then
                            local row = event.representation == 'ranges' and hunk.after_start_row or first - 1
                            if type(row) == 'number' and row >= 0 then
                                add(
                                    source,
                                    row,
                                    row + math.max(0, after_last - first + 1),
                                    text,
                                    'history',
                                    'Actual prior edit ' .. event.seq,
                                    65 + math.min(30, relevance) + 1 / rank
                                )
                            end
                        end
                    end
                end
            end)
        end
        for _, path in ipairs(focus_paths) do
            if canonical(path) ~= target then
                enqueue(path)
            end
        end
        local paths = {}
        for path in pairs(overlays) do
            if path ~= target then
                paths[#paths + 1] = path
            end
        end
        for path in pairs(loaded) do
            if not overlays[path] and path ~= target then
                paths[#paths + 1] = path
            end
        end
        table.sort(paths)
        for _, path in ipairs(paths) do
            enqueue(path)
        end
        lsp()
        if snapshot.replay then
            discovery_done = true
        else
            local parent = vim.fs.dirname(target)
            scan_dirs = parent ~= snapshot.root and { parent, snapshot.root } or { snapshot.root }
        end
        pump()
    end)
    timer:start(math.max(1, math.floor(timeout - math.min(25, timeout / 5))), 0, vim.schedule_wrap(finish))
    return function()
        if stopped or cancelled then
            return
        end
        cancelled = true
        close_timer()
        cancel_requests()
    end
end

return M
