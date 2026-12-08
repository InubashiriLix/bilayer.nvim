-- Headless repair benchmark: breaks real Rust code, asks the interweave repair
-- prompt to fix it, and checks whether `cargo check` passes again.
--
-- Every case runs twice. The repair arm sends the prompt the plugin builds
-- from the diagnostic; the control arm sends the same prompt with the
-- diagnostics block left out. Both requests share the same messages, model and
-- sampling settings, so the difference measures the diagnostic block itself.
--
-- Environment variables:
--   BENCH_PROJECT          path of the Rust project            (required)
--   BENCH_SCRATCH          scratch directory outside the repo  (default /tmp/bilayer-repair-bench)
--   BENCH_CASES            number of cases                    (default 24)
--   BENCH_BANK             case bank directory                (default: unset, build from BENCH_PROJECT)
--   BENCH_SPLIT            dev | heldout                      (default: dev; heldout needs an explicit value)
--   BENCH_MODEL            model name                         (default Qwen/Qwen3-Coder-30B-A3B-Instruct)
--   BENCH_MAX_TOKENS       completion budget                  (default 4096)
--   BENCH_TEMPERATURE      sampling temperature               (default 0)
--   BENCH_TPM              starting tokens-per-minute budget  (default 200000)
--   BENCH_END_POINT        chat completions endpoint          (default SiliconFlow)
--   BENCH_KEY_PATH         file with the bearer token         (default SiliconFlow key)
--   BENCH_RESULTS          results directory                  (default bench/results)
--   BENCH_DEBUG            1 writes the first case prompts to the results
--                          directory and logs their sizes     (default 0)
--   BENCH_DEADLINE_S       budget for the whole run           (default 3600)
--   BENCH_REQUEST_BUDGET_S time allowed for one request       (default 240)
--   BENCH_COMFORT_BUDGET_S per-case wait that still feels fine (default 6)
--   BENCH_COLD_TARGET      1 skips copying the project target dir
--
-- Progress goes to stderr. A run that cannot finish a request stops with
-- status 2 instead of scoring the failure as a wrong repair.

local script_path = debug.getinfo(1, 'S').source:sub(2)
local bench_dir = vim.fs.dirname(script_path)
local repo_dir = vim.fs.dirname(bench_dir)
package.path = bench_dir .. '/?.lua;' .. package.path

local run_start = vim.uv.hrtime()

---@param name string
---@param default number
---@return number
local function env_number(name, default)
    return tonumber(vim.env[name] or '') or default
end

local MODEL = vim.env.BENCH_MODEL or 'Qwen/Qwen3-Coder-30B-A3B-Instruct'
local END_POINT = vim.env.BENCH_END_POINT or 'https://api.siliconflow.cn/v1/chat/completions'
local KEY_PATH = vim.env.BENCH_KEY_PATH or '~/.config/sm-ds/siliconflow.key'
local REQUEST_TIMEOUT_S = env_number('BENCH_REQUEST_BUDGET_S', 240)
local REQUEST_BUDGET_MS = 600 * 1000
local VERIFY_TIMEOUT_S = 300
local RETRY_DELAYS_MS = { 2000, 6000, 15000 }
local GATE = 0.60
local COMFORT_MS = env_number('BENCH_COMFORT_BUDGET_S', 6) * 1000

---@param fmt string
local function log(fmt, ...)
    local message = fmt
    if select('#', ...) > 0 then
        message = fmt:format(...)
    end
    io.stderr:write(('[repair %7.1fs] %s\n'):format((vim.uv.hrtime() - run_start) / 1e9, message))
    io.stderr:flush()
end

---@param stage string
---@param message string
local function fail(stage, message)
    io.stderr:write(('repair: %s failed: %s\n'):format(stage, message))
    io.stderr:flush()
    os.exit(2)
end

--------------------------------------------------------------------- configuration

local project = vim.env.BENCH_PROJECT
if not project or project == '' then
    fail('config', 'BENCH_PROJECT is required')
end
if vim.fn.isdirectory(project) == 0 then
    fail('config', 'project directory does not exist: ' .. project)
end
project = vim.fn.fnamemodify(project, ':p'):gsub('/$', '')

