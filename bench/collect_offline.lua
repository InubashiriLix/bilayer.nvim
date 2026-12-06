-- Collector-only Rust workload. Run under the namespace and timeout in bench/README.md.
local M = {}
local uv = vim.uv
local limits = { cases = 10, readiness_ms = 30000, settle_ms = 120, collector_ms = 120 }
local installed = '/home/inubashiri/.rustup/toolchains/stable-x86_64-unknown-linux-gnu'
local parser = '/home/inubashiri/.local/share/nvim/site/parser/rust.so'

---@return number
local function now()
    return uv.hrtime() / 1e6
end

---@param path string
---@return string
local function bytes(path)
    local fd = assert(uv.fs_open(path, 'r', 0), 'cannot read ' .. path)
    local stat = assert(uv.fs_fstat(fd))
    local data = assert(uv.fs_read(fd, stat.size > 0 and stat.size or 65536, 0))
    uv.fs_close(fd)
    return data
end

---@param path string
---@return integer
function M.reserve(path)
    assert(type(path) == 'string' and path:match '^/tmp/[^/]+%.json$', 'output must be a new /tmp/*.json file')
    return assert(uv.fs_open(path, 'wx', 384), 'output already exists or cannot be reserved')
end

---@param fd integer
---@param value table
local function publish(fd, value)
    local text = vim.json.encode(value) .. '\n'
    assert(uv.fs_ftruncate(fd, 0))
    assert(uv.fs_write(fd, text, 0) == #text, 'incomplete output write')
    uv.fs_close(fd)
end

---@param count integer
function M.check_count(count)
    assert(type(count) == 'number' and count % 1 == 0 and count >= 1 and count <= limits.cases, 'sample cap exceeded')
end

---@param text string
---@param self_net string?
---@param parent string?
function M.check_namespace(text, self_net, parent)
    assert(type(text) == 'string', 'network namespace interfaces unavailable')
    assert(type(self_net) == 'string' and self_net:match '^net:%[%d+%]$', 'invalid current network namespace')
    assert(type(parent) == 'string' and parent:match '^net:%[%d+%]$', 'invalid parent network namespace')
    assert(self_net ~= parent, 'private network namespace required')
    local found = false
    for line in text:gmatch '[^\n]+' do
        local interface = line:match '^%s*([^%s:]+):'
        if interface then
            assert(interface == 'lo', 'network namespace has an external interface')
            found = true
        end
    end
    assert(found, 'network namespace has no loopback evidence')
end

---@param case bench.Case
---@param lines string[]
---@return string[]
function M.cut(case, lines)
    local out = vim.deepcopy(lines)
    assert(case.close_col, 'args case requires closing parenthesis')
    out[case.row + 1] = lines[case.row + 1]:sub(1, case.col) .. lines[case.row + 1]:sub(case.close_col + 1)
    return out
end

---@param stats table?
function M.check_stats(stats)
    assert(type(stats) == 'table', 'missing production collector stats')
    assert(type(stats.elapsed_ms) == 'number' and stats.elapsed_ms >= 0, 'invalid elapsed_ms')
    assert(type(stats.cache_hit) == 'boolean' and type(stats.timed_out) == 'boolean', 'invalid cache/timeout flags')
    assert(type(stats.sources) == 'table', 'missing source stats')
    for _, source in pairs(stats.sources) do
        assert(type(source.chars) == 'number' and source.chars >= 0, 'invalid source chars')
        assert(type(source.dropped_chars) == 'number' and source.dropped_chars >= 0, 'invalid dropped chars')
    end
end

---@param samples table[]
---@return table
function M.summarize(samples)
    local result = { count = #samples, timed_out = 0, over_120ms = 0, warm_cache_hits = 0, sources = {} }
    local values = {}
    for _, sample in ipairs(samples) do
        values[#values + 1] = sample.collector_ms
        result.over_120ms = result.over_120ms + (sample.collector_ms > limits.collector_ms and 1 or 0)
        local stats = sample.lsp_stats
        if stats then
            M.check_stats(stats)
            result.timed_out = result.timed_out + (stats.timed_out and 1 or 0)
            result.warm_cache_hits = result.warm_cache_hits + (sample.label == 'warm' and stats.cache_hit and 1 or 0)
            for name, source in pairs(stats.sources) do
                local total = result.sources[name] or { chars = 0, dropped_chars = 0 }
                total.chars = total.chars + source.chars
                total.dropped_chars = total.dropped_chars + source.dropped_chars
                result.sources[name] = total
            end
        end
    end
    table.sort(values)
    if #values > 0 then
        local mid = math.floor((#values + 1) / 2)
        result.median_ms = #values % 2 == 0 and (values[mid] + values[mid + 1]) / 2 or values[mid]
        result.p90_ms = values[math.ceil(#values * 0.9)]
        result.max_ms = values[#values]
    end
    result.timeout_proportion = #samples > 0 and result.timed_out / #samples or 0
    return result
end

---@param arm string
---@param utils table
---@return table, number
function M.collect(arm, utils)
    assert(arm == 'on' or arm == 'off', 'invalid arm')
    local start = now()
    local context = utils.get_context(utils.make_cmp_context())
    local elapsed = now() - start
    if arm == 'on' then
        M.check_stats(context.opts.lsp_stats)
    else
        assert(context.opts.lsp_stats == nil and context.opts.lsp_context == nil, 'off arm collected context')
        assert(#vim.lsp.get_clients() == 0, 'off arm started a server')
    end
    return context, elapsed
end

---@param tools table<string, string>
---@param nvim string
---@return table
function M.guards(tools, nvim)
    local audit = { processes = {}, model_requests = 0, credentials_read = 0 }
    local system, spawn = vim.system, uv.spawn
    local allowed = { [nvim] = true }
    for _, path in pairs(tools) do
        allowed[path] = true
    end
    local function check(command, argv)
        assert(type(command) == 'string' and allowed[command], 'non-allowlisted process: ' .. tostring(command))
        audit.processes[#audit.processes + 1] = { command = command, args = vim.deepcopy(argv or {}) }
    end
    ---@diagnostic disable-next-line: duplicate-set-field, redundant-parameter
    vim.system = function(argv, opts, callback)
        check(argv[1], argv)
        return system(argv, opts, callback)
    end
    uv.spawn = function(command, opts, callback)
        check(command, opts.args)
        return spawn(command, opts, callback)
    end
    local function denied()
        error('network, provider, credential and shell operations are forbidden', 0)
    end
    for _, name in ipairs { 'system', 'systemlist', 'jobstart', 'termopen' } do
        vim.fn[name] = denied
    end
    table.insert(package.loaders, 1, function(name)
        if
            name == 'provider'
            or name:match '^bilayer%.backends'
            or name:match '^plenary%.curl'
            or name:match '^socket'
            or name:match '^ssl'
            or name:match '^http'
        then
            return denied
        end
    end)
    local utils = require 'bilayer.utils'
    utils.get_api_key = denied
    utils.make_curl_args = denied
    return audit
end

---@param root string
---@return table
function M.fixture(root)
    local files = {
        ['Cargo.toml'] = '[package]\nname = "bilayer-offline-fixture"\nversion = "0.1.0"\nedition = "2021"\n',
        ['Cargo.lock'] = '# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 4\n\n[[package]]\nname = "bilayer-offline-fixture"\nversion = "0.1.0"\n',
        ['src/math.rs'] = '/// Combine the seed and the offset.\npub fn combine(seed: i32, offset: i32) -> i32 {\n    seed + offset\n}\n',
    }
    local lines = { 'mod math;', '', 'pub fn workload() -> i32 {', '    let seed = 7;' }
    for i = 1, limits.cases do
        lines[#lines + 1] = ('    let value_%d = math::combine(seed, %d);'):format(i, i)
    end
    lines[#lines + 1] = '    value_10'
    lines[#lines + 1] = '}'
    lines[#lines + 1] = '#[path = "bilayer_native_diagnostic_missing.rs"]'
    lines[#lines + 1] = 'mod bilayer_native_diagnostic;'
    files['src/lib.rs'] = table.concat(lines, '\n') .. '\n'
    local manifest = {}
    for path, text in pairs(files) do
        vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
        local fd = assert(uv.fs_open(root .. '/' .. path, 'wx', 384))
        assert(uv.fs_write(fd, text, 0) == #text)
        uv.fs_close(fd)
        manifest[path] = { text = text, sha256 = vim.fn.sha256(text) }
    end
    return manifest
end

---@return table
function M.server_settings()
    return {
        ['rust-analyzer'] = {
            cargo = { offline = true, buildScripts = { enable = false } },
            procMacro = { enable = false },
            check = { enable = false },
        },
    }
end

---@param method string
---@param response table
---@param ctx table
---@return table
function M.diagnostic_evidence(method, response, ctx)
    local pull = method == 'textDocument/diagnostic'
    local buffer = pull and ctx.bufnr or vim.uri_to_bufnr(response.uri)
    local items = pull and response.items or response.diagnostics
    local count = items and #items or 0
    if pull and response.kind == 'unchanged' then
        local namespace = vim.lsp.diagnostic.get_namespace(ctx.client_id, true, ctx.params.identifier)
        count = #vim.diagnostic.get(buffer, { namespace = namespace })
    end
    local evidence = {
        method = method,
        observed_tick = vim.api.nvim_buf_get_changedtick(buffer),
        kind = response.kind,
        result_id = response.resultId,
        items_present = items ~= nil,
        count = count,
        items = items,
        received_ms = now(),
    }
    if pull then
        -- ctx.version is the client's request context, not a report version.
        evidence.request_tick = ctx.version
        evidence.content_tie = 'request_tick_unproven'
    else
        evidence.version = response.version
        evidence.server_version = response.version
        if type(response.version) == 'number' then
            evidence.version_source = 'server_publish'
            evidence.content_tie = 'server_publish_version'
        end
    end
    return evidence
end

---Reports whether a diagnostic proves an edited buffer settled, plus how it ties to that edit.
---@param diagnostic table?
---@param tick integer
---@return boolean, string?
function M.settled(diagnostic, tick)
    if type(diagnostic) ~= 'table' or type(tick) ~= 'number' then
        return false, nil
    end
    if diagnostic.method == 'textDocument/diagnostic' then
        local request_tick = diagnostic.request_tick
        if type(request_tick) == 'number' and request_tick >= tick then
            return true, 'request_tick_unproven'
        end
        return false, nil
    end
    if diagnostic.method == 'textDocument/publishDiagnostics' then
        local version = diagnostic.version
        if type(version) == 'number' and version >= tick then
            return true, 'server_publish_version'
        end
        return false, nil
    end
    return false, nil
end

---@param client vim.lsp.Client
---@param bufnr integer
---@param diagnostics table
---@param evidence table
---@param observe? fun()
---@return table
function M.readiness(client, bufnr, diagnostics, evidence, observe)
    local start = now()
    local deadline = start + limits.readiness_ms
    local initialized = vim.wait(limits.readiness_ms, function()
        return client.initialized == true or client:is_stopped()
    end, 20)
    evidence.initialized = client.initialized == true
    if observe then
        observe()
    end
    assert(initialized and client.initialized, 'server initialization failed')
    local symbol_count, requests = 0, 0
    for _ = 1, 60 do
        local remaining = deadline - now()
        if remaining <= 0 or client:is_stopped() then
            break
        end
        requests = requests + 1
        local response = client:request_sync('textDocument/documentSymbol', {
            textDocument = { uri = vim.uri_from_bufnr(bufnr) },
        }, math.min(500, math.floor(remaining)), bufnr)
        if response and type(response.result) == 'table' then
            symbol_count = #response.result
        end
        if symbol_count > 0 and diagnostics[bufnr] and diagnostics[bufnr].count > 0 then
            break
        end
        vim.wait(math.min(100, math.max(0, math.floor(deadline - now()))), function()
            return false
        end, 10)
    end
    evidence.initialized = client.initialized == true
    evidence.method = 'textDocument/documentSymbol'
    evidence.symbols = symbol_count
    evidence.requests = requests
    evidence.elapsed_ms = now() - start
    evidence.diagnostic = diagnostics[bufnr]
    assert(now() <= deadline and symbol_count > 0, 'nonempty server response readiness failed')
    assert(evidence.diagnostic and evidence.diagnostic.count > 0, 'initial diagnostic readiness failed')
    return evidence
end

---@param result table
---@param project string
---@param arm string
function M.run_arm(result, project, arm)
    local runtime = require 'runtime'
    local identity = require 'identity'
    local provenance_start = now()
    local plan, errors = runtime.resolve(project)
    assert(plan, table.concat(errors, '; '))
    ---@cast plan -nil
    local before = runtime.capture(plan)
    result.runtime_manifest = before.runtime_manifest
    result.runtime_manifest_hash = before.runtime_manifest_hash
    assert(#before.identity_errors == 0, table.concat(before.identity_errors, '; '))
    assert(
        plan.parser_path == result.inputs.parser and before.runtime_manifest.parser.state == 'loaded',
        'pinned parser unavailable'
    )
    assert(plan.commands.rust_analyzer[1] == result.inputs.tools.rust_analyzer, 'server pin mismatch')
    assert(before.runtime_manifest.compiler.sysroot == result.inputs.sysroot, 'sysroot pin mismatch')
    result.provenance_ms = now() - provenance_start
    local config = vim.deepcopy(require 'bilayer.config')
    config.context_providers.lsp.enable = arm == 'on'
    package.loaded['bilayer'] = { config = config }
    local settings = M.server_settings()
    result.config = {
        collector = vim.deepcopy(config.context_providers.lsp),
        context_window = config.context_window,
        context_ratio = config.context_ratio,
        server_settings = settings,
        workload_only_server_settings = true,
        limits = limits,
    }
    result.config.collector.enable = nil
    result.config_hash = identity.value_hash(result.config)
    local cases = require('cases').args(project, limits.cases)
    M.check_count(#cases)
    assert(#cases == limits.cases, 'fixture must have exactly ten production args cases')
    result.case_manifest = cases
    result.case_manifest_hash = identity.value_hash(cases)
    local bufnr = vim.fn.bufadd(project .. '/src/lib.rs')
    vim.fn.bufload(bufnr)
    vim.api.nvim_set_current_buf(bufnr)
    vim.bo[bufnr].filetype = 'rust'
    local trees = vim.treesitter.get_parser(bufnr, 'rust'):parse()
    assert(trees and #trees > 0 and not trees[1]:root():has_error(), 'fixture parser probe failed')
    result.parser_probe = { pinned_path = plan.parser_path, parsed = true }
    local diagnostics, client = {}, nil
    result.collect_calls = 0
    local collector = require 'bilayer.context.lsp'
    local real_collect = collector.collect
    ---@diagnostic disable-next-line: duplicate-set-field
    collector.collect = function(...)
        result.collect_calls = result.collect_calls + 1
        assert(arm == 'on', 'off arm must not collect')
        return real_collect(...)
    end
    if arm == 'on' then
        local warmup_start = now()
        local base = vim.lsp.handlers['textDocument/publishDiagnostics']
        local base_pull = vim.lsp.handlers['textDocument/diagnostic']
        local id = vim.lsp.start {
            name = 'rust_analyzer',
            cmd = { plan.commands.rust_analyzer[1] },
            root_dir = plan.project,
            cmd_env = { RUSTC = plan.commands.rustc[1], CARGO = plan.commands.cargo[1] },
            flags = { debounce_text_changes = 0 },
            settings = settings,
            handlers = {
                ['textDocument/publishDiagnostics'] = function(err, response, ctx, conf)
                    if not err and response then
                        local buffer = vim.uri_to_bufnr(response.uri)
                        diagnostics[buffer] = M.diagnostic_evidence('textDocument/publishDiagnostics', response, ctx)
                    end
                    return base(err, response, ctx, conf)
                end,
                ['textDocument/diagnostic'] = function(err, response, ctx)
                    base_pull(err, response, ctx)
                    if not err and response then
                        diagnostics[ctx.bufnr] = M.diagnostic_evidence('textDocument/diagnostic', response, ctx)
                    end
                end,
            },
        }
        assert(id, 'server start failed')
        client = assert(vim.lsp.get_client_by_id(id), 'server client unavailable')
        result.readiness = { initialized = false }
        M.readiness(client, bufnr, diagnostics, result.readiness, function()
            result.runtime_observation = runtime.observe(plan, true, bufnr)
        end)
        result.warmup_ms = now() - warmup_start
    else
        result.warmup_ms = 0
        result.readiness = { not_applicable = true, reason = 'off arm never starts LSP' }
    end
    result.runtime_observation = runtime.observe(plan, arm == 'on', bufnr)
    local valid, validation_error = runtime.validate(result, arm == 'on')
    assert(valid, validation_error)
    local original = vim.fn.readfile(cases[1].file)
    local utils = require 'bilayer.utils'
    result.samples = {}
    result.settle_outcomes = {}
    for index, case in ipairs(cases) do
        local prep_start = now()
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, M.cut(case, original))
        vim.api.nvim_win_set_cursor(0, { case.row + 1, case.col })
        local tick = vim.api.nvim_buf_get_changedtick(bufnr)
        local settle = { not_applicable = arm == 'off' }
        if arm == 'on' then
            local settle_start = now()
            settle.ready = vim.wait(limits.settle_ms, function()
                return (M.settled(diagnostics[bufnr], tick))
            end, 5)
            settle.elapsed_ms = now() - settle_start
            settle.expected_tick = tick
            local _, content_tie = M.settled(diagnostics[bufnr], tick)
            settle.content_tie = content_tie
            settle.diagnostic = vim.deepcopy(diagnostics[bufnr])
        end
        result.settle_outcomes[index] = settle
        assert(arm == 'off' or settle.ready, 'edited buffer diagnostic settle failed at case ' .. index)
        local preparation_ms = now() - prep_start
        local labels = arm == 'on' and { 'cold', 'warm' } or { 'off' }
        for _, label in ipairs(labels) do
            local context, elapsed = M.collect(arm, utils)
            result.samples[#result.samples + 1] = {
                case_index = index,
                label = label,
                collector_ms = elapsed,
                preparation_ms = label ~= 'warm' and preparation_ms or 0,
                settle = label ~= 'warm' and settle or nil,
                changedtick = tick,
                cursor = { case.row + 1, case.col },
                context = context.opts.lsp_context,
                lsp_stats = context.opts.lsp_stats,
            }
        end
    end
    assert(result.collect_calls == (arm == 'on' and 20 or 0), 'unexpected collector call count')
    result.summary = M.summarize(result.samples)
    result.runtime_observation_after = runtime.observe(plan, arm == 'on', bufnr)
    local after_valid, after_error = runtime.validate({
        runtime_manifest = result.runtime_manifest,
        runtime_manifest_hash = result.runtime_manifest_hash,
        runtime_observation = result.runtime_observation_after,
    }, arm == 'on')
    assert(after_valid, after_error)
    local after_start = now()
    local after = runtime.capture(plan)
    result.provenance_ms = result.provenance_ms + now() - after_start
    assert(#after.identity_errors == 0, table.concat(after.identity_errors, '; '))
    assert(before.runtime_manifest_hash == after.runtime_manifest_hash, 'runtime changed during collection')
    for _, case in ipairs(cases) do
        assert(vim.deep_equal(original, vim.fn.readfile(case.file)), 'source buffer was written to disk')
    end
    if client then
        client:stop(true)
    end
end

---@param result table
function M.validate_workload(result)
    local on, off = result.arms.on, result.arms.off
    assert(on.status == 'ok' and off.status == 'ok', 'arm execution failed')
    assert(on.runtime_manifest_hash == off.runtime_manifest_hash, 'arm runtime mismatch')
    assert(on.case_manifest_hash == off.case_manifest_hash and on.config_hash == off.config_hash, 'arm input mismatch')
    assert(#on.samples <= 20 and #off.samples <= 10, 'sample cap exceeded')
    local counts, real_source = { cold = 0, warm = 0, off = 0 }, false
    for _, arm in ipairs { on, off } do
        for _, sample in ipairs(arm.samples) do
            counts[sample.label] = assert(counts[sample.label], 'invalid sample label') + 1
            if sample.label == 'cold' then
                assert(sample.settle.ready, 'edited buffer diagnostic settle failed')
                assert(not sample.lsp_stats.cache_hit, 'cold sample reused cache')
            end
            for name, source in pairs(sample.lsp_stats and sample.lsp_stats.sources or {}) do
                if
                    ({ symbols = true, hover = true, call_signature = true, diagnostics = true })[name]
                    and source.chars > 0
                then
                    real_source = true
                end
            end
        end
    end
    assert(counts.cold == 10 and counts.warm == 10 and counts.off == 10, 'incomplete workload')
    assert(on.summary.warm_cache_hits > 0, 'no observed warm cache hit')
    assert(real_source, 'no nonempty LSP-derived source')
    result.sample_counts = counts
end

---@param root string
---@param inputs table
---@return table<string, string>
function M.environment(root, inputs)
    local env = {
        HOME = root .. '/home',
        XDG_CONFIG_HOME = root .. '/config',
        XDG_CACHE_HOME = root .. '/cache',
        XDG_DATA_HOME = root .. '/data',
        XDG_STATE_HOME = root .. '/state',
        CARGO_HOME = root .. '/cargo',
        RUSTUP_HOME = root .. '/rustup',
        PATH = vim.fs.dirname(inputs.tools.rustc),
        VIMRUNTIME = inputs.vimruntime,
        RUSTC = inputs.tools.rustc,
        CARGO = inputs.tools.cargo,
        RUST_SYSROOT = inputs.sysroot,
        CARGO_NET_OFFLINE = 'true',
        RUSTUP_AUTO_INSTALL = '0',
        RUSTUP_NO_UPDATE_CHECK = '1',
        LANG = 'C.UTF-8',
        TMPDIR = '/tmp',
        BENCH_COLLECT_PARENT_NETNS = vim.env.BENCH_COLLECT_PARENT_NETNS,
    }
    for _, key in ipairs {
        'HOME',
        'XDG_CONFIG_HOME',
        'XDG_CACHE_HOME',
        'XDG_DATA_HOME',
        'XDG_STATE_HOME',
        'CARGO_HOME',
        'RUSTUP_HOME',
    } do
        vim.fn.mkdir(env[key], 'p')
        vim.env[key] = env[key]
    end
    vim.env.PATH = env.PATH
    vim.env.CARGO_NET_OFFLINE = env.CARGO_NET_OFFLINE
    vim.env.RUSTUP_AUTO_INSTALL = env.RUSTUP_AUTO_INSTALL
    vim.env.RUSTUP_NO_UPDATE_CHECK = env.RUSTUP_NO_UPDATE_CHECK
    return env
end

---@return integer
function M.main()
    local start = now()
    local output = vim.env.BENCH_COLLECT_OUTPUT
    local reserved, fd = pcall(M.reserve, output)
    if not reserved then
        io.stderr:write(tostring(fd) .. '\n')
        return 2
    end
    local result = {
        workload_schema_version = 1,
        kind = 'offline_collector',
        status = 'failed/inconclusive',
        error = 'interrupted before finalization',
        model_requests = 0,
        credentials_read = 0,
        limits = limits,
    }
    assert(uv.fs_write(fd, vim.json.encode(result) .. '\n', 0))
    local ok, err = xpcall(function()
        result.namespace = {
            interfaces = bytes '/proc/self/net/dev',
            current = uv.fs_readlink '/proc/self/ns/net',
            parent = vim.env.BENCH_COLLECT_PARENT_NETNS,
            proof = 'trusted-outer-unshare-v1',
        }
        M.check_namespace(result.namespace.interfaces, result.namespace.current, result.namespace.parent)
        local repo = vim.fn.getcwd()
        local nvim = assert(uv.fs_realpath(vim.v.progpath))
        local toolchain = vim.env.BENCH_COLLECT_TOOLCHAIN or installed
        local parser_path = vim.env.BENCH_COLLECT_PARSER or parser
        local tools = {
            rust_analyzer = toolchain .. '/bin/rust-analyzer',
            cargo = toolchain .. '/bin/cargo',
            rustc = toolchain .. '/bin/rustc',
        }
        result.inputs =
            { tools = tools, parser = parser_path, sysroot = toolchain, nvim = nvim, vimruntime = vim.env.VIMRUNTIME }
        assert(uv.fs_stat(parser_path), 'pinned parser unavailable')
        for _, path in pairs(tools) do
            assert(uv.fs_stat(path), 'pinned tool unavailable')
        end
        local root = assert(uv.fs_mkdtemp '/tmp/bilayer-collector-XXXXXX')
        result.isolation_root = root
        local env = M.environment(root, result.inputs)
        result.environment = env
        vim.opt.runtimepath = { repo, vim.env.VIMRUNTIME, vim.fs.dirname(vim.fs.dirname(parser_path)) }
        package.path = repo .. '/bench/?.lua;' .. repo .. '/lua/?.lua;' .. repo .. '/lua/?/init.lua;' .. package.path
        result.audit = M.guards(tools, nvim)
        local arm = vim.env.BENCH_COLLECT_ARM
        if arm then
            assert(arm == 'on' or arm == 'off', 'invalid child arm')
            result.arm = arm
            local project = assert(vim.env.BENCH_COLLECT_PROJECT, 'missing fixture')
            M.run_arm(result, project, arm)
        else
            local prep_start = now()
            local project = root .. '/fixture'
            result.fixture_root = project
            result.fixture_manifest = M.fixture(project)
            local identity = require 'identity'
            result.fixture_manifest_hash = identity.value_hash(result.fixture_manifest)
            result.preparation_ms = now() - prep_start
            result.arms = {}
            for _, name in ipairs { 'off', 'on' } do
                local arm_output = root .. '-' .. name .. '.json'
                local child_env = vim.tbl_extend('force', env, {
                    BENCH_COLLECT_ARM = name,
                    BENCH_COLLECT_PROJECT = project,
                    BENCH_COLLECT_OUTPUT = arm_output,
                    BENCH_COLLECT_TOOLCHAIN = toolchain,
                    BENCH_COLLECT_PARSER = parser_path,
                })
                io.stderr:write('offline collector: starting ' .. name .. ' session\n')
                local child = vim.system(
                    { nvim, '--headless', '-u', 'NONE', '-i', 'NONE', '-n', '-l', repo .. '/bench/collect_offline.lua' },
                    {
                        cwd = repo,
                        env = child_env,
                        clear_env = true,
                        timeout = math.max(1, math.floor(110000 - (now() - start))),
                        text = true,
                    }
                ):wait()
                io.stderr:write(child.stderr or '')
                assert(uv.fs_stat(arm_output), 'child failed to publish artifact')
                result.arms[name] = vim.json.decode(bytes(arm_output))
                result.arms[name].artifact = arm_output
                local proof = assert(result.arms[name].namespace, 'missing child namespace proof')
                M.check_namespace(proof.interfaces, proof.current, proof.parent)
                assert(
                    proof.proof == result.namespace.proof
                        and proof.parent == result.namespace.parent
                        and proof.current == result.namespace.current
                        and proof.interfaces == result.namespace.interfaces,
                    'child namespace mismatch'
                )
                assert(child.code == 0, name .. ' session failed: ' .. tostring(result.arms[name].error))
            end
            for relative, file in pairs(result.fixture_manifest) do
                assert(vim.fn.sha256(bytes(project .. '/' .. relative)) == file.sha256, 'fixture changed on disk')
            end
            M.validate_workload(result)
            local on = result.arms.on
            result.runtime_manifest = on.runtime_manifest
            result.runtime_manifest_hash = on.runtime_manifest_hash
            result.config = on.config
            result.config_hash = on.config_hash
            result.case_manifest = on.case_manifest
            result.case_manifest_hash = on.case_manifest_hash
            result.summary = { cold = {}, warm = {}, off = M.summarize(result.arms.off.samples) }
            for _, label in ipairs { 'cold', 'warm' } do
                local samples = {}
                for _, sample in ipairs(on.samples) do
                    if sample.label == label then
                        samples[#samples + 1] = sample
                    end
                end
                result.summary[label] = M.summarize(samples)
            end
        end
        result.status = 'ok'
        result.error = nil
    end, debug.traceback)
    if not ok then
        result.error = tostring(err)
        io.stderr:write(result.error .. '\n')
        for _, client in ipairs(vim.lsp.get_clients()) do
            client:stop(true)
        end
    end
    result.total_wall_ms = now() - start
    publish(fd, result)
    return ok and 0 or 2
end

if ... == 'collect_offline' then
    return M
end
local code = M.main()
if code == 0 then
    vim.cmd 'qa!'
else
    vim.cmd('cquit ' .. code)
end
return M
