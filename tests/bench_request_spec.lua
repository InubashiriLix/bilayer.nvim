local helpers = require 'tests.helpers'

helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path

local editor_context = '<editor_context>offline symbols</editor_context>'

--- Run a test with replacements that are restored even after an assertion fails.
---@param run fun(replace: fun(target: table, key: string, value: any))
local function with_replacements(run)
    local restore = {}
    local ok, err = xpcall(function()
        run(function(target, key, value)
            local original = target[key]
            table.insert(restore, function()
                target[key] = original
            end)
            target[key] = value
        end)
    end, debug.traceback)
    for i = #restore, 1, -1 do
        restore[i]()
    end
    if not ok then
        error(err, 0)
    end
end

---@return table
local function context()
    return {
        lines_before = 'fn main() {\n    call(',
        lines_after = ');\n}',
        opts = { is_incomplete_before = true, is_incomplete_after = false, lsp_context = editor_context },
    }
end

---@param kind 'chat'|'fim'
---@return table
local function provider_options(kind)
    local key = kind == 'chat' and 'openai_compatible' or 'openai_fim_compatible'
    local options = vim.deepcopy(require('bilayer').config.provider_options[key])
    options.api_key = function()
        error 'the real API-key source must not be evaluated'
    end
    options.model = 'offline-model'
    options.end_point = 'https://offline.invalid/' .. kind
    options.optional = {
        model = 'optional-model',
        temperature = 0.8,
        max_tokens = 33,
        nested = { from_options = true },
        stream = true,
    }
    options.transform = {
        function(request)
            request.end_point = request.end_point .. '/transformed'
            request.headers['X-Offline'] = 'first'
            request.body.transform_order = 'first'
            return request
        end,
        function(request)
            helpers.expect_equal(request.body.transform_order, 'first')
            request.body.transform_order = 'second'
            request.headers['X-Offline'] = 'second'
            return request
        end,
    }
    return options
end

--- Capture production dispatch without creating files or starting a process.
---@param replace fun(target: table, key: string, value: any)
---@param base table
---@param kind 'chat'|'fim'
---@param options table
---@param ctx table
---@return table
local function production_request(replace, base, kind, options, ctx)
    local utils = require 'bilayer.utils'
    local common = require 'bilayer.backends.common'
    local captured = {}
    local started = 0
    replace(common, 'terminate_all_jobs', function() end)
    replace(utils, 'run_event', function() end)
    replace(utils, 'make_tmp_file', function(body)
        captured.body = vim.deepcopy(body)
        return 'offline-body.json'
    end)
    replace(utils, 'make_curl_args', function(end_point, headers, file)
        captured.end_point = end_point
        captured.headers = vim.deepcopy(headers)
        helpers.expect_equal(file, 'offline-body.json')
        return {}
    end)
    replace(common, 'start_job', function()
        started = started + 1
        return {}
    end)
    if kind == 'chat' then
        base.complete_openai_base(vim.deepcopy(options), vim.deepcopy(ctx), function() end)
    else
        base.complete_openai_fim_base(vim.deepcopy(options), function() end, vim.deepcopy(ctx), function() end)
    end
    helpers.expect_equal(started, 1)
    return captured
end