local scratch = vim.fn.fnamemodify(vim.env.BENCH_SCRATCH or '/tmp/bilayer-repair-bench', ':p'):gsub('/$', '')
local scratch_project = scratch .. '/project'
local target_dir = scratch .. '/target'
if
    scratch == '/'
    or scratch == project
    or scratch:sub(1, #project + 1) == project .. '/'
    or project:sub(1, #scratch + 1) == scratch .. '/'
then
    fail('config', 'BENCH_SCRATCH must be outside the project and must not contain it: ' .. scratch)
end

local n_cases = math.max(env_number('BENCH_CASES', 24), 1)
local max_tokens = math.max(env_number('BENCH_MAX_TOKENS', 4096), 64)
local temperature = env_number('BENCH_TEMPERATURE', 0)
local deadline_s = env_number('BENCH_DEADLINE_S', 3600)
local deadline = run_start + deadline_s * 1e9
local results_dir = vim.env.BENCH_RESULTS or (bench_dir .. '/results')
local debug_run = env_number('BENCH_DEBUG', 0) > 0
local tpm_limit = env_number('BENCH_TPM', 200000)
local window_start = vim.uv.hrtime()
local window_tokens = 0

---@param stage string
local function check_deadline(stage)
    if vim.uv.hrtime() > deadline then
        fail(stage, ('run deadline of %d s reached'):format(deadline_s))
    end
end

--------------------------------------------------------------------- plugin setup

vim.opt.runtimepath:append(repo_dir)
package.path = repo_dir .. '/lua/?.lua;' .. repo_dir .. '/lua/?/init.lua;' .. package.path

local config = vim.deepcopy(require 'bilayer.config')
config.notify = false
config.curl_cmd = 'curl'
config.interweave.provider = 'openai_compatible'
config.interweave.request_timeout = REQUEST_TIMEOUT_S
config.interweave.recent_edits.enabled = false
config.interweave.provider_options.openai_compatible.model = MODEL
config.interweave.provider_options.openai_compatible.end_point = END_POINT
package.loaded['bilayer'] = { config = config }

local interweave_context = require 'bilayer.interweave.context'
local interweave_utils = require 'bilayer.interweave.utils'
local budget = require 'budget'
local repair_cases = require 'repair_cases'
local bank_cases = require 'bank_cases'
local chat_options = config.interweave.provider_options.openai_compatible

local bank_candidates
if vim.env.BENCH_BANK and vim.env.BENCH_BANK ~= '' then
    local ok, result = pcall(bank_cases.repair, vim.env, project)
    if not ok then
        fail('case bank', tostring(result))
    end
    bank_candidates = result
    n_cases = math.min(n_cases, #bank_candidates)
end

log(
    'start: model=%s, cases=%d, temperature=%s, max_tokens=%d, scratch=%s',
    MODEL,
    n_cases,
    tostring(temperature),
    max_tokens,
    scratch
)

--------------------------------------------------------------------- scratch project

---@param path string
local function remove_tree(path)
    if path == '/' or path == '' then
        error('refusing to remove ' .. path)
    end
    vim.fn.delete(path, 'rf')
end

---@param source string
---@param destination string
local function copy_entry(source, destination)
    local result = vim.system({ 'cp', '-a', source, destination }):wait()
    if result.code ~= 0 then
        fail('project copy', ('cp -a %s failed: %s'):format(source, (result.stderr or ''):sub(1, 300)))
    end
end

log('copying %s to %s', project, scratch_project)
remove_tree(scratch_project)
vim.fn.mkdir(scratch_project, 'p')
for name in vim.fs.dir(project) do
    if name ~= 'target' and name ~= '.git' then
        copy_entry(project .. '/' .. name, scratch_project .. '/' .. name)
    end
end

if vim.uv.fs_stat(target_dir) == nil and vim.env.BENCH_COLD_TARGET ~= '1' then
    local project_target = project .. '/target'
    if vim.uv.fs_stat(project_target) then
        log('copying the build cache from %s', project_target)
        copy_entry(project_target, target_dir)
    end
end
vim.fn.mkdir(target_dir, 'p')

--------------------------------------------------------------------- cargo check

--- The one cargo command this harness runs. `--offline` forbids downloads and
--- `--locked` forbids lockfile updates, so a check never reaches the network.
local CARGO_CHECK_ARGS = { 'cargo', 'check', '--offline', '--locked', '--message-format=json' }

---@class bench.CargoError
---@field file string
---@field line integer
---@field message string
---@field code string?

--- @param cwd string
--- @return { errors: bench.CargoError[], code: integer, ms: number, stderr: string }
local function cargo_check(cwd)
    local started = vim.uv.hrtime()
    local finished, result = false, nil
    local job = vim.system(CARGO_CHECK_ARGS, {
        cwd = cwd,
        env = { CARGO_TARGET_DIR = target_dir },
        clear_env = false,
        text = true,
    }, function(out)
        result = out
        finished = true
    end)
    if not vim.wait(VERIFY_TIMEOUT_S * 1000, function()
        return finished
    end, 100) then
        pcall(job.kill, job, 'sigterm')
        fail('cargo check', ('cargo check did not finish in %d s'):format(VERIFY_TIMEOUT_S))
    end
    check_deadline 'cargo check'

    local errors = {}
    for line in ((result or {}).stdout or ''):gmatch '[^\n]+' do
        if line:sub(1, 1) == '{' then
            local ok, message = pcall(vim.json.decode, line)
            if ok and type(message) == 'table' and message.reason == 'compiler-message' then
                local body = type(message.message) == 'table' and message.message or {}
                local spans = type(body.spans) == 'table' and body.spans or {}
                if body.level == 'error' then
                    local file, line_no
                    for _, span in ipairs(spans) do
                        if span.is_primary then
                            file, line_no = span.file_name, span.line_start
                            break
                        end
                    end
                    if not file then
                        for _, span in ipairs(spans) do
                            file, line_no = span.file_name, span.line_start
                            break
                        end
                    end
                    if file then
                        table.insert(errors, {
                            file = file,
                            line = line_no,
                            message = type(body.message) == 'string' and body.message or '',
                            code = type(body.code) == 'table' and body.code.code or nil,
                        })
                    end
                end
            end
        end
    end
    local code = result and result.code or -1
    -- A check that cannot build offline (dependencies missing, lockfile out of
    -- date) exits nonzero without compiler diagnostics. Stop with that reason
    -- instead of scoring it as a wrong repair.
    if code ~= 0 and #errors == 0 then
        local stderr = ((result and result.stderr) or ''):gsub('%s+', ' '):sub(1, 400)
        local message = ('%s exited %d without compiler errors'):format(table.concat(CARGO_CHECK_ARGS, ' '), code)
        message = message .. '; the check is offline and needs the dependencies already vendored or in the cargo cache'
        fail('cargo check', message .. ': ' .. (stderr ~= '' and stderr or '(no stderr)'))
    end
    return {
        errors = errors,
        code = code,
        ms = (vim.uv.hrtime() - started) / 1e6,
        stderr = result and result.stderr or '',
    }
end

---@param check { errors: bench.CargoError[] }
---@param relative string
---@return bench.CargoError[]
local function errors_in_file(check, relative)
    local out = {}
    for _, error in ipairs(check.errors) do
        if error.file == relative then
            table.insert(out, error)
        end
    end
    return out
end

log 'checking that the copied project compiles'
local baseline = cargo_check(scratch_project)
if baseline.code ~= 0 then
    local first = baseline.errors[1]
    fail(
        'baseline',
        ('the copied project does not compile%s'):format(
            first and (': ' .. first.file .. ':' .. first.line .. ': ' .. first.message) or ''
        )
    )
end
log('baseline compiles in %.0f ms', baseline.ms)

--------------------------------------------------------------------- language model

---@type string?
local api_key
---@return string
local function get_api_key()
    if not api_key then
        local ok, lines = pcall(vim.fn.readfile, vim.fn.expand(KEY_PATH))
        local key = ok and type(lines) == 'table' and lines[1] or nil
        if type(key) ~= 'string' or key == '' then
            fail('api key', 'cannot read the API key from ' .. KEY_PATH)
        end
        ---@cast key string
        api_key = key:gsub('%s+$', '')
    end
    return api_key
end

--- One chat completion request. The key stays out of argv and out of any log.
---@param body table
---@param callback fun(response: { text: string, usage: table }?, err: string?, ms: number)
local function post(body, callback)
    local body_path = vim.fn.tempname()
    vim.fn.writefile({ vim.json.encode(body) }, body_path)
    local curl_config = table.concat({
        'url = "' .. END_POINT .. '"',
        'header = "Content-Type: application/json"',
        'header = "Authorization: Bearer ' .. get_api_key() .. '"',
        'data = "@' .. body_path .. '"',
        'silent',
        'show-error',
        'max-time = "' .. tostring(REQUEST_TIMEOUT_S) .. '"',
        'write-out = "\\n%{http_code}"',
    }, '\n')
    local started = vim.uv.hrtime()

    vim.system(
        { 'curl', '--config', '-' },
        { stdin = curl_config, text = true, timeout = (REQUEST_TIMEOUT_S + 5) * 1000 },
        function(result)
            vim.schedule(function()
                pcall(vim.fn.delete, body_path)
                local ms = (vim.uv.hrtime() - started) / 1e6
                if result.code ~= 0 then
                    callback(nil, ('curl exit %d: %s'):format(result.code, (result.stderr or ''):gsub('%s+$', '')), ms)
                    return
                end
                local out = result.stdout or ''
                local payload, status = out:match '^(.*)\n(%d%d%d)$'
                payload = payload or out
                if status and status ~= '200' then
                    callback(nil, ('http %s: %s'):format(status, (payload:gsub('%s+', ' ')):sub(1, 300)), ms)
                    return
                end
                local ok, json = pcall(vim.json.decode, payload)
                if not ok or type(json) ~= 'table' then
                    callback(nil, 'invalid JSON response', ms)
                    return
                end
                if json.error then
                    callback(nil, 'api error: ' .. vim.inspect(json.error):sub(1, 300), ms)
                    return
                end
                local choice = json.choices and json.choices[1]
                local text = choice and choice.message and choice.message.content
                if type(text) ~= 'string' or text == '' then
                    callback(nil, 'response has no choices[1].message.content', ms)
                    return
                end
                callback({ text = text, usage = json.usage or {} }, nil, ms)
            end)
        end
    )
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
        check_deadline 'token budget'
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

--- Send one request and wait for it, retrying transport and rate-limit errors.
---@param body table
---@return { text: string, usage: table }? response
---@return string? err
---@return number ms
local function request_sync(body)
    -- Rust code is roughly four characters per token; overestimating is safe.
    local estimate = math.ceil(#vim.json.encode(body) / 3.5)
    reserve_tokens(estimate)

    local finished, response, failure, total_ms = false, nil, nil, 0
    local attempts = 0
    local function send()
        check_deadline 'request'
        attempts = attempts + 1
        post(body, function(result, err, ms)
            total_ms = total_ms + ms
            if err and retryable(err) and attempts <= #RETRY_DELAYS_MS then
                local delay = RETRY_DELAYS_MS[attempts]
                if err:match '^http 429' then
                    delay = math.max(delay, attempts * 15000)
                    if attempts > 1 then
                        tpm_limit = math.max(math.floor(tpm_limit * 0.7), 40000)
                        window_start = vim.uv.hrtime()
                        window_tokens = 0
                        log('still rate limited, token budget lowered to %d per minute', tpm_limit)
                    end
                end
                log('request failed in %.0f ms, retry %d in %d ms: %s', ms, attempts, delay, err)
                vim.defer_fn(send, delay)
                return
            end
            response, failure = result, err
            finished = true
        end)
    end
    send()
    if not vim.wait(REQUEST_BUDGET_MS, function()
        return finished
    end, 100) then
        fail('request', ('a request did not finish within %d s'):format(REQUEST_BUDGET_MS / 1000))
    end
    return response, failure, total_ms
end

--------------------------------------------------------------------- prompts

---@param context bilayer.InterweaveContext
---@return { system: string, repair: string, control: string, control_context: bilayer.InterweaveContext }
local function make_prompts(context)
    local system = interweave_utils.make_system_prompt(chat_options.system)
    local control_context = vim.deepcopy(context)
    control_context.diagnostics = ''
    return {
        system = system,
        repair = interweave_utils.make_interweave_llm_shot(context, chat_options.chat_input),
        control = interweave_utils.make_interweave_llm_shot(control_context, chat_options.chat_input),
        control_context = control_context,
    }
end

---@param system string
---@param user string
---@return table
local function make_body(system, user)
    local messages = vim.deepcopy(interweave_utils.get_or_eval_value(chat_options.few_shots) or {})
    table.insert(messages, 1, { role = 'system', content = system })
    table.insert(messages, { role = 'user', content = user })
    return {
        model = MODEL,
        messages = messages,
        stream = false,
        temperature = temperature,
        max_tokens = max_tokens,
    }
end

--------------------------------------------------------------------- cases

vim.opt.swapfile = false
local diag_ns = vim.api.nvim_create_namespace 'bilayer_repair_bench'
local candidates
if bank_candidates then
    candidates = {}
    for _, record in ipairs(bank_candidates) do
        candidates[#candidates + 1] = {
            file = scratch_project .. '/' .. record.relative,
            relative = record.relative,
            kind = record.kind,
            line = record.line,
            find = record.find,
            replace = record.replace,
            expected = record.expected,
            note = record.note,
            case_id = record.case_id,
            case_hash = record.case_hash,
        }
    end
    log('loaded %d repair cases from the bank', #candidates)
else
    candidates = repair_cases.candidates(scratch_project)
    log('built %d break candidates', #candidates)
end
local file_lines = {}

---@param path string
---@return string[]
local function pristine_lines(path)
    if not file_lines[path] then
        file_lines[path] = vim.fn.readfile(path)
    end
    return file_lines[path]
end

---@param lines string[]
---@param path string
local function write_lines(lines, path)
    vim.fn.writefile(lines, path)
end

---@param error bench.CargoError
---@return vim.Diagnostic
local function to_diagnostic(error)
    local line = error.line or 1
    return {
        lnum = line - 1,
        col = 0,
        end_lnum = line - 1,
        end_col = 0,
        severity = vim.diagnostic.severity.ERROR,
        message = error.message,
        source = 'rustc',
        code = error.code,
    }
end

---@param check { errors: bench.CargoError[] }
---@param relative string
---@return vim.Diagnostic[]
local function file_diagnostics(check, relative)
    local out = {}
    for _, error in ipairs(errors_in_file(check, relative)) do
        table.insert(out, to_diagnostic(error))
    end
    return out
end

---@param message string
---@param fragments string[]
---@return boolean
local function mentions_any(message, fragments)
    for _, fragment in ipairs(fragments) do
        if message:find(fragment, 1, true) then
            return true
        end
    end
    return false
end

--- Check that the broken file produces an error on the edited line and build
--- the repair context for it.
---@param candidate bench.RepairCandidate
---@param pristine string[]
---@param broken string[]
---@return table? case
---@return string? reason
local function prepare_case(candidate, pristine, broken)
    write_lines(broken, candidate.file)
    local check = cargo_check(scratch_project)
    local errors = errors_in_file(check, candidate.relative)
    local target
    for _, error in ipairs(errors) do
        if error.line == candidate.line then
            target = error
            break
        end
    end
    if not target then
        write_lines(pristine, candidate.file)
        return nil, ('no rustc error on line %d (%d errors in file)'):format(candidate.line, #errors)
    end
    if not mentions_any(target.message, candidate.expected) then
        write_lines(pristine, candidate.file)
        return nil, ('rustc reported an unexpected error: %s'):format(target.message:sub(1, 160))
    end

    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, broken)
    vim.bo[bufnr].filetype = 'rust'

    -- Place the cursor far from the broken line: the editable region can only
    -- be anchored by the diagnostic.
    local far_line = target.line > 10 and 1 or #broken
    vim.api.nvim_win_set_cursor(0, { math.max(far_line, 1), 0 })

    local diagnostics = file_diagnostics(check, candidate.relative)
    vim.diagnostic.set(diag_ns, bufnr, diagnostics)
    local context = interweave_context.build(bufnr, { diagnostic = to_diagnostic(target) })
    local prompts = make_prompts(context)

    if not context.diagnostics:find('line ' .. candidate.line .. ':', 1, true) then
        vim.api.nvim_buf_delete(bufnr, { force = true })
        write_lines(pristine, candidate.file)
        return nil, 'the repair prompt does not name the broken line'
    end
    if not prompts.repair:find(context.diagnostics, 1, true) then
        vim.api.nvim_buf_delete(bufnr, { force = true })
        write_lines(pristine, candidate.file)
        return nil, 'the repair prompt does not contain the diagnostics block'
    end
    if prompts.control:find('The language server reports', 1, true) then
        vim.api.nvim_buf_delete(bufnr, { force = true })
        write_lines(pristine, candidate.file)
        return nil, 'the control prompt still contains the diagnostics block'
    end

    return {
        candidate = candidate,
        bufnr = bufnr,
        context = context,
        prompts = prompts,
        target = target,
        broken = broken,
        pristine = pristine,
        cursor_distance = math.abs(far_line - target.line),
        before_errors = #errors,
        check_ms = check.ms,
    }
end

---@class bench.ArmResult
---@field pass boolean
---@field parse_error? string
---@field request_ms number
---@field verify_ms number
---@field prompt_chars integer
---@field output_chars integer
---@field usage table
---@field file_errors integer
---@field crate_errors integer
---@field new_errors string[]
---@field changed boolean
---@field verify_exit integer The exit code of the `cargo check` that verified this arm.
---@field request_error? string

--- Apply one parsed response to the buffer and verify the scratch copy.
---@param prepared table
---@param arm 'repair'|'control'
---@param response { text: string, usage: table }
---@return bench.ArmResult
local function score_arm(prepared, arm, response)
    local context = arm == 'control' and prepared.prompts.control_context or prepared.context
    ---@type bench.ArmResult
    local result = {
        pass = false,
        request_ms = 0,
        verify_ms = 0,
        prompt_chars = #prepared.prompts[arm],
        output_chars = #response.text,
        usage = response.usage or {},
        file_errors = -1,
        crate_errors = -1,
        new_errors = {},
        changed = false,
        verify_exit = -1,
    }
    if debug_run then
        log('first output of the %s arm (%d chars):\n%s', arm, #response.text, response.text:sub(1, 1200))
    end

    local parsed, parse_error = interweave_utils.parse_interweave_response(response.text, context)
    if not parsed then
        result.parse_error = parse_error
        return result
    end

    vim.api.nvim_buf_set_lines(prepared.bufnr, 0, -1, false, prepared.broken)
    vim.api.nvim_buf_set_lines(
        prepared.bufnr,
        prepared.context.range.start_row,
        prepared.context.range.end_row,
        false,
        parsed.lines
    )
    local repaired = vim.api.nvim_buf_get_lines(prepared.bufnr, 0, -1, false)
    result.changed = not vim.deep_equal(repaired, prepared.broken)
    write_lines(repaired, prepared.candidate.file)
    local check = cargo_check(scratch_project)
    result.verify_ms = check.ms
    result.verify_exit = check.code
    local errors = errors_in_file(check, prepared.candidate.relative)
    result.file_errors = #errors
    result.crate_errors = #check.errors
    result.pass = check.code == 0
    for _, error in ipairs(errors) do
        table.insert(result.new_errors, error.message)
    end
    return result
end

--------------------------------------------------------------------- run

local arms = {} ---@type table<string, table>
for _, arm in ipairs { 'repair', 'control' } do
    arms[arm] = {
        cases = {},
        passed = 0,
        prompt_tokens = 0,
        completion_tokens = 0,
        request_ms = 0,
        verify_ms = 0,
        prompt_chars = 0,
        request_failures = 0,
    }
end

local cases = {}
local skipped = {}
local case_index = 0
local request_failures = 0
for _, candidate in ipairs(candidates) do
    if #cases >= n_cases then
        break
    end
    check_deadline 'cases'
    local pristine = pristine_lines(candidate.file)
    local broken = repair_cases.broken_lines(pristine, candidate)
    local prepared, reason = prepare_case(candidate, pristine, broken)
    if not prepared then
        table.insert(skipped, {
            file = candidate.relative,
            line = candidate.line,
            kind = candidate.kind,
            reason = reason,
        })
        log('skipped %s:%d (%s): %s', candidate.relative, candidate.line, candidate.kind, reason)
    else
        case_index = case_index + 1
        if debug_run and case_index == 1 then
            vim.fn.mkdir(results_dir, 'p')
            for _, arm in ipairs { 'repair', 'control' } do
                local path = ('%s/debug_%s_prompt.txt'):format(results_dir, arm)
                vim.fn.writefile(vim.split(prepared.prompts[arm], '\n', { plain = true }), path)
                log('%s prompt written to %s (%d chars)', arm, path, #prepared.prompts[arm])
            end
            log(
                'diagnostics block: %d chars, in repair prompt at %s, marker in control prompt at %s',
                #prepared.context.diagnostics,
                tostring(prepared.prompts.repair:find(prepared.context.diagnostics, 1, true)),
                tostring(prepared.prompts.control:find('The language server reports', 1, true))
            )
        end
        local order = case_index % 2 == 0 and { 'control', 'repair' } or { 'repair', 'control' }
        local responses = {}
        for _, arm in ipairs(order) do
            local body = make_body(prepared.prompts.system, prepared.prompts[arm])
            local response, request_error, request_ms = request_sync(body)
            responses[arm] = { response = response, error = request_error, ms = request_ms }
            if request_error then
                request_failures = request_failures + 1
                log(
                    'case %d/%d %s: request failed after %.0f ms: %s',
                    case_index,
                    n_cases,
                    arm,
                    request_ms,
                    request_error
                )
            else
                log(
                    'case %d/%d %s: request done in %.0f ms, prompt %d chars, output %d chars',
                    case_index,
                    n_cases,
                    arm,
                    request_ms,
                    #prepared.prompts[arm],
                    #(response and response.text or '')
                )
            end
        end

        local record = {
            case_id = candidate.case_id,
            case_hash = candidate.case_hash,
            kind = candidate.kind,
            file = candidate.relative,
            line = candidate.line,
            note = candidate.note,
            cursor_distance = prepared.cursor_distance,
            before_errors = prepared.before_errors,
            diagnostic = prepared.target.message,
            diagnostic_code = prepared.target.code,
            arms = {},
        }
        for _, arm in ipairs(order) do
            local answer = responses[arm]
            local result
            if answer.error then
                -- A failed request cannot be verified, so the arm fails and the
                -- case keeps the error next to its row in the result file.
                result = {
                    pass = false,
                    request_error = answer.error,
                    request_ms = answer.ms,
                    verify_ms = 0,
                    prompt_chars = #prepared.prompts[arm],
                    output_chars = 0,
                    usage = {},
                    file_errors = -1,
                    crate_errors = -1,
                    new_errors = {},
                    changed = false,
                    verify_exit = -1,
                }
            else
                result = score_arm(prepared, arm, answer.response)
                result.request_ms = answer.ms
            end
            record.arms[arm] = result
            write_lines(pristine, prepared.candidate.file)
            log(
                'case %d/%d %s: %s%s',
                case_index,
                n_cases,
                arm,
                result.pass and 'PASS' or 'FAIL',
                result.parse_error and (' (parse: ' .. result.parse_error:sub(1, 80) .. ')') or ''
            )
        end

        vim.api.nvim_buf_delete(prepared.bufnr, { force = true })
        table.insert(cases, record)
        for _, arm in ipairs { 'repair', 'control' } do
            local result = record.arms[arm]
            local summary = arms[arm]
            summary.cases[#summary.cases + 1] = {
                file = record.file,
                line = record.line,
                kind = record.kind,
                pass = result.pass,
                parse_error = result.parse_error,
                file_errors = result.file_errors,
                crate_errors = result.crate_errors,
                new_errors = result.new_errors,
                request_ms = result.request_ms,
                verify_ms = result.verify_ms,
                prompt_chars = result.prompt_chars,
                output_chars = result.output_chars,
                usage = result.usage,
                verify_exit = result.verify_exit,
                request_error = result.request_error,
            }
            if result.pass then
                summary.passed = summary.passed + 1
            end
            if result.request_error then
                summary.request_failures = summary.request_failures + 1
            end
            summary.request_ms = summary.request_ms + result.request_ms
            summary.verify_ms = summary.verify_ms + result.verify_ms
            summary.prompt_chars = summary.prompt_chars + result.prompt_chars
            summary.prompt_tokens = summary.prompt_tokens + (tonumber(result.usage.prompt_tokens) or 0)
            summary.completion_tokens = summary.completion_tokens + (tonumber(result.usage.completion_tokens) or 0)
        end
    end
end

if #cases < n_cases then
    fail('cases', ('only %d of %d cases could be built'):format(#cases, n_cases))
end

local wall_s = (vim.uv.hrtime() - run_start) / 1e9
local n = #cases
local repair_rate = arms.repair.passed / n
local control_rate = arms.control.passed / n
local delta = 100 * (repair_rate - control_rate)

--- Milliseconds one case took, request and verification together.
---@param summary table
---@return number[]
local function case_timings(summary)
    local out = {}
    for _, case in ipairs(summary.cases) do
        out[#out + 1] = (case.request_ms or 0) + (case.verify_ms or 0)
    end
    return out
end

--- Cases that passed without exceeding the comfortable wait.
---@param summary table
---@return integer
local function passed_in_budget(summary)
    local n_ok = 0
    for _, case in ipairs(summary.cases) do
        if case.pass and (case.request_ms or 0) + (case.verify_ms or 0) <= COMFORT_MS then
            n_ok = n_ok + 1
        end
    end
    return n_ok
end

local latencies = {
    repair = budget.summarize(case_timings(arms.repair), COMFORT_MS),
    control = budget.summarize(case_timings(arms.control), COMFORT_MS),
}
local fast_passes = {
    repair = passed_in_budget(arms.repair),
    control = passed_in_budget(arms.control),
}

local payload = {
    experiment = 'repair',
    project = project,
    scratch = scratch,
    model = MODEL,
    endpoint = END_POINT,
    diagnostic_source = 'cargo check --message-format=json (rustc)',
    verification = 'cargo check on the scratch copy',
    timestamp = os.date '%Y-%m-%dT%H:%M:%S',
    n_cases = n,
    temperature = temperature,
    max_tokens = max_tokens,
    gate = GATE,
    comfort_budget_ms = COMFORT_MS,
    repair_rate = repair_rate,
    control_rate = control_rate,
    delta_pp = delta,
    gate_passed = repair_rate >= GATE,
    request_failures = request_failures,
    wall_s = wall_s,
    skipped = skipped,
    arms = {
        repair = {
            passed = arms.repair.passed,
            passed_in_budget = fast_passes.repair,
            rate = repair_rate,
            prompt_tokens = arms.repair.prompt_tokens,
            completion_tokens = arms.repair.completion_tokens,
            mean_request_ms = arms.repair.request_ms / n,
            mean_verify_ms = arms.repair.verify_ms / n,
            mean_prompt_chars = arms.repair.prompt_chars / n,
            median_case_ms = latencies.repair.median_ms,
            p90_case_ms = latencies.repair.p90_ms,
            over_budget = latencies.repair.over,
            request_failures = arms.repair.request_failures,
            cases = arms.repair.cases,
        },
        control = {
            passed = arms.control.passed,
            passed_in_budget = fast_passes.control,
            rate = control_rate,
            prompt_tokens = arms.control.prompt_tokens,
            completion_tokens = arms.control.completion_tokens,
            mean_request_ms = arms.control.request_ms / n,
            mean_verify_ms = arms.control.verify_ms / n,
            mean_prompt_chars = arms.control.prompt_chars / n,
            median_case_ms = latencies.control.median_ms,
            p90_case_ms = latencies.control.p90_ms,
            over_budget = latencies.control.over,
            request_failures = arms.control.request_failures,
            cases = arms.control.cases,
        },
    },
    cases = cases,
}

vim.fn.mkdir(results_dir, 'p')
local stamp = os.date '%Y%m%dT%H%M%S'
local result_path = ('%s/repair_n%d_%s.json'):format(results_dir, n, stamp)
vim.fn.writefile({ vim.json.encode(payload) }, result_path)

local function pct(value)
    return ('%.1f%%'):format(100 * value)
end

print(
    ('%-8s %6s %8s %9s %10s %6s %6s %9s'):format(
        'arm',
        'cases',
        'passed',
        'rate',
        'ok_fast',
        'over',
        'median',
        'p90_ms'
    )
)
for _, arm in ipairs { 'repair', 'control' } do
    local summary = arms[arm]
    print(
        ('%-8s %6d %8d %9s %10s %6d %6.0f %9.0f'):format(
            arm,
            n,
            summary.passed,
            pct(summary.passed / n),
            ('%d (%s)'):format(fast_passes[arm], pct(fast_passes[arm] / n)),
            latencies[arm].over,
            latencies[arm].median_ms,
            latencies[arm].p90_ms
        )
    )
end
print(('delta (repair - control): %+.1f pp'):format(delta))
print(('gate %.0f%%: %s'):format(100 * GATE, repair_rate >= GATE and 'PASS' or 'FAIL'))
print(('ok_fast: passed and done within the %.0f ms comfort budget'):format(COMFORT_MS))
print(
    ('per-case: %.0f prompt tokens, %.0f completion tokens, %.0f ms request, %.0f ms verify'):format(
        (arms.repair.prompt_tokens + arms.control.prompt_tokens) / (2 * n),
        (arms.repair.completion_tokens + arms.control.completion_tokens) / (2 * n),
        (arms.repair.request_ms + arms.control.request_ms) / (2 * n),
        (arms.repair.verify_ms + arms.control.verify_ms) / (2 * n)
    )
)
print(('request failures: %d of %d requests'):format(request_failures, 2 * n))
print 'verify exits: case file:line repair control'
for case_number, record in ipairs(cases) do
    print(
        ('  %d %s:%d %d %d'):format(
            case_number,
            record.file,
            record.line,
            record.arms.repair.verify_exit,
            record.arms.control.verify_exit
        )
    )
end
print(('wall: %.1f s, results: %s'):format(wall_s, result_path))

io.stdout:flush()
os.exit(request_failures > 0 and 1 or 0)
