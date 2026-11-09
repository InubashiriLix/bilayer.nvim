-- Headless entry point for the editor-context benchmark.
--
-- Environment variables:
--   BENCH_EXPERIMENT       line | args | block          (required)
--   BENCH_PROJECT          path of the Rust project      (required)
--   BENCH_PROVIDER         fim | chat                    (default: fim)
--   BENCH_MODEL            model name                    (default: Qwen/Qwen3-Coder-30B-A3B-Instruct)
--   BENCH_CASES            number of cases               (default: 200 line, 50 args, 60 block)
--   BENCH_CONTEXT          on | off                      (default: on)
--   BENCH_AFTER_FILTER     after_cursor_filter_length    (default: 0)
--   BENCH_CONCURRENCY      parallel requests              (default: 2)
--   BENCH_MAX_TOKENS       completion budget              (default: 24 line, 40 args, 128 block)
--   BENCH_BLOCK_LINES      lines per block case           (default: 3)
--   BENCH_LSP_SETTLE_MS    diagnostics settle time        (default: 120)
--   BENCH_RESULTS          results directory              (default: bench/results)
--   BENCH_DEBUG            print the first N case bodies  (default: 0)
--   BENCH_INIT_TIMEOUT_S   language server start budget   (default: 60)
--   BENCH_INDEX_TIMEOUT_S  workspace index budget         (default: 300)
--   BENCH_REQUEST_BUDGET_S budget for one case, retries included (default: 180)
--   BENCH_DEADLINE_S       whole run budget               (default: 1800)
--   BENCH_NO_SUFFIX        1 leaves the suffix out of the FIM body (default: 0)
--   BENCH_COMFORT_BUDGET_S latency that still feels fine, for the report (default: unset)
--
-- The answer is scored after the plugin's own `utils.filter_text` has been
-- applied with `after_cursor_filter_length = BENCH_AFTER_FILTER`, so the bench
-- measures what the editor would insert. The default of 0 leaves the answer
-- unfiltered, which is how every recorded run was scored before this knob
-- existed.
--
-- Progress lines go to stderr and are flushed right away, so a run whose output
-- is piped still shows which stage it reached. A run that exceeds a budget
-- exits with status 2 and names the stage that ran out of time.

local script_path = debug.getinfo(1, 'S').source:sub(2)
local bench_dir = vim.fs.dirname(script_path)
local repo_dir = vim.fs.dirname(bench_dir)
package.path = bench_dir .. '/?.lua;' .. package.path

local MODEL = 'Qwen/Qwen3-Coder-30B-A3B-Instruct'
local MAX_TIMEOUT_S = 90
-- The API rate limits bursts; retry 429s and transport errors instead of
-- counting them as wrong completions.
local RETRY_DELAYS_MS = { 2000, 6000, 15000 }

local run_start = vim.uv.hrtime()

---@param name string
---@param default number
---@return number
local function env_number(name, default)
    return tonumber(vim.env[name] or '') or default
end

--- Write one progress line to stderr and flush it.
---@param fmt string
local function log(fmt, ...)
    local message = fmt
    if select('#', ...) > 0 then
        message = fmt:format(...)
    end
    io.stderr:write(('[bench %8.1fs] %s\n'):format((vim.uv.hrtime() - run_start) / 1e9, message))
    io.stderr:flush()
end

--- Stop the run and name the stage that failed.
---@param stage string
---@param message string
local function fail(stage, message)
    io.stderr:write(('bench: %s failed: %s\n'):format(stage, message))
    io.stderr:flush()
    os.exit(2)
end

--------------------------------------------------------------------- configuration

local experiment = vim.env.BENCH_EXPERIMENT
if experiment ~= 'line' and experiment ~= 'args' and experiment ~= 'block' then
    fail('config', 'BENCH_EXPERIMENT must be "line", "args" or "block"')
end
local provider_name = vim.env.BENCH_PROVIDER or 'fim'
if provider_name ~= 'fim' and provider_name ~= 'chat' then
    fail('config', 'BENCH_PROVIDER must be "fim" or "chat"')
