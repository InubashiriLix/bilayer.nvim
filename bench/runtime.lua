-- Bounded local runtime evidence for the Rust benchmark.
local M = {}

---@class bench.RuntimePlan
---@field project string
---@field commands table<string, string[]> Immutable commands; materialize argv with `{ command[1] }`.
---@field parser_path? string

---@class bench.RuntimeCapture
---@field runtime_manifest? table
---@field runtime_manifest_hash? string
---@field identity_errors string[]

local identity = require 'identity'
local uv = vim.uv
local plans = setmetatable({}, { __mode = 'k' })
local loaded_parser
local limits = {
    processes = 16,
    output = 16384,
    files = 16000,
    file_bytes = 256 * 1024 * 1024,
    bytes = 512 * 1024 * 1024,
    ns = 30e9,
}

--- The nearest ancestor directory of `file` that contains a Cargo.toml.
--- Falls back to `fallback` when no ancestor has one.
---@param file string
---@param fallback string
---@return string
function M.lsp_root(file, fallback)
    local dir = vim.fs.dirname(vim.fs.normalize(file))
    while dir ~= '' and dir ~= '.' do
        if uv.fs_stat(dir .. '/Cargo.toml') then
            return dir
        end
        local parent = vim.fs.dirname(dir)
        if parent == dir then
            break
        end
        dir = parent
    end
    return vim.fs.normalize(fallback)
end