---@param kind 'chat'|'fim'
local function check_builder(kind)
    helpers.setup_root_config { n_completions = 1 }
    with_replacements(function(replace)
        local utils = require 'bilayer.utils'
        local key_calls = 0
        replace(utils, 'get_api_key', function()
            key_calls = key_calls + 1
            return 'offline-placeholder'
        end)
        replace(vim, 'system', function()
            error 'unexpected process creation'
        end)
        local base = helpers.reload 'bilayer.backends.openai_base'
        local options = provider_options(kind)
        local ctx = context()
        ctx.request = {
            stream = false,
            body = { model = 'request-model', max_tokens = 9, nested = { from_request = true }, prompt = 'ignored' },
        }
        if kind == 'chat' then
            options.system = {
                template = '{{{value}}}:{{{n_completion_template}}}',
                value = 'system',
                n_completion_template = '%d answer',
            }
            options.few_shots = function()
                return { { role = 'assistant', content = 'few-shot' } }
            end
            options.chat_input = {
                template = { '{{{before}}}|{{{after}}}|{{{context}}}', 'assistant tail' },
                before = function(before, _, opts)
                    helpers.expect_equal(opts.is_incomplete_before, true)
                    return before
                end,
                after = function(_, after)
                    return after
                end,
                context = function(_, _, opts)
                    return opts.lsp_context
                end,
            }
        else
            options.template = {
                prompt = function(before, after, opts)
                    helpers.expect_equal(opts.is_incomplete_before, true)
                    return 'template:' .. before .. '|' .. after
                end,
                suffix = function(_, after)
                    return 'suffix:' .. after
                end,
            }
            ctx.request.body.suffix = 'ignored'
        end
        local build = kind == 'chat' and base.build_chat_request or base.build_fim_request
        local assembled, stream = build(vim.deepcopy(options), vim.deepcopy(ctx))
        helpers.expect_equal(stream, false)
        helpers.expect_equal(assembled.body.model, 'request-model')
        helpers.expect_equal(assembled.body.stream, true, 'body overrides must not change the production decoding mode')
        helpers.expect_equal(assembled.body.max_tokens, 9)
        helpers.expect_equal(assembled.body.temperature, 0.8)
        helpers.expect_equal(assembled.body.nested, { from_options = true, from_request = true })
        helpers.expect_equal(assembled.body.transform_order, 'second')
        if kind == 'chat' then
            helpers.expect_equal(assembled.body.messages, {
                { role = 'system', content = 'system:1 answer' },
                { role = 'assistant', content = 'few-shot' },
                { role = 'user', content = ctx.lines_before .. '|' .. ctx.lines_after .. '|' .. editor_context },
                { role = 'assistant', content = 'assistant tail' },
            })
        else
            helpers.expect_equal(
                assembled.body.prompt,
                editor_context .. '\n\n' .. 'template:' .. ctx.lines_before .. '|' .. ctx.lines_after
            )
            helpers.expect_equal(assembled.body.suffix, 'suffix:' .. ctx.lines_after)
            for _, absent in ipairs { false, '' } do
                local bare = vim.deepcopy(ctx)
                bare.opts.lsp_context = absent or nil
                local without = build(vim.deepcopy(options), bare)
                helpers.expect_equal(without.body.prompt, 'template:' .. ctx.lines_before .. '|' .. ctx.lines_after)
            end
            local no_suffix_options = vim.deepcopy(options)
            no_suffix_options.template.suffix = nil
            local without_suffix = build(no_suffix_options, vim.deepcopy(ctx))
            helpers.expect_equal(without_suffix.body.suffix, nil)
        end
        local sent = production_request(replace, base, kind, options, ctx)
        helpers.expect_equal(sent.body, assembled.body)
        helpers.expect_equal(sent.end_point, assembled.end_point)
        helpers.expect_truthy(vim.deep_equal(sent.headers, assembled.headers), 'production must use the built headers')
        helpers.expect_truthy(key_calls >= 2)

        local fallback = context()
        fallback.request = nil
        options.stream = false
        options.optional.stream = nil
        local default, default_stream = build(vim.deepcopy(options), fallback)
        helpers.expect_equal(default_stream, false)
        helpers.expect_equal(default.body.stream, false)
    end)
end

