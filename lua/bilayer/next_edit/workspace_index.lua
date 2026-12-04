---Bounded, cancelable, local-only lexical index of a few workspace files.
---
---Only the requested paths are read; the module never scans directories and
---never uses the network. Staging runs in small slices so the editor stays
---responsive, and a newer stage for the same root replaces the older one.
local M = {}
local api = vim.api
local uv = vim.uv or vim.loop
local policy = require 'bilayer.next_edit.policy'

---@class bilayer.next_edit.WorkspaceIndexOptions
---@field enable boolean
---@field max_files integer Maximum staged files per root.
---@field max_file_bytes integer Largest file that may be staged.
---@field max_bytes integer Total staged line bytes per root.
---@field slice_ms integer CPU time per staging slice.

---@class bilayer.next_edit.WorkspaceIndexEntry
---@field root string Real root path.
---@field path string Real file path.
---@field rel string Path relative to the root.
---@field lines string[] One-based line text.
---@field index table<string, integer[]> Identifier to one-based rows.
---@field complete boolean Whether the lexical index includes every identifier.
---@field identity table Source identity: buffer changedtick or disk stat.
---@field bytes integer Line bytes held by this entry.
---@field sequence integer Order in which the entry was committed.

---@class bilayer.next_edit.WorkspaceIndexJob
---@field id integer
---@field root string
---@field cancel fun() Stop staging and release the job.
---@field finished boolean

local defaults = {
    max_files = 24,
    max_file_bytes = 120000,
    max_bytes = 524288,
    slice_ms = 4,
}

local config = {} ---@type table
local index = {} ---@type table<string, {files: table<string, bilayer.next_edit.WorkspaceIndexEntry>, order: string[], bytes: integer}>
local root_order = {} ---@type string[]
local jobs = {} ---@type table<integer, table>
local job_sequence = 0
local entry_sequence = 0
local staged_count = 0
local skipped_count = 0
local cancelled_count = 0
local max_roots = 4
local max_words_per_file = 4096
local max_rows_per_word = 32

---@param job table
local function skip(job)
    skipped_count = skipped_count + 1
    job.skipped = (job.skipped or 0) + 1
end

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

---@param value any
---@param default integer
---@param maximum integer
---@return integer
local function integer(value, default, maximum)
    local number = tonumber(value)
    if not number or number ~= number then
        return default
    end
    return math.max(0, math.min(maximum, math.floor(number)))
end

---@param opts table?
---@return {enable: boolean, max_files: integer, max_file_bytes: integer, max_bytes: integer, slice_ms: integer}
local function settings(opts)
    opts = type(opts) == 'table' and opts or config
    local source = type(opts.workspace_index) == 'table' and opts.workspace_index or {}
    local working = type(opts.working_set) == 'table' and opts.working_set or {}
    local enable = source.enable
    if enable == nil then
        enable = working.idle_prepare
    end
    if enable == nil then
        enable = true
    end
    return {
        enable = not not enable,
        max_files = integer(source.max_files, defaults.max_files, 128),
        max_file_bytes = integer(source.max_file_bytes, defaults.max_file_bytes, 1000000),
        max_bytes = integer(source.max_bytes, defaults.max_bytes, 4000000),
        slice_ms = math.max(1, integer(source.slice_ms, defaults.slice_ms, 50)),
    }
end

---@param path any
---@return boolean
local function valid_path(path)
    return type(path) == 'string'
        and path:sub(1, 1) == '/'
        and #path <= 4096
        and not path:find '[%z\r\n]'
        and not ('/' .. path .. '/'):find('/../', 1, true)
end

---@param path string
---@return string?
local function canonical(path)
    if not valid_path(path) then
        return nil
    end
    local real = uv.fs_realpath(path)
    if real then
        return vim.fs.normalize(real)
    end
    local parent = uv.fs_realpath(vim.fs.dirname(path))
    return parent and vim.fs.normalize(parent .. '/' .. vim.fs.basename(path))
end

---@param root string
---@param path string
---@return string?
local function real_path(root, path)
    if type(path) ~= 'string' or path == '' then
        return nil
    end
    if path:sub(1, 1) ~= '/' then
        if path:sub(1, 1) == '-' then
            return nil
        end
        path = root .. '/' .. path
    end
    local real = canonical(path)
    return real and vim.fs.normalize(path) == real and real or nil
end

