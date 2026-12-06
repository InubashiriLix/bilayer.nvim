local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path
local workload = require 'collect_offline'

---@param run fun(replace: fun(target: table, key: string, value: any))
local function isolated(run)
    local restores = {}
    local function replace(target, key, value)
        local previous = target[key]
        restores[#restores + 1] = function()
            target[key] = previous
        end
        target[key] = value
    end
    local ok, err = xpcall(function()
        run(replace)
    end, debug.traceback)
    for i = #restores, 1, -1 do
        restores[i]()
    end
    if not ok then
        error(err, 0)
    end
end

---@param run function
---@param pattern string
local function rejects(run, pattern)
    local ok, err = pcall(run)
    helpers.expect_falsy(ok)
    helpers.expect_match(tostring(err), pattern)
end

local sentinel = '#[path = "bilayer_native_diagnostic_missing.rs"]\nmod bilayer_native_diagnostic;\n'

---@param manifest table
---@param missing_stat table?
---@param missing_code string?
local function validate_reference(manifest, missing_stat, missing_code)
    local names = vim.tbl_keys(manifest)
    table.sort(names)
    helpers.expect_equal(names, { 'Cargo.lock', 'Cargo.toml', 'src/lib.rs', 'src/math.rs' })
    local text = manifest['src/lib.rs'].text
    helpers.expect_equal(text:sub(-#sentinel - 2), '}\n' .. sentinel)
    helpers.expect_falsy(text:find('missing_name', 1, true))
    helpers.expect_falsy(text:find('#[cfg', 1, true))
    helpers.expect_falsy(text:find('#[allow', 1, true))
    for _, file in pairs(manifest) do
        helpers.expect_equal(vim.fn.sha256(file.text), file.sha256)
    end
    helpers.expect_equal(missing_stat, nil)
    helpers.expect_equal(missing_code, 'ENOENT')
end

---@return table
local function complete_result()
    local on = {
        status = 'ok',
        runtime_manifest_hash = 'runtime',
        case_manifest_hash = 'cases',
        config_hash = 'config',
        samples = {},
        summary = { warm_cache_hits = 10 },
    }
    local off = vim.deepcopy(on)
    for i = 1, 10 do
        on.samples[#on.samples + 1] = {
            label = 'cold',
            settle = { ready = true },
            lsp_stats = { cache_hit = false, sources = { call_signature = { chars = 10, dropped_chars = 0 } } },
        }
        on.samples[#on.samples + 1] = { label = 'warm', lsp_stats = { cache_hit = true, sources = {} } }
        off.samples[#off.samples + 1] = { label = 'off' }
    end
    return { arms = { on = on, off = off } }
end

return {
    {
        name = 'offline collector fixture reference paths hashes and production cases',
        run = function()
            local root = assert(vim.uv.fs_mkdtemp '/tmp/bilayer-reference-unit-XXXXXX')
            local manifest = workload.fixture(root)
            local missing = root .. '/src/bilayer_native_diagnostic_missing.rs'
            local stat, _, code = vim.uv.fs_lstat(missing)
            validate_reference(manifest, stat, code)
            helpers.expect_equal(vim.uv.fs_lstat(root .. '/src/math.rs').type, 'file')
            helpers.expect_equal(#vim.fn.glob(root .. '/**/*.rs', true, true), 2)
            -- BENCH_FIXTURE_REFERENCE must be exactly '1', so a shell that exports it changes the default gate into the local-reference gate.
            local local_reference = vim.env.BENCH_FIXTURE_REFERENCE == '1'
            local parser_path = vim.env.BENCH_COLLECT_PARSER or '/home/inubashiri/.local/share/nvim/site/parser/rust.so'
            if local_reference then
                local already_registered = type(vim._ts_has_language) == 'function' and vim._ts_has_language 'rust'
                if already_registered then
                    local stat = vim.uv.fs_stat(parser_path)
                    -- The explicit path must exist even when the parser is already registered.
                    assert(stat and stat.type == 'file')
                end
                assert(vim.treesitter.language.add('rust', { path = parser_path }))
            end
            local source_count = 0
            for path in pairs(manifest) do
                source_count = source_count + (path:match '%.rs$' and 1 or 0)
            end
            helpers.expect_equal(source_count, 2)
            local evidence = {
                parser_path = local_reference and parser_path or nil,
                parse_errors = {},
                source_hashes = {},
                missing_path = missing,
                missing_code = code,
                source_count = 2,
                lsp_diagnostic_observed = false,
                actual_server_acceptance = 'outstanding',
            }
            for path, file in pairs(manifest) do
                local disk = table.concat(vim.fn.readfile(root .. '/' .. path), '\n') .. '\n'
                helpers.expect_equal(disk, file.text)
                evidence.source_hashes[path] = vim.fn.sha256(disk)
                helpers.expect_equal(evidence.source_hashes[path], file.sha256)
                if local_reference and path:match '%.rs$' then
                    local buffer = vim.api.nvim_create_buf(false, true)
                    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, vim.split(file.text, '\n', { plain = true }))
                    local tree = vim.treesitter.get_parser(buffer, 'rust'):parse()[1]
                    evidence.parse_errors[path] = tree:root():has_error()
                    helpers.expect_equal(evidence.parse_errors[path], false)
                    vim.api.nvim_buf_delete(buffer, { force = true })
                end
            end
            local cases = require('cases').args(root, 10)
            helpers.expect_equal(#cases, 10)
            evidence.case_count = #cases
            for i, case in ipairs(cases) do
                helpers.expect_equal(case.file, root .. '/src/lib.rs')
                helpers.expect_equal(case.expected, 'seed, ' .. i)
                local lines = vim.fn.readfile(case.file)
                helpers.expect_equal(lines[case.row + 1]:sub(case.close_col, case.close_col), ')')
                helpers.expect_equal(
                    workload.cut(case, lines)[case.row + 1],
                    ('    let value_%d = math::combine(;'):format(i)
                )
            end
            if local_reference then
                local toolchain = vim.env.BENCH_COLLECT_TOOLCHAIN
                    or '/home/inubashiri/.rustup/toolchains/stable-x86_64-unknown-linux-gnu'
                local library = toolchain .. '/lib/rustlib/src/rust/library/'
                local example = table.concat(vim.fn.readfile(library .. 'core/src/lib.rs'), '\n')
                helpers.expect_match(example, '#%[path = "[^"]+"%]%s+mod [%w_]+;')
                local semantics = table.concat(vim.fn.readfile(library .. 'core/src/panic/location.rs'), '\n')
                helpers.expect_match(semantics, 'module system.-#%[path')
                print('local reference: ' .. vim.json.encode(evidence))
            end
            -- This exact test-created temporary fixture root is no longer needed.
            helpers.expect_equal(vim.fn.delete(root, 'rf'), 0)
        end,
    },
    {
        name = 'offline collector fixture reference rejects invalid sentinel sources and missing path proof',
        run = function()
            local root = assert(vim.uv.fs_mkdtemp '/tmp/bilayer-reference-negative-XXXXXX')
            local manifest = workload.fixture(root)
            for _, mutate in ipairs {
                function(m)
                    m['src/lib.rs'].text = m['src/lib.rs'].text:sub(1, -#sentinel - 1)
                end,
                function(m)
                    m['src/lib.rs'].text = m['src/lib.rs'].text:gsub('mod bilayer_native_diagnostic;', 'mod changed;')
                end,
                function(m)
                    m['src/extra.rs'] = { text = '', sha256 = vim.fn.sha256 '' }
                end,
                function(m)
                    m['src/math.rs'] = nil
                end,
            } do
                local candidate = vim.deepcopy(manifest)
                mutate(candidate)
                helpers.expect_falsy(pcall(validate_reference, candidate, nil, 'ENOENT'))
            end
            for _, row in ipairs {
                { { type = 'file' }, 'ENOENT' },
                { { type = 'link' }, 'ENOENT' },
                { false, 'EACCES' },
                { false, 'ELOOP' },
            } do
                helpers.expect_falsy(pcall(validate_reference, manifest, row[1] or nil, row[2]))
            end
            print 'reference negatives: absent/mutated sentinel, source inventory, present/symlink/error path evidence rejected'
            -- This exact test-created temporary fixture root is no longer needed.
            helpers.expect_equal(vim.fn.delete(root, 'rf'), 0)
        end,
    },
    {
        name = 'offline collector caps cases and rejects fractional or empty workloads',
        run = function()
            workload.check_count(1)
            workload.check_count(10)
            for _, count in ipairs { 0, -1, 11, 1.5 } do
                rejects(function()
                    workload.check_count(count)
                end, 'sample cap')
            end
        end,
    },
    {
        name = 'offline collector requires a private namespace without external interfaces',
        run = function()
            workload.check_namespace('header\n lo: 0 0\n', 'net:[2]', 'net:[1]')
            for _, row in ipairs {
                { 'lo: 0', 'net:[1]', 'net:[1]' },
                { 'eth0: 0\nlo: 0', 'net:[2]', 'net:[1]' },
                { 'headers only', 'net:[2]', 'net:[1]' },
                { 'lo: 0', 'net:[2]' },
                { 'lo: 0', '', 'net:[1]' },
                { 'lo: 0', 'net:[2]', '' },
                { 'lo: 0', 'net:[x]', 'net:[1]' },
                { 'lo: 0', 'net:[2]', 'net:[1]junk' },
            } do
                rejects(function()
                    workload.check_namespace(unpack(row))
                end, 'namespace')
            end
        end,
    },
    {
        name = 'offline collector reserves output exclusively and never overwrites collisions',
        run = function()
            local path = '/tmp/bilayer-collector-unit-' .. vim.fn.getpid() .. '.json'
            local fd = workload.reserve(path)
            assert(vim.uv.fs_write(fd, 'preserved', 0))
            vim.uv.fs_close(fd)
            rejects(function()
                workload.reserve(path)
            end, 'already exists')
            helpers.expect_equal(vim.fn.readfile(path), { 'preserved' })
            -- This exact test-owned path was created above.
            helpers.expect_equal(vim.fn.delete(path), 0)
            rejects(function()
                workload.reserve '/tmp/../not-output.json'
            end, 'output must')
            rejects(function()
                workload.reserve '/home/not-output.json'
            end, 'output must')
        end,
    },
    {
        name = 'offline collector fixture has a lockfile two sources and ten production args cuts',
        run = function()
            local root = assert(vim.uv.fs_mkdtemp '/tmp/bilayer-collector-unit-XXXXXX')
            local manifest = workload.fixture(root)
            local cases = require('cases').args(root, 10)
            helpers.expect_equal(vim.tbl_count(manifest), 4)
            helpers.expect_equal(#cases, 10)
            for i, case in ipairs(cases) do
                helpers.expect_equal(case.expected, 'seed, ' .. i)
                local original = vim.fn.readfile(case.file)
                local cut = workload.cut(case, original)
                helpers.expect_equal(cut[case.row + 1], ('    let value_%d = math::combine(;'):format(i))
                helpers.expect_equal(original, vim.fn.readfile(case.file))
                helpers.expect_equal(vim.fn.sha256(manifest['src/lib.rs'].text), manifest['src/lib.rs'].sha256)
            end
            helpers.expect_match(manifest['Cargo.lock'].text, 'version = 4')
            -- Cargo rewrites a lockfile without this header, which would fail the fixture integrity check.
            helpers.expect_match(manifest['Cargo.lock'].text, '^# This file is automatically @generated by Cargo%.')
            helpers.expect_falsy(manifest['src/lib.rs'].text:find('missing_name', 1, true))
            helpers.expect_equal(manifest['src/lib.rs'].text:sub(-#sentinel), sentinel)
            -- This exact temporary root was created above.
            helpers.expect_equal(vim.fn.delete(root, 'rf'), 0)
        end,
    },
    {
        name = 'offline collector preserves real stats timeouts overruns and nearest rank p90',
        run = function()
            local samples = {}
            for i = 1, 10 do
                samples[i] = {
                    label = i % 2 == 0 and 'warm' or 'cold',
                    collector_ms = i * 20,
                    lsp_stats = {
                        elapsed_ms = i * 19,
                        cache_hit = i % 2 == 0,
                        timed_out = i > 6,
                        sources = { hover = { chars = 2, dropped_chars = 3 } },
                    },
                }
            end
            local summary = workload.summarize(samples)
            helpers.expect_equal(summary.count, 10)
            helpers.expect_equal(summary.median_ms, 110)
            helpers.expect_equal(summary.p90_ms, 180)
            helpers.expect_equal(summary.max_ms, 200)
            helpers.expect_equal(summary.timed_out, 4)
            helpers.expect_equal(summary.over_120ms, 4)
            helpers.expect_equal(summary.timeout_proportion, 0.4)
            helpers.expect_equal(summary.warm_cache_hits, 5)
            helpers.expect_equal(summary.sources.hover, { chars = 20, dropped_chars = 30 })
            helpers.expect_equal(workload.summarize({}).count, 0)
            helpers.expect_equal(workload.summarize({ samples[1] }).median_ms, 20)
            rejects(function()
                workload.check_stats {
                    elapsed_ms = 1,
                    cache_hit = false,
                    timed_out = false,
                    sources = { hover = { chars = -1 } },
                }
            end, 'source chars')
            rejects(function()
                workload.check_stats(nil)
            end, 'missing production')
        end,
    },
    {
        name = 'offline collector uses the production context integration and gates the off arm',
        run = function()
            isolated(function(replace)
                replace(vim.lsp, 'get_clients', function()
                    return {}
                end)
                local calls = 0
                local stats = { elapsed_ms = 1, cache_hit = false, timed_out = false, sources = {} }
                local utils = {
                    make_cmp_context = function()
                        return { marker = 'production' }
                    end,
                    get_context = function(context)
                        helpers.expect_equal(context.marker, 'production')
                        calls = calls + 1
                        return { opts = calls == 1 and {} or { lsp_stats = stats } }
                    end,
                }
                workload.collect('off', utils)
                local context = workload.collect('on', utils)
                helpers.expect_equal(context.opts.lsp_stats, stats)
                rejects(function()
                    workload.collect('off', utils)
                end, 'off arm collected')
                replace(vim.lsp, 'get_clients', function()
                    return { {} }
                end)
                rejects(function()
                    workload.collect('off', {
                        make_cmp_context = function() end,
                        get_context = function()
                            return { opts = {} }
                        end,
                    })
                end, 'off arm started')
            end)
        end,
    },
    {
        name = 'offline collector traps API keys HTTP providers and every nonallowlisted process',
        run = function()
            isolated(function(replace)
                local processes = 0
                replace(vim, 'system', function()
                    processes = processes + 1
                    return {}
                end)
                replace(vim.uv, 'spawn', function()
                    processes = processes + 1
                end)
                for _, key in ipairs { 'system', 'systemlist', 'jobstart', 'termopen' } do
                    replace(vim.fn, key, vim.fn[key])
                end
                local searchers = {}
                for i, searcher in ipairs(package.loaders) do
                    searchers[i] = searcher
                end
                replace(package, 'loaders', searchers)
                replace(package.loaded, 'bilayer.utils', {})
                local audit = workload.guards(
                    { rust_analyzer = '/pinned/ra', cargo = '/pinned/cargo', rustc = '/pinned/rustc' },
                    '/pinned/nvim'
                )
                vim.system { '/pinned/rustc', '--version' }
                vim.uv.spawn('/pinned/ra', { args = {} }, function() end)
                helpers.expect_equal(processes, 2)
                helpers.expect_equal(#audit.processes, 2)
                for _, command in ipairs { 'curl', '/usr/bin/curl', 'sh', 'rustup', '/unpinned/ra' } do
                    rejects(function()
                        vim.system { command }
                    end, 'non%-allowlisted')
                    rejects(function()
                        vim.uv.spawn(command, { args = {} }, function() end)
                    end, 'non%-allowlisted')
                end
                for _, module in ipairs {
                    'provider',
                    'bilayer.backends.openai_base',
                    'plenary.curl',
                    'socket.http',
                    'ssl.https',
                } do
                    rejects(package.loaders[1](module), 'forbidden')
                end
                rejects(require('bilayer.utils').get_api_key, 'forbidden')
                rejects(require('bilayer.utils').make_curl_args, 'forbidden')
                rejects(function()
                    vim.fn.system 'curl'
                end, 'forbidden')
                helpers.expect_equal(audit.model_requests, 0)
                helpers.expect_equal(audit.credentials_read, 0)
                helpers.expect_equal(processes, 2)
            end)
        end,
    },
    {
        name = 'offline collector readiness requires initialization nonempty symbols and diagnostics',
        run = function()
            isolated(function(replace)
                replace(vim, 'wait', function(_, predicate)
                    return predicate()
                end)
                replace(vim, 'uri_from_bufnr', function()
                    return 'file:///tmp/unit.rs'
                end)
                local client = {
                    initialized = true,
                    is_stopped = function()
                        return false
                    end,
                    request_sync = function(_, method)
                        helpers.expect_equal(method, 'textDocument/documentSymbol')
                        return { result = { { name = 'workload' } } }
                    end,
                }
                local evidence = {}
                workload.readiness(client, 7, { [7] = { version = 1, count = 1 } }, evidence)
                helpers.expect_equal(evidence.symbols, 1)
                helpers.expect_equal(evidence.diagnostic.count, 1)
                helpers.expect_equal(evidence.requests, 1)
                rejects(function()
                    workload.readiness(client, 7, {}, {})
                end, 'diagnostic readiness')
                client.request_sync = function()
                    return { result = {} }
                end
                rejects(function()
                    workload.readiness(client, 7, { [7] = { count = 1 } }, {})
                end, 'response readiness')
                client.initialized = false
                rejects(function()
                    workload.readiness(client, 7, {}, {})
                end, 'initialization failed')
            end)
        end,
    },
    {
        name = 'offline collector refuses incomplete unsettled cacheless or tree only evidence',
        run = function()
            local result = complete_result()
            workload.validate_workload(result)
            helpers.expect_equal(result.sample_counts, { cold = 10, warm = 10, off = 10 })
            for _, mutate in ipairs {
                function(r)
                    r.arms.on.status = 'failed/inconclusive'
                end,
                function(r)
                    r.arms.off.runtime_manifest_hash = 'other'
                end,
                function(r)
                    r.arms.off.config_hash = 'other'
                end,
                function(r)
                    r.arms.off.samples[10] = nil
                end,
                function(r)
                    r.arms.on.samples[1].settle.ready = false
                end,
                function(r)
                    r.arms.on.samples[1].lsp_stats.cache_hit = true
                end,
                function(r)
                    r.arms.on.summary.warm_cache_hits = 0
                end,
                function(r)
                    for _, sample in ipairs(r.arms.on.samples) do
                        sample.lsp_stats.sources = { enclosing = { chars = 100 } }
                    end
                end,
                function(r)
                    r.arms.off.samples[11] = { label = 'off' }
                end,
            } do
                local candidate = complete_result()
                mutate(candidate)
                helpers.expect_falsy(pcall(workload.validate_workload, candidate))
            end
        end,
    },
    {
        name = 'offline collector disables build scripts proc macros checks and network cargo',
        run = function()
            helpers.expect_equal(workload.server_settings()['rust-analyzer'], {
                cargo = { offline = true, buildScripts = { enable = false } },
                procMacro = { enable = false },
                check = { enable = false },
            })
        end,
    },
    {
        name = 'offline collector runtime and parser failures never start a server',
        run = function()
            isolated(function(replace)
                replace(vim.lsp, 'start', function()
                    error 'unexpected server'
                end)
                local fake = {
                    resolve = function()
                        return nil, { 'runtime unavailable' }
                    end,
                }
                replace(package.loaded, 'runtime', fake)
                rejects(function()
                    workload.run_arm({}, '/tmp/unused', 'on')
                end, 'runtime unavailable')
                fake.resolve = function()
                    return { commands = {}, parser_path = nil }, {}
                end
                fake.capture = function()
                    return { identity_errors = {}, runtime_manifest = { parser = { state = 'absent' } } }
                end
                rejects(function()
                    workload.run_arm({ inputs = { parser = '/pinned/parser' } }, '/tmp/unused', 'on')
                end, 'pinned parser unavailable')
            end)
        end,
    },
    {
        name = 'offline collector off integration has no collect or LSP and on server failure stops',
        run = function()
            isolated(function(replace)
                local root = assert(vim.uv.fs_mkdtemp '/tmp/bilayer-collector-arm-unit-XXXXXX')
                workload.fixture(root)
                local result = {
                    inputs = {
                        parser = '/pinned/parser',
                        tools = { rust_analyzer = '/pinned/ra' },
                        sysroot = '/pinned/sysroot',
                    },
                }
                local plan =
                    { project = root, parser_path = '/pinned/parser', commands = { rust_analyzer = { '/pinned/ra' } } }
                replace(package.loaded, 'runtime', {
                    resolve = function()
                        return plan, {}
                    end,
                    capture = function()
                        return {
                            identity_errors = {},
                            runtime_manifest_hash = 'stable',
                            runtime_manifest = {
                                parser = { state = 'loaded' },
                                compiler = { sysroot = '/pinned/sysroot' },
                            },
                        }
                    end,
                    observe = function(_, arm)
                        return { context_on = arm }
                    end,
                    validate = function()
                        return true
                    end,
                })
                replace(package.loaded, 'bilayer', package.loaded['bilayer'])
                local collector = require 'bilayer.context.lsp'
                replace(collector, 'collect', function()
                    error 'unexpected collector'
                end)
                replace(vim.treesitter, 'get_parser', function()
                    return {
                        parse = function()
                            return {
                                {
                                    root = function()
                                        return {
                                            has_error = function()
                                                return false
                                            end,
                                        }
                                    end,
                                },
                            }
                        end,
                    }
                end)
                replace(vim.lsp, 'get_clients', function()
                    return {}
                end)
                replace(vim.lsp, 'start', function()
                    error 'unexpected server'
                end)
                workload.run_arm(result, root, 'off')
                helpers.expect_equal(result.collect_calls, 0)
                helpers.expect_equal(#result.samples, 10)
                helpers.expect_equal(result.summary.count, 10)
                for _, sample in ipairs(result.samples) do
                    helpers.expect_equal(sample.label, 'off')
                    helpers.expect_equal(sample.lsp_stats, nil)
                end
                plan.commands.rustc = { '/pinned/rustc' }
                plan.commands.cargo = { '/pinned/cargo' }
                replace(vim.lsp, 'start', function(config)
                    helpers.expect_equal(config.cmd, { '/pinned/ra' })
                    helpers.expect_equal(config.settings['rust-analyzer'].check.enable, false)
                    return nil
                end)
                rejects(function()
                    workload.run_arm(result, root, 'on')
                end, 'server start failed')
                local buffer = vim.fn.bufnr(root .. '/src/lib.rs')
                vim.api.nvim_buf_delete(buffer, { force = true })
                -- This exact temporary root was created above.
                helpers.expect_equal(vim.fn.delete(root, 'rf'), 0)
            end)
        end,
    },
    {
        name = 'offline collector retains actual initialized runtime evidence on diagnostic readiness failure',
        run = function()
            isolated(function(replace)
                local root = assert(vim.uv.fs_mkdtemp '/tmp/bilayer-evidence-unit-XXXXXX')
                workload.fixture(root)
                local plan = {
                    project = root,
                    parser_path = '/pinned/parser',
                    commands = {
                        rust_analyzer = { '/pinned/ra' },
                        rustc = { '/pinned/rustc' },
                        cargo = { '/pinned/cargo' },
                    },
                }
                local client
                replace(package.loaded, 'runtime', {
                    resolve = function()
                        return plan, {}
                    end,
                    capture = function()
                        return {
                            identity_errors = {},
                            runtime_manifest_hash = 'stable',
                            runtime_manifest = {
                                parser = { state = 'loaded' },
                                compiler = { sysroot = '/pinned/sysroot' },
                            },
                        }
                    end,
                    observe = function(_, on)
                        return {
                            context_on = on,
                            lsp = {
                                initialized = client.initialized,
                                cmd = vim.deepcopy(client.config.cmd),
                                server_info = client.server_info and vim.deepcopy(client.server_info) or nil,
                            },
                        }
                    end,
                    validate = function()
                        error 'readiness failure must stop before validation'
                    end,
                })
                replace(package.loaded, 'bilayer', package.loaded['bilayer'])
                replace(require 'bilayer.context.lsp', 'collect', function()
                    error 'unexpected collector'
                end)
                replace(vim.treesitter, 'get_parser', function()
                    return {
                        parse = function()
                            return {
                                {
                                    root = function()
                                        return {
                                            has_error = function()
                                                return false
                                            end,
                                        }
                                    end,
                                },
                            }
                        end,
                    }
                end)
                replace(vim, 'wait', function(_, predicate)
                    return predicate()
                end)
                replace(vim.lsp.handlers, 'textDocument/diagnostic', function() end)
                replace(vim.lsp, 'get_client_by_id', function()
                    return client
                end)
                replace(vim.lsp, 'start', function(config)
                    client.config = config
                    config.handlers['textDocument/diagnostic'](
                        nil,
                        { kind = 'full', items = {}, resultId = 'mock-empty' },
                        { bufnr = vim.api.nvim_get_current_buf(), version = 0 }
                    )
                    return 99
                end)
                for _, initialized in ipairs { true, false } do
                    client = {
                        initialized = initialized,
                        server_info = initialized and { name = 'mock-actual-server', version = 'unit-1' } or nil,
                        is_stopped = function()
                            return not initialized
                        end,
                        request_sync = function()
                            return { result = { { name = 'workload' }, { name = 'math' } } }
                        end,
                    }
                    local result = {
                        inputs = {
                            parser = '/pinned/parser',
                            tools = { rust_analyzer = '/pinned/ra' },
                            sysroot = '/pinned/sysroot',
                        },
                    }
                    rejects(function()
                        workload.run_arm(result, root, 'on')
                    end, initialized and 'initial diagnostic readiness failed' or 'server initialization failed')
                    helpers.expect_equal(result.runtime_observation.lsp.initialized, initialized)
                    helpers.expect_equal(result.runtime_observation.lsp.cmd, { '/pinned/ra' })
                    helpers.expect_equal(result.runtime_observation.lsp.server_info, client.server_info)
                    helpers.expect_equal(result.readiness.initialized, initialized)
                    helpers.expect_equal(result.samples, nil)
                    if initialized then
                        helpers.expect_equal(result.readiness.symbols, 2)
                        helpers.expect_equal(result.readiness.diagnostic.count, 0)
                        helpers.expect_equal(result.readiness.diagnostic.items, {})
                        client.server_info.version = 'mutated-after-observation'
                        helpers.expect_equal(result.runtime_observation.lsp.server_info.version, 'unit-1')
                    else
                        helpers.expect_equal(result.runtime_observation.lsp.server_info, nil)
                    end
                end
                vim.api.nvim_buf_delete(vim.fn.bufnr(root .. '/src/lib.rs'), { force = true })
                -- This exact temporary fixture root was created above.
                helpers.expect_equal(vim.fn.delete(root, 'rf'), 0)
            end)
        end,
    },
    {
        name = 'offline collector records genuine push and pull diagnostic version provenance',
        run = function()
            isolated(function(replace)
                replace(vim, 'uri_to_bufnr', function()
                    return 5
                end)
                replace(vim.api, 'nvim_buf_get_changedtick', function()
                    return 19
                end)
                local push = workload.diagnostic_evidence(
                    'textDocument/publishDiagnostics',
                    { uri = 'file:///fixture.rs', version = 17, diagnostics = { { message = 'real error' } } },
                    {}
                )
                helpers.expect_equal(push.version, 17)
                helpers.expect_equal(push.server_version, 17)
                helpers.expect_equal(push.observed_tick, 19)
                helpers.expect_equal(push.version_source, 'server_publish')
                helpers.expect_equal(push.request_tick, nil)
                helpers.expect_equal(push.content_tie, 'server_publish_version')
                local pull = workload.diagnostic_evidence(
                    'textDocument/diagnostic',
                    { kind = 'full', resultId = 'actual-id', items = { { message = 'real error' } } },
                    { bufnr = 5, version = 18 }
                )
                helpers.expect_equal(pull.version, nil)
                helpers.expect_equal(pull.version_source, nil)
                helpers.expect_equal(pull.request_version, nil)
                helpers.expect_equal(pull.server_version, nil)
                helpers.expect_equal(pull.request_tick, 18)
                helpers.expect_equal(pull.observed_tick, 19)
                helpers.expect_equal(pull.kind, 'full')
                helpers.expect_equal(pull.result_id, 'actual-id')
                helpers.expect_equal(pull.items_present, true)
                helpers.expect_equal(pull.content_tie, 'request_tick_unproven')
                helpers.expect_equal(pull.count, 1)
                helpers.expect_equal(pull.items[1].message, 'real error')
            end)
        end,
    },
    {
        name = 'offline collector records empty and missing item lists and server publish versions only',
        run = function()
            isolated(function(replace)
                replace(vim, 'uri_to_bufnr', function()
                    return 5
                end)
                replace(vim.api, 'nvim_buf_get_changedtick', function()
                    return 19
                end)
                local empty = workload.diagnostic_evidence(
                    'textDocument/diagnostic',
                    { kind = 'full', items = {} },
                    { bufnr = 5, version = 18 }
                )
                helpers.expect_equal(empty.items_present, true)
                helpers.expect_equal(empty.count, 0)
                helpers.expect_equal(empty.items, {})
                local namespace_args
                replace(vim.lsp.diagnostic, 'get_namespace', function(client_id, is_pull, identifier)
                    namespace_args = { client_id, is_pull, identifier }
                    return 42
                end)
                replace(vim.diagnostic, 'get', function(buffer, opts)
                    helpers.expect_equal(buffer, 5)
                    helpers.expect_equal(opts.namespace, 42)
                    return { { message = 'cached error' } }
                end)
                local unchanged = workload.diagnostic_evidence(
                    'textDocument/diagnostic',
                    { kind = 'unchanged', resultId = 'actual-id' },
                    { bufnr = 5, client_id = 3, version = 18, params = { identifier = 'actual-identifier' } }
                )
                helpers.expect_equal(unchanged.items_present, false)
                helpers.expect_equal(unchanged.items, nil)
                helpers.expect_equal(unchanged.count, 1)
                helpers.expect_equal(unchanged.kind, 'unchanged')
                helpers.expect_equal(namespace_args, { 3, true, 'actual-identifier' })
                local push = workload.diagnostic_evidence(
                    'textDocument/publishDiagnostics',
                    { uri = 'file:///fixture.rs', version = 17, diagnostics = { { message = 'real error' } } },
                    { version = 99 }
                )
                helpers.expect_equal(push.version, 17)
                helpers.expect_equal(push.server_version, 17)
                helpers.expect_equal(push.request_tick, nil)
                helpers.expect_equal(push.items_present, true)
                local unversioned = workload.diagnostic_evidence(
                    'textDocument/publishDiagnostics',
                    { uri = 'file:///fixture.rs', diagnostics = {} },
                    { version = 99 }
                )
                helpers.expect_equal(unversioned.version, nil)
                helpers.expect_equal(unversioned.version_source, nil)
                helpers.expect_equal(unversioned.content_tie, nil)
                helpers.expect_equal(unversioned.request_tick, nil)
            end)
        end,
    },
    {
        name = 'offline collector settle gate keeps push version and pull request timing apart',
        run = function()
            local push = { method = 'textDocument/publishDiagnostics', version = 18 }
            local pull = { method = 'textDocument/diagnostic', request_tick = 18 }
            helpers.expect_equal({ workload.settled(push, 18) }, { true, 'server_publish_version' })
            helpers.expect_equal({ workload.settled(push, 19) }, { false })
            helpers.expect_equal({ workload.settled({ method = push.method, version = 17 }, 18) }, { false })
            helpers.expect_equal({ workload.settled({ method = push.method }, 18) }, { false })
            helpers.expect_equal({ workload.settled({ method = push.method, version = '18' }, 18) }, { false })
            helpers.expect_equal({ workload.settled(pull, 18) }, { true, 'request_tick_unproven' })
            helpers.expect_equal({ workload.settled(pull, 19) }, { false })
            helpers.expect_equal({ workload.settled({ method = pull.method, request_tick = 17 }, 18) }, { false })
            helpers.expect_equal({ workload.settled({ method = pull.method, version = 18 }, 18) }, { false })
            helpers.expect_equal({ workload.settled(nil, 18) }, { false })
            helpers.expect_equal({ workload.settled({}, 18) }, { false })
            helpers.expect_equal({ workload.settled({ method = 'textDocument/hover', version = 18 }, 18) }, { false })
        end,
    },
    {
        name = 'offline collector missing parser fails preflight without spawning tools',
        run = function()
            isolated(function(replace)
                local path = '/tmp/bilayer-collector-parser-unit-' .. vim.fn.getpid() .. '.json'
                replace(vim.env, 'BENCH_COLLECT_OUTPUT', path)
                replace(vim.env, 'BENCH_COLLECT_PARSER', '/tmp/bilayer-no-such-parser.so')
                replace(workload, 'check_namespace', function() end)
                replace(vim, 'system', function()
                    error 'unexpected process'
                end)
                replace(vim.uv, 'spawn', function()
                    error 'unexpected process'
                end)
                replace(vim.lsp, 'get_clients', function()
                    return {}
                end)
                helpers.expect_equal(workload.main(), 2)
                local value = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
                helpers.expect_match(value.error, 'pinned parser unavailable')
                -- This exact test-owned artifact was created above.
                helpers.expect_equal(vim.fn.delete(path), 0)
            end)
        end,
    },
    {
        name = 'offline collector strict namespace proof rejects unreadable and malformed evidence',
        run = function()
            for _, token in ipairs { '', 'net:[a]', 'net:[1]x', 'xnet:[1]', 'net:1', 'net:[]', 'net:[1]\n' } do
                rejects(function()
                    workload.check_namespace('lo: 0', token, 'net:[2]')
                end, 'namespace')
                rejects(function()
                    workload.check_namespace('lo: 0', 'net:[2]', token)
                end, 'namespace')
            end
            rejects(function()
                workload.check_namespace('lo: 0', nil, 'net:[1]')
            end, 'namespace')
            rejects(function()
                workload.check_namespace(nil, 'net:[2]', 'net:[1]')
            end, 'namespace')
        end,
    },
    {
        name = 'offline collector propagates trusted parent into both actual clear environment child calls',
        run = function()
            isolated(function(replace)
                local output = '/tmp/bilayer-collector-propagation-unit-' .. vim.fn.getpid() .. '.json'
                for _, key in ipairs {
                    'HOME',
                    'XDG_CONFIG_HOME',
                    'XDG_CACHE_HOME',
                    'XDG_DATA_HOME',
                    'XDG_STATE_HOME',
                    'CARGO_HOME',
                    'RUSTUP_HOME',
                    'PATH',
                    'CARGO_NET_OFFLINE',
                    'RUSTUP_AUTO_INSTALL',
                    'RUSTUP_NO_UPDATE_CHECK',
                    'BENCH_COLLECT_OUTPUT',
                    'BENCH_COLLECT_PARENT_NETNS',
                    'BENCH_COLLECT_ARM',
                } do
                    replace(vim.env, key, vim.env[key])
                end
                replace(vim.env, 'BENCH_COLLECT_OUTPUT', output)
                replace(vim.env, 'BENCH_COLLECT_PARENT_NETNS', 'net:[123]')
                replace(vim.env, 'BENCH_COLLECT_ARM', nil)
                replace(package, 'path', package.path)
                replace(vim.o, 'runtimepath', vim.o.runtimepath)
                local namespace, calls, paths = nil, {}, {}
                replace(workload, 'check_namespace', function(interfaces, current, parent)
                    namespace = {
                        proof = 'trusted-outer-unshare-v1',
                        interfaces = interfaces,
                        current = current,
                        parent = parent,
                    }
                end)
                replace(workload, 'guards', function()
                    return {}
                end)
                replace(vim, 'system', function(_, opts)
                    calls[#calls + 1] = opts
                    helpers.expect_equal(opts.clear_env, true)
                    helpers.expect_equal(opts.env.BENCH_COLLECT_PARENT_NETNS, 'net:[123]')
                    helpers.expect_equal(opts.env.BENCH_COLLECT_ARM, #calls == 1 and 'off' or 'on')
                    helpers.expect_equal(opts.env.OPENAI_API_KEY, nil)
                    local arm = complete_result().arms[opts.env.BENCH_COLLECT_ARM]
                    arm.namespace = vim.deepcopy(assert(namespace))
                    for _, sample in ipairs(arm.samples) do
                        sample.collector_ms = 1
                        if sample.lsp_stats then
                            sample.lsp_stats.elapsed_ms = 1
                            sample.lsp_stats.timed_out = false
                        end
                    end
                    paths[#paths + 1] = opts.env.BENCH_COLLECT_OUTPUT
                    vim.fn.writefile({ vim.json.encode(arm) }, opts.env.BENCH_COLLECT_OUTPUT)
                    return {
                        wait = function()
                            return { code = 0, stderr = '' }
                        end,
                    }
                end)
                helpers.expect_equal(workload.main(), 0)
                helpers.expect_equal(#calls, 2)
                local result = vim.json.decode(table.concat(vim.fn.readfile(output), '\n'))
                helpers.expect_equal(result.namespace.parent, 'net:[123]')
                helpers.expect_equal(result.arms.on.namespace, result.namespace)
                helpers.expect_equal(result.arms.off.namespace, result.namespace)
                -- These exact paths were created by this test and recorded above.
                for _, path in ipairs(paths) do
                    helpers.expect_equal(vim.fn.delete(path), 0)
                end
                helpers.expect_equal(vim.fn.delete(result.isolation_root, 'rf'), 0)
                helpers.expect_equal(vim.fn.delete(output), 0)
            end)
        end,
    },
    {
        name = 'offline collector invalid proof prevents fixture tool server and sample activity',
        run = function()
            isolated(function(replace)
                local path = '/tmp/bilayer-collector-proof-unit-' .. vim.fn.getpid() .. '.json'
                replace(vim.env, 'BENCH_COLLECT_OUTPUT', path)
                replace(vim.env, 'BENCH_COLLECT_PARENT_NETNS', nil)
                replace(workload, 'fixture', function()
                    error 'unexpected fixture'
                end)
                replace(workload, 'run_arm', function()
                    error 'unexpected samples'
                end)
                replace(vim, 'system', function()
                    error 'unexpected process'
                end)
                replace(vim.lsp, 'start', function()
                    error 'unexpected server'
                end)
                replace(vim.lsp, 'get_clients', function()
                    return {}
                end)
                helpers.expect_equal(workload.main(), 2)
                local result = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
                helpers.expect_match(result.error, 'invalid parent network namespace')
                helpers.expect_equal(result.isolation_root, nil)
                -- This exact test-owned output was created above.
                helpers.expect_equal(vim.fn.delete(path), 0)
            end)
        end,
    },
    {
        name = 'offline collector namespace failure writes an inconclusive artifact without processes',
        run = function()
            isolated(function(replace)
                local path = '/tmp/bilayer-collector-failure-unit-' .. vim.fn.getpid() .. '.json'
                replace(vim.env, 'BENCH_COLLECT_OUTPUT', path)
                replace(workload, 'check_namespace', function()
                    error 'namespace unavailable'
                end)
                replace(vim, 'system', function()
                    error 'unexpected process'
                end)
                replace(vim.uv, 'spawn', function()
                    error 'unexpected process'
                end)
                replace(vim.lsp, 'get_clients', function()
                    return {}
                end)
                helpers.expect_equal(workload.main(), 2)
                local value = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
                helpers.expect_equal(value.status, 'failed/inconclusive')
                helpers.expect_match(value.error, 'namespace unavailable')
                helpers.expect_equal(value.model_requests, 0)
                -- This exact test-owned artifact was created above.
                helpers.expect_equal(vim.fn.delete(path), 0)
            end)
        end,
    },
}
