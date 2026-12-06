local M = {}
local uv = vim.uv or vim.loop

---@type table<string, {allowed:boolean, expires:number, version:string}>
local ignore_cache = {}
local ignore_cache_size = 0

---@class bilayer.IgnoreSources
---@field files string[]
---@field version string
---@field environment string
---@field valid boolean
---@field expires number
local source_cache = {} ---@type table<string, bilayer.IgnoreSources>
local source_cache_size = 0

---@param path string
---@return string?
local function canonical(path)
    local resolved = uv.fs_realpath(path)
    if resolved then
        return vim.fs.normalize(resolved)
    end
    if uv.fs_lstat(path) then
        return nil
    end
    local suffix = {}
    local parent = path
    while not resolved do
        local next_parent = vim.fs.dirname(parent)
        if not next_parent or next_parent == parent then
            return nil
        end
        table.insert(suffix, 1, vim.fs.basename(parent))
        parent = next_parent
        resolved = uv.fs_realpath(parent)
        if not resolved and uv.fs_lstat(parent) then
            return nil
        end
    end
    local stat = uv.fs_stat(resolved)
    if not stat or stat.type ~= 'directory' then
        return nil
    end
    return vim.fs.normalize(resolved .. '/' .. table.concat(suffix, '/'))
end

---@param path any
---@return boolean
local function valid_path(path)
    return type(path) == 'string'
        and path:sub(1, 1) == '/'
        and not path:find '[%z\r\n]'
        and not path:find('://', 1, true)
        and not ('/' .. path .. '/'):find('/../', 1, true)
end

---@param path string
---@return boolean
local function private(path)
    for component in path:lower():gmatch '[^/]+' do
        if
            component == '.env'
            or component:match '^%.env%.'
            or component == '.git'
            or component == '.ssh'
            or component == '.gnupg'
            or component == '.aws'
            or component == '.azure'
            or component == '.kube'
            or component == '.netrc'
            or component == '.npmrc'
            or component == '.pypirc'
            or component == 'credentials'
            or component == 'credentials.json'
            or component == 'secrets'
            or component:match '^secrets?%.'
            or component:match '^id_[re]?[ds][a-z0-9]*$'
            or component:match '%.pem$'
            or component:match '%.key$'
            or component:match '%.p12$'
            or component:match '%.pfx$'
        then
            return true
        end
    end
    return false
end