end
local model = vim.env.BENCH_MODEL
if not model or model == '' then
    model = MODEL
end
local project = vim.env.BENCH_PROJECT
if not project or project == '' then
    fail('config', 'BENCH_PROJECT is required')
end
if vim.fn.isdirectory(project) == 0 then
    fail('config', 'project directory does not exist: ' .. project)
end

local context_on = (vim.env.BENCH_CONTEXT or 'on') ~= 'off'
local after_filter = env_number('BENCH_AFTER_FILTER', 0)
local block_rows = env_number('BENCH_BLOCK_LINES', 3)
local n_cases = env_number('BENCH_CASES', experiment == 'line' and 200 or experiment == 'block' and 60 or 50)
local concurrency = math.max(env_number('BENCH_CONCURRENCY', 2), 1)
local max_tokens = env_number('BENCH_MAX_TOKENS', experiment == 'line' and 24 or experiment == 'block' and 128 or 40)
local settle_ms = env_number('BENCH_LSP_SETTLE_MS', 120)
local debug_cases = env_number('BENCH_DEBUG', 0)
local init_timeout_s = env_number('BENCH_INIT_TIMEOUT_S', 60)
local index_timeout_s = env_number('BENCH_INDEX_TIMEOUT_S', 300)
local request_budget_ms = env_number('BENCH_REQUEST_BUDGET_S', 180) * 1000
local deadline_s = env_number('BENCH_DEADLINE_S', 1800)
local deadline = run_start + deadline_s * 1e9
-- SiliconFlow rejects requests over a tokens-per-minute limit, so keep a
-- one-minute token budget and lower it whenever a 429 still comes back.
local tpm_limit = env_number('BENCH_TPM', 200000)
local window_start = vim.uv.hrtime()
local window_tokens = 0

---@param stage string
local function check_deadline(stage)
    if vim.uv.hrtime() > deadline then
        fail(stage, ('run deadline of %d s reached'):format(deadline_s))
    end
end

log(
    'start: nvim %s, experiment=%s, provider=%s, model=%s, project=%s, cases=%d, context=%s, concurrency=%d',
    tostring(vim.version().major) .. '.' .. tostring(vim.version().minor) .. '.' .. tostring(vim.version().patch),
    experiment,
    provider_name,
    model,
    project,
    n_cases,
    context_on and 'on' or 'off',
    concurrency
)
log('after_cursor_filter_length = %d', after_filter)

vim.opt.runtimepath:append(vim.fn.expand '~/.local/share/nvim/site')
vim.opt.runtimepath:append(repo_dir)
vim.opt.swapfile = false
vim.cmd 'filetype plugin indent on'
log 'runtime path set, loading the plugin'

local bilayer = require 'bilayer'
local config = require 'bilayer.config'
config.context_providers.lsp.enable = context_on
config.after_cursor_filter_length = after_filter
-- The bench asks for and scores one completion per case.
config.n_completions = 1
bilayer.config = config

local utils = require 'bilayer.utils'
local common = require 'bilayer.backends.common'
local cases_mod = require 'cases'
local provider = require 'provider'
local report = require 'report'
local scoring = require 'scoring'
log 'plugin and bench modules loaded'

local template = config.provider_options.openai_fim_compatible.template
log('building %s cases from %s', experiment, project)
local build_start = vim.uv.hrtime()
local cases = cases_mod[experiment](project, n_cases, block_rows)
if #cases == 0 then
    fail('case building', 'no cases found in ' .. project)