--- Execute the benchmark with a fake language server, key source and HTTP transport.
---@param kind 'chat'|'fim'
---@param context_on boolean
---@param no_suffix boolean?
---@param experiment string?
---@param failed boolean?
---@param identity_change string?
---@param extra? { edits_on?: boolean, seed_edits?: string, context?: string, placement?: string }
---@return table
local function benchmark_request(kind, context_on, no_suffix, experiment, failed, identity_change, extra)
    extra = extra or {}
    local fixture = vim.fn.tempname() .. '.rs'
    vim.fn.writefile({ 'fn main() {', '    target();', '}' }, fixture)
    local previous_buffer = vim.api.nvim_get_current_buf()
    local result
    local ok, err = xpcall(function()
        with_replacements(function(replace)
            local root = helpers.setup_root_config()
            replace(package.loaded, 'bilayer.config', root.config)
            local selected = kind == 'chat' and 'openai_compatible' or 'openai_fim_compatible'
            root.config.provider_options[selected] = provider_options(kind)
            local utils = require 'bilayer.utils'
            local base = require 'bilayer.backends.openai_base'
            local transport = dofile 'bench/provider.lua'
            replace(package.loaded, 'provider', transport)
            local key_calls = 0
            replace(transport, 'get_api_key', function()
                key_calls = key_calls + 1
                return 'offline-placeholder'
            end)
            replace(utils, 'get_api_key', function(getter)
                helpers.expect_truthy(getter == transport.get_api_key, 'benchmark must use its injected key source')
                return getter()
            end)
            local ctx
            replace(utils, 'get_context', function()
                helpers.expect_equal(root.config.provider, selected)
                helpers.expect_equal(root.config.provider_options[selected].model, 'bench-model')
                ctx = context()
                ctx.opts.lsp_context = context_on and (extra.context or editor_context) or nil
                ctx.opts.lsp_stats = context_on
                        and {
                            elapsed_ms = 17,
                            cache_hit = false,
                            timed_out = false,
                            sources = { hover = { chars = 12, dropped_chars = 0 } },
                        }
                    or nil
                return ctx
            end)
            local assembled, sent_options
            local builder_name = kind == 'chat' and 'build_chat_request' or 'build_fim_request'
            local build = base[builder_name]
            replace(base, builder_name, function(options, request_context)
                sent_options = vim.deepcopy(options)
                assembled = build(options, request_context)
                return assembled
            end)
            local case = {
                file = fixture,
                row = 1,
                col = 4,
                expected = failed and 'first\nsecond\nthird' or 'answer',
                nrows = 1,
            }
            replace(package.loaded, 'cases', {
                line = function()
                    return { case }
                end,
                block = function()
                    return { case }
                end,
            })
            local runtime_calls = 0
            local runtime_plan = {
                commands = {
                    rust_analyzer = { '/offline/rust-analyzer' },
                    rustc = { '/offline/rustc' },
                    cargo = { '/offline/cargo' },
                },
            }
            replace(package.loaded, 'runtime', {
                resolve = function(project)
                    helpers.expect_equal(project, vim.fn.getcwd())
                    return runtime_plan, {}
                end,
                roots = function(cases, fallback)
                    helpers.expect_truthy(type(cases) == 'table' and #cases > 0)
                    return { fallback }
                end,
                lsp_root = function(file, fallback)
                    helpers.expect_truthy(type(file) == 'string')
                    return fallback
                end,
                capture = function(plan)
                    helpers.expect_truthy(plan == runtime_plan)
                    runtime_calls = runtime_calls + 1
                    return {
                        runtime_manifest = { schema_version = 1 },
                        runtime_manifest_hash = 'mocked-runtime',
                        identity_errors = {},
                    }
                end,
                observe = function(plan, enabled)
                    helpers.expect_truthy(plan == runtime_plan)
                    helpers.expect_equal(enabled, context_on)
                    return { context_on = enabled }
                end,
                validate = function(evidence, enabled)
                    helpers.expect_equal(evidence.runtime_manifest_hash, 'mocked-runtime')
                    helpers.expect_equal(evidence.runtime_observation.context_on, enabled)
                    return true
                end,
            })
            local capture_calls = 0
            replace(require 'identity', 'capture', function(project, _, effective, request_options, settings)
                capture_calls = capture_calls + 1
                helpers.expect_equal(project, vim.fn.getcwd())
                helpers.expect_truthy(effective == root.config)
                helpers.expect_equal(request_options.model, 'bench-model')
                helpers.expect_equal(settings.settle_ms, 0)
                local captured = {
                    input_manifest_hash = 'offline-input',
                    context_config_hash = 'offline-config',
                    implementation_hash = 'offline-implementation',
                    identity_errors = {},
                }
                if identity_change and capture_calls == 2 then
                    captured[identity_change] = 'changed-offline-identity'
                end
                return captured
            end)
            local recorded
            local edit_calls = { reset = 0, seeds = {} }
            replace(package.loaded, 'bilayer.context.edits', {
                reset = function()
                    edit_calls.reset = edit_calls.reset + 1
                end,
                seed = function(path, line, text)
                    table.insert(edit_calls.seeds, { path = path, line = line, text = text })
                end,
            })
            replace(package.loaded, 'report', {
                write = function(meta, enabled, results)
                    helpers.expect_equal(enabled, context_on)
                    helpers.expect_equal(capture_calls, 2)
                    helpers.expect_equal(runtime_calls, 2)
                    helpers.expect_equal(meta.runtime_manifest_hash, 'mocked-runtime')
                    helpers.expect_equal(meta.runtime_observation.context_on, enabled)
                    for field, value in pairs {
                        input_manifest_hash = 'offline-input',
                        context_config_hash = 'offline-config',
                        implementation_hash = 'offline-implementation',
                    } do
                        helpers.expect_equal(meta[field], field ~= identity_change and value or nil)
                    end
                    helpers.expect_equal(
                        meta.identity_errors,
                        identity_change and { identity_change .. ': changed during the run' } or {}
                    )
                    recorded = results[1]
                    helpers.expect_equal(recorded.collection_stats, ctx.opts.lsp_stats)
                    return 'offline-result.json'
                end,
                print_table = function() end,
            })
            local env = {
                BENCH_EXPERIMENT = experiment or 'line',
                BENCH_PROJECT = vim.fn.getcwd(),
                BENCH_PROVIDER = kind,
                BENCH_MODEL = 'bench-model',
                BENCH_CONTEXT = context_on and 'on' or 'off',
                BENCH_LSP_PLACEMENT = extra.placement or 'top',
                BENCH_CASES = '1',
                BENCH_LSP_SETTLE_MS = '0',
                BENCH_MAX_TOKENS = '17',
                BENCH_DEBUG = '0',
                BENCH_NO_SUFFIX = no_suffix and '1' or '0',
                BENCH_AFTER_FILTER = '0',
                BENCH_CONCURRENCY = '1',
                BENCH_CONTEXT_EDITS = extra.edits_on and '1' or '0',
                BENCH_SEED_EDITS = extra.seed_edits or '',
            }
            for name, value in pairs(env) do
                replace(vim.env, name, value)
            end
            replace(vim.lsp.handlers, '$/progress', function() end)
            replace(vim.lsp, 'start', function(server)
                helpers.expect_equal(context_on, true, 'off arm must not start LSP')
                helpers.expect_equal(server.cmd, { '/offline/rust-analyzer' })
                helpers.expect_equal(server.cmd_env.RUSTC, '/offline/rustc')
                helpers.expect_equal(server.cmd_env.CARGO, '/offline/cargo')
                vim.lsp.handlers['$/progress'](
                    nil,
                    { token = 'rustAnalyzer/cachePriming', value = { kind = 'end' } },
                    { method = '$/progress', client_id = 4242 }
                )
                return 4242
            end)
            replace(vim.lsp, 'get_client_by_id', function()
                return { initialized = true, server_info = { name = 'offline' } }
            end)
            replace(vim.lsp, 'get_clients', function()
                return {}
            end)
            replace(vim.lsp, 'buf_attach_client', function()
                return true
            end)
            replace(vim.lsp, 'buf_request_sync', function()
                return { { result = { { name = 'offline' } } } }
            end)
            replace(vim.lsp.diagnostic, 'get_namespace', function()
                return 1
            end)
            replace(vim.diagnostic, 'reset', function() end)
            replace(vim.lsp.handlers, 'textDocument/publishDiagnostics', function() end)
            local readfile = vim.fn.readfile
            replace(vim.fn, 'readfile', function(path, ...)
                helpers.expect_truthy(path == fixture or path:match '/body%-%d+%.json$', 'unexpected file read')
                return readfile(path, ...)
            end)
            local posted
            replace(vim, 'system', function(cmd, opts, callback)
                if cmd[1] == 'git' then
                    return {
                        wait = function()
                            return { code = 0, stdout = 'offline-revision' }
                        end,
                    }
                end
                helpers.expect_equal(cmd, { 'curl', '--config', '-' })
                local file = opts.stdin:match 'data = "@(.-)"'
                helpers.expect_truthy(file, 'transport must reference its body file')
                posted = vim.json.decode(table.concat(vim.fn.readfile(file), '\n'))
                helpers.expect_truthy(
                    opts.stdin:find('https://api.siliconflow.cn/v1/', 1, true),
                    'selected endpoint missing'
                )
                helpers.expect_truthy(opts.stdin:find('/transformed', 1, true), 'endpoint transform missing')
                helpers.expect_truthy(
                    opts.stdin:find('url = ' .. vim.json.encode(assembled.end_point), 1, true),
                    'transport must use the constructed endpoint'
                )
                for name, value in pairs(assembled.headers) do
                    helpers.expect_truthy(
                        opts.stdin:find('header = ' .. vim.json.encode(name .. ': ' .. value), 1, true),
                        'transport must retain every constructed header'
                    )
                end
                local choice = kind == 'chat' and { message = { content = 'answer' } } or { text = 'answer' }
                callback {
                    code = 0,
                    stdout = failed and 'offline failure\n400' or vim.json.encode { choices = { choice } } .. '\n200',
                }
                return {}
            end)
            replace(io, 'stderr', { write = function() end, flush = function() end })
            local exit_code
            replace(os, 'exit', function(code)
                exit_code = code
                error('offline-benchmark-finished', 0)
            end)
            local ran, run_err = pcall(dofile, 'bench/run.lua')
            helpers.expect_equal(ran, false)
            helpers.expect_equal(run_err, 'offline-benchmark-finished')
            helpers.expect_equal(exit_code, failed and 1 or 0)
            helpers.expect_equal(key_calls, 1)
            helpers.expect_equal(posted, assembled.body)
            helpers.expect_equal(assembled.body.model, 'bench-model')
            helpers.expect_equal(assembled.body.max_tokens, 17)
            helpers.expect_equal(assembled.body.temperature, 0)
            helpers.expect_equal(assembled.body.stream, false)
            helpers.expect_equal(sent_options.name, 'SiliconFlow')
            local production = production_request(replace, base, kind, sent_options, ctx)
            helpers.expect_equal(production.body, posted)
            helpers.expect_equal(production.end_point, assembled.end_point)
            helpers.expect_truthy(
                vim.deep_equal(production.headers, assembled.headers),
                'benchmark must send production headers'
            )
            if failed then
                helpers.expect_equal(recorded.lines_ok, 0)
                helpers.expect_equal(recorded.lines_total, 3)
            end
            result = {
                body = posted,
                end_point = assembled.end_point,
                context_chars = recorded.context_chars,
                prompt_chars = recorded.prompt_chars,
                suffix_chars = recorded.suffix_chars,
                context_offset = recorded.context_offset,
                recent_edits_chars = recorded.recent_edits_chars,
                recent_edits_reset = edit_calls.reset,
                recent_edit_seeds = edit_calls.seeds,
            }
        end)
    end, debug.traceback)
    vim.api.nvim_set_current_buf(previous_buffer)
    local bufnr = vim.fn.bufnr(fixture)
    helpers.delete_buffer(bufnr >= 0 and bufnr or nil)
    vim.fn.delete(fixture)
    if not ok then
        error(err, 0)
    end
    return result
end

return {
    {
        name = 'chat request builder preserves production options, overrides, messages and transforms',
        run = function()
            check_builder 'chat'
        end,
    },
    {
        name = 'fim request builder preserves production templates, context, overrides and transforms',
        run = function()
            check_builder 'fim'
        end,
    },
    {
        name = 'benchmark fim arms send production requests and differ only by editor context',
        run = function()
            local off = benchmark_request('fim', false)
            local on = benchmark_request('fim', true)
            helpers.expect_equal(off.context_chars, 0)
            helpers.expect_equal(on.context_chars, #editor_context)
            helpers.expect_equal(on.body.prompt, editor_context .. '\n\n' .. off.body.prompt)
            on.body.prompt = off.body.prompt
            helpers.expect_equal(on.body, off.body)
            helpers.expect_equal(on.end_point, off.end_point)
        end,
    },
    {
        name = 'benchmark records where the FIM context sits in the prompt',
        run = function()
            local off = benchmark_request('fim', false)
            local on = benchmark_request('fim', true)
            helpers.expect_equal(off.prompt_chars, #off.body.prompt)
            helpers.expect_equal(on.prompt_chars, #on.body.prompt)
            helpers.expect_equal(off.suffix_chars, #off.body.suffix)
            helpers.expect_equal(on.suffix_chars, #on.body.suffix)
            helpers.expect_equal(off.context_offset, 0)
            helpers.expect_equal(on.context_offset, 1)

            local before_cursor =
                benchmark_request('fim', true, false, 'line', false, nil, { placement = 'before_cursor' })
            helpers.expect_equal(before_cursor.context_offset, #off.body.prompt + 3)
            helpers.expect_equal(off.recent_edits_chars, 0)
            helpers.expect_equal(on.recent_edits_chars, 0)
        end,
    },
    {
        name = 'benchmark clears recent edits before collecting and seeds only on request',
        run = function()
            local bare = benchmark_request('fim', true)
            helpers.expect_equal(bare.recent_edits_reset, 1)
            helpers.expect_equal(#bare.recent_edit_seeds, 0)

            local context_with_edits = table.concat({
                '<editor_context>',
                'symbols:',
                'offline',
                'recent_edits:',
                'case.rs:3: seeded()',
                '</editor_context>',
            }, '\n')
            local seeded = benchmark_request('fim', true, false, 'line', false, nil, {
                edits_on = true,
                context = context_with_edits,
            })
            helpers.expect_equal(seeded.recent_edits_reset, 1)
            helpers.expect_equal(#seeded.recent_edit_seeds, 1)
            helpers.expect_equal(
                seeded.recent_edits_chars,
                #'recent_edits:\ncase.rs:3: seeded()\n',
                'the recent_edits block must be measured from the collected context'
            )

            local fixed = benchmark_request('fim', true, false, 'line', false, nil, {
                seed_edits = '{"path":"/tmp/seeded.rs","line":3,"text":"fixed()"}',
            })
            helpers.expect_equal(fixed.recent_edits_reset, 1)
            helpers.expect_equal(#fixed.recent_edit_seeds, 1)
            helpers.expect_equal(fixed.recent_edit_seeds[1].path, '/tmp/seeded.rs')
            helpers.expect_equal(fixed.recent_edit_seeds[1].line, 3)
            helpers.expect_equal(fixed.recent_edit_seeds[1].text, 'fixed()')
        end,
    },
    {
        name = 'benchmark chat arms send production requests and differ only by editor context',
        run = function()
            local off = benchmark_request('chat', false)
            local on = benchmark_request('chat', true)
            helpers.expect_equal(off.context_chars, 0)
            helpers.expect_equal(on.context_chars, #editor_context)
            local last = #on.body.messages
            helpers.expect_truthy(on.body.messages[last].content:find(editor_context, 1, true))
            on.body.messages[last].content = on.body.messages[last].content:gsub(vim.pesc(editor_context .. '\n'), '')
            helpers.expect_equal(on.body, off.body)
            helpers.expect_equal(on.end_point, off.end_point)
        end,
    },
    {
        name = 'benchmark no-suffix uses the production template option',
        run = function()
            local result = benchmark_request('fim', false, true)
            helpers.expect_equal(result.body.suffix, nil)
        end,
    },
    {
        name = 'benchmark removes identity evidence that changes between request snapshots',
        run = function()
            for _, field in ipairs { 'input_manifest_hash', 'context_config_hash', 'implementation_hash' } do
                benchmark_request('fim', false, false, 'line', false, field)
            end
        end,
    },
    {
        name = 'benchmark failed block requests keep their line denominator',
        run = function()
            benchmark_request('fim', false, false, 'block', true)
        end,
    },
}