--- The sorted LSP roots that serve the given files, one entry per root.
---@param cases { file: string }[]
---@param fallback string
---@return string[]
function M.roots(cases, fallback)
    local seen, roots = {}, {}
    for _, case in ipairs(cases) do
        local root = M.lsp_root(case.file, fallback)
        if not seen[root] then
            seen[root] = true
            roots[#roots + 1] = root
        end
    end
    table.sort(roots)
    return roots
end

---@param code string
---@param detail string
local function reject(code, detail)
    error(code .. ': ' .. detail, 0)
end

---@param state table
local function budget(state)
    if uv.hrtime() - state.started > limits.ns then
        reject('RUNTIME_BUDGET', 'snapshot time limit')
    end
end

---@return table
local function snapshot_state()
    return { started = uv.hrtime(), processes = 0, files = 0, enumerated = 0, bytes = 0, cache = {}, stamps = {} }
end

---@param stat table
---@return table
local function stamp(stat)
    return { stat.type, stat.dev, stat.ino, stat.size, stat.mode, stat.mtime, stat.ctime }
end

---@param path string
---@param state table
---@return string
local function terminal(path, state)
    local current = vim.fs.normalize(path)
    local seen = {}
    for hop = 0, 16 do
        budget(state)
        if seen[current] then
            reject('RUNTIME_RESOLVE', 'artifact symlink loop')
        end
        seen[current] = true
        local stat = uv.fs_lstat(current)
        if not stat then
            reject('RUNTIME_UNREADABLE', 'artifact is missing or unreadable')
        end
        ---@cast stat -nil
        local target = stat.type == 'link' and uv.fs_readlink(current) or nil
        local observed = { stat = stamp(stat), target = target }
        if state.expected and not vim.deep_equal(state.expected[current], observed) then
            reject('RUNTIME_CHANGED', 'pinned artifact changed')
        end
        state.stamps[current] = observed
        if stat.type ~= 'link' then
            if stat.type ~= 'file' then
                reject('RUNTIME_UNSUPPORTED', 'artifact is not a regular file')
            end
            return assert(uv.fs_realpath(current))
        end
        if hop == 16 or not target then
            reject('RUNTIME_RESOLVE', 'artifact symlink hop limit')
        end
        ---@cast target -nil
        current = vim.fs.normalize(target:sub(1, 1) == '/' and target or vim.fs.dirname(current) .. '/' .. target)
    end
    error 'unreachable'
end

---@param path string
---@param state table
---@return table
local function artifact(path, state)
    state.enumerated = state.enumerated + 1
    if state.enumerated > limits.files then
        reject('RUNTIME_BUDGET', 'artifact enumeration limit')
    end
    local real = terminal(path, state)
    local cached = state.cache[real]
    if not cached then
        local before = uv.fs_stat(real)
        if not before or before.type ~= 'file' then
            reject('RUNTIME_UNREADABLE', 'artifact stat failed')
        end
        ---@cast before -nil
        state.files = state.files + 1
        state.bytes = state.bytes + before.size
        if state.files > limits.files or before.size > limits.file_bytes or state.bytes > limits.bytes then
            reject('RUNTIME_BUDGET', 'artifact file or byte limit')
        end
        local fd = uv.fs_open(real, 'r', 0)
        if not fd then
            reject('RUNTIME_UNREADABLE', 'artifact open failed')
        end
        ---@cast fd -nil
        local data = uv.fs_read(fd, before.size, 0)
        local after_fd = uv.fs_fstat(fd)
        uv.fs_close(fd)
        local after = uv.fs_stat(real)
        if not data or #data ~= before.size then
            reject('RUNTIME_UNREADABLE', 'artifact read was incomplete')
        end
        if
            not after
            or not after_fd
            or not vim.deep_equal(stamp(before), stamp(after))
            or not vim.deep_equal(stamp(before), stamp(after_fd))
        then
            reject('RUNTIME_CHANGED', 'artifact changed while reading')
        end
        ---@cast data -nil
        ---@cast after -nil
        cached = { sha256 = vim.fn.sha256(data), native = data:sub(1, 4) == '\127ELF' }
        state.cache[real] = cached
        state.stamps[real] = { stat = stamp(after) }
        budget(state)
    end
    return { entry_path = path, resolved_path = real, sha256 = cached.sha256, native = cached.native }
end

---@param root string
---@param state table
---@return table
local function source_tree(root, state)
    local rows, count = {}, 0
    local root_stat, _, stat_code = uv.fs_lstat(root)
    if not root_stat then
        if stat_code ~= 'ENOENT' then
            reject('RUNTIME_UNREADABLE', 'source root is unreadable')
        end
        return { path = root, present = false }
    end
    if root_stat.type ~= 'directory' then
        reject('RUNTIME_UNSUPPORTED', 'source root is not a directory')
    end
    local function walk(dir, relative)
        budget(state)
        local before = uv.fs_stat(dir)
        local scan = uv.fs_scandir(dir)
        if not scan or not before then
            reject('RUNTIME_UNREADABLE', 'source directory is unreadable')
        end
        ---@cast before -nil
        ---@cast scan -nil
        local names = {}
        while true do
            local name, kind = uv.fs_scandir_next(scan)
            if not name then
                break
            end
            names[#names + 1] = { name, kind }
            state.enumerated = state.enumerated + 1
            if state.enumerated > limits.files then
                reject('RUNTIME_BUDGET', 'source enumeration limit')
            end
        end
        table.sort(names, function(a, b)
            return a[1] < b[1]
        end)
        for _, item in ipairs(names) do
            local path = dir .. '/' .. item[1]
            local rel = relative .. item[1]
            if item[2] == 'directory' then
                walk(path, rel .. '/')
            elseif item[2] == 'file' then
                local file = artifact(path, state)
                count = count + 1
                if count > limits.files then
                    reject('RUNTIME_BUDGET', 'source enumeration limit')
                end
                rows[#rows + 1] = { path = rel, resolved_path = file.resolved_path, sha256 = file.sha256 }
            else
                reject('RUNTIME_UNSUPPORTED', 'source tree entry is not a regular file or directory')
            end
        end
        local after = uv.fs_stat(dir)
        if not after or not vim.deep_equal(stamp(before), stamp(after)) then
            reject('RUNTIME_CHANGED', 'source directory changed')
        end
        ---@cast after -nil
        state.stamps[dir] = { stat = stamp(after) }
    end
    walk(root, '')
    return { path = root, present = true, hash = identity.value_hash(rows), files = count }
end

---@param argv string[]
---@param project string
---@param state table
---@return string
local function probe(argv, project, state)
    budget(state)
    state.processes = state.processes + 1
    if state.processes > limits.processes then
        reject('RUNTIME_BUDGET', 'process limit')
    end
    local chunks, retained, overflow = {}, 0, false
    local job
    local function receive(is_stdout, err, data)
        if err then
            overflow = true
        end
        if data then
            retained = retained + #data
            if retained > limits.output then
                overflow = true
                if job then
                    job:kill(15)
                end
            elseif is_stdout then
                chunks[#chunks + 1] = data
            end
        end
    end
    local ok, result = pcall(function()
        job = vim.system(argv, {
            cwd = project,
            timeout = 2000,
            env = { RUSTUP_AUTO_INSTALL = '0', RUSTUP_NO_UPDATE_CHECK = '1', CARGO_NET_OFFLINE = 'true' },
            stdout = function(err, data)
                receive(true, err, data)
            end,
            stderr = function(err, data)
                receive(false, err, data)
            end,
        })
        return job:wait(2000)
    end)
    if overflow then
        reject('RUNTIME_BUDGET', 'probe output limit')
    end
    if not ok or not result then
        reject('RUNTIME_RESOLVE', 'probe could not run')
    end
    if result.code == 124 then
        reject('RUNTIME_TIMEOUT', 'probe timeout')
    end
    if result.code ~= 0 then
        reject('RUNTIME_RESOLVE', 'probe failed')
    end
    local text = table.concat(chunks)
    if text == '' and type(result.stdout) == 'string' then
        text = result.stdout
    end
    ---@cast text string
    if #text > limits.output then
        reject('RUNTIME_BUDGET', 'probe output limit')
    end
    if text:find '[%z\1-\8\11\12\14-\31]' then
        reject('RUNTIME_UNSUPPORTED', 'probe output is not text')
    end
    text = vim.trim(text)
    if text == '' then
        reject('RUNTIME_RESOLVE', 'probe returned no evidence')
    end
    budget(state)
    return text
end

---@param name string
---@return string
local function executable(name)
    local path = vim.fn.exepath(name)
    if path == '' then
        reject('RUNTIME_RESOLVE', 'required executable is missing')
    end
    return vim.fs.normalize(vim.fn.fnamemodify(path, ':p'))
end

---@param state table
---@return table
local function parser_evidence(state)
    local candidates = vim.api.nvim_get_runtime_file('parser/rust.*', true)
    if #candidates > limits.files then
        reject('RUNTIME_BUDGET', 'parser candidate limit')
    end
    if #candidates == 0 then
        if vim._ts_has_language 'rust' then
            reject('RUNTIME_PARSER', 'preloaded parser origin is unknown')
        end
        return { language = 'rust', state = 'absent', candidates = {} }
    end
    local selected = candidates[1]
    if selected:match '%.wasm$' then
        reject('RUNTIME_PARSER', 'WASM parser is unsupported')
    end
    local file = artifact(selected, state)
    if
        vim._ts_has_language 'rust'
        and (not loaded_parser or loaded_parser.path ~= selected or loaded_parser.sha256 ~= file.sha256)
    then
        reject('RUNTIME_PARSER', 'preloaded parser origin is unknown or changed')
    end
    local ok, info = pcall(function()
        assert(vim.treesitter.language.add('rust', { path = selected }))
        local bufnr = vim.api.nvim_create_buf(false, true)
        local parsed, err = pcall(function()
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'fn main() { let value = 1; }' })
            local trees = vim.treesitter.get_parser(bufnr, 'rust'):parse()
            assert(trees and trees[1])
        end)
        vim.api.nvim_buf_delete(bufnr, { force = true })
        assert(parsed, err)
        return vim.treesitter.language.inspect 'rust'
    end)
    if not ok or not info or info._wasm then
        reject('RUNTIME_PARSER', 'Rust parser load or parse failed')
    end
    if type(info.abi_version) ~= 'number' then
        reject('RUNTIME_PARSER', 'Rust parser ABI is unavailable')
    end
    loaded_parser = { path = selected, sha256 = file.sha256 }
    return {
        language = 'rust',
        state = 'loaded',
        candidates = candidates,
        selected_path = selected,
        resolved_path = file.resolved_path,
        sha256 = file.sha256,
        abi_version = info.abi_version,
        grammar_version = info.metadata or { state = 'unavailable' },
    }
end

---@param project string
---@return table, table
local function inventory(project, expected)
    local state = snapshot_state()
    state.expected = expected
    local platform = uv.os_uname()
    if platform.sysname ~= 'Linux' then
        reject('RUNTIME_UNSUPPORTED', 'runtime attestation supports Linux ELF only')
    end
    local nvim = artifact(vim.v.progpath, state)
    if not nvim.native then
        reject('RUNTIME_UNSUPPORTED', 'Neovim is not a native executable')
    end
    local runtime_root = uv.fs_realpath(vim.env.VIMRUNTIME or '')
    if not runtime_root then
        reject('RUNTIME_RESOLVE', 'Neovim runtime is missing')
    end
    local runtime_lua = source_tree(runtime_root .. '/lua', state)
    if not runtime_lua.present then
        reject('RUNTIME_UNREADABLE', 'Neovim Lua runtime is missing')
    end
    local tools, rustup = {}, nil
    local rustup_path = vim.fn.exepath 'rustup'
    if rustup_path ~= '' then
        local file = artifact(vim.fs.normalize(vim.fn.fnamemodify(rustup_path, ':p')), state)
        if not file.native then
            reject('RUNTIME_UNSUPPORTED', 'rustup is not a native executable')
        end
        rustup = {
            entry_path = file.entry_path,
            entry_sha256 = file.sha256,
            resolved_path = file.resolved_path,
            sha256 = file.sha256,
        }
    end
    for _, spec in ipairs { { 'rust_analyzer', 'rust-analyzer' }, { 'cargo', 'cargo' }, { 'rustc', 'rustc' } } do
        local entry = artifact(executable(spec[2]), state)
        if not entry.native then
            reject('RUNTIME_UNSUPPORTED', 'tool wrapper is unattested')
        end
        local dispatched = rustup and entry.sha256 == rustup.sha256
        local path = entry.resolved_path
        if dispatched then
            path = probe({ assert(rustup).resolved_path, 'which', spec[2] }, project, state)
            if path:sub(1, 1) ~= '/' or path:find('\n', 1, true) then
                reject('RUNTIME_RESOLVE', 'rustup returned an invalid target')
            end
        end
        local target = artifact(path, state)
        if not target.native or (dispatched and target.sha256 == assert(rustup).sha256) then
            reject('RUNTIME_UNSUPPORTED', 'resolved tool is not native or is still a shim')
        end
        tools[spec[1]] = {
            requested_argv = { spec[2] },
            entry_path = entry.entry_path,
            entry_sha256 = entry.sha256,
            resolved_path = target.resolved_path,
            sha256 = target.sha256,
            version = probe({ target.resolved_path, '--version' }, project, state),
            dispatch = dispatched and 'rustup' or 'direct',
        }
    end
    local uses_rustup = tools.rust_analyzer.dispatch == 'rustup'
        or tools.cargo.dispatch == 'rustup'
        or tools.rustc.dispatch == 'rustup'
    if uses_rustup then
        assert(rustup)
        rustup.toolchain = probe({ rustup.resolved_path, 'show', 'active-toolchain' }, project, state)
    else
        rustup = nil
    end
    local sysroot = probe({ tools.rustc.resolved_path, '--print', 'sysroot' }, project, state)
    if sysroot:sub(1, 1) ~= '/' or sysroot:find('\n', 1, true) or not uv.fs_realpath(sysroot) then
        reject('RUNTIME_RESOLVE', 'compiler sysroot is invalid')
    end
    sysroot = assert(uv.fs_realpath(sysroot))
    local driver_paths = vim.fn.glob(sysroot .. '/lib/librustc_driver*.so', false, true)
    table.sort(driver_paths)
    if #driver_paths == 0 then
        reject('RUNTIME_UNREADABLE', 'compiler driver is missing')
    end
    if #driver_paths > limits.files then
        reject('RUNTIME_BUDGET', 'compiler driver enumeration limit')
    end
    local drivers, driver_targets = {}, {}
    for _, path in ipairs(driver_paths) do
        local file = artifact(path, state)
        if not driver_targets[file.resolved_path] then
            drivers[#drivers + 1] = { entry_path = path, resolved_path = file.resolved_path, sha256 = file.sha256 }
            driver_targets[file.resolved_path] = true
        end
    end
    table.sort(drivers, function(a, b)
        return a.resolved_path < b.resolved_path
    end)
    local manifest = {
        schema_version = 1,
        platform = { sysname = platform.sysname, release = platform.release, machine = platform.machine },
        nvim = {
            entry_path = nvim.entry_path,
            resolved_path = nvim.resolved_path,
            sha256 = nvim.sha256,
            version = tostring(vim.version()),
            runtime_root = runtime_root,
            runtime_lua_hash = runtime_lua.hash,
        },
        tools = tools,
        dispatch = { project_cwd = project, rustup = rustup },
        compiler = {
            sysroot = sysroot,
            drivers = drivers,
            standard_source = source_tree(sysroot .. '/lib/rustlib/src/rust/library', state),
        },
        parser = parser_evidence(state),
    }
    for path, before in pairs(state.stamps) do
        budget(state)
        local stat = uv.fs_lstat(path)
        local target = stat and stat.type == 'link' and uv.fs_readlink(path) or nil
        if not stat or not vim.deep_equal(before, { stat = stamp(stat), target = target }) then
            reject('RUNTIME_CHANGED', 'artifact changed during snapshot')
        end
    end
    return manifest, state.stamps
end

---@param value table
---@return table
local function readonly(value)
    local proxy = {}
    return setmetatable(proxy, {
        __index = function(_, key)
            local item = value[key]
            return type(item) == 'table' and readonly(item) or item
        end,
        __newindex = function()
            error('runtime plan is immutable', 0)
        end,
        __metatable = false,
    })
end

---@param err any
---@return string
local function sanitized(err)
    local text = tostring(err)
    if text:match '^RUNTIME_[A-Z]+: [a-zA-Z ]+$' then
        return text
    end
    return 'RUNTIME_UNREADABLE: runtime evidence is unavailable'
end

--- Resolve and pin the local runtime in the benchmark project.
---@param project string
---@return bench.RuntimePlan? plan
---@return string[] errors
function M.resolve(project)
    local ok, result = pcall(function()
        local cwd = uv.fs_realpath(project)
        if not cwd or not uv.fs_stat(cwd) or uv.fs_stat(cwd).type ~= 'directory' then
            reject('RUNTIME_RESOLVE', 'project directory is missing')
        end
        ---@cast cwd -nil
        local manifest, stamps = inventory(cwd)
        local data = { project = cwd, parser_path = manifest.parser.selected_path, commands = {} }
        for name, tool in pairs(manifest.tools) do
            data.commands[name] = { tool.resolved_path }
        end
        local plan = readonly(data)
        plans[plan] = { project = cwd, manifest = manifest, stamps = stamps }
        return plan
    end)
    if not ok then
        return nil, { sanitized(result) }
    end
    return result, {}
end

--- Capture the pinned runtime without switching artifacts.
---@param plan bench.RuntimePlan
---@return bench.RuntimeCapture
function M.capture(plan)
    local pinned = plans[plan]
    if not pinned then
        return { identity_errors = { 'RUNTIME_RESOLVE: unknown runtime plan' } }
    end
    local ok, manifest = pcall(function()
        local current, stamps = inventory(pinned.project, pinned.stamps)
        if not vim.deep_equal(current, pinned.manifest) or not vim.deep_equal(stamps, pinned.stamps) then
            reject('RUNTIME_CHANGED', 'pinned runtime changed')
        end
        return current
    end)
    if not ok then
        return { identity_errors = { sanitized(manifest) } }
    end
    return { runtime_manifest = manifest, runtime_manifest_hash = identity.value_hash(manifest), identity_errors = {} }
end

---@param value any
---@return boolean
local function digest(value)
    return type(value) == 'string' and #value == 64 and value:match '^[a-f0-9]+$' ~= nil
end

---@param value any
---@return boolean
local function absolute(value)
    return type(value) == 'string' and value:sub(1, 1) == '/' and not value:find '[%z\r\n]'
end

--- The LSP roots recorded on the case results, when those results carry them.
--- Older results have no `lsp_root` field and return nil.
---@param meta table
---@return string[]?
local function recorded_roots(meta)
    local seen, roots = {}, {}
    local found = false
    for _, case in ipairs(meta.cases or {}) do
        local root = type(case) == 'table' and case.lsp_root or nil
        if type(root) == 'string' then
            found = true
            if not seen[root] then
                seen[root] = true
                roots[#roots + 1] = root
            end
        end
    end
    if not found then
        return nil
    end
    table.sort(roots)
    return roots
end

--- Validate the common inventory and the observation of one arm.
---@param meta table
---@param context_on boolean
---@return boolean
---@return string?
function M.validate(meta, context_on)
    local ok, err = pcall(function()
        local manifest = meta.runtime_manifest
        assert(type(manifest) == 'table' and manifest.schema_version == 1, 'missing schema1 runtime manifest')
        assert(
            digest(meta.runtime_manifest_hash) and identity.value_hash(manifest) == meta.runtime_manifest_hash,
            'inconsistent runtime manifest hash'
        )
        local platform, nvim, tools = manifest.platform, manifest.nvim, manifest.tools
        assert(
            type(platform) == 'table'
                and platform.sysname == 'Linux'
                and type(platform.release) == 'string'
                and platform.release ~= ''
                and type(platform.machine) == 'string'
                and platform.machine ~= '',
            'incomplete platform evidence'
        )
        local function file(value, entry)
            assert(
                type(value) == 'table' and absolute(value.resolved_path) and digest(value.sha256),
                'incomplete artifact evidence'
            )
            if entry then
                assert(absolute(value.entry_path), 'missing artifact entry path')
            end
        end
        file(nvim, true)
        assert(
            type(nvim.version) == 'string'
                and nvim.version ~= ''
                and absolute(nvim.runtime_root)
                and digest(nvim.runtime_lua_hash),
            'incomplete Neovim evidence'
        )
        assert(
            type(tools) == 'table' and type(manifest.dispatch) == 'table' and absolute(manifest.dispatch.project_cwd),
            'incomplete dispatch evidence'
        )
        local uses_rustup = false
        for _, spec in ipairs { { 'rust_analyzer', 'rust-analyzer' }, { 'cargo', 'cargo' }, { 'rustc', 'rustc' } } do
            local tool = tools[spec[1]]
            file(tool, true)
            assert(
                vim.deep_equal(tool.requested_argv, { spec[2] })
                    and digest(tool.entry_sha256)
                    and type(tool.version) == 'string'
                    and tool.version ~= '',
                'incomplete tool evidence'
            )
            assert(tool.dispatch == 'direct' or tool.dispatch == 'rustup', 'invalid tool dispatch')
            if tool.dispatch == 'rustup' then
                uses_rustup = true
                local rustup = manifest.dispatch.rustup
                file(rustup, true)
                assert(
                    digest(rustup.entry_sha256)
                        and rustup.entry_sha256 == rustup.sha256
                        and tool.entry_sha256 == rustup.sha256
                        and tool.sha256 ~= rustup.sha256
                        and type(rustup.toolchain) == 'string'
                        and rustup.toolchain ~= '',
                    'inconsistent rustup dispatch'
                )
            else
                assert(tool.entry_sha256 == tool.sha256, 'inconsistent direct dispatch')
            end
        end
        assert(uses_rustup or manifest.dispatch.rustup == nil, 'unexpected rustup evidence')
        local compiler = manifest.compiler
        assert(
            type(compiler) == 'table'
                and absolute(compiler.sysroot)
                and type(compiler.drivers) == 'table'
                and #compiler.drivers > 0,
            'incomplete compiler evidence'
        )
        local previous
        for _, driver in ipairs(compiler.drivers) do
            file(driver, true)
            assert(not previous or previous < driver.resolved_path, 'compiler drivers are not unique and sorted')
            previous = driver.resolved_path
        end
        local source = compiler.standard_source
        assert(
            type(source) == 'table'
                and source.path == compiler.sysroot .. '/lib/rustlib/src/rust/library'
                and type(source.present) == 'boolean',
            'incomplete standard source evidence'
        )
        if source.present then
            assert(
                digest(source.hash)
                    and type(source.files) == 'number'
                    and source.files >= 0
                    and source.files <= limits.files
                    and source.files % 1 == 0,
                'incomplete standard source hash'
            )
        else
            assert(source.hash == nil and source.files == nil, 'inconsistent source absence')
        end
        local parser = manifest.parser
        assert(
            type(parser) == 'table' and parser.language == 'rust' and type(parser.candidates) == 'table',
            'incomplete parser evidence'
        )
        for _, path in ipairs(parser.candidates) do
            assert(absolute(path), 'invalid parser candidate')
        end
        if parser.state == 'absent' then
            assert(
                #parser.candidates == 0
                    and parser.selected_path == nil
                    and parser.resolved_path == nil
                    and parser.sha256 == nil
                    and parser.abi_version == nil
                    and parser.grammar_version == nil,
                'inconsistent parser absence'
            )
        else
            assert(
                parser.state == 'loaded'
                    and parser.selected_path == parser.candidates[1]
                    and absolute(parser.selected_path)
                    and not parser.selected_path:match '%.wasm$',
                'invalid selected parser'
            )
            file(parser, false)
            assert(
                type(parser.abi_version) == 'number' and type(parser.grammar_version) == 'table',
                'incomplete parser version'
            )
            local version = parser.grammar_version
            assert(
                version.state == 'unavailable'
                    or (
                        type(version.major_version) == 'number'
                        and type(version.minor_version) == 'number'
                        and type(version.patch_version) == 'number'
                    ),
                'invalid parser grammar version'
            )
        end
        local observation = meta.runtime_observation
        assert(type(observation) == 'table' and observation.context_on == context_on, 'missing arm observation')
        assert(
            vim.deep_equal(observation.parser_probe, { state = parser.state, language = 'rust' }),
            'invalid parser observation'
        )
        local lsp = observation.lsp
        assert(type(lsp) == 'table', 'missing LSP observation')
        local analyzer_cmd = { tools.rust_analyzer.resolved_path }
        ---@param entry table
        local function client_evidence(entry)
            return type(entry) == 'table'
                and absolute(entry.root_dir)
                and entry.initialized == true
                and vim.deep_equal(entry.cmd, analyzer_cmd)
                and type(entry.server_info) == 'table'
                and type(entry.server_info.name) == 'string'
                and entry.server_info.name ~= ''
        end
        if context_on then
            assert(lsp.active == true and lsp.attached_clients == 1, 'invalid on arm LSP observation')
            local expected_roots = recorded_roots(meta)
            if lsp.roots ~= nil then
                assert(type(lsp.roots) == 'table' and #lsp.roots >= 1, 'invalid LSP root evidence')
                local names = {}
                for _, entry in ipairs(lsp.roots) do
                    assert(client_evidence(entry), 'invalid LSP client evidence')
                    names[#names + 1] = entry.root_dir
                end
                table.sort(names)
                for i = 2, #names do
                    assert(names[i] ~= names[i - 1], 'duplicate LSP root evidence')
                end
                if expected_roots then
                    assert(vim.deep_equal(names, expected_roots), 'LSP roots do not match the cases')
                end
                if #lsp.roots == 1 then
                    assert(
                        lsp.initialized == true
                            and vim.deep_equal(lsp.cmd, analyzer_cmd)
                            and type(lsp.server_info) == 'table'
                            and type(lsp.server_info.name) == 'string'
                            and lsp.server_info.name ~= '',
                        'invalid on arm LSP observation'
                    )
                else
                    assert(
                        lsp.initialized == nil and lsp.cmd == nil and lsp.server_info == nil,
                        'a multi-root observation must not describe one client'
                    )
                end
            else
                assert(expected_roots == nil, 'missing LSP root evidence')
                assert(
                    lsp.initialized == true
                        and vim.deep_equal(lsp.cmd, analyzer_cmd)
                        and type(lsp.server_info) == 'table'
                        and type(lsp.server_info.name) == 'string'
                        and lsp.server_info.name ~= '',
                    'invalid on arm LSP observation'
                )
            end
        else
            assert(
                lsp.active == false
                    and lsp.attached_clients == 0
                    and lsp.initialized == nil
                    and lsp.cmd == nil
                    and lsp.server_info == nil
                    and lsp.roots == nil,
                'invalid off arm LSP observation'
            )
        end
    end)
    if ok then
        return true
    end
    local message = tostring(err):match ': ([^:\n]+)$' or 'invalid runtime evidence'
    return false, message
end

---@param client table
---@return string?
local function client_root(client)
    local root = client.config and client.config.root_dir
    return type(root) == 'string' and vim.fs.normalize(root) or nil
end

--- Evidence about one client that serves a root.
---@param client table
---@return table
local function client_observation(client)
    local cmd = client.config and client.config.cmd
    return {
        root_dir = assert(client_root(client)),
        initialized = client.initialized == true,
        cmd = type(cmd) == 'table' and vim.deepcopy(cmd) or nil,
        server_info = client.server_info and vim.deepcopy(client.server_info) or nil,
    }
end

--- Observe active clients without starting a server or collecting context.
---
--- `roots` names the roots the run serves. With more than one root the
--- observation lists the client of each root in `lsp.roots` and leaves the
--- single-client fields empty. Without `roots`, the clients attached to
--- `bufnr` are described.
---@param plan table
---@param context_on boolean
---@param bufnr integer
---@param roots? string[]
---@return table
function M.observe(plan, context_on, bufnr, roots)
    local pinned = assert(plans[plan], 'unknown runtime plan')
    local clients = vim.lsp.get_clients()
    local attached = vim.lsp.get_clients { bufnr = bufnr }
    local lsp = { active = #clients > 0, attached_clients = #attached }
    local selected = attached
    if roots then
        local wanted = {}
        for _, root in ipairs(roots) do
            wanted[vim.fs.normalize(root)] = true
        end
        selected = {}
        for _, client in ipairs(clients) do
            if wanted[client_root(client) or ''] then
                selected[#selected + 1] = client
            end
        end
    end
    -- Keep the flat fields for the ordinary run of one client, and describe
    -- every root as a list when the run spans several.
    if context_on and #clients == 1 and #attached == 1 then
        local client = attached[1]
        lsp.initialized = client.initialized == true
        local cmd = client.config.cmd
        if type(cmd) == 'table' then
            lsp.cmd = vim.deepcopy(cmd)
        end
        lsp.server_info = client.server_info and vim.deepcopy(client.server_info) or nil
    end
    if context_on and roots and #selected > 0 then
        local named = true
        for _, client in ipairs(selected) do
            if not client_root(client) then
                named = false
            end
        end
        if named then
            lsp.roots = {}
            for _, client in ipairs(selected) do
                lsp.roots[#lsp.roots + 1] = client_observation(client)
            end
        end
    end
    return {
        context_on = context_on,
        lsp = lsp,
        parser_probe = { state = pinned.manifest.parser.state, language = 'rust' },
    }
end

return M