---@param root string
---@param path string
---@return string?
local function relative(root, path)
    local prefix = root == '/' and '/' or root .. '/'
    if path:sub(1, #prefix) == prefix then
        return path:sub(#prefix + 1)
    end
    return nil
end

---@param stat table
---@param root string
---@return table
local function disk_identity(stat, root)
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

---@param identity table
---@param stat table?
---@return boolean
local function same_stat(identity, stat)
    return type(identity) == 'table'
        and stat ~= nil
        and stat.type == 'file'
        and identity.size == stat.size
        and identity.ino == stat.ino
        and identity.dev == stat.dev
        and identity.mtime_sec == stat.mtime.sec
        and identity.mtime_nsec == stat.mtime.nsec
        and identity.ctime_sec == stat.ctime.sec
        and identity.ctime_nsec == stat.ctime.nsec
end

---@param path string
---@return integer?, table?
local function loaded_buffer(path)
    local fallback
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_loaded(buf) then
            local name = api.nvim_buf_get_name(buf)
            if name ~= '' then
                if name == path then
                    return buf
                end
                if not fallback and canonical(name) == path then
                    fallback = buf
                end
            end
        end
    end
    return fallback
end

---@param buf integer
---@param path string
---@return boolean
local function buffer_usable(buf, path)
    return type(buf) == 'number'
        and buf == math.floor(buf)
        and api.nvim_buf_is_valid(buf)
        and api.nvim_buf_is_loaded(buf)
        and vim.bo[buf].buftype == ''
        and vim.bo[buf].modifiable
        and canonical(api.nvim_buf_get_name(buf)) == path
end

---@param lines string[]
---@param maximum integer
---@return integer?, boolean
local function line_bytes(lines, maximum)
    local bytes = 0
    for _, line in ipairs(lines) do
        if type(line) ~= 'string' or line:find '%z' then
            return nil, false
        end
        bytes = bytes + #line + 1
        if bytes > maximum then
            return nil, true
        end
    end
    return bytes, false
end

---@param entry bilayer.next_edit.WorkspaceIndexEntry?
---@return boolean
local function fresh(entry)
    if not entry then
        return false
    end
    local identity = entry.identity
    if identity.kind == 'overlay' then
        return false
    end
    local exists = uv.fs_stat(entry.path) ~= nil
    if identity.kind == 'buffer' then
        local buf = identity.bufnr
        return buffer_usable(buf, entry.path)
            and api.nvim_buf_get_changedtick(buf) == identity.changedtick
            and exists == identity.exists
    end
    return identity.kind == 'disk' and same_stat(identity, uv.fs_stat(entry.path)) and loaded_buffer(entry.path) == nil
end

---@param root string
---@param path string
---@return boolean
local function drop(root, path)
    local state = index[root]
    local entry = state and state.files[path]
    if not entry then
        return false
    end
    state.bytes = state.bytes - entry.bytes
    state.files[path] = nil
    for position, value in ipairs(state.order) do
        if value == path then
            table.remove(state.order, position)
            break
        end
    end
    if #state.order == 0 then
        index[root] = nil
        for position, value in ipairs(root_order) do
            if value == root then
                table.remove(root_order, position)
                break
            end
        end
    end
    return true
end

---@param root string
local function touch_root(root)
    for position, value in ipairs(root_order) do
        if value == root then
            table.remove(root_order, position)
            break
        end
    end
    root_order[#root_order + 1] = root
    while #root_order > max_roots do
        local oldest = table.remove(root_order, 1)
        index[oldest] = nil
    end
end

---@param job table
---@param build table
local function commit(job, build)
    local state = index[job.root]
    if not state then
        state = { files = {}, order = {}, bytes = 0 }
        index[job.root] = state
    end
    local previous = state.files[build.path]
    if previous then
        state.bytes = state.bytes - previous.bytes
        for position, value in ipairs(state.order) do
            if value == build.path then
                table.remove(state.order, position)
                break
            end
        end
    end
    entry_sequence = entry_sequence + 1
    local entry = {
        root = job.root,
        path = build.path,
        rel = build.rel,
        lines = build.lines,
        index = build.index,
        complete = not build.truncated,
        identity = build.identity,
        bytes = build.bytes,
        sequence = entry_sequence,
    }
    state.files[build.path] = entry
    state.order[#state.order + 1] = build.path
    state.bytes = state.bytes + entry.bytes
    staged_count = staged_count + 1
    job.staged = (job.staged or 0) + 1
    if build.path ~= job.target then
        job.accepted = job.accepted + 1
    end
    touch_root(job.root)
    while #state.order > job.settings.max_files or state.bytes > job.settings.max_bytes do
        local victim = table.remove(state.order, 1)
        if not victim then
            break
        end
        local removed = state.files[victim]
        state.files[victim] = nil
        if removed then
            state.bytes = state.bytes - removed.bytes
        end
    end
    if #state.order == 0 then
        index[job.root] = nil
    end
end

---@param job table
---@return boolean
local function close(job, reason)
    if job.finished then
        return false
    end
    job.finished = true
    jobs[job.id] = nil
    if job.reading then
        job.reading = false
    end
    local callback = job.on_done
    job.on_done = nil
    if callback then
        pcall(callback, {
            state = reason,
            id = job.id,
            root = job.root,
            staged = job.staged or 0,
            skipped = job.skipped or 0,
        })
    end
    return true
end

---@param job table
local function cancel(job)
    if job.finished then
        return
    end
    job.cancelled = true
    cancelled_count = cancelled_count + 1
    close(job, 'cancelled')
end

---@param job table
local function schedule(job)
    if job.finished then
        return
    end
    vim.schedule(function()
        if job.finished or jobs[job.id] ~= job then
            return
        end
        job.advance()
    end)
end

---@param job table
---@param deadline number
---@return boolean
local function build_index(job, deadline)
    local build = job.build
    local lines = build.lines
    local row = build.row
    while row < #lines do
        local line = lines[row + 1]
        local offset = 1
        while true do
            local first, last, word = line:find('([%a_][%w_]*)', offset)
            if not first then
                break
            end
            offset = last + 1
            if #word > 1 and not keywords[word] then
                local rows = build.index[word]
                if rows then
                    if #rows < max_rows_per_word and rows[#rows] ~= row + 1 then
                        rows[#rows + 1] = row + 1
                    end
                elseif build.words < max_words_per_file then
                    build.index[word] = { row + 1 }
                    build.words = build.words + 1
                else
                    build.truncated = true
                end
            end
        end
        row = row + 1
        if row % 64 == 0 and uv.hrtime() / 1e6 >= deadline then
            break
        end
    end
    build.row = row
    return row >= #lines
end

---@param job table
---@param build table
local function commit_if_current(job, build)
    local allowed_ok, allowed = pcall(policy.allowed, build.path, job.root, job.opts)
    if not allowed_ok or not allowed then
        return false
    end
    local identity = build.identity
    if identity.kind == 'buffer' then
        local buf = identity.bufnr
        if
            not buffer_usable(buf, build.path)
            or api.nvim_buf_get_changedtick(buf) ~= identity.changedtick
            or (uv.fs_stat(build.path) ~= nil) ~= identity.exists
        then
            return false
        end
    elseif identity.kind == 'disk' then
        if not same_stat(identity, uv.fs_stat(build.path)) or loaded_buffer(build.path) then
            return false
        end
    end
    if build.bytes > job.settings.max_bytes then
        return false
    end
    commit(job, build)
    return true
end

---@param job table
---@param build table
local function start_build(job, build)
    build.index = build.index or {}
    build.row = build.row or 0
    build.words = build.words or 0
    job.build = build
end

---@param job table
---@param path string
---@return boolean continue_now
local function begin(job, path)
    local maximum = math.min(job.settings.max_file_bytes, job.settings.max_bytes)
    local allowed_ok, allowed = pcall(policy.allowed, path, job.root, job.opts)
    if not allowed_ok or not allowed then
        skip(job)
        return true
    end
    local real = canonical(path)
    if not real or relative(job.root, real) == nil then
        skip(job)
        return true
    end
    local state = index[job.root]
    local existing = state and state.files[real]
    if fresh(existing) then
        job.accepted = job.accepted + 1
        return true
    end
    if existing then
        drop(job.root, real)
    end
    local buf = loaded_buffer(real)
    if buf then
        if not buffer_usable(buf, real) then
            skip(job)
            return true
        end
        local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
        local bytes, overflow = line_bytes(lines, maximum)
        if not bytes or overflow then
            skip(job)
            return true
        end
        start_build(job, {
            path = real,
            rel = relative(job.root, real),
            lines = lines,
            bytes = bytes,
            identity = {
                kind = 'buffer',
                root = job.root,
                bufnr = buf,
                changedtick = api.nvim_buf_get_changedtick(buf),
                exists = uv.fs_stat(real) ~= nil,
            },
        })
        return true
    end
    job.reading = true
    uv.fs_open(real, 'r', 438, function(open_error, fd)
        if open_error or not fd then
            vim.schedule(function()
                if job.finished then
                    return
                end
                job.reading = false
                skip(job)
                schedule(job)
            end)
            return
        end
        if job.finished then
            uv.fs_close(fd)
            return
        end
        uv.fs_fstat(fd, function(stat_error, stat)
            if job.finished then
                uv.fs_close(fd)
                return
            end
            if stat_error or not stat or stat.type ~= 'file' or stat.size > maximum then
                uv.fs_close(fd)
                vim.schedule(function()
                    if job.finished then
                        return
                    end
                    job.reading = false
                    skip(job)
                    schedule(job)
                end)
                return
            end
            uv.fs_read(fd, maximum + 1, 0, function(read_error, text)
                uv.fs_close(fd)
                vim.schedule(function()
                    if job.finished then
                        return
                    end
                    job.reading = false
                    if
                        read_error
                        or type(text) ~= 'string'
                        or #text > maximum
                        or text:find '%z'
                        or not same_stat(disk_identity(stat, job.root), uv.fs_stat(real))
                        or loaded_buffer(real) ~= nil
                    then
                        skip(job)
                        schedule(job)
                        return
                    end
                    text = text:gsub('\r\n', '\n')
                    local lines = vim.split(text, '\n', { plain = true })
                    if lines[#lines] == '' and #lines > 1 then
                        table.remove(lines)
                    end
                    local bytes, overflow = line_bytes(lines, maximum)
                    if not bytes or overflow then
                        skip(job)
                        schedule(job)
                        return
                    end
                    local identity = disk_identity(stat, job.root)
                    identity.hash = vim.fn.sha256(table.concat(lines, '\n'))
                    start_build(job, {
                        path = real,
                        rel = relative(job.root, real),
                        lines = lines,
                        bytes = bytes,
                        identity = identity,
                    })
                    schedule(job)
                end)
            end)
        end)
    end)
    return false
end

---@param job table
---@return boolean
local function advance(job)
    local deadline = uv.hrtime() / 1e6 + job.settings.slice_ms
    while not job.finished do
        if job.build then
            local complete = build_index(job, deadline)
            if not complete then
                schedule(job)
                return true
            end
            local build = job.build
            job.build = nil
            if not commit_if_current(job, build) then
                skip(job)
            end
        elseif job.current then
            start_build(job, job.current)
            job.current = nil
        else
            if job.reading then
                return true
            end
            if job.accepted >= job.settings.max_files then
                close(job, 'done')
                return true
            end
            local path = job.queue[job.head]
            if path == nil then
                close(job, 'done')
                return true
            end
            job.head = job.head + 1
            if not begin(job, path) then
                return true
            end
        end
        if uv.hrtime() / 1e6 >= deadline then
            break
        end
    end
    schedule(job)
    return true
end

---Configure the index.
---@param opts? table Whole next-edit configuration; reads `workspace_index`.
function M.setup(opts)
    config = type(opts) == 'table' and opts or {}
    M.reset()
end

---Stage the snapshot file and the requested paths in small slices.
---
---The snapshot text wins over its buffer or disk copy. Every path is checked
---with the policy before it is read. A new call for a root stops the older job
---for that root and keeps entries that are still current.
---
---@param snapshot bilayer.NextEditSnapshot
---@param paths string[] Absolute or root-relative candidate paths.
---@param opts? table Whole next-edit configuration.
---@param on_done? fun(result: {state: string, id: integer, root: string, staged: integer, skipped: integer})
---@return bilayer.next_edit.WorkspaceIndexJob? job
function M.stage(snapshot, paths, opts, on_done)
    local active = settings(opts)
    if not active.enable or active.max_files == 0 or type(snapshot) ~= 'table' then
        return nil
    end
    if
        type(snapshot.root) ~= 'string'
        or type(snapshot.path) ~= 'string'
        or type(snapshot.lines) ~= 'table'
        or not vim.islist(snapshot.lines)
    then
        return nil
    end
    local root = canonical(snapshot.root)
    local target = canonical(snapshot.path)
    if not root or not target or relative(root, target) == nil then
        return nil
    end
    if
        snapshot.replay == true
        or not buffer_usable(snapshot.bufnr, target)
        or api.nvim_buf_get_changedtick(snapshot.bufnr) ~= snapshot.changedtick
        or not vim.deep_equal(api.nvim_buf_get_lines(snapshot.bufnr, 0, -1, false), snapshot.lines)
    then
        return nil
    end
    local allowed_ok, allowed = pcall(policy.allowed, target, root, opts or config)
    if not allowed_ok or not allowed then
        return nil
    end
    local maximum = math.min(active.max_file_bytes, active.max_bytes)
    local bytes, overflow = line_bytes(snapshot.lines, maximum)
    if not bytes or overflow then
        return nil
    end

    for _, running in pairs(jobs) do
        if running.root == root then
            cancel(running)
        end
    end
    local running = {}
    for _, value in pairs(jobs) do
        running[#running + 1] = value
    end
    table.sort(running, function(a, b)
        return a.id < b.id
    end)
    while #running >= max_roots do
        cancel(table.remove(running, 1))
    end

    local identity = {
        kind = 'buffer',
        root = root,
        bufnr = snapshot.bufnr,
        changedtick = snapshot.changedtick,
        exists = uv.fs_stat(target) ~= nil,
    }

    job_sequence = job_sequence + 1
    local job = {
        id = job_sequence,
        root = root,
        opts = opts or config,
        settings = active,
        target = target,
        accepted = 0,
        queue = {},
        head = 1,
        on_done = on_done,
        current = {
            path = target,
            rel = relative(root, target),
            lines = vim.deepcopy(snapshot.lines),
            bytes = bytes,
            identity = identity,
        },
    }
    job.advance = function()
        advance(job)
    end
    job.cancel = function()
        cancel(job)
    end
    job.finished = false
    jobs[job.id] = job

    local seen = { [target] = true }
    local max_attempts = math.min(256, active.max_files * 12)
    for _, value in ipairs(paths or {}) do
        if #job.queue >= max_attempts then
            break
        end
        local path = type(value) == 'string' and value or nil
        if path and path:sub(1, 1) ~= '/' then
            path = root .. '/' .. path
        end
        local absolute = path and canonical(path) or nil
        if
            absolute
            and vim.fs.normalize(path) == absolute
            and absolute ~= target
            and not seen[absolute]
            and relative(root, absolute)
        then
            seen[absolute] = true
            job.queue[#job.queue + 1] = absolute
        end
    end
    schedule(job)
    return job
end

---Read one staged entry.
---
---The path may be absolute or relative to the root. Returns nil when the entry
---is absent, belongs to another root, or no longer matches its buffer or disk
---version. A stale entry is dropped. Treat the returned table as read-only.
---
---@param root string
---@param path string
---@param opts? table Whole next-edit configuration.
---@return bilayer.next_edit.WorkspaceIndexEntry?
function M.lookup(root, path, opts)
    if not settings(opts).enable then
        return nil
    end
    local real_root = canonical(root)
    local target = real_root and real_path(real_root, path) or nil
    if not real_root or not target then
        return nil
    end
    local state = index[real_root]
    local entry = state and state.files[target]
    if not entry then
        return nil
    end
    local allowed_ok, allowed = pcall(policy.allowed, target, real_root, opts or config)
    if not allowed_ok or not allowed or not fresh(entry) then
        drop(real_root, target)
        return nil
    end
    return entry
end

---Drop one entry, or every entry for a root, and stop that root's staging job.
---The path may be absolute or relative to the root.
---@param root string
---@param path? string
---@return boolean changed
function M.invalidate(root, path)
    local real_root = canonical(root)
    if not real_root then
        return false
    end
    local ids = {}
    for id in pairs(jobs) do
        ids[#ids + 1] = id
    end
    for _, id in ipairs(ids) do
        local job = jobs[id]
        if job and job.root == real_root then
            cancel(job)
        end
    end
    if path ~= nil then
        local target = real_path(real_root, path)
        return target ~= nil and drop(real_root, target)
    end
    local had = index[real_root] ~= nil
    index[real_root] = nil
    for position, value in ipairs(root_order) do
        if value == real_root then
            table.remove(root_order, position)
            break
        end
    end
    return had
end

---Stop all staging jobs and drop every entry. Configuration is kept.
function M.reset()
    local ids = {}
    for id in pairs(jobs) do
        ids[#ids + 1] = id
    end
    for _, id in ipairs(ids) do
        local job = jobs[id]
        if job then
            close(job, 'reset')
        end
    end
    index = {}
    root_order = {}
    entry_sequence = 0
    staged_count = 0
    skipped_count = 0
    cancelled_count = 0
end

---@return {state: string, roots: integer, files: integer, bytes: integer, jobs: integer, staged: integer, skipped: integer, cancelled: integer}
function M.stats()
    local files, bytes = 0, 0
    for _, state in pairs(index) do
        files = files + #state.order
        bytes = bytes + state.bytes
    end
    local count = 0
    for _ in pairs(jobs) do
        count = count + 1
    end
    return {
        state = count > 0 and 'staging' or 'idle',
        roots = #root_order,
        files = files,
        bytes = bytes,
        jobs = count,
        staged = staged_count,
        skipped = skipped_count,
        cancelled = cancelled_count,
    }
end

return M
