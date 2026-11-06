-- Headless entry point for the editor-context benchmark.
--
-- Environment variables:
--   BENCH_EXPERIMENT  line | args                  (required)
--   BENCH_PROJECT     path of the Rust project    (required)
--   BENCH_CASES       number of cases              (default: 200 line, 50 args)
--   BENCH_CONTEXT     on | off                     (default: on)
--   BENCH_CONCURRENCY parallel requests            (default: 6)
--   BENCH_MAX_TOKENS  completion budget            (default: 40)
--   BENCH_LSP_SETTLE_MS diagnostics settle time    (default: 120)
--   BENCH_RESULTS     results directory            (default: bench/results)
--   BENCH_DEBUG       print the first N case bodies (default: 0)

local script_path = debug.getinfo(1, 'S').source:sub(2)
local bench_dir = vim.fs.dirname(script_path)
local repo_dir = vim.fs.dirname(bench_dir)
package.path = bench_dir .. '/?.lua;' .. package.path

local MODEL = 'Qwen/Qwen3-Coder-30B-A3B-Instruct'
local MAX_TIMEOUT_S = 90
local HARD_DEADLINE_S = 900

local function fail(message)
    io.stderr:write('bench: ' .. message .. '\n')
    os.exit(2)
end

local experiment = vim.env.BENCH_EXPERIMENT
if experiment ~= 'line' and experiment ~= 'args' then
    fail 'BENCH_EXPERIMENT must be "line" or "args"'
end
local project = vim.env.BENCH_PROJECT
if not project or project == '' then
    fail 'BENCH_PROJECT is required'
end
if vim.fn.isdirectory(project) == 0 then
    fail('project directory does not exist: ' .. project)
end

local context_on = (vim.env.BENCH_CONTEXT or 'on') ~= 'off'
local n_cases = tonumber(vim.env.BENCH_CASES or '') or (experiment == 'line' and 200 or 50)
local concurrency = tonumber(vim.env.BENCH_CONCURRENCY or '') or 2
local max_tokens = tonumber(vim.env.BENCH_MAX_TOKENS or '') or (experiment == 'line' and 24 or 40)
local settle_ms = tonumber(vim.env.BENCH_LSP_SETTLE_MS or '') or 120
local debug_cases = tonumber(vim.env.BENCH_DEBUG or '') or 0
-- The API rate limits bursts; retry 429s and transport errors instead of
-- counting them as wrong completions.
local RETRY_DELAYS_MS = { 2000, 6000, 15000 }
-- SiliconFlow rejects requests over a tokens-per-minute limit, so keep a
-- one-minute token budget and lower it whenever a 429 still comes back.
local tpm_limit = tonumber(vim.env.BENCH_TPM or '') or 200000
local window_start = vim.uv.hrtime()
local window_tokens = 0

local run_start = vim.uv.hrtime()

vim.opt.runtimepath:append(vim.fn.expand '~/.local/share/nvim/site')
vim.opt.runtimepath:append(repo_dir)
vim.opt.swapfile = false
vim.cmd 'filetype plugin indent on'

local minuet = require 'minuet'
local config = require 'minuet.config'
config.context_providers.lsp.enable = context_on
minuet.config = config

local utils = require 'minuet.utils'
local cases_mod = require 'cases'
local provider = require 'provider'
local report = require 'report'

local template = config.provider_options.openai_fim_compatible.template
local build_start = vim.uv.hrtime()
local cases = cases_mod[experiment](project, n_cases)
if #cases == 0 then
    fail 'no cases found in the project'