end
log('built %d cases in %.0f ms', #cases, (vim.uv.hrtime() - build_start) / 1e6)

--------------------------------------------------------------------- language server

local client_id ---@type integer?
local diag_namespace ---@type integer?
local diag_version = {} ---@type table<integer, integer>
-- rust-analyzer primes its caches after the initialize handshake. Requests that
-- need the index are queued behind it, so this flag reports the real readiness.
local index_state = { started = false, done = false }

if context_on then
    local base_handler = vim.lsp.handlers['textDocument/publishDiagnostics']
    vim.lsp.handlers['textDocument/publishDiagnostics'] = function(err, result, ctx, conf)
        if type(result) == 'table' and type(result.version) == 'number' then
            diag_version[ctx.bufnr] = math.max(diag_version[ctx.bufnr] or 0, result.version)
        end
        return base_handler(err, result, ctx, conf)
    end

    local base_progress = vim.lsp.handlers['$/progress']
    vim.lsp.handlers['$/progress'] = function(err, result, ctx, conf)
        local value = result and result.value
        if result and result.token == 'rustAnalyzer/cachePriming' and type(value) == 'table' then
            if value.kind == 'begin' then
                index_state.started = true
                log 'rust-analyzer started priming its caches'
            elseif value.kind == 'end' then
                index_state.done = true
                log 'rust-analyzer finished priming its caches'
            end
        end
        if base_progress then
            return base_progress(err, result, ctx, conf)
        end
    end

    log('starting rust-analyzer in %s', project)
    client_id = vim.lsp.start {
        name = 'rust_analyzer',
        cmd = { 'rust-analyzer' },
        root_dir = project,
        flags = { debounce_text_changes = 0 },
        on_exit = function(code, signal)
            log('rust-analyzer exited: code=%s signal=%s', tostring(code), tostring(signal))
        end,
    }
    if not client_id then
        fail('language server start', 'vim.lsp.start returned no client id')
    end
    ---@cast client_id integer
    local client = vim.lsp.get_client_by_id(client_id)
    if
        not vim.wait(init_timeout_s * 1000, function()
            return client ~= nil and client.initialized == true
        end, 20)
    then
        fail('language server initialize', ('client %d not initialized after %d s'):format(client_id, init_timeout_s))
    end
    ---@cast client vim.lsp.Client
    diag_namespace = vim.lsp.diagnostic.get_namespace(client_id)
    log(
        'rust-analyzer client %d initialized (%s), diagnostics namespace %d',
        client_id,
        client.server_info and (client.server_info.name or 'unknown') or 'unknown',
        diag_namespace
    )
end

--------------------------------------------------------------------- buffers

local buffers = {} ---@type table<string, integer>
local file_lines = {} ---@type table<string, string[]>

--- Load the file into a buffer once, then reuse it for every case in that file.
---@param case bench.Case
---@return integer
local function buffer_for(case)
    local bufnr = buffers[case.file]
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
        return bufnr
    end
    bufnr = vim.fn.bufadd(case.file)
    vim.fn.bufload(bufnr)
    vim.bo[bufnr].filetype = 'rust'
    buffers[case.file] = bufnr
    if client_id and not vim.lsp.buf_attach_client(bufnr, client_id) then
        fail('buffer attach', ('could not attach buffer %d (%s) to rust-analyzer'):format(bufnr, case.file))
    end
    return bufnr
end

---@param path string
---@return string[]
local function lines_for(path)
    if not file_lines[path] then
        file_lines[path] = vim.fn.readfile(path)
    end
    return file_lines[path]
end

--- The buffer text with the text the model has to produce cut out.
---@param case bench.Case
---@return string[]
local function cut_lines(case)
    local lines = lines_for(case.file)
    local out = {}
    if experiment == 'line' then
        for i, line in ipairs(lines) do
            if i ~= case.row + 1 then
                out[#out + 1] = line
            end
        end
    elseif experiment == 'block' then
        local first = case.row + 1
        local last = case.row + (case.nrows or 1)
        for i, line in ipairs(lines) do
            if i < first or i > last then
                out[#out + 1] = line
            end
        end
    else
        for i, line in ipairs(lines) do
            if i == case.row + 1 then
                -- The model writes the arguments and the `)` that closes the
                -- call, so both are cut out of the line. The expected text is
                -- the arguments plus that `)`; a missing `)` scores as
                -- call_closed instead of exact.
                out[#out + 1] = line:sub(1, case.col) .. line:sub(case.close_col + 1)
            else
                out[#out + 1] = line
            end
        end
    end
    return out
end

--- Wait until diagnostics for the current buffer version arrive, so a case never
--- sees diagnostics left over from the previous case.
---@param bufnr integer
local function settle(bufnr)
    if settle_ms <= 0 then
        return
    end
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    vim.wait(settle_ms, function()
        return (diag_version[bufnr] or 0) >= tick
    end, 10)
end

--- Wait until rust-analyzer has primed its caches and answers workspace/symbol.
--- Cache priming starts after the initialize handshake, and until it is done the
--- server answers workspace/symbol right away with an empty list, so wait for
--- the priming progress token and only then probe the query.
---@param bufnr integer
---@return boolean ready
local function wait_for_index(bufnr)
    ---@cast client_id integer
    local started = vim.uv.hrtime()
    log('waiting for the workspace index (budget %d s)', index_timeout_s)
    local ok = vim.wait(index_timeout_s * 1000, function()
        return index_state.done or vim.lsp.get_client_by_id(client_id) == nil
    end, 50)
    if not ok or not index_state.done then
        log(
            'cache priming did not finish within %d s (client %s)',
            index_timeout_s,
            vim.lsp.get_client_by_id(client_id) and 'alive' or 'gone'
        )
        return false
    end
    local primed_s = (vim.uv.hrtime() - started) / 1e9
    local response = vim.lsp.buf_request_sync(bufnr, 'workspace/symbol', { query = 'a' }, 5000)
    local n_symbols = 0
    for _, item in pairs(response or {}) do
        if type(item.result) == 'table' then
            n_symbols = n_symbols + #item.result
        end
    end
    if n_symbols > 0 then
        log('workspace index ready after %.1f s (%d symbols)', primed_s, n_symbols)
        return true
    end
    log('workspace symbols are still empty after priming (%.1f s)', primed_s)
    return false
end

--------------------------------------------------------------------- request

local no_suffix = vim.env.BENCH_NO_SUFFIX == '1'

--- Build the request body the same way `complete_openai_fim_base` does: the
--- template function makes the prompt, then the collected context is put in
--- front of it with two newlines between.
---@return table body
---@return integer context_chars
---@return string? lsp_context
---@return { lines_before: string, lines_after: string } filter_context
local function build_fim_body()
    local ctx = utils.get_context(utils.make_cmp_context())
    local opts = ctx.opts
    local prompt = template.prompt(ctx.lines_before, ctx.lines_after, opts)
    local lsp_context = opts.lsp_context
    if lsp_context and lsp_context ~= '' then
        prompt = lsp_context .. '\n\n' .. prompt
    end
    local suffix = not no_suffix and template.suffix and template.suffix(ctx.lines_before, ctx.lines_after, opts) or nil
    return {
        model = model,
        prompt = prompt,
        suffix = suffix,
        max_tokens = max_tokens,
        temperature = 0,
        stream = false,
    },
        lsp_context and #lsp_context or 0,
        lsp_context,
        {
            lines_before = ctx.lines_before,
            lines_after = ctx.lines_after,
        }
end

--- Build the request body the same way `complete_openai_base` does. The chat
--- input and system prompt specs are modified in place, so the options are
--- copied first.
---@return table body
---@return integer context_chars
---@return string? lsp_context
---@return { lines_before: string, lines_after: string } filter_context
local function build_chat_body()
    local ctx = utils.get_context(utils.make_cmp_context())
    local lsp_context = ctx.opts.lsp_context
    local options = vim.deepcopy(config.provider_options.openai_compatible)
    local chat_input = utils.make_chat_llm_shot(ctx, options.chat_input)
    local chat_messages = common.create_chat_messages_from_list(chat_input)
    local few_shots = vim.deepcopy(utils.get_or_eval_value(options.few_shots))
    local system = utils.make_system_prompt(options.system, config.n_completions)
    table.insert(few_shots, 1, { role = 'system', content = system })
    vim.list_extend(few_shots, chat_messages)
    local body = { model = model, messages = few_shots, stream = false }
    body = vim.tbl_deep_extend('force', body, options.optional or {})
    body.max_tokens = max_tokens
    body.temperature = 0
    return body,
        lsp_context and #lsp_context or 0,
        lsp_context,
        {
            lines_before = ctx.lines_before,
            lines_after = ctx.lines_after,
        }
end

local build_body = build_fim_body
if provider_name == 'chat' then
    build_body = build_chat_body
end

---@param case bench.Case
---@param output string?
---@return boolean match Exact match.
---@return string? got
---@return integer? lines_ok Lines of the block that matched, for block cases.
---@return integer? lines_total Lines the block has, for block cases.
---@return boolean call_closed The call is closed, with a missing final `)` tolerated.
local function score(case, output)
    if not output then
        return false, nil, nil, nil, false
    end
    local text = output:gsub('\r', '')
    if experiment == 'line' then
        local line = vim.trim(scoring.first_line(text) or '')
        local match = line == vim.trim(case.expected)
        return match, line, nil, nil, match
    end
    if experiment == 'block' then
        local want = scoring.block_lines(case.expected)
        local got = scoring.block_lines(text)
        local lines_ok = 0
        for i = 1, math.min(#want, #got) do
            if want[i] == got[i] then
                lines_ok = lines_ok + 1
            end
        end
        local match = #got == #want and lines_ok == #want
        return match, table.concat(got, '\n'), lines_ok, #want, match
    end
    local outcome = scoring.args(text, case.expected)
    return outcome.match, outcome.got, nil, nil, outcome.call_closed
end

---@class bench.ScoredResult : bench.Result
---@field got string?
---@field lines_ok? integer
---@field lines_total? integer
---@field call_closed boolean The call is closed, with a missing final `)` tolerated.
---@field raw_output? string? The model answer before filtering.
---@field trimmed_chars? integer Characters the filter removed.

---@param case bench.Case
---@param text string?
---@param err string?
---@param ms number
---@param context_chars integer
---@return bench.ScoredResult
local function make_result(case, text, err, ms, context_chars)
    local match, got, lines_ok, lines_total, call_closed = false, nil, nil, nil, false
    if not err then
        match, got, lines_ok, lines_total, call_closed = score(case, text)
    end
    return {
        file = case.file,
        row = case.row,
        expected = case.expected,
        output = text,
        got = got,
        match = match,
        call_closed = call_closed,
        lines_ok = lines_ok,
        lines_total = lines_total,
        error = err,
        context_chars = context_chars,
        ms = ms,
    }
end

--------------------------------------------------------------------- run

local results = {} ---@type bench.ScoredResult[]
local pending = 0
local win = vim.api.nvim_get_current_win()

---@param err string
---@return boolean
local function retryable(err)
    if err:match '^http 429' then
        return true
    end
    local status = err:match '^http (%d%d%d)'
    if status then
        return status:sub(1, 1) == '5'
    end
    return true
end

--- Wait until the one-minute token budget has room for `tokens`.
---@param tokens integer
local function reserve_tokens(tokens)
    local now = vim.uv.hrtime()
    if now - window_start >= 60e9 then
        window_start = now
        window_tokens = 0
    end
    local announced = false
    while window_tokens + tokens > tpm_limit do
        check_deadline 'token budget'
        local wait_ms = (window_start + 60e9 - vim.uv.hrtime()) / 1e6
        if not announced and wait_ms > 500 then
            log('token budget is full, pausing up to %.0f s (limit %d per minute)', wait_ms / 1000, tpm_limit)
            announced = true
        end
        vim.wait(math.max(math.min(wait_ms, 1000), 50))
        now = vim.uv.hrtime()
        if now - window_start >= 60e9 then
            window_start = now
            window_tokens = 0
        end
    end
    if announced then
        log 'token budget has room again'
    end
    window_tokens = window_tokens + tokens
end

---@param index integer
---@param case bench.Case
---@param body table
---@param context_chars integer
---@param filter_context { lines_before: string, lines_after: string }
local function request(index, case, body, context_chars, filter_context)
    pending = pending + 1
    local attempts = 0
    local total_ms = 0
    -- Rust code is roughly four characters per token; overestimating is safe.
    local prompt_chars = #(body.prompt or '')
    if body.messages then
        prompt_chars = 0
        for _, message in ipairs(body.messages) do
            prompt_chars = prompt_chars + #message.content
        end
    end
    local estimate = math.ceil((prompt_chars + #(body.suffix or '')) / 3.5) + max_tokens

    local complete = provider.complete
    if provider_name == 'chat' then
        complete = provider.complete_chat
    end

    local function send()
        attempts = attempts + 1
        if index == 1 and attempts == 1 then
            if body.messages then
                log(
                    'first request sent: %d messages, %d chars, about %d tokens',
                    #body.messages,
                    prompt_chars,
                    estimate
                )
            else
                log(
                    'first request sent: prompt=%d chars, suffix=%d chars, about %d tokens',
                    #body.prompt,
                    body.suffix and #body.suffix or 0,
                    estimate
                )
            end
        end
        complete(body, MAX_TIMEOUT_S, function(text, err, ms)
            total_ms = total_ms + ms
            if err and retryable(err) and attempts <= #RETRY_DELAYS_MS and total_ms < request_budget_ms then
                local delay_ms = RETRY_DELAYS_MS[attempts]
                if err:match '^http 429' then
                    -- The server's token window is ahead of ours, so retrying
                    -- quickly hits the same limit. Wait for the window to clear
                    -- and lower our budget only if it still refuses afterwards.
                    delay_ms = math.max(delay_ms, attempts * 15000)
                    if attempts > 1 then
                        tpm_limit = math.max(math.floor(tpm_limit * 0.7), 40000)
                        window_start = vim.uv.hrtime()
                        window_tokens = 0
                        log('still rate limited, token budget lowered to %d per minute', tpm_limit)
                    end
                end
                log(
                    'request %d/%d failed in %.0f ms, retry %d in %d ms: %s',
                    index,
                    #cases,
                    ms,
                    attempts,
                    delay_ms,
                    err
                )
                vim.defer_fn(send, delay_ms)
                return
            end
            if err and total_ms >= request_budget_ms then
                err = ('%s (request budget of %.0f s exceeded)'):format(err, request_budget_ms / 1000)
            end
            -- Score the text the editor would insert, not the raw answer.
            local scored_text = text
            if text and after_filter > 0 then
                scored_text = common.filter_context_sequences_in_items({ text }, filter_context)[1]
            end
            local result = make_result(case, scored_text, err, total_ms, context_chars)
            result.raw_output = text
            result.trimmed_chars = text and (vim.fn.strchars(text) - vim.fn.strchars(scored_text or '')) or 0
            results[index] = result
            pending = pending - 1
            if result.error then
                log('request %d/%d FAILED after %.0f ms: %s', index, #cases, total_ms, result.error)
            else
                log(
                    'request %d/%d done in %.0f ms: %s (context %d chars, pending %d)',
                    index,
                    #cases,
                    total_ms,
                    result.match and 'match' or 'miss',
                    context_chars,
                    pending
                )
            end
        end)
    end

    reserve_tokens(estimate)
    send()
end

if context_on then
    ---@cast client_id integer
    local first_bufnr = buffer_for(cases[1])
    vim.api.nvim_set_current_buf(first_bufnr)
    local first_client = vim.lsp.get_client_by_id(client_id)
    if first_client == nil then
        fail('language server', ('client %d exited before the run started'):format(client_id))
    end
    if not wait_for_index(vim.api.nvim_get_current_buf()) then
        fail('workspace index', ('workspace symbols still empty after %d s'):format(index_timeout_s))
    end
    log(
        'case buffers ready: attached to client %d, %d workspace clients',
        client_id,
        #vim.lsp.get_clients { bufnr = first_bufnr }
    )
end

log('running %d cases with concurrency %d', #cases, concurrency)
for index, case in ipairs(cases) do
    check_deadline 'cases'
    local prep_start = vim.uv.hrtime()
    local bufnr = buffer_for(case)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, cut_lines(case))
    vim.api.nvim_win_set_cursor(win, { case.row + 1, case.col })

    if context_on then
        if diag_namespace == nil then
            fail('diagnostics', ('no diagnostics namespace for client %d'):format(client_id))
        end
        vim.diagnostic.reset(diag_namespace, bufnr)
        settle(bufnr)
    end

    local body, context_chars, lsp_context, filter_context = build_body()
    if index <= debug_cases then
        if body.messages then
            print(
                ('case %d: %s:%d ctx=%d messages=%d prep=%.0fms'):format(
                    index,
                    case.file,
                    case.row + 1,
                    context_chars,
                    #body.messages,
                    (vim.uv.hrtime() - prep_start) / 1e6
                )
            )
            if index == 1 then
                local last = body.messages[#body.messages]
                print '--- last chat message (first 600 chars) ---'
                print(last.content:sub(1, 600))
                print '--- end ---'
            end
        else
            print(
                ('case %d: %s:%d ctx=%d prompt=%d suffix=%d prep=%.0fms'):format(
                    index,
                    case.file,
                    case.row + 1,
                    context_chars,
                    #body.prompt,
                    body.suffix and #body.suffix or 0,
                    (vim.uv.hrtime() - prep_start) / 1e6
                )
            )
        end
        if lsp_context and index == 1 then
            print '--- editor_context (first 600 chars) ---'
            print(lsp_context:sub(1, 600))
            print '--- end ---'
        end
    end

    request(index, case, body, context_chars, filter_context)

    while pending >= concurrency do
        check_deadline 'requests'
        vim.wait(100, function()
            return pending < concurrency
        end, 10)
    end
end

while pending > 0 do
    check_deadline 'requests'
    vim.wait(100, function()
        return pending == 0
    end, 10)
end

local wall_s = (vim.uv.hrtime() - run_start) / 1e9

if #results ~= #cases then
    fail('results', ('only %d of %d cases returned a result'):format(#results, #cases))
end

local n_errors = 0
local first_error
for _, result in ipairs(results) do
    if result.error then
        n_errors = n_errors + 1
        first_error = first_error or result.error
    end
end
if n_errors > 0 then
    -- The failed cases score as misses, and the run still writes its results
    -- and exits non-zero so the failures cannot go unnoticed.
    log(
        '%d of %d requests failed and were scored as misses, first error: %s',
        n_errors,
        #results,
        tostring(first_error)
    )
end

log('all %d requests finished in %.1f s, writing the result', #cases, wall_s)

local trimmed_cases = 0
local trimmed_chars = 0
for _, result in ipairs(results) do
    if result.trimmed_chars > 0 then
        trimmed_cases = trimmed_cases + 1
        trimmed_chars = trimmed_chars + result.trimmed_chars
    end
end
log('after-cursor filter changed %d of %d completions, %d characters trimmed', trimmed_cases, #results, trimmed_chars)

local function plugin_version()
    local result = vim.system({ 'git', '-C', repo_dir, 'rev-parse', 'HEAD' }, { text = true }):wait()
    if result.code == 0 and result.stdout then
        return (result.stdout:gsub('%s+$', ''))
    end
    return 'unknown'
end

local meta = {
    experiment = experiment,
    provider = provider_name,
    project = project,
    n_cases = #cases,
    model = model,
    max_tokens = max_tokens,
    temperature = 0,
    after_filter = after_filter,
    no_suffix = no_suffix,
    concurrency = concurrency,
    lsp_settle_ms = settle_ms,
    plugin_version = plugin_version(),
    request_failures = n_errors,
    cases = cases,
    results_dir = vim.env.BENCH_RESULTS,
}
local path = report.write(meta, context_on, results, wall_s)
report.print_table(meta, context_on, results, wall_s, path)

if debug_cases > 0 then
    local shown = 0
    for _, result in ipairs(results) do
        if not result.match and shown < 5 then
            shown = shown + 1
            print(
                ('miss %s:%d\n  want %q\n  got  %q%s'):format(
                    result.file,
                    result.row + 1,
                    vim.trim(result.expected),
                    result.got or '',
                    result.error and ('\n  err  ' .. result.error) or ''
                )
            )
        end
    end
end

io.stdout:flush()
log('results written to %s', path)
-- Only request failures make the run exit non-zero; they are already in the
-- result file and in the printed summary.
os.exit(n_errors > 0 and 1 or 0)
