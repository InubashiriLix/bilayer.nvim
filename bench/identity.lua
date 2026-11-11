-- Content identities for offline benchmark pairing.
local M = {}
local pairing = require 'pairing'

---@param value any
---@param active table?
---@return string
local function canonical(value, active)
    if value == vim.NIL then
        return 'null'
    end
    local kind = type(value)
    if kind == 'table' and next(value) == nil and getmetatable(value) == getmetatable(vim.empty_dict()) then
        return 'object:{}'
    end
    if kind == 'nil' or kind == 'boolean' or kind == 'number' or kind == 'string' then
        return kind .. ':' .. vim.json.encode(value)
    end
    active = active or {}
    if active[value] then
        error 'cyclic identity value'
    end
    active[value] = true
    local rows = {}
    if kind == 'table' then
        if getmetatable(value) ~= nil then
            error 'identity tables must not have metatables'
        end
        for key, item in pairs(value) do
            if type(key) ~= 'string' and type(key) ~= 'number' then
                error 'unsupported identity key'
            end
            rows[#rows + 1] = canonical(key, active) .. '=' .. canonical(item, active)
        end
        table.sort(rows)
    elseif kind == 'function' then
        local info = debug.getinfo(value, 'S')
        if info.what == 'C' then
            error 'native callbacks cannot be identified'
        end
        rows[1] = pairing.hash(string.dump(value, true))
        local index = 1
        while true do
            local name, item = debug.getupvalue(value, index)
            if not name then
                break
            end
            rows[#rows + 1] = name .. '=' .. canonical(item, active)
            index = index + 1
        end
        if getfenv(value) ~= _G then
            error 'custom callback environments cannot be identified'
        end
    else
        error('unsupported identity value: ' .. kind)
    end
    active[value] = nil
    return kind .. '{' .. table.concat(rows, ';') .. '}'
end

---@param value any
---@return string
function M.value_hash(value)
    return pairing.hash(canonical(value))
end

---@class bench.TreeOptions
---@field implementation? boolean
---@field exclude? table<string, boolean> Absolute paths to omit.
---@field max_bytes? integer
---@field max_files? integer

--- Hash regular files without following symbolic links.
---@param root string
---@param opts? bench.TreeOptions
---@return string
function M.tree_hash(root, opts)
    opts = opts or {}
    root = assert(vim.uv.fs_realpath(root), 'identity root does not exist')
    local rows, total_bytes, total_files = {}, 0, 0
    local function walk(dir, relative)
        local scan = assert(vim.uv.fs_scandir(dir), 'cannot read identity directory')
        while true do
            local name, kind = vim.uv.fs_scandir_next(scan)
            if not name then
                break
            end
            local path = dir .. '/' .. name
            local rel = relative == '' and name or relative .. '/' .. name
            if name ~= '.git' and name ~= 'target' and not (opts.exclude or {})[path] then
                if kind == 'link' then
                    error 'symbolic input links cannot be identified'
                elseif kind == 'directory' then
                    walk(path, rel)
                elseif not opts.implementation or name:match '%.lua$' or name:match '%.py$' then
                    if
                        name:match '^%.env'
                        or name:lower():match 'credential'
                        or name:match '%.pem$'
                        or name:match '^id_[re]'
                    then
                        error 'sensitive input file is not read'
                    end
                    if kind ~= 'file' then
                        error 'non-regular input file cannot be identified'
                    end
                    local stat = assert(vim.uv.fs_stat(path), 'cannot stat identity file')
                    total_files = total_files + 1
                    total_bytes = total_bytes + stat.size
                    if
                        total_files > (opts.max_files or 20000)
                        or total_bytes > (opts.max_bytes or 128 * 1024 * 1024)
                    then
                        error 'input identity exceeds its file or byte budget'
                    end
                    local fd = assert(vim.uv.fs_open(path, 'r', 438), 'cannot open identity file')
                    local data = vim.uv.fs_read(fd, stat.size, 0)
                    vim.uv.fs_close(fd)
                    assert(data and #data == stat.size, 'cannot read complete identity file')
                    rows[#rows + 1] = canonical(rel) .. '=' .. pairing.hash(data)
                end
            end
        end
    end
    walk(root, '')
    table.sort(rows)
    return pairing.hash(table.concat(rows, '\n'))
end

--- Hash project files and the resolved Cargo package sources without network access.
---@param project string
---@param exclude? table<string, boolean>
---@return string
function M.input_hash(project, exclude)
    local result = vim.system({ 'cargo', 'metadata', '--offline', '--locked', '--format-version', '1' }, {
        cwd = project,
        text = true,
        timeout = 20000,
        env = { CARGO_NET_OFFLINE = 'true', RUSTUP_AUTO_INSTALL = '0', RUSTUP_NO_UPDATE_CHECK = '1' },
    }):wait()
    assert(result.code == 0 and result.stdout, 'offline Cargo dependency metadata is unavailable')
    local metadata = vim.json.decode(result.stdout)
    assert(
        type(metadata) == 'table' and type(metadata.packages) == 'table' and #metadata.packages > 0,
        'invalid Cargo dependency metadata'
    )
    local roots = { [assert(vim.uv.fs_realpath(project))] = true }
    if metadata.workspace_root then
        roots[assert(vim.uv.fs_realpath(metadata.workspace_root))] = true
    end
    for _, package in ipairs(metadata.packages) do
        local path = assert(vim.uv.fs_realpath(vim.fs.dirname(package.manifest_path)), 'missing Cargo package source')
        roots[path] = true
    end
    local rows = { M.value_hash(metadata) }
    for root in pairs(roots) do
        rows[#rows + 1] = root .. '=' .. M.tree_hash(root, { exclude = exclude })
    end
    table.sort(rows)
    return pairing.hash(table.concat(rows, '\n'))
end

--- Hash effective request and context settings without evaluating API-key sources.
---@param config table
---@param options table
---@param settings table
---@return string
function M.config_hash(config, options, settings)
    local request_options = {}
    for key, value in pairs(options) do
        if key ~= 'api_key' then
            request_options[key] = value
        end
    end
    local providers = vim.deepcopy(config.context_providers)
    if providers.lsp then
        providers.lsp.enable = nil
    end
    return M.value_hash {
        provider = config.provider,
        context_window = config.context_window,
        context_ratio = config.context_ratio,
        context_providers = providers,
        n_completions = config.n_completions,
        before_cursor_filter_length = config.before_cursor_filter_length,
        after_cursor_filter_length = config.after_cursor_filter_length,
        options = request_options,
        settings = settings,
    }
end

--- Capture identities, leaving failed fields absent.
---@param project string
---@param repo string
---@param config table
---@param options table
---@param settings table
---@param exclude? table<string, boolean>
---@return table
function M.capture(project, repo, config, options, settings, exclude)
    local captured, errors = {}, {}
    for _, item in ipairs {
        {
            'input_manifest_hash',
            function()
                return M.input_hash(project, exclude)
            end,
        },
        {
            'context_config_hash',
            function()
                return M.config_hash(config, options, settings)
            end,
        },
        {
            'implementation_hash',
            function()
                return M.value_hash {
                    lua = M.tree_hash(repo .. '/lua', { implementation = true }),
                    bench = M.tree_hash(repo .. '/bench', { implementation = true, exclude = exclude }),
                    plugin = vim.fn.isdirectory(repo .. '/plugin') == 1
                            and M.tree_hash(repo .. '/plugin', { implementation = true })
                        or '',
                }
            end,
        },
    } do
        local ok, value = pcall(item[2])
        if ok then
            captured[item[1]] = value
        else
            errors[#errors + 1] = item[1] .. ': unavailable'
        end
    end
    captured.identity_errors = errors
    return captured
end

return M
