local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path
local runtime = require 'runtime'
local identity = require 'identity'

---@param run fun(f: table, replace: fun(target: table, key: string, value: any))
local function fixture(run)
    local root = vim.fn.tempname()
    local restore = {}
    local function replace(target, key, value)
        local previous = target[key]
        restore[#restore + 1] = function()
            target[key] = previous
        end
        target[key] = value
    end
    local function put(path, text)
        vim.fn.mkdir(vim.fs.dirname(path), 'p')
        vim.fn.writefile({ text }, path)
    end
    for _, name in ipairs { 'nvim', 'rust-analyzer', 'rustc', 'cargo', 'rustup' } do
        put(root .. '/bin/' .. name, '\127ELF' .. name)
    end
    put(root .. '/runtime/lua/core.lua', 'return 1')
    put(root .. '/sysroot/lib/librustc_driver-test.so', '\127ELFdriver')
    put(root .. '/sysroot/lib/rustlib/src/rust/library/core/lib.rs', 'pub fn core() {}')
    put(root .. '/parser/rust.so', '\127ELFparser')
    local f = {
        root = root,
        put = put,
        processes = {},
        parser_calls = 0,
        targets = {},
        output = nil,
        code = 0,
        clients = {},
        candidates = { root .. '/parser/rust.so' },
    }
    for _, name in ipairs { 'rust-analyzer', 'cargo', 'rustc' } do
        f.targets[name] = root .. '/bin/' .. name
    end
    local ok, err = xpcall(function()
        replace(vim, 'v', { progpath = root .. '/bin/nvim' })
        replace(vim.env, 'VIMRUNTIME', root .. '/runtime')
        replace(vim.fn, 'exepath', function(name)
            return f.targets[name] or (name == 'rustup' and root .. '/bin/rustup' or '')
        end)
        replace(vim.api, 'nvim_get_runtime_file', function(pattern, all)
            helpers.expect_equal(pattern, 'parser/rust.*')
            helpers.expect_equal(all, true)
            return vim.deepcopy(f.candidates)
        end)
        replace(vim, '_ts_has_language', function()
            return f.preloaded == true
        end)
        replace(vim.treesitter.language, 'add', function(language, opts)
            helpers.expect_equal(language, 'rust')
            helpers.expect_equal(opts.path, f.candidates[1])
            f.parser_calls = f.parser_calls + 1
            return not f.parser_error
        end)
        replace(vim.treesitter.language, 'inspect', function()
            return { abi_version = 15, metadata = { major_version = 0, minor_version = 24, patch_version = 1 } }
        end)
        replace(vim.treesitter, 'get_parser', function()
            return {
                parse = function()
                    return f.parse_error and {} or { {} }
                end,
            }
        end)
        replace(vim.lsp, 'start', function()
            error 'runtime must not start an LSP server'
        end)
        replace(require 'bilayer.context.lsp', 'collect', function()
            error 'runtime must not invoke the collector'
        end)
        replace(vim.lsp, 'get_clients', function(opts)
            if type(opts) == 'table' and opts.bufnr ~= nil then
                return f.attached or f.clients
            end
            return f.clients
        end)
        replace(vim, 'system', function(argv, opts)
            helpers.expect_equal(opts.cwd, root)
            helpers.expect_equal(opts.env.RUSTUP_AUTO_INSTALL, '0')
            helpers.expect_equal(opts.env.RUSTUP_NO_UPDATE_CHECK, '1')
            helpers.expect_equal(opts.env.CARGO_NET_OFFLINE, 'true')
            helpers.expect_equal(opts.timeout, 2000)
            f.processes[#f.processes + 1] = vim.deepcopy(argv)
            local output
            if argv[1] == root .. '/bin/rustup' and argv[2] == 'which' and f.targets[argv[3]] then
                output = f.dispatched and f.dispatched[argv[3]] or f.targets[argv[3]]
            elseif
                argv[1] == root .. '/bin/rustup'
                and vim.deep_equal({ argv[2], argv[3] }, { 'show', 'active-toolchain' })
            then
                output = 'stable-local (default)'
            elseif #argv == 2 and argv[2] == '--version' then
                local allowed = false
                for _, name in ipairs { 'rust-analyzer', 'cargo', 'rustc' } do
                    if argv[1] == vim.uv.fs_realpath(f.dispatched and f.dispatched[name] or f.targets[name]) then
                        allowed = true
                    end
                end
                helpers.expect_truthy(allowed, 'only pinned real tools can run')
                output = 'same-version-1'
            elseif
                argv[1] == (f.dispatched and f.dispatched.rustc or f.targets.rustc)
                and vim.deep_equal({ argv[2], argv[3] }, { '--print', 'sysroot' })
            then
                output = root .. '/sysroot'
            else
                error('nonallowlisted probe: ' .. vim.inspect(argv))
            end
            if f.stream_output then
                opts.stdout(nil, f.stream_output)
            end
            return {
                wait = function(_, timeout)
                    helpers.expect_equal(timeout, 2000)
                    return { code = f.code, stdout = f.output or output, stderr = 'unretained private error' }
                end,
                kill = function() end,
            }
        end)
        run(f, replace)
    end, debug.traceback)
    for i = #restore, 1, -1 do
        restore[i]()
    end
    vim.fn.delete(root, 'rf')
    if not ok then
        error(err, 0)
    end
end

---@param f table
---@return table, table
local function capture(f)
    local plan, errors = runtime.resolve(f.root)
    helpers.expect_truthy(plan, vim.inspect(errors))
    local result = runtime.capture(plan)
    helpers.expect_equal(result.identity_errors, {})
    helpers.expect_truthy(result.runtime_manifest_hash)
    return result, plan
end

---@param f table
---@param prefix string
local function refused(f, prefix)
    local plan, errors = runtime.resolve(f.root)
    helpers.expect_equal(plan, nil)
    helpers.expect_truthy(errors[1]:find(prefix, 1, true) == 1, errors[1])
    helpers.expect_equal(errors[1]:find('private', 1, true), nil)
end

---@param fn function
---@param seen table?
---@return table?
local function find_limits(fn, seen)
    seen = seen or {}
    if seen[fn] then
        return
    end
    seen[fn] = true
    for i = 1, 50 do
        local name, value = debug.getupvalue(fn, i)
        if not name then
            break
        end
        if name == 'limits' then
            return value
        end
        if type(value) == 'function' then
            local result = find_limits(value, seen)
            if result then
                return result
            end
        end
    end
end

local tests = {
    {
        name = 'runtime captures native bytes and identical inventories for both arms without LSP or collector calls',
        run = function()
            fixture(function(f)
                local result, plan = capture(f)
                helpers.expect_truthy(#f.processes <= 32)
                helpers.expect_equal(plan.commands.rust_analyzer[1], f.root .. '/bin/rust-analyzer')
                helpers.expect_equal(plan.parser_path, f.root .. '/parser/rust.so')
                helpers.expect_equal(
                    pcall(function()
                        plan.project = 'changed'
                    end),
                    false
                )
                helpers.expect_equal(
                    pcall(function()
                        plan.commands.rustc[1] = 'changed'
                    end),
                    false
                )
                result.runtime_observation = runtime.observe(plan, false, 0)
                helpers.expect_equal(runtime.validate(result, false), true)
                local common = result.runtime_manifest_hash
                f.clients = {
                    {
                        initialized = true,
                        config = { cmd = { plan.commands.rust_analyzer[1] } },
                        server_info = { name = 'rust-analyzer', version = 'same-version-1' },
                    },
                }
                result.runtime_observation = runtime.observe(plan, true, 0)
                helpers.expect_equal(runtime.validate(result, true), true)
                helpers.expect_equal(runtime.capture(plan).runtime_manifest_hash, common)
                helpers.expect_equal(common, identity.value_hash(result.runtime_manifest))
            end)
        end,
    },
    {
        name = 'runtime groups case files under one Cargo.toml directory',
        run = function()
            local root = vim.fn.tempname()
            local ok, err = pcall(function()
                vim.fn.mkdir(root .. '/crate/src/deep', 'p')
                vim.fn.writefile({ '[package]' }, root .. '/crate/Cargo.toml')
                vim.fn.writefile({ 'fn a() {}' }, root .. '/crate/src/deep/a.rs')
                vim.fn.writefile({ 'fn b() {}' }, root .. '/crate/src/b.rs')
                local roots = runtime.roots({
                    { file = root .. '/crate/src/deep/a.rs' },
                    { file = root .. '/crate/src/b.rs' },
                }, root .. '/fallback')
                helpers.expect_equal(roots, { root .. '/crate' })
                local plan = runtime.lsp_root(root .. '/crate/src/deep/a.rs', root .. '/fallback')
                helpers.expect_equal(plan, root .. '/crate')
            end)
            vim.fn.delete(root, 'rf')
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'runtime groups case files under two Cargo.toml directories',
        run = function()
            local root = vim.fn.tempname()
            local ok, err = pcall(function()
                for _, name in ipairs { 'alpha', 'beta' } do
                    vim.fn.mkdir(root .. '/' .. name .. '/src', 'p')
                    vim.fn.writefile({ '[package]' }, root .. '/' .. name .. '/Cargo.toml')
                    vim.fn.writefile({ 'fn f() {}' }, root .. '/' .. name .. '/src/lib.rs')
                end
                local roots = runtime.roots({
                    { file = root .. '/beta/src/lib.rs' },
                    { file = root .. '/alpha/src/lib.rs' },
                }, root .. '/fallback')
                helpers.expect_equal(roots, { root .. '/alpha', root .. '/beta' })
            end)
            vim.fn.delete(root, 'rf')
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'runtime falls back when no ancestor has a Cargo.toml',
        run = function()
            local root = vim.fn.tempname()
            local ok, err = pcall(function()
                vim.fn.mkdir(root .. '/loose/src', 'p')
                vim.fn.writefile({ 'fn f() {}' }, root .. '/loose/src/lib.rs')
                local roots = runtime.roots({
                    { file = root .. '/loose/src/lib.rs' },
                }, root .. '/fallback')
                helpers.expect_equal(roots, { root .. '/fallback' })
            end)
            vim.fn.delete(root, 'rf')
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'runtime describes every root when the run has several LSP clients',
        run = function()
            fixture(function(f)
                local result, plan = capture(f)
                local cmd = { plan.commands.rust_analyzer[1] }
                local alpha, beta = f.root .. '/alpha', f.root .. '/beta'
                f.clients = {
                    {
                        initialized = true,
                        config = { cmd = cmd, root_dir = alpha },
                        server_info = { name = 'rust-analyzer' },
                    },
                    {
                        initialized = true,
                        config = { cmd = cmd, root_dir = beta },
                        server_info = { name = 'rust-analyzer' },
                    },
                }
                f.attached = { f.clients[1] }
                result.cases = { { lsp_root = alpha }, { lsp_root = beta } }
                local observation = runtime.observe(plan, true, 0, { beta, alpha })
                result.runtime_observation = observation
                helpers.expect_equal(observation.lsp.attached_clients, 1)
                helpers.expect_equal(observation.lsp.initialized, nil)
                helpers.expect_equal(observation.lsp.cmd, nil)
                helpers.expect_equal(observation.lsp.server_info, nil)
                helpers.expect_equal(#observation.lsp.roots, 2)
                helpers.expect_equal(observation.lsp.roots[1].root_dir, alpha)
                helpers.expect_equal(observation.lsp.roots[2].root_dir, beta)
                helpers.expect_equal(runtime.validate(result, true), true)
                for _, mutate in ipairs {
                    function(value)
                        value.runtime_observation.lsp.initialized = true
                        value.runtime_observation.lsp.cmd = cmd
                        value.runtime_observation.lsp.server_info = { name = 'rust-analyzer' }
                    end,
                    function(value)
                        value.runtime_observation.lsp.roots = nil
                    end,
                    function(value)
                        value.runtime_observation.lsp.roots[2].root_dir = f.root .. '/other'
                    end,
                    function(value)
                        value.cases = { { lsp_root = alpha } }
                    end,
                } do
                    local changed = vim.deepcopy(result)
                    mutate(changed)
                    helpers.expect_equal(runtime.validate(changed, true), false)
                end
            end)
        end,
    },
    {
        name = 'runtime records explicit parser and standard source absence',
        run = function()
            fixture(function(f)
                f.candidates = {}
                vim.fn.delete(f.root .. '/sysroot/lib/rustlib', 'rf')
                local result, plan = capture(f)
                helpers.expect_equal(result.runtime_manifest.parser.state, 'absent')
                helpers.expect_equal(result.runtime_manifest.compiler.standard_source.present, false)
                helpers.expect_equal(f.parser_calls, 0)
                result.runtime_observation = runtime.observe(plan, false, 0)
                helpers.expect_equal(runtime.validate(result, false), true)
            end)
        end,
    },
    {
        name = 'runtime resolves ordinary executable symlinks and records entry and terminal paths',
        run = function()
            fixture(function(f)
                assert(vim.uv.fs_symlink(f.targets.cargo, f.root .. '/bin/cargo-link'))
                f.targets.cargo = f.root .. '/bin/cargo-link'
                local result = capture(f)
                local tool = result.runtime_manifest.tools.cargo
                helpers.expect_equal(tool.entry_path, f.targets.cargo)
                helpers.expect_equal(tool.resolved_path, f.root .. '/bin/cargo')
            end)
        end,
    },
    {
        name = 'runtime resolves rustup hardlink and symlink dispatch in the project cwd',
        run = function()
            fixture(function(f)
                f.dispatched = {}
                for i, name in ipairs { 'rust-analyzer', 'cargo', 'rustc' } do
                    local real = f.root .. '/toolchain/' .. name
                    f.put(real, '\127ELFreal-' .. name)
                    f.dispatched[name] = real
                    vim.fn.delete(f.targets[name])
                    if i == 1 then
                        assert(vim.uv.fs_link(f.root .. '/bin/rustup', f.targets[name]))
                    else
                        assert(vim.uv.fs_symlink(f.root .. '/bin/rustup', f.targets[name]))
                    end
                end
                local result, plan = capture(f)
                helpers.expect_equal(plan.commands.rust_analyzer[1], f.dispatched['rust-analyzer'])
                helpers.expect_equal(result.runtime_manifest.tools.rust_analyzer.dispatch, 'rustup')
                helpers.expect_equal(result.runtime_manifest.dispatch.rustup.toolchain, 'stable-local (default)')
                local initial_calls = #f.processes
                local changed = f.root .. '/toolchain/other-analyzer'
                f.put(changed, '\127ELFother-analyzer')
                f.dispatched['rust-analyzer'] = changed
                local drift = runtime.capture(plan)
                helpers.expect_equal(drift.runtime_manifest_hash, nil)
                helpers.expect_match(drift.identity_errors[1], '^RUNTIME_CHANGED')
                for i = initial_calls + 1, #f.processes do
                    helpers.expect_truthy(f.processes[i][1] ~= changed)
                end
            end)
        end,
    },
    {
        name = 'runtime rejects incomplete manifests and invalid arm observations even with recomputed hashes',
        run = function()
            fixture(function(f)
                local result, plan = capture(f)
                result.runtime_observation = runtime.observe(plan, false, 0)
                for _, mutate in ipairs {
                    function(value)
                        value.runtime_manifest_hash = string.rep('0', 64)
                    end,
                    function(value)
                        value.runtime_manifest.tools.cargo = nil
                        value.runtime_manifest_hash = identity.value_hash(value.runtime_manifest)
                    end,
                    function(value)
                        value.runtime_observation.lsp.active = true
                    end,
                    function(value)
                        value.runtime_observation.lsp.attached_clients = 1
                    end,
                    function(value)
                        value.runtime_observation.parser_probe.state = 'absent'
                    end,
                    function(value)
                        value.runtime_observation.context_on = true
                    end,
                } do
                    local changed = vim.deepcopy(result)
                    mutate(changed)
                    helpers.expect_equal(runtime.validate(changed, false), false)
                end
                helpers.expect_equal(runtime.validate(result, true), false)
            end)
        end,
    },
}

for _, item in ipairs {
    { 'tool', '/bin/rust-analyzer' },
    { 'parser', '/parser/rust.so' },
    { 'compiler driver', '/sysroot/lib/librustc_driver-test.so' },
    { 'standard source', '/sysroot/lib/rustlib/src/rust/library/core/lib.rs' },
    { 'Neovim Lua', '/runtime/lua/core.lua' },
    { 'Neovim executable', '/bin/nvim' },
} do
    tests[#tests + 1] = {
        name = 'runtime identifies changed ' .. item[1] .. ' bytes despite unchanged versions',
        run = function()
            fixture(function(f)
                local original, plan = capture(f)
                f.put(f.root .. item[2], '\127ELFdifferent-content')
                local drift = runtime.capture(plan)
                helpers.expect_equal(drift.runtime_manifest_hash, nil)
                helpers.expect_match(drift.identity_errors[1], '^RUNTIME_CHANGED')
                local changed = capture(f)
                helpers.expect_truthy(changed.runtime_manifest_hash ~= original.runtime_manifest_hash)
            end)
        end,
    }
end

for _, item in ipairs {
    {
        'missing tool',
        'RUNTIME_RESOLVE',
        function(f)
            f.targets.cargo = ''
        end,
    },
    {
        'wrapper script',
        'RUNTIME_UNSUPPORTED',
        function(f)
            f.put(f.targets.cargo, '#!/bin/sh')
        end,
    },
    {
        'broken symlink',
        'RUNTIME_UNREADABLE',
        function(f)
            vim.fn.delete(f.targets.cargo)
            assert(vim.uv.fs_symlink(f.root .. '/missing', f.targets.cargo))
        end,
    },
    {
        'symlink loop',
        'RUNTIME_RESOLVE',
        function(f)
            vim.fn.delete(f.targets.cargo)
            assert(vim.uv.fs_symlink(f.targets.cargo, f.targets.cargo))
        end,
    },
    {
        'symlink hop cap',
        'RUNTIME_RESOLVE',
        function(f)
            for i = 0, 17 do
                assert(
                    vim.uv.fs_symlink(
                        i == 17 and f.targets.cargo or f.root .. '/link' .. (i + 1),
                        f.root .. '/link' .. i
                    )
                )
            end
            f.targets.cargo = f.root .. '/link0'
        end,
    },
    {
        'parser load error',
        'RUNTIME_PARSER',
        function(f)
            f.parser_error = true
        end,
    },
    {
        'parser parse error',
        'RUNTIME_PARSER',
        function(f)
            f.parse_error = true
        end,
    },
    {
        'unknown preloaded parser',
        'RUNTIME_PARSER',
        function(f)
            f.preloaded = true
        end,
    },
    {
        'WASM parser',
        'RUNTIME_PARSER',
        function(f)
            f.candidates = { f.root .. '/parser/rust.wasm' }
        end,
    },
    {
        'probe failure',
        'RUNTIME_RESOLVE',
        function(f)
            f.code = 1
        end,
    },
    {
        'probe timeout',
        'RUNTIME_TIMEOUT',
        function(f)
            f.code = 124
        end,
    },
    {
        'probe output cap',
        'RUNTIME_BUDGET',
        function(f)
            f.output = string.rep('x', 16385)
        end,
    },
    {
        'streaming output cap',
        'RUNTIME_BUDGET',
        function(f)
            f.stream_output = string.rep('x', 16385)
        end,
    },
    {
        'source symlink',
        'RUNTIME_UNSUPPORTED',
        function(f)
            assert(vim.uv.fs_symlink(f.root .. '/bin/cargo', f.root .. '/runtime/lua/link.lua'))
        end,
    },
    {
        'partial read',
        'RUNTIME_UNREADABLE',
        function(_, replace)
            replace(vim.uv, 'fs_read', function()
                return ''
            end)
        end,
    },
    {
        'unreadable file',
        'RUNTIME_UNREADABLE',
        function(_, replace)
            replace(vim.uv, 'fs_open', function()
                return nil
            end)
        end,
    },
    {
        'raced file',
        'RUNTIME_CHANGED',
        function(_, replace)
            local fstat = vim.uv.fs_fstat
            replace(vim.uv, 'fs_fstat', function(fd)
                local stat = assert(fstat(fd))
                stat.size = stat.size + 1
                return stat
            end)
        end,
    },
    {
        'unreadable source root',
        'RUNTIME_UNREADABLE',
        function(f, replace)
            local lstat = vim.uv.fs_lstat
            replace(vim.uv, 'fs_lstat', function(path)
                if path == f.root .. '/runtime/lua' then
                    return nil, 'denied', 'EACCES'
                end
                return lstat(path)
            end)
        end,
    },
    {
        'oversized file',
        'RUNTIME_BUDGET',
        function(_, replace)
            local stat = vim.uv.fs_stat
            replace(vim.uv, 'fs_stat', function(path)
                local value = stat(path)
                if value and value.type == 'file' then
                    value.size = 256 * 1024 * 1024 + 1
                end
                return value
            end)
        end,
    },
} do
    tests[#tests + 1] = {
        name = 'runtime fails closed for ' .. item[1],
        run = function()
            fixture(function(f, replace)
                local mutate = item[3] ---@type function
                mutate(f, replace)
                refused(f, item[2])
            end)
        end,
    }
end

for _, key in ipairs { 'processes', 'files', 'bytes', 'ns' } do
    tests[#tests + 1] = {
        name = 'runtime enforces the snapshot ' .. key .. ' cap',
        run = function()
            fixture(function(f, replace)
                local bounds = assert(find_limits(runtime.resolve))
                replace(bounds, key, key == 'ns' and -1 or 1)
                refused(f, 'RUNTIME_BUDGET')
            end)
        end,
    }
end

tests[#tests + 1] = {
    name = 'runtime refuses a retargeted executable symlink before launching the new target',
    run = function()
        fixture(function(f)
            local entry = f.root .. '/bin/link'
            assert(vim.uv.fs_symlink(f.targets.cargo, entry))
            f.targets.cargo = entry
            local _, plan = capture(f)
            f.put(f.root .. '/bin/replacement', '\127ELFreplacement')
            vim.fn.delete(entry)
            assert(vim.uv.fs_symlink(f.root .. '/bin/replacement', entry))
            local result = runtime.capture(plan)
            helpers.expect_equal(result.runtime_manifest_hash, nil)
            helpers.expect_match(result.identity_errors[1], '^RUNTIME_CHANGED')
        end)
    end,
}

return tests
