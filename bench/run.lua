-- Headless entry point for the editor-context benchmark.
--
-- Environment variables:
--   BENCH_EXPERIMENT       line | args | block          (required)
--   BENCH_PROJECT          path of the Rust project      (required)
--   BENCH_PROVIDER         fim | chat                    (default: fim)
--   BENCH_MODEL            model name                    (default: Qwen/Qwen3-Coder-30B-A3B-Instruct)
--   BENCH_CASES            number of cases               (default: 200 line, 50 args, 60 block)
--   BENCH_BANK             case bank directory           (default: unset, build from BENCH_PROJECT)
--   BENCH_SPLIT            dev | heldout                 (default: dev; heldout needs an explicit value)
--   BENCH_CONTEXT          on | off                      (default: on)
--   BENCH_LSP_PLACEMENT    top | top_comment | before_cursor | before_cursor_comment (default: top)
--   BENCH_AFTER_FILTER     after_cursor_filter_length    (default: 0)
--   BENCH_CONCURRENCY      parallel requests              (default: 2)
--   BENCH_MAX_TOKENS       completion budget              (default: 96 line, 40 args, 128 block)
--   BENCH_BLOCK_LINES      lines per block case           (default: 3)
--   BENCH_LSP_SETTLE_MS    diagnostics settle time        (default: 120)
--   BENCH_RESULTS          results directory              (default: bench/results)
--   BENCH_DEBUG            print the first N case bodies  (default: 0)
--   BENCH_INIT_TIMEOUT_S   language server start budget   (default: 60)
--   BENCH_INDEX_TIMEOUT_S  workspace index budget         (default: 300)
--   BENCH_REQUEST_BUDGET_S budget for one case, retries included (default: 180)
--   BENCH_DEADLINE_S       whole run budget               (default: 1800)
--   BENCH_NO_SUFFIX        1 leaves the suffix out of the FIM body (default: 0)
--   BENCH_CONTEXT_EDITS    1 seeds a recent edit for every case (default: 0)
--   BENCH_SEED_EDITS       JSON {"path","line","text"} to seed instead (default: unset)
--   BENCH_CASE_IDS         comma-separated case ids to run (default: unset, run the whole split)
--   BENCH_CONTEXT_MAX_CHARS character budget of the collected context (default: the plugin's own value)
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
local repo_context_on = vim.env.BENCH_REPO_CONTEXT == 'on' or vim.env.BENCH_REPO_CONTEXT == '1'
local repo_format = vim.env.BENCH_REPO_FORMAT or 'comment'
if repo_format ~= 'comment' and repo_format ~= 'raw' then
    fail('config', 'BENCH_REPO_FORMAT must be "comment" or "raw"')
end
local fim_header = vim.env.BENCH_FIM_HEADER or 'default'
if fim_header ~= 'default' and fim_header ~= 'path' and fim_header ~= 'none' then
    fail('config', 'BENCH_FIM_HEADER must be "default", "path" or "none"')
end
local lsp_skip_cursor_diag = vim.env.BENCH_LSP_SKIP_CURSOR_DIAG == '1'
local lsp_dedupe = vim.env.BENCH_LSP_DEDUPE == '1'
local virtualedit_on = vim.env.BENCH_VIRTUALEDIT == '1'
local lsp_placement = vim.env.BENCH_LSP_PLACEMENT or 'top'
local lsp_placements = {
    top = true,
    top_comment = true,
    before_cursor = true,
    before_cursor_comment = true,
}
if not lsp_placements[lsp_placement] then
    fail('config', 'BENCH_LSP_PLACEMENT must be "top", "top_comment", "before_cursor" or "before_cursor_comment"')
end
local after_filter = env_number('BENCH_AFTER_FILTER', 0)
local block_rows = env_number('BENCH_BLOCK_LINES', 3)
local n_cases = env_number('BENCH_CASES', experiment == 'line' and 200 or experiment == 'block' and 60 or 50)
local concurrency = math.max(env_number('BENCH_CONCURRENCY', 2), 1)
local max_tokens = env_number('BENCH_MAX_TOKENS', experiment == 'line' and 96 or experiment == 'block' and 128 or 40)
local settle_ms = env_number('BENCH_LSP_SETTLE_MS', 120)
local edits_on = vim.env.BENCH_CONTEXT_EDITS == '1'
---@type { path: string, line: integer, text: string }?
local seed_edit
local seed_edits = vim.env.BENCH_SEED_EDITS
if seed_edits and seed_edits ~= '' then
    local ok, decoded = pcall(vim.json.decode, seed_edits)
    if not ok or type(decoded) ~= 'table' or type(decoded.path) ~= 'string' or type(decoded.text) ~= 'string' then
        fail('config', 'BENCH_SEED_EDITS must be a JSON object with path, line and text')
    end
    seed_edit = { path = decoded.path, line = tonumber(decoded.line) or 1, text = decoded.text }
    edits_on = true
end
local debug_cases = env_number('BENCH_DEBUG', 0)
local init_timeout_s = env_number('BENCH_INIT_TIMEOUT_S', 60)
local index_timeout_s = env_number('BENCH_INDEX_TIMEOUT_S', 300)
local request_budget_ms = env_number('BENCH_REQUEST_BUDGET_S', 180) * 1000
local deadline_s = env_number('BENCH_DEADLINE_S', 1800)
local deadline = run_start + deadline_s * 1e9
-- SiliconFlow rejects requests over a tokens-per-minute limit, so keep a
-- one-minute token budget and lower it whenever a 429 still comes back. Only
-- the starting value describes the configuration; the lowered value tracks how
-- the run was paced and stays out of the identity.
local tpm_limit_start = env_number('BENCH_TPM', 200000)
local tpm_limit = tpm_limit_start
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
local context_max_chars = env_number('BENCH_CONTEXT_MAX_CHARS', config.context_providers.lsp.max_chars)
config.context_providers.lsp.max_chars = context_max_chars
local max_diagnostics = env_number('BENCH_LSP_MAX_DIAGNOSTICS', config.context_providers.lsp.max_diagnostics)
config.context_providers.lsp.max_diagnostics = max_diagnostics
config.context_providers.lsp.skip_cursor_line_diagnostics = lsp_skip_cursor_diag
config.context_providers.lsp.dedupe_visible = lsp_dedupe
config.context_providers.repo.enable = repo_context_on
config.context_providers.repo.format = repo_format
config.context_providers.repo.max_chars = env_number('BENCH_REPO_MAX_CHARS', config.context_providers.repo.max_chars)
config.context_providers.repo.include_manifest = (vim.env.BENCH_REPO_MANIFEST or '1') ~= '0'
config.context_providers.repo.include_definitions = (vim.env.BENCH_REPO_DEFS or '1') ~= '0'
config.context_providers.repo.include_similar = (vim.env.BENCH_REPO_SIMILAR or '1') ~= '0'
config.context_providers.repo.min_score = env_number('BENCH_REPO_MIN_SCORE', config.context_providers.repo.min_score)
config.context_window = env_number('BENCH_CONTEXT_WINDOW', config.context_window)
if virtualedit_on then
    vim.opt.virtualedit = 'onemore'
end
config.after_cursor_filter_length = after_filter
-- The bench asks for and scores one completion per case.
config.n_completions = 1
config.provider = provider_name == 'chat' and 'openai_compatible' or 'openai_fim_compatible'
bilayer.config = config

local utils = require 'bilayer.utils'
local common = require 'bilayer.backends.common'
local bank_cases = require 'bank_cases'
local provider = require 'provider'
local report = require 'report'
local scoring = require 'scoring'
log 'plugin and bench modules loaded'

local options = config.provider_options[config.provider]
options.model = model
options.name = vim.env.BENCH_PROVIDER_NAME or 'SiliconFlow'
local default_ep = 'https://api.siliconflow.cn/v1/' .. (provider_name == 'chat' and 'chat/completions' or 'completions')
options.end_point = (vim.env.BENCH_END_POINT and vim.env.BENCH_END_POINT ~= '') and vim.env.BENCH_END_POINT
    or default_ep
options.api_key = provider.get_api_key
options.stream = false
if provider_name == 'chat' and vim.env.BENCH_CHAT_STYLE == 'lean' then
    options.system = config.lean_fim_system
    options.chat_input = config.lean_fim_chat_input
    options.few_shots = {}
end
if vim.env.BENCH_DISABLE_THINKING == '1' then
    options.optional = vim.tbl_deep_extend('force', options.optional or {}, { enable_thinking = false })
end
local runtime = require 'runtime'
local runtime_plan, runtime_errors = runtime.resolve(project)
if not runtime_plan then
    fail('runtime resolve', table.concat(runtime_errors, '; '))
end
local run_runtime = runtime.capture(runtime_plan)
if not run_runtime.runtime_manifest_hash then
    fail('runtime capture', table.concat(run_runtime.identity_errors, '; '))
end
-- The runtime resolver loads this exact parser before case parsing or collection.
if runtime_plan.parser_path then
    local loaded = vim.treesitter.language.add('rust', { path = runtime_plan.parser_path })
    if not loaded then
        fail('runtime parser', 'RUNTIME_PARSER: pinned parser could not load')
    end
end
local bank_dir = vim.env.BENCH_BANK
if bank_dir and bank_dir ~= '' then
    log('loading %s cases from bank %s (split %s)', experiment, bank_dir, vim.env.BENCH_SPLIT or 'dev')
else
    log('building %s cases from %s', experiment, project)
end
local build_start = vim.uv.hrtime()
local ok_cases, cases = pcall(bank_cases.load, vim.env, project, experiment, n_cases, block_rows)
if not ok_cases then
    fail('case building', tostring(cases))
end
---@cast cases table[]
if #cases == 0 then
    fail('case building', 'no cases found in ' .. project)
end
log('loaded %d cases in %.0f ms', #cases, (vim.uv.hrtime() - build_start) / 1e6)

local case_ids_env = vim.env.BENCH_CASE_IDS
if case_ids_env and case_ids_env ~= '' then
    local wanted = {}
    for id in case_ids_env:gmatch '[^,%s]+' do
        wanted[id] = true
    end
    local kept = {}
    for _, case in ipairs(cases) do
        if wanted[case.case_id] then
            kept[#kept + 1] = case
        end
    end
    if #kept == 0 then
        fail('config', 'BENCH_CASE_IDS names no case from this split')
    end
    cases = kept
    log('kept %d cases named by BENCH_CASE_IDS', #kept)
end

-- Cases may live in several crates; rust-analyzer has to run from the crate
-- that owns each file, so group the files by their Cargo.toml directory.
local lsp_roots = runtime.roots(cases, project)
log('language server roots: %s', table.concat(lsp_roots, ', '))
local roots_by_file = {} ---@type table<string, string>

--- The LSP root that owns a case file.
---@param file string
---@return string
local function case_root(file)
    local root = roots_by_file[file]
    if not root then
        root = runtime.lsp_root(file, project)
        roots_by_file[file] = root
    end
    return root
end

local identity = require 'identity'
local results_dir = vim.fs.normalize(vim.fn.fnamemodify(vim.env.BENCH_RESULTS or (bench_dir .. '/results'), ':p'))
local identity_exclude = { [results_dir] = true }
local identity_settings = {
    experiment = experiment,
    max_tokens = max_tokens,
    temperature = 0,
    edits_on = edits_on,
    lsp_placement = lsp_placement,
    seed_kind = seed_edit and 'explicit' or (edits_on and 'next_line' or 'none'),
    definition_body_lines = config.context_providers.lsp.definition_body_lines,
    timeout_ms = config.context_providers.lsp.timeout_ms,
    context_max_chars = context_max_chars,
    max_diagnostics = max_diagnostics,
    lsp_skip_cursor_diag = lsp_skip_cursor_diag,
    lsp_dedupe = lsp_dedupe,
    repo_context_on = repo_context_on,
    repo_format = repo_format,
    repo_max_chars = config.context_providers.repo.max_chars,
    repo_manifest = config.context_providers.repo.include_manifest,
    repo_defs = config.context_providers.repo.include_definitions,
    repo_similar = config.context_providers.repo.include_similar,
    fim_header = fim_header,
    virtualedit_on = virtualedit_on,
    context_window = config.context_window,
    no_suffix = vim.env.BENCH_NO_SUFFIX == '1',
    case_ids = vim.env.BENCH_CASE_IDS,
    concurrency = concurrency,
    settle_ms = settle_ms,
    request_budget_ms = request_budget_ms,
    retry_delays_ms = RETRY_DELAYS_MS,
    request_timeout_s = MAX_TIMEOUT_S,
    tpm_limit = tpm_limit_start,
    init_timeout_s = init_timeout_s,
    index_timeout_s = index_timeout_s,
    deadline_s = deadline_s,
    nvim = tostring(vim.version()),
    expandtab = vim.o.expandtab,
    shiftwidth = vim.o.shiftwidth,
    tabstop = vim.o.tabstop,
}
log 'capturing source and configuration identities without network access'
local run_identity = identity.capture(project, repo_dir, config, options, identity_settings, identity_exclude)

--------------------------------------------------------------------- language server

local client_ids = {} ---@type table<string, integer>
local diag_namespaces = {} ---@type table<string, integer>
local diag_version = {} ---@type table<integer, integer>
-- rust-analyzer primes its caches after the initialize handshake. Requests that
-- need the index are queued behind it, so this flag reports the real readiness.
-- It is kept per client because every root has its own server.
local index_state = {} ---@type table<integer, { started: boolean, done: boolean }>

---@param id integer
---@return { started: boolean, done: boolean }
local function index_state_for(id)
    local state = index_state[id]
    if not state then
        state = { started = false, done = false }
        index_state[id] = state
    end
    return state
end

if context_on then
    local base_handler = vim.lsp.handlers['textDocument/publishDiagnostics']
    vim.lsp.handlers['textDocument/publishDiagnostics'] = function(err, result, ctx, conf)
        if type(result) == 'table' and type(result.version) == 'number' then
            -- Server-initiated pushes carry no buffer, only a URI.
            local bufnr = ctx.bufnr
            if not bufnr and type(result.uri) == 'string' then
                bufnr = vim.uri_to_bufnr(result.uri)
            end
            if bufnr then
                diag_version[bufnr] = math.max(diag_version[bufnr] or 0, result.version)
            end
        end
        return base_handler(err, result, ctx, conf)
    end

    local base_progress = vim.lsp.handlers['$/progress']
    vim.lsp.handlers['$/progress'] = function(err, result, ctx, conf)
        local value = result and result.value
        if result and result.token == 'rustAnalyzer/cachePriming' and type(value) == 'table' then
            local state = index_state_for(ctx.client_id or 0)
            if value.kind == 'begin' then
                state.started = true
                log('rust-analyzer client %d started priming its caches', ctx.client_id or 0)
            elseif value.kind == 'end' then
                state.done = true
                log('rust-analyzer client %d finished priming its caches', ctx.client_id or 0)
            end
        end
        if base_progress then
            return base_progress(err, result, ctx, conf)
        end
    end

    for _, root in ipairs(lsp_roots) do
        log('starting rust-analyzer in %s', root)
        local id = vim.lsp.start {
            name = 'rust_analyzer',
            cmd = { runtime_plan.commands.rust_analyzer[1] },
            cmd_env = {
                RUSTC = runtime_plan.commands.rustc[1],
                CARGO = runtime_plan.commands.cargo[1],
                RUSTUP_AUTO_INSTALL = '0',
                RUSTUP_NO_UPDATE_CHECK = '1',
                CARGO_NET_OFFLINE = 'true',
            },
            root_dir = root,
            flags = { debounce_text_changes = 0 },
            on_exit = function(code, signal)
                log('rust-analyzer in %s exited: code=%s signal=%s', root, tostring(code), tostring(signal))
            end,
        }
        if not id then
            fail('language server start', ('vim.lsp.start returned no client id for %s'):format(root))
        end
        ---@cast id integer
        local client = vim.lsp.get_client_by_id(id)
        if
            not vim.wait(init_timeout_s * 1000, function()
                return client ~= nil and client.initialized == true
            end, 20)
        then
            fail(
                'language server initialize',
                ('client %d (%s) not initialized after %d s'):format(id, root, init_timeout_s)
            )
        end
        ---@cast client vim.lsp.Client
        client_ids[root] = id
        diag_namespaces[root] = vim.lsp.diagnostic.get_namespace(id)
        log(
            'rust-analyzer client %d initialized in %s (%s), diagnostics namespace %d',
            id,
            root,
            client.server_info and (client.server_info.name or 'unknown') or 'unknown',
            diag_namespaces[root]
        )
    end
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
    local root = case_root(case.file)
    local client_id = client_ids[root]
    if client_id and not vim.lsp.buf_attach_client(bufnr, client_id) then
        fail(
            'buffer attach',
            ('could not attach buffer %d (%s) to rust-analyzer for %s'):format(bufnr, case.file, root)
        )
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
                -- This reconstruction task removes the arguments and the closing
                -- `)`. Exact match requires both; arguments_match tolerates a
                -- missing closing `)` and does not establish compilation success.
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
---@param client_id integer
---@param bufnr integer
---@return boolean ready
local function wait_for_index(client_id, bufnr)
    local state = index_state_for(client_id)
    local started = vim.uv.hrtime()
    log('waiting for the workspace index of client %d (budget %d s)', client_id, index_timeout_s)
    local ok = vim.wait(index_timeout_s * 1000, function()
        return state.done or vim.lsp.get_client_by_id(client_id) == nil
    end, 50)
    if not ok or not state.done then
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

local openai_base = require 'bilayer.backends.openai_base'
local build_request = provider_name == 'chat' and openai_base.build_chat_request or openai_base.build_fim_request

--- Assemble the request with the production provider options and transforms.
---@return bilayer.OpenAIRequest
---@return integer context_chars
---@return string? lsp_context
---@return { lines_before: string, lines_after: string } filter_context
---@return bilayer.context.lsp.Stats? collection_stats
---@return bilayer.context.repo.Stats? repo_stats
local function build_case_request()
    local ctx = utils.get_context(utils.make_cmp_context())
    ctx.opts.lsp_placement = lsp_placement
    ctx.opts.fim_header = fim_header
    ctx.request = {
        stream = false,
        body = { model = model, max_tokens = max_tokens, temperature = 0, stream = false },
    }
    local lsp_context = ctx.opts.lsp_context
    local repo_context = ctx.opts.repo_context
    local request_options = vim.deepcopy(options)
    if provider_name == 'fim' and no_suffix then
        request_options.template.suffix = nil
    end
    local assembled = build_request(request_options, ctx)
    local total_ctx_chars = (lsp_context and #lsp_context or 0) + (repo_context and #repo_context or 0)
    return assembled,
        total_ctx_chars,
        lsp_context or repo_context,
        {
            lines_before = ctx.lines_before,
            lines_after = ctx.lines_after,
        },
        ctx.opts.lsp_stats,
        ctx.opts.repo_stats
end

--- Characters in the recent_edits block of the collected context, 0 when the
--- context has no such block.
---@param context string?
---@return integer
local function recent_edits_chars(context)
    if not context then
        return 0
    end
    local chars = 0
    local in_block = false
    for line in (context .. '\n'):gmatch '([^\n]*)\n' do
        if in_block then
            -- The header of the next block or the closing wrapper ends the body.
            if line == '</editor_context>' or line:sub(-1) == ':' then
                break
            end
            chars = chars + vim.fn.strchars(line) + 1
        elseif line == 'recent_edits:' then
            in_block = true
            chars = vim.fn.strchars(line) + 1
        end
    end
    return chars
end

--- Describe the request that was actually built for one case.
--- Chat requests carry a list of messages instead of one prompt, so their prompt
--- fields are nil; the suffix and the recent-edits block only exist on FIM
--- requests.
---@param assembled bilayer.OpenAIRequest
---@param lsp_context string?
---@return { prompt_chars: integer?, suffix_chars: integer, context_offset: integer?, recent_edits_chars: integer, prompt_dump: string? }
local function request_evidence(assembled, lsp_context)
    local body = assembled.body
    local prompt = body.prompt
    local evidence = {
        prompt_chars = prompt and vim.fn.strchars(prompt) or nil,
        suffix_chars = body.suffix and vim.fn.strchars(body.suffix) or 0,
        context_offset = prompt and 0 or nil,
        recent_edits_chars = recent_edits_chars(lsp_context),
    }
    if prompt and lsp_context and lsp_context ~= '' then
        evidence.context_offset = prompt:find(lsp_context, 1, true) or 0
    end
    if debug_cases > 0 and prompt then
        evidence.prompt_dump = vim.fn.strcharpart(prompt, 0, 4000)
    end
    return evidence
end

---@param case bench.Case
---@param output string?
---@return boolean match Exact match.
---@return string? got
---@return integer? lines_ok Lines of the block that matched, for block cases.
---@return integer? lines_total Lines the block has, for block cases.
---@return boolean arguments_match Arguments match, with a missing final `)` tolerated.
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
    return outcome.match, outcome.got, nil, nil, outcome.arguments_match
end

---@class bench.ScoredResult : bench.Result
---@field got string?
---@field lines_ok? integer
---@field lines_total? integer
---@field arguments_match boolean Arguments match, with a missing final `)` tolerated.
---@field raw_output? string? The model answer before filtering.
---@field trimmed_chars? integer Characters the filter removed.
---@field prompt_chars? integer Characters in the FIM prompt.
---@field suffix_chars? integer Characters in the FIM suffix.
---@field context_offset? integer 1-based byte index where the collected context starts in the FIM prompt.
---@field recent_edits_chars integer Characters in the recent_edits block of the collected context.
---@field prompt_dump? string The start of the FIM prompt, recorded with BENCH_DEBUG.
---@field lsp_root? string Root of the rust-analyzer client that served the case.

---@param case bench.Case|bench.BankCase
---@param text string?
---@param err string?
---@param ms number
---@param context_chars integer
---@param evidence table Per-case request evidence.
---@return bench.ScoredResult
local function make_result(case, text, err, ms, context_chars, evidence)
    local match, got, lines_ok, lines_total, arguments_match = false, nil, nil, nil, false
    if not err then
        match, got, lines_ok, lines_total, arguments_match = score(case, text)
    elseif experiment == 'block' then
        lines_ok = 0
        lines_total = #scoring.block_lines(case.expected)
    end
    return {
        file = case.file,
        row = case.row,
        case_id = case.case_id,
        case_hash = case.case_hash,
        expected = case.expected,
        output = text,
        got = got,
        match = match,
        arguments_match = arguments_match,
        lines_ok = lines_ok,
        lines_total = lines_total,
        error = err,
        context_chars = context_chars,
        prompt_chars = evidence.prompt_chars,
        suffix_chars = evidence.suffix_chars,
        context_offset = evidence.context_offset,
        recent_edits_chars = evidence.recent_edits_chars,
        prompt_dump = evidence.prompt_dump,
        lsp_root = case_root(case.file),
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
---@param assembled bilayer.OpenAIRequest
---@param context_chars integer
---@param filter_context { lines_before: string, lines_after: string }
---@param collection_stats bilayer.context.lsp.Stats?
---@param evidence table Per-case request evidence.
local function request(index, case, assembled, context_chars, filter_context, collection_stats, evidence)
    local body = assembled.body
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

    local response_field = provider_name == 'chat' and 'message' or 'text'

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
        provider.complete_request(assembled, MAX_TIMEOUT_S, response_field, function(text, err, ms)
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
            local result = make_result(case, scored_text, err, total_ms, context_chars, evidence)
            result.collection_stats = collection_stats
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
    for _, root in ipairs(lsp_roots) do
        local first
        for _, case in ipairs(cases) do
            if case_root(case.file) == root then
                first = case
                break
            end
        end
        if not first then
            fail('language server', ('no case uses the language server root %s'):format(root))
        end
        local bufnr = buffer_for(first)
        vim.api.nvim_set_current_buf(bufnr)
        local client_id = client_ids[root]
        local first_client = vim.lsp.get_client_by_id(client_id)
        if first_client == nil then
            fail('language server', ('client %d for %s exited before the run started'):format(client_id, root))
        end
        if not wait_for_index(client_id, bufnr) then
            fail(
                'workspace index',
                ('workspace symbols in %s are still empty after %d s'):format(root, index_timeout_s)
            )
        end
        log(
            'case buffers for %s ready: attached to client %d, %d clients on the buffer',
            root,
            client_id,
            #vim.lsp.get_clients { bufnr = bufnr }
        )
    end
end

log('running %d cases with concurrency %d', #cases, concurrency)
for index, case in ipairs(cases) do
    check_deadline 'cases'
    local prep_start = vim.uv.hrtime()
    local bufnr = buffer_for(case)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, cut_lines(case))
    vim.api.nvim_win_set_cursor(win, { case.row + 1, case.col })

    -- The cut above is a buffer write, so the recorder counts it as a recent
    -- edit. Clear the records before collecting the context and seed only when
    -- this run asks for them.
    local edits = require 'bilayer.context.edits'
    edits.reset()
    if edits_on then
        if seed_edit then
            edits.seed(seed_edit.path, seed_edit.line, seed_edit.text)
        else
            -- The record must not carry the answer, so seed the line below the
            -- cut rather than the removed line.
            edits.seed(case.file, case.row + 2, lines_for(case.file)[case.row + 2] or '')
        end
    end

    if context_on then
        local diag_namespace = diag_namespaces[case_root(case.file)]
        if diag_namespace == nil then
            fail('diagnostics', ('no diagnostics namespace for the root of %s'):format(case.file))
        end
        vim.diagnostic.reset(diag_namespace, bufnr)
        settle(bufnr)
    end

    local assembled, context_chars, lsp_context, filter_context, collection_stats, repo_stats = build_case_request()
    local evidence = request_evidence(assembled, lsp_context)
    local body = assembled.body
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
                ('case %d: %s:%d ctx=%d prompt=%d suffix=%d prep=%.0fms repo=%.1fms'):format(
                    index,
                    case.file,
                    case.row + 1,
                    context_chars,
                    #body.prompt,
                    body.suffix and #body.suffix or 0,
                    (vim.uv.hrtime() - prep_start) / 1e6,
                    repo_stats and repo_stats.elapsed_ms or 0
                )
            )
        end
        if lsp_context and index == 1 then
            print '--- editor_context (first 600 chars) ---'
            print(lsp_context:sub(1, 600))
            print '--- end ---'
        end
    end

    if repo_stats and not collection_stats then
        collection_stats = repo_stats --[[@as any]]
    end
    request(index, case, assembled, context_chars, filter_context, collection_stats, evidence)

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

local final_identity = identity.capture(project, repo_dir, config, options, identity_settings, identity_exclude)
for _, field in ipairs { 'input_manifest_hash', 'context_config_hash', 'implementation_hash' } do
    if run_identity[field] ~= final_identity[field] then
        run_identity[field] = nil
        run_identity.identity_errors[#run_identity.identity_errors + 1] = field .. ': changed during the run'
    end
end
for _, message in ipairs(final_identity.identity_errors) do
    run_identity.identity_errors[#run_identity.identity_errors + 1] = message
end

local runtime_observation = runtime.observe(runtime_plan, context_on, vim.api.nvim_get_current_buf(), lsp_roots)
local final_runtime = runtime.capture(runtime_plan)
if run_runtime.runtime_manifest_hash ~= final_runtime.runtime_manifest_hash then
    run_runtime.runtime_manifest_hash = nil
    run_identity.identity_errors[#run_identity.identity_errors + 1] = 'RUNTIME_CHANGED: runtime changed during run'
end
for _, message in ipairs(final_runtime.identity_errors) do
    run_identity.identity_errors[#run_identity.identity_errors + 1] = message
end
local valid_runtime, runtime_error = runtime.validate({
    runtime_manifest = run_runtime.runtime_manifest,
    runtime_manifest_hash = run_runtime.runtime_manifest_hash,
    runtime_observation = runtime_observation,
    cases = results,
}, context_on)
if not valid_runtime then
    run_runtime.runtime_manifest_hash = nil
    run_identity.identity_errors[#run_identity.identity_errors + 1] = 'RUNTIME_CHANGED: ' .. runtime_error
end

local meta = {
    experiment = experiment,
    provider = provider_name,
    project = project,
    n_cases = #cases,
    model = model,
    max_tokens = max_tokens,
    edits_on = edits_on,
    definition_body_lines = config.context_providers.lsp.definition_body_lines,
    timeout_ms = config.context_providers.lsp.timeout_ms,
    context_max_chars = context_max_chars,
    temperature = 0,
    after_filter = after_filter,
    no_suffix = no_suffix,
    concurrency = concurrency,
    lsp_settle_ms = settle_ms,
    plugin_version = plugin_version(),
    input_manifest_hash = run_identity.input_manifest_hash,
    context_config_hash = run_identity.context_config_hash,
    implementation_hash = run_identity.implementation_hash,
    runtime_manifest = run_runtime.runtime_manifest,
    runtime_manifest_hash = run_runtime.runtime_manifest_hash,
    runtime_observation = runtime_observation,
    identity_errors = run_identity.identity_errors,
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