end
if debug_cases > 0 then
    print(('cases=%d build_ms=%d'):format(#cases, (vim.uv.hrtime() - build_start) / 1e6))
end

--------------------------------------------------------------------- language server

local client_id ---@type integer?
local diag_version = {} ---@type table<integer, integer>

if context_on then
    local base_handler = vim.lsp.handlers['textDocument/publishDiagnostics']
    vim.lsp.handlers['textDocument/publishDiagnostics'] = function(err, result, ctx, conf)
        if type(result) == 'table' and type(result.version) == 'number' then
            diag_version[ctx.bufnr] = math.max(diag_version[ctx.bufnr] or 0, result.version)
        end
        return base_handler(err, result, ctx, conf)
    end

    client_id = vim.lsp.start {
        name = 'rust_analyzer',
        cmd = { 'rust-analyzer' },
        root_dir = project,
        flags = { debounce_text_changes = 0 },
    }
    if not client_id then
        fail 'failed to start rust-analyzer'
    end
    local client = vim.lsp.get_client_by_id(client_id)
    if not vim.wait(60000, function()
        return client ~= nil and client.initialized == true
    end, 50) then
        fail 'rust-analyzer did not initialize'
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
    if client_id then
        vim.lsp.buf_attach_client(bufnr, client_id)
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
    else
        for i, line in ipairs(lines) do
            if i == case.row + 1 then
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

--- Wait until rust-analyzer answers workspace/symbol, which needs the crate
--- graph loaded.
---@param bufnr integer
local function wait_for_index(bufnr)
    local deadline = vim.uv.hrtime() + 120 * 1e9
    local queries = { 'main', 'new', 'a' }
    local q = 1
    while vim.uv.hrtime() < deadline do
        local response = vim.lsp.buf_request_sync(bufnr, 'workspace/symbol', { query = queries[q] }, 3000)
        for _, item in pairs(response or {}) do
            if type(item.result) == 'table' and #item.result > 0 then
                return true
            end
        end
        q = q % #queries + 1
        vim.wait(300)
    end
    return false
end

--------------------------------------------------------------------- request

--- Build the request body the same way `complete_openai_fim_base` does: the
--- template function makes the prompt, then the collected context is put in
--- front of it with two newlines between.
---@param case bench.Case
---@return table body
---@return integer context_chars
---@return string? lsp_context
local function build_body(case)
    local ctx = utils.get_context(utils.make_cmp_context())
    local opts = ctx.opts
    local prompt = template.prompt(ctx.lines_before, ctx.lines_after, opts)
    local lsp_context = opts.lsp_context
    if lsp_context and lsp_context ~= '' then
        prompt = lsp_context .. '\n\n' .. prompt
    end
    local suffix = template.suffix and template.suffix(ctx.lines_before, ctx.lines_after, opts) or nil
    return {
        model = MODEL,
        prompt = prompt,
        suffix = suffix,
        max_tokens = max_tokens,
        temperature = 0,
        stream = false,
    }, lsp_context and #lsp_context or 0, lsp_context
end

--- First non-empty line of the generated text.
---@param text string
---@return string?
local function first_line(text)
    for line in text:gmatch '[^\n]*' do
        if line:find '%S' then
            return line
        end
    end
end

--- The argument text a model wrote, ending at the `)` that closes the call the
--- cut point opened, so nested calls such as `Foo::new()` stay intact.
---@param output string
---@return string
local function argument_text(output)
    local depth = 0
    for i = 1, #output do
        local ch = output:sub(i, i)
        if ch == '(' then
            depth = depth + 1
        elseif ch == ')' then
            if depth == 0 then
                return vim.trim(output:sub(1, i - 1))
            end
            depth = depth - 1
        end
    end
    return vim.trim(output)
end

---@param case bench.Case
---@param output string?
---@return boolean match
---@return string? got
local function score(case, output)
    if not output then
        return false
    end
    local got
    if experiment == 'line' then
        got = vim.trim(first_line((output:gsub('\r', ''))) or '')
    else
        got = argument_text(output)
    end
    return got == vim.trim(case.expected), got
end

---@param case bench.Case
---@param text string?
---@param err string?
---@param ms number
---@param context_chars integer
---@return bench.Result
local function make_result(case, text, err, ms, context_chars)
    local match, got = false, nil
    if not err then
        match, got = score(case, text)
    end
    return {
        file = case.file,
        row = case.row,
        expected = case.expected,
        output = text,
        got = got,
        match = match,
        error = err,
        context_chars = context_chars,
        ms = ms,
    }
end

--------------------------------------------------------------------- run

local results = {} ---@type bench.Result[]
local pending = 0
local deadline = vim.uv.hrtime() + HARD_DEADLINE_S * 1e9
local win = vim.api.nvim_get_current_win()

if context_on then
    vim.api.nvim_set_current_buf(buffer_for(cases[1]))
    if not wait_for_index(vim.api.nvim_get_current_buf()) then
        io.stderr:write 'bench: workspace symbols still empty after 120 s, continuing\n'
    end
end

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
    while window_tokens + tokens > tpm_limit do
        if vim.uv.hrtime() > deadline then
            fail 'the token budget waits longer than the run deadline'
        end
        local wait_ms = (window_start + 60e9 - vim.uv.hrtime()) / 1e6
        vim.wait(math.max(math.min(wait_ms, 1000), 50))
        now = vim.uv.hrtime()
        if now - window_start >= 60e9 then
            window_start = now
            window_tokens = 0
        end
    end
    window_tokens = window_tokens + tokens
end

---@param index integer
---@param case bench.Case
---@param body table
---@param context_chars integer
local function request(index, case, body, context_chars)
    pending = pending + 1
    local attempts = 0
    local total_ms = 0
    -- Rust code is roughly four characters per token; overestimating is safe.
    local estimate = math.ceil(#body.prompt / 3.5) + max_tokens

    local function send()
        attempts = attempts + 1
        provider.complete(body, MAX_TIMEOUT_S, function(text, err, ms)
            total_ms = total_ms + ms
            if err and retryable(err) and attempts <= #RETRY_DELAYS_MS then
                if err:match '^http 429' and tpm_limit > 20000 then
                    tpm_limit = math.floor(tpm_limit * 0.6)
                    io.stderr:write(('bench: rate limited, token budget lowered to %d per minute\n'):format(tpm_limit))
                end
                vim.defer_fn(send, RETRY_DELAYS_MS[attempts])
                return
            end
            results[index] = make_result(case, text, err, total_ms, context_chars)
            pending = pending - 1
        end)
    end

    reserve_tokens(estimate)
    send()
end

for index, case in ipairs(cases) do
    local prep_start = vim.uv.hrtime()
    local bufnr = buffer_for(case)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, cut_lines(case))
    vim.api.nvim_win_set_cursor(win, { case.row + 1, case.col })

    if context_on then
        vim.diagnostic.reset(vim.lsp.get_client_by_id(client_id).namespace, bufnr)
        settle(bufnr)
    end

    local body, context_chars, lsp_context = build_body(case)
    if index <= debug_cases then
        print(('case %d: %s:%d ctx=%d prompt=%d suffix=%d prep=%.0fms'):format(
            index,
            case.file,
            case.row + 1,
            context_chars,
            #body.prompt,
            body.suffix and #body.suffix or 0,
            (vim.uv.hrtime() - prep_start) / 1e6
        ))
        if lsp_context and index == 1 then
            print('--- editor_context (first 600 chars) ---')
            print(lsp_context:sub(1, 600))
            print '--- end ---'
        end
    end

    request(index, case, body, context_chars)

    while pending >= concurrency do
        if vim.uv.hrtime() > deadline then
            fail(('run exceeded %d s with %d requests pending'):format(HARD_DEADLINE_S, pending))
        end
        vim.wait(100, function()
            return pending < concurrency
        end, 10)
    end
end

while pending > 0 do
    if vim.uv.hrtime() > deadline then
        fail(('run exceeded %d s with %d requests pending'):format(HARD_DEADLINE_S, pending))
    end
    vim.wait(100, function()
        return pending == 0
    end, 10)
end

local wall_s = (vim.uv.hrtime() - run_start) / 1e9

local n_errors = 0
local first_error
for _, result in ipairs(results) do
    if result.error then
        n_errors = n_errors + 1
        first_error = first_error or result.error
    end
end
if n_errors > 0 then
    io.stderr:write(('bench: %d of %d requests failed, first: %s\n'):format(n_errors, #results, first_error))
end

local meta = {
    experiment = experiment,
    project = project,
    n_cases = #cases,
    model = MODEL,
    max_tokens = max_tokens,
    concurrency = concurrency,
    lsp_settle_ms = settle_ms,
    results_dir = vim.env.BENCH_RESULTS,
}
local path = report.write(meta, context_on, results, wall_s)
report.print_table(meta, context_on, results, wall_s, path)

if debug_cases > 0 then
    local shown = 0
    for _, result in ipairs(results) do
        if not result.match and shown < 5 then
            shown = shown + 1
            print(('miss %s:%d\n  want %q\n  got  %q%s'):format(
                result.file,
                result.row + 1,
                vim.trim(result.expected),
                result.got or '',
                result.error and ('\n  err  ' .. result.error) or ''
            ))
        end
    end
end

os.exit(0)