---@param files string[]
---@return string
local function source_version(files)
    local version = {}
    for _, file in ipairs(files) do
        version[#version + 1] = file
        for _, stat in ipairs { uv.fs_lstat(file) or false, uv.fs_stat(file) or false } do
            if stat then
                version[#version + 1] = table.concat({
                    stat.type,
                    stat.ino,
                    stat.size,
                    stat.mtime.sec,
                    stat.mtime.nsec,
                    stat.ctime.sec,
                    stat.ctime.nsec,
                }, ':')
            else
                version[#version + 1] = 'missing'
            end
        end
    end
    return table.concat(version, '\000')
end

---@param root string
---@param args string[]
---@param deadline number
---@return integer?, string?
local function git_read(root, args, deadline)
    local remaining = math.floor(deadline - uv.hrtime() / 1e6)
    if remaining < 1 then
        return nil
    end
    local command = { 'git', '-C', root }
    vim.list_extend(command, args)
    local chunks, bytes, overflow = {}, 0, false
    local process
    local ok, result = pcall(function()
        process = vim.system(command, {
            text = true,
            timeout = remaining,
            stdout = function(err, data)
                if err then
                    overflow = true
                elseif data then
                    bytes = bytes + #data
                    if bytes <= 32768 then
                        chunks[#chunks + 1] = data
                    else
                        overflow = true
                        if process then
                            process:kill(15)
                        end
                    end
                end
            end,
            stderr = function() end,
        })
        return process:wait(remaining)
    end)
    if not ok or overflow or uv.hrtime() / 1e6 > deadline then
        return nil
    end
    return result.code, table.concat(chunks)
end

---@param root string
---@param git_root string
---@param deadline number
---@return bilayer.IgnoreSources?
local function git_sources(root, git_root, deadline)
    local environment = {}
    for _, key in ipairs {
        'HOME',
        'XDG_CONFIG_HOME',
        'GIT_DIR',
        'GIT_COMMON_DIR',
        'GIT_WORK_TREE',
        'GIT_CONFIG',
        'GIT_CONFIG_SYSTEM',
        'GIT_CONFIG_GLOBAL',
        'GIT_CONFIG_NOSYSTEM',
        'GIT_CONFIG_PARAMETERS',
        'GIT_CONFIG_COUNT',
    } do
        environment[#environment + 1] = key .. '=' .. (vim.env[key] or '')
    end
    local count = tonumber(vim.env.GIT_CONFIG_COUNT or '0')
    if vim.env.GIT_CONFIG or not count or count < 0 or count > 32 or count ~= math.floor(count) then
        return nil
    end
    for index = 0, count - 1 do
        environment[#environment + 1] = vim.env['GIT_CONFIG_KEY_' .. index] or ''
        environment[#environment + 1] = vim.env['GIT_CONFIG_VALUE_' .. index] or ''
    end
    local signature = vim.fn.sha256(table.concat(environment, '\000'))
    local cached = source_cache[root]
    if cached and cached.environment == signature and cached.version == source_version(cached.files) then
        if cached.valid or cached.expires > uv.hrtime() / 1e6 then
            return cached
        end
    end
    if source_cache_size >= 32 then
        source_cache = {}
        source_cache_size = 0
    end
    local files, seen = {}, {}
    local supported, transient = true, false
    local function add(path)
        if not valid_path(path) or #path > 4096 then
            supported = false
            return
        end
        path = vim.fs.normalize(path)
        if not seen[path] then
            if #files >= 128 then
                supported = false
                return
            end
            seen[path] = true
            files[#files + 1] = path
        end
    end
    local home = vim.env.HOME or uv.os_homedir()
    add(git_root .. '/.git')
    add '/etc/gitconfig'
    if home then
        add(home .. '/.gitconfig')
        local xdg = vim.env.XDG_CONFIG_HOME
        if not xdg or xdg == '' then
            xdg = home .. '/.config'
        end
        add(xdg .. '/git/config')
        add(xdg .. '/git/ignore')
    end
    for _, key in ipairs { 'GIT_CONFIG_SYSTEM', 'GIT_CONFIG_GLOBAL' } do
        if vim.env[key] then
            add(vim.env[key])
        end
    end
    local code, directories =
        git_read(root, { 'rev-parse', '--path-format=absolute', '--git-dir', '--git-common-dir' }, deadline)
    transient = transient or code == nil
    if code == 0 and directories then
        local paths = vim.split(directories, '\n', { plain = true, trimempty = true })
        if #paths ~= 2 then
            supported = false
        else
            for _, directory in ipairs(paths) do
                add(directory .. '/config')
                add(directory .. '/config.worktree')
                add(directory .. '/info/exclude')
                add(directory .. '/commondir')
                add(directory .. '/HEAD')
            end
        end
    else
        supported = false
    end
    local function config_path(value, origin)
        if value:sub(1, 2) == '~/' and home then
            return home .. value:sub(2)
        elseif value:sub(1, 1) == '~' or value:find '%%%(prefix%)' or value == '' then
            supported = false
            return nil
        elseif value:sub(1, 1) == '/' then
            return value
        elseif origin then
            return vim.fs.dirname(origin) .. '/' .. value
        end
        supported = false
    end
    local config_code, config =
        git_read(root, { 'config', '--null', '--show-origin', '--includes', '--list' }, deadline)
    transient = transient or config_code == nil
    if config_code == 0 and config then
        local tokens = vim.split(config, '\000', { plain = true })
        if tokens[#tokens] ~= '' or #tokens % 2 ~= 1 then
            supported = false
        else
            for index = 1, #tokens - 1, 2 do
                local origin, entry = tokens[index], tokens[index + 1]
                local origin_path
                if origin:sub(1, 5) == 'file:' then
                    origin_path = origin:sub(6)
                    if origin_path:sub(1, 1) ~= '/' then
                        origin_path = root .. '/' .. origin_path
                    end
                    add(origin_path)
                elseif origin ~= 'command line:' then
                    supported = false
                end
                local key, value = entry:match '^([^\n]+)\n(.*)$'
                if not key then
                    key, value = entry, ''
                end
                key = key:lower()
                if key == 'include.path' or key:match '^includeif%..*%.path$' then
                    local included = config_path(value, origin_path)
                    if included then
                        add(included)
                    end
                end
            end
        end
    else
        supported = false
    end
    local excludes_code, excludes = git_read(root, { 'config', '--path', '--get', 'core.excludesFile' }, deadline)
    transient = transient or excludes_code == nil
    if excludes_code == 0 and excludes then
        local path = excludes:gsub('\n$', '')
        if path:sub(1, 1) ~= '/' then
            path = root .. '/' .. path
        end
        add(path)
    elseif excludes_code ~= 1 then
        supported = false
    end
    table.sort(files)
    local sources = {
        files = files,
        version = source_version(files),
        environment = signature,
        valid = supported,
        expires = uv.hrtime() / 1e6 + 2000,
    }
    if not transient then
        if not source_cache[root] then
            source_cache_size = source_cache_size + 1
        end
        source_cache[root] = sources
    end
    return sources
end

---@param path string
---@param root string
---@param deadline number
---@return string?, string?, boolean
local function ignore_version(path, root, deadline)
    local git_root = vim.fs.root(root, '.git')
    local boundary = git_root or root
    local files, base = {}, ''
    if git_root then
        local sources = git_sources(root, git_root, deadline)
        if not sources or not sources.valid then
            return nil, git_root, true
        end
        base = sources.version
    end
    local has_ignore = false
    local parent = vim.fs.dirname(path)
    while parent do
        if #files >= 128 then
            return nil, git_root, true
        end
        files[#files + 1] = parent .. '/.gitignore'
        has_ignore = has_ignore or uv.fs_stat(parent .. '/.gitignore') ~= nil
        if parent == boundary then
            break
        end
        local next_parent = vim.fs.dirname(parent)
        if next_parent == parent then
            break
        end
        parent = next_parent
    end
    return base .. '\000' .. source_version(files), git_root, has_ignore
end

---Return the current Git ignore source identity for a directory's file.
---@param path string Absolute path under root.
---@param root string Absolute workspace root.
---@return string?
function M.ignore_version(path, root)
    if not valid_path(path) or not valid_path(root) then
        return nil
    end
    local real_root = uv.fs_realpath(root)
    if not real_root then
        return nil
    end
    return ignore_version(vim.fs.normalize(path), vim.fs.normalize(real_root), uv.hrtime() / 1e6 + 60)
end

---@param path string
---@param root string
---@return boolean
local function not_ignored(path, root)
    local key = root .. '\000' .. path
    local now = uv.hrtime() / 1e6
    local deadline = now + 60
    local version, git_root, has_ignore = ignore_version(path, root, deadline)
    if not version then
        return false
    end
    ---@type {allowed:boolean, expires:number, version:string}?
    local cached = ignore_cache[key]
    if cached and cached.expires > now and cached.version == version then
        return cached.allowed
    end
    if ignore_cache_size >= 256 then
        ignore_cache = {}
        ignore_cache_size = 0
        cached = nil
    end
    local allowed = true
    if git_root then
        local code = git_read(root, { 'check-ignore', '--no-index', '--quiet', '--', path }, deadline)
        if code == nil then
            return false
        end
        local current_version = ignore_version(path, root, deadline)
        if not current_version then
            return false
        end
        allowed = code == 1 and version == current_version
    elseif has_ignore then
        allowed = false
    end
    if not cached then
        ignore_cache_size = ignore_cache_size + 1
    end
    ignore_cache[key] = { allowed = allowed, expires = now + 2000, version = version }
    return allowed
end

---@param path string
---@param root string
---@param opts? table
---@param bufnr? integer
---@return table?, string?
local function inspect(path, root, opts, bufnr)
    opts = opts or {}
    if not valid_path(path) or not valid_path(root) then
        return nil, 'invalid_path'
    end
    path, root = vim.fs.normalize(path), vim.fs.normalize(root)
    if private(path) then
        return nil, 'privacy_denied'
    end
    local real_path, real_root = canonical(path), uv.fs_realpath(root)
    local root_stat = real_root and uv.fs_stat(real_root)
    if not real_path or not real_root or not root_stat or root_stat.type ~= 'directory' then
        return nil, 'invalid_path'
    end
    real_root = vim.fs.normalize(real_root)
    local prefix = real_root == '/' and '/' or real_root .. '/'
    if real_path == real_root or real_path:sub(1, #prefix) ~= prefix then
        return nil, 'invalid_path'
    end
    if private(real_path) then
        return nil, 'privacy_denied'
    end
    local stat = uv.fs_stat(real_path)
    if stat and stat.type ~= 'file' then
        return nil, 'invalid_path'
    end
    if not not_ignored(path, real_root) or (path ~= real_path and not not_ignored(real_path, real_root)) then
        return nil, 'privacy_denied'
    end
    local predicates = opts.enable_predicates or {}
    if type(predicates) ~= 'table' or not vim.islist(predicates) then
        return nil, 'privacy_denied'
    end
    if not bufnr then
        for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_loaded(candidate) then
                local name = vim.api.nvim_buf_get_name(candidate)
                if name ~= '' and canonical(name) == real_path then
                    bufnr = candidate
                    break
                end
            end
        end
    end
    if bufnr and (not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr)) then
        return nil, 'invalid_snapshot'
    end
    for _, predicate in ipairs(predicates) do
        if type(predicate) ~= 'function' or not bufnr then
            return nil, 'privacy_denied'
        end
        local ok, result = pcall(predicate, bufnr)
        if not ok or not result then
            return nil, 'privacy_denied'
        end
    end
    if bufnr then
        if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
            return nil, 'invalid_snapshot'
        end
        if vim.bo[bufnr].buftype ~= '' or not vim.bo[bufnr].modifiable then
            return nil, 'privacy_denied'
        end
        if canonical(vim.api.nvim_buf_get_name(bufnr)) ~= real_path then
            return nil, 'stale_snapshot'
        end
    end
    if canonical(path) ~= real_path or uv.fs_realpath(root) ~= real_root then
        return nil, 'invalid_path'
    end
    local current_stat = uv.fs_stat(real_path)
    if current_stat and current_stat.type ~= 'file' then
        return nil, 'invalid_path'
    end
    return { path = real_path, root = real_root }
end

---@param bufnr integer
---@param opts? table
---@return table?, string?
function M.check(bufnr, opts)
    opts = opts or {}
    if
        type(bufnr) ~= 'number'
        or bufnr <= 0
        or bufnr >= math.huge
        or bufnr ~= math.floor(bufnr)
        or not vim.api.nvim_buf_is_valid(bufnr)
        or not vim.api.nvim_buf_is_loaded(bufnr)
    then
        return nil, 'invalid_snapshot'
    end
    if vim.bo[bufnr].buftype ~= '' or not vim.bo[bufnr].modifiable then
        return nil, 'privacy_denied'
    end
    local path = vim.api.nvim_buf_get_name(bufnr)
    if not valid_path(path) then
        return nil, 'invalid_path'
    end
    local root = opts.root or vim.fs.root(path, '.git') or uv.cwd()
    if not root then
        return nil, 'invalid_path'
    end
    local identity, err = inspect(path, root, opts, bufnr)
    if not identity then
        return nil, err
    end
    local current_root = opts.root or vim.fs.root(vim.api.nvim_buf_get_name(bufnr), '.git') or uv.cwd()
    if not current_root or uv.fs_realpath(current_root) ~= identity.root then
        return nil, 'stale_snapshot'
    end
    return identity
end

---@param path string
---@param root string
---@param opts? table
---@return boolean
function M.allowed(path, root, opts)
    return inspect(path, root, opts) ~= nil
end

return M
