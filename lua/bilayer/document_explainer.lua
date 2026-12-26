local M = {}

local api = vim.api
local common = require 'bilayer.backends.common'
local routes = require 'bilayer.ai_routes'
local utils = require 'bilayer.utils'
local cache = require 'bilayer.document_explainer_cache'
local cli_runner = require 'bilayer.cli_runner'

local SYSTEM_CONTRACT = [[
You are a careful Document Explainer. Return Markdown with these sections when the
source contains enough evidence: 概念, 用法, 最小示例, 参数与返回值, 边界条件与常见错误,
推断, 依据. Keep API names, identifiers, and code syntax exactly as written. Do not
invent facts or secrets. Mark uncertain statements as “推断”. Examples are not
compiled or executed; say “未编译验证” instead of claiming they work.
]]

---@class bilayer.DocumentExplainerState
---@field source_buf integer
---@field source_win integer?
---@field origin_cursor integer[]
---@field original string
---@field explanation string?
---@field partial string?
---@field history string[]
---@field mode 'original'|'explanation'
---@field winid integer?
---@field bufnr integer?
---@field job vim.SystemObj?
---@field generation integer
---@field request_generation integer
---@field reference_used boolean
---@field closed boolean
---@field changedtick integer
---@field base_explanation string?
---@field status string
---@field cancel fun()?
---@field diagnostic_text string?
---@field diagnostic_fingerprint string?
---@field has_diagnostics boolean
local state_by_buf = {}
local fallback_by_buf = {}
local owned_by_buf = {}
local config_generation = 0

local function config()
    return require('bilayer').config.document_explainer
end

local function trim_markdown(text)
    if type(text) ~= 'string' then
        return ''
    end
    return vim.trim(text:gsub('\r\n', '\n'))
end

local function limit_text(text, max_chars)
    text = text or ''
    if type(max_chars) ~= 'number' or max_chars <= 0 then
        return text
    end
    return vim.fn.strcharpart(text, 0, max_chars)
end

local function flatten_hover(contents)
    if type(contents) == 'string' then
        return contents
    end
    if type(contents) ~= 'table' then
        return ''
    end
    if type(contents.value) == 'string' then
        return contents.value
    end
    local parts = {}
    for _, item in ipairs(contents) do
        if type(item) == 'string' then
            parts[#parts + 1] = item
        elseif type(item) == 'table' and type(item.value) == 'string' then
            if type(item.language) == 'string' and item.language ~= '' then
                parts[#parts + 1] = ('```%s\n%s\n```'):format(item.language, item.value)
            else
                parts[#parts + 1] = item.value
            end
        end
    end
    return table.concat(parts, '\n')
end

local function first_hover(response, clients)
    if type(response) ~= 'table' then
        return ''
    end
    local parts = {}
    local seen = {}
    for _, client in ipairs(clients or {}) do
        local item = response[client.id] or response[tostring(client.id)]
        local result = type(item) == 'table' and item.result or nil
        local text = trim_markdown(flatten_hover(result and result.contents))
        if text ~= '' then
            parts[#parts + 1] = text
            seen[client.id] = true
        end
    end
    local remaining = {}
    for key, item in pairs(response) do
        local numeric = tonumber(key)
        if not numeric or not seen[numeric] then
            remaining[#remaining + 1] = { key = tostring(key), item = item }
        end
    end
    table.sort(remaining, function(a, b)
        return a.key < b.key
    end)
    for _, entry in ipairs(remaining) do
        local result = type(entry.item) == 'table' and entry.item.result or nil
        local text = trim_markdown(flatten_hover(result and result.contents))
        if text ~= '' then
            parts[#parts + 1] = text
        end
    end
    return table.concat(parts, '\n\n')
end

local function hover_text(bufnr, row, col, win)
    local clients = vim.lsp.get_clients { bufnr = bufnr }
    if #clients == 0 then
        return '', 'no_lsp_client'
    end
    local line = api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
    local client = clients[1]
    local encoding = client.offset_encoding or 'utf-16'
    local ok, character = pcall(vim.str_utfindex, line, encoding, math.max(0, math.min(col, #line)))
    local params = {
        textDocument = { uri = vim.uri_from_bufnr(bufnr) },
        position = { line = row, character = ok and character or col },
    }
    local ok, result = pcall(function()
        return vim.lsp.buf_request_sync(bufnr, 'textDocument/hover', params, config().request_timeout_ms or 3000)
    end)
    if not ok then
        return '', 'hover_request_failed'
    end
    table.sort(clients, function(a, b)
        return (a.id or 0) < (b.id or 0)
    end)
    local text = first_hover(result, clients)
    if text == '' then
        return '', 'no_hover'
    end
    return text
end

local severity_names = {
    [vim.diagnostic.severity.ERROR] = 'error',
    [vim.diagnostic.severity.WARN] = 'warning',
    [vim.diagnostic.severity.INFO] = 'info',
    [vim.diagnostic.severity.HINT] = 'hint',
}

local function collect_diagnostics(bufnr, row)
    local cfg = config()
    local radius = cfg.diagnostic_context_lines or 3
    local diagnostics = {}
    for _, diagnostic in ipairs(vim.diagnostic.get(bufnr)) do
        local end_lnum = diagnostic.end_lnum or diagnostic.lnum
        if diagnostic.lnum <= row + radius and end_lnum >= row - radius then
            diagnostics[#diagnostics + 1] = diagnostic
        end
    end
    table.sort(diagnostics, function(a, b)
        return (a.lnum or 0) < (b.lnum or 0)
            or ((a.lnum or 0) == (b.lnum or 0) and (a.col or 0) < (b.col or 0))
    end)
    if #diagnostics == 0 then
        return '', '', false
    end
    local lines = { '## 当前诊断' }
    local fingerprint = {}
    for _, diagnostic in ipairs(diagnostics) do
        local range = ('%d:%d-%d:%d'):format(
            (diagnostic.lnum or 0) + 1,
            (diagnostic.col or 0) + 1,
            (diagnostic.end_lnum or diagnostic.lnum or 0) + 1,
            (diagnostic.end_col or diagnostic.col or 0) + 1
        )
        local message = vim.trim(diagnostic.message or '')
        local code = diagnostic.code and tostring(diagnostic.code) or ''
        local source = diagnostic.source and tostring(diagnostic.source) or ''
        lines[#lines + 1] = ('- severity=%s source=%s code=%s range=%s message=%s'):format(
            severity_names[diagnostic.severity] or tostring(diagnostic.severity or ''),
            source,
            code,
            range,
            message
        )
        fingerprint[#fingerprint + 1] = table.concat({ source, code, range, message }, '|')
    end
    local text = limit_text(table.concat(lines, '\n'), cfg.max_diagnostic_chars or 2000)
    local start_row = math.max(0, row - radius)
    local end_row = math.min(api.nvim_buf_line_count(bufnr), row + radius + 1)
    local context = api.nvim_buf_get_lines(bufnr, start_row, end_row, false)
    text = text .. '\n\n## 诊断附近代码\n```' .. (vim.bo[bufnr].filetype or 'text') .. '\n'
        .. limit_text(table.concat(context, '\n'), cfg.max_diagnostic_chars or 2000) .. '\n```'
    return text, table.concat(fingerprint, '\n'), true
end

local function word_at_cursor(bufnr, row, col)
    local line = api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
    local left = line:sub(1, col)
    local right = line:sub(col + 1)
    return (left:match('[%w_:.%-]+$') or '') .. (right:match('^[%w_:.%-]*') or '')
end

local function window_size(lines)
    local width = 40
    for _, line in ipairs(lines) do
        width = math.max(width, vim.fn.strdisplaywidth(line) + 2)
    end
    width = math.min(width, math.max(40, math.floor(vim.o.columns * 0.85)))
    local height = math.min(math.max(#lines, 3), math.max(8, math.floor(vim.o.lines * 0.65)))
    return width, height
end

local function close_window(state)
    if state.winid and api.nvim_win_is_valid(state.winid) then
        api.nvim_win_close(state.winid, true)
    end
    state.winid = nil
    state.bufnr = nil
end

local function set_float_content(state, text, title, focus)
    local lines = vim.split(text ~= '' and text or 'Loading…', '\n', { plain = true })
    local width, height = window_size(lines)
    if not state.bufnr or not api.nvim_buf_is_valid(state.bufnr) then
        state.bufnr = api.nvim_create_buf(false, true)
        vim.bo[state.bufnr].bufhidden = 'wipe'
        vim.bo[state.bufnr].filetype = 'markdown'
    end
    vim.bo[state.bufnr].modifiable = true
    api.nvim_buf_set_lines(state.bufnr, 0, -1, false, lines)
    vim.bo[state.bufnr].modifiable = false

    local cfg = {
        relative = 'editor',
        row = math.max(1, math.floor((vim.o.lines - height) / 2)),
        col = math.max(0, math.floor((vim.o.columns - width) / 2)),
        width = width,
        height = height,
        style = 'minimal',
        border = 'rounded',
        title = ' ' .. title .. ' ',
        title_pos = 'center',
        focusable = focus,
        zindex = 60,
    }
    if state.winid and api.nvim_win_is_valid(state.winid) then
        api.nvim_win_set_config(state.winid, cfg)
    else
        state.winid = api.nvim_open_win(state.bufnr, focus, cfg)
    end
    vim.wo[state.winid].wrap = true
    vim.wo[state.winid].linebreak = true
end

local function show_original(state)
    state.mode = 'original'
    set_float_content(state, state.original, 'LSP 文档', false)
end

local function explanation_text(state)
    return state.partial or state.explanation or '正在准备解释…'
end

local function show_explanation(state, focus)
    state.mode = 'explanation'
    set_float_content(state, explanation_text(state), 'Document Explainer', focus)
    if focus and state.winid and api.nvim_win_is_valid(state.winid) then
        api.nvim_set_current_win(state.winid)
    end
end

local function render_current(state, focus)
    if state.mode == 'explanation' then
        set_float_content(state, explanation_text(state), 'Document Explainer', focus)
        if focus and state.winid and api.nvim_win_is_valid(state.winid) then
            api.nvim_set_current_win(state.winid)
        end
    else
        set_float_content(state, state.original, 'LSP 文档', false)
    end
end

local function close(state, restore_focus)
    state.closed = true
    state.status = 'closed'
    state.request_generation = state.request_generation + 1
    if state.job and state.job.pid then
        pcall(state.job.kill, state.job, 'sigterm')
        state.job = nil
    end
    if state.cancel then
        pcall(state.cancel)
        state.cancel = nil
    end
    local origin = state.source_win
    close_window(state)
    if restore_focus and origin and api.nvim_win_is_valid(origin) then
        api.nvim_set_current_win(origin)
    end
end

local function cancel_request(state, restore_focus)
    state.request_generation = state.request_generation + 1
    state.status = 'error'
    if state.job and state.job.pid then
        pcall(state.job.kill, state.job, 'sigterm')
        state.job = nil
    end
    if state.cancel then
        pcall(state.cancel)
        state.cancel = nil
    end
    utils.run_event('BilayerDocumentExplainerCancelled', {
        workload = state.workload,
        reason = 'user',
        output_chars = vim.fn.strchars(state.partial or ''),
    })
    if restore_focus and state.source_win and api.nvim_win_is_valid(state.source_win) then
        api.nvim_set_current_win(state.source_win)
    end
end

local function run_fallback(bufnr, lhs)
    local previous = fallback_by_buf[bufnr]
    local owned = owned_by_buf[bufnr]
    local current = vim.fn.maparg(lhs, 'n', false, true)
    if current and ((current.callback and current.callback ~= owned) or (not current.callback and owned)) then
        if current.callback then
            current.callback()
        elseif current.rhs and current.rhs ~= '' then
            local keys = api.nvim_replace_termcodes(current.rhs, true, false, true)
            api.nvim_feedkeys(keys, 'm', false)
        end
    elseif previous and previous.callback then
        previous.callback()
    elseif previous and previous.rhs and previous.rhs ~= '' then
        local keys = api.nvim_replace_termcodes(previous.rhs, true, false, true)
        api.nvim_feedkeys(keys, 'm', false)
    else
        local keys = api.nvim_replace_termcodes(lhs, true, false, true)
        api.nvim_feedkeys(keys, 'n', false)
    end
end

local function install_float_maps(state)
    local bufnr = state.bufnr
    if not bufnr or not api.nvim_buf_is_valid(bufnr) then
        return
    end
    local cfg = config()
    local opts = { buffer = bufnr, silent = true, nowait = true }
    local toggle_key = cfg.keymap
    if not toggle_key or toggle_key == '' then
        return
    end
    local input_key = cfg.input_key or 'i'
    local reference_key = cfg.reference_key or cfg.retry_key or 'r'
    local clear_key = cfg.clear_history_key or 'c'
    local diagnostic_key = cfg.diagnostic_key or 'd'
    vim.keymap.set('n', toggle_key, function()
        if state.mode == 'original' then
            show_explanation(state, true)
        else
            show_original(state)
            if state.winid and api.nvim_win_is_valid(state.winid) then
                api.nvim_set_current_win(state.winid)
            end
        end
    end, opts)
    vim.keymap.set('n', input_key, function()
        vim.ui.input({ prompt = 'Document question: ' }, function(question)
            if question and vim.trim(question) ~= '' then
                state.history[#state.history + 1] = question
                M.request(state, question, false)
            end
        end)
    end, opts)
    vim.keymap.set('n', reference_key, function()
        state.reference_used = true
        M.request(state, nil, state.status == 'error' and false or true)
    end, opts)
    vim.keymap.set('n', diagnostic_key, function()
        if not state.has_diagnostics then
            utils.notify('Document Explainer: no diagnostics near the symbol', 'info', vim.log.levels.INFO)
            return
        end
        state.diagnostic_requested = true
        M.request(state)
    end, opts)
    vim.keymap.set('n', clear_key, function()
        state.history = {}
        state.partial = nil
        state.explanation = state.base_explanation
        if state.explanation then
            show_explanation(state, true)
        end
    end, opts)
    vim.keymap.set('n', 'q', function()
        close(state, false)
    end, opts)
    vim.keymap.set('n', '<Esc>', function()
        if state.status == 'preparing' or state.status == 'streaming' then
            cancel_request(state, true)
        else
            close(state, true)
        end
    end, opts)
end

local function build_prompt(state, question, use_reference)
    local bufnr = state.source_buf
    local row = state.origin_cursor[1] - 1
    local line = api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
    local radius = config().reference_context_lines or 3
    local start_row = math.max(0, row - radius)
    local end_row = math.min(api.nvim_buf_line_count(bufnr), row + radius + 1)
    local nearby = api.nvim_buf_get_lines(bufnr, start_row, end_row, false)
    nearby[row - start_row + 1] = (nearby[row - start_row + 1] or '') .. ' <cursor>'
    local diagnostic_text = state.diagnostic_text or ''
    local prompt = table.concat({
        SYSTEM_CONTRACT,
        config().style_prompt or '',
        config().task_prompt or '',
        '\n## Language\n' .. (config().language or 'zh'),
        '\n## Symbol\n' .. word_at_cursor(bufnr, row, state.origin_cursor[2]),
        '\n## Original LSP Markdown\n' .. limit_text(state.original, config().max_context_chars),
    }, '\n')
    if use_reference then
        state.reference_text = table.concat(nearby, '\n')
        prompt = prompt .. '\n\n## Reference code\n```' .. (vim.bo[bufnr].filetype or 'text') .. '\n'
            .. limit_text(table.concat(nearby, '\n'), config().max_reference_chars or 6000) .. '\n```'
            .. '\n\n## Current explanation\n' .. (state.explanation or '')
    end
    if question and state.explanation and not use_reference then
        prompt = prompt .. '\n\n## Current explanation\n' .. limit_text(state.explanation, config().max_context_chars)
    end
    if #state.history > 0 then
        prompt = prompt .. '\n\n## Follow-up questions\n'
        for _, item in ipairs(state.history) do
            prompt = prompt .. '- ' .. item .. '\n'
        end
    end
    if question then
        prompt = prompt .. '\nAnswer the latest question as a new `## 追问` section. Keep the base explanation unless the user clearly asks to rewrite or replace it:\n' .. question
    end
    prompt = prompt .. diagnostic_text
    return limit_text(prompt, (config().max_context_chars or 2400) * 3)
end

local function rewrite_requested(question)
    if type(question) ~= 'string' then
        return false
    end
    return question:lower():find('rewrite', 1, true) ~= nil
        or question:lower():find('replace', 1, true) ~= nil
        or question:find('重写', 1, true) ~= nil
        or question:find('重新整理', 1, true) ~= nil
        or question:find('替换整页', 1, true) ~= nil
end

local function safe_explanation(text)
    text = trim_markdown(text)
    if text == '' then
        return ''
    end
    local has_example = text:find('```', 1, true)
        or text:find('示例', 1, true)
        or text:lower():find('example', 1, true)
    if has_example and not text:find('未编译验证', 1, true) and not text:lower():find('not compiled', 1, true) then
        text = text .. '\n\n> 示例未编译验证。'
    end
    return limit_text(text, config().max_output_chars)
end

local function route_options(route)
    local profile = route.profile
    if profile.transport == 'codex_cli' then
        local ok, err = routes.preflight(route, { chat = true })
        if not ok then
            return nil, err
        end
        local argv, command_err = cli_runner.build_command {
            preset = profile.preset or 'codex',
            cmd = profile.cmd,
            model = route.model,
            extra_args = profile.extra_args,
        }
        if not argv then
            return nil, command_err
        end
        if vim.fn.executable(argv[1]) ~= 1 then
            return nil, 'cli_executable_unavailable:' .. tostring(argv[1])
        end
        return {
            cli = true,
            cli_options = vim.tbl_deep_extend('force', {
                preset = profile.preset or 'codex',
                model = route.model,
                timeout_ms = route.timeout,
                extra_args = profile.extra_args,
                cwd = profile.cwd,
                env = profile.env,
            }, profile.cli_options or {}),
        }
    end
    local endpoint = profile.endpoint or profile.end_point
    local key = utils.get_api_key(profile.api_key)
    if type(endpoint) ~= 'string' or endpoint == '' then
        return nil, 'route_missing_endpoint'
    end
    if not key then
        return nil, 'route_api_key_unavailable'
    end
    if profile.transport ~= 'openai_compatible' then
        return nil, 'unsupported_document_transport:' .. tostring(profile.transport)
    end
    if profile.capabilities and profile.capabilities.chat == false then
        return nil, 'route_does_not_support_chat:' .. route.provider .. ':' .. route.model
    end
    local preflight_ok, preflight_err = routes.preflight(route, { chat = true })
    if not preflight_ok then
        return nil, preflight_err
    end
    if profile.stream ~= false and profile.capabilities and profile.capabilities.streaming == false then
        return nil, 'route_does_not_support_streaming:' .. route.provider .. ':' .. route.model
    end
    local headers = {
        ['Content-Type'] = 'application/json',
        ['Authorization'] = 'Bearer ' .. key,
    }
    for name, value in pairs(profile.headers or {}) do
        if type(value) == 'string' and value:sub(1, 1) == '$' then
            value = vim.env[value:sub(2)]
        end
        if value ~= nil then
        headers[name] = value
        end
    end
    local body = {
        model = route.model,
        stream = profile.stream ~= false,
        messages = {},
    }
    for name, value in pairs(profile.optional or {}) do
        body[name] = vim.deepcopy(value)
    end
    body.model = route.model
    body.stream = profile.stream ~= false
    body.messages = {}
    if route.effort then
        body[profile.effort_field or 'reasoning_effort'] = route.effort
    end
    return { endpoint = endpoint, headers = headers, body = body, stream = body.stream }
end

local function state_is_current(state, generation)
    return not state.closed
        and generation == state.request_generation
        and state.config_generation == config_generation
        and api.nvim_buf_is_valid(state.source_buf)
        and api.nvim_buf_get_changedtick(state.source_buf) == state.changedtick
        and (not state.source_win or api.nvim_win_is_valid(state.source_win))
        and (not state.winid or api.nvim_win_is_valid(state.winid))
        and (not state.origin_cursor or (api.nvim_win_get_cursor(state.source_win)[1] == state.origin_cursor[1]
            and api.nvim_win_get_cursor(state.source_win)[2] == state.origin_cursor[2]))
end

local function current_cache_key(state, route, reference)
    return cache.key {
        symbol = word_at_cursor(state.source_buf, state.origin_cursor[1] - 1, state.origin_cursor[2]),
        original = state.original,
        filetype = vim.bo[state.source_buf].filetype,
        language = config().language or 'zh',
        style_prompt = config().style_prompt,
        task_prompt = config().task_prompt,
        provider = route.provider,
        model = route.model,
        effort = route.effort,
        reference = reference and state.reference_text or '',
        diagnostics = state.diagnostic_fingerprint,
    }
end

---@param state bilayer.DocumentExplainerState
---@param question string?
---@param use_reference boolean?
function M.request(state, question, use_reference)
    state.closed = false
    state.status = 'preparing'
    state.request_generation = state.request_generation + 1
    local generation = state.request_generation
    if state.job and state.job.pid then
        pcall(state.job.kill, state.job, 'sigterm')
        state.job = nil
    end

    local config_root = require('bilayer').config
    local workload = question and 'document_explainer_followup'
        or (state.diagnostic_requested and state.has_diagnostics and 'document_diagnostic' or 'document_explainer')
    local fallback = config_root.ai_routes
        and config_root.ai_routes.fallback
        and config_root.ai_routes.fallback[workload]
    state.workload = workload
    local route_candidates, route_err = routes.resolve_candidates(
        config_root,
        workload,
        fallback
    )
    if #route_candidates == 0 then
        state.partial = '无法准备 Document Explainer 路由：' .. tostring(route_err)
        render_current(state, false)
        return
    end
    local prompt = build_prompt(state, question, use_reference)
    local attempt = 0
    local function start_attempt()
        if not state_is_current(state, generation) then
            return
        end
        attempt = attempt + 1
        local route = route_candidates[attempt]
        if not route then
            state.partial = state.partial ~= '' and state.partial or '所有 Document Explainer 路由都失败了。'
            render_current(state, false)
            return
        end
        utils.run_event('BilayerDocumentExplainerPrepareStarted', {
            workload = workload,
            requested_provider = route_candidates[1] and route_candidates[1].provider,
            selected_provider = route.provider,
            transport = route.transport,
            model = route.model,
            effort = route.effort,
            fallback_attempt = attempt > 1,
        })
        local options, options_err = route_options(route)
        if not options then
            state.partial = '路由 ' .. route.provider .. ' 不可用：' .. options_err
            if attempt < #route_candidates then
                utils.run_event('BilayerDocumentExplainerRouteFallback', {
                    workload = workload,
                    failed_provider = route.provider,
                    failed_model = route.model,
                    reason = 'preflight:' .. tostring(options_err),
                })
                vim.schedule(start_attempt)
            else
                state.status = 'error'
                render_current(state, false)
            end
            return
        end
        if options.cli then
            state.partial = ''
            state.status = 'preparing'
            render_current(state, false)
            state.cancel = cli_runner.run(prompt, options.cli_options, function(text, err)
                if not state_is_current(state, generation) then
                    return
                end
                state.cancel = nil
                if err then
                    if attempt < #route_candidates then
                        utils.run_event('BilayerDocumentExplainerRouteFallback', {
                            workload = workload,
                            failed_provider = route.provider,
                            failed_model = route.model,
                            reason = tostring(err):find('timeout', 1, true) and 'timeout' or 'cli_error',
                        })
                        vim.schedule(start_attempt)
                        return
                    end
                    state.status = 'error'
                    state.partial = state.partial ~= '' and state.partial or ('Codex CLI 请求失败：' .. tostring(err))
                    render_current(state, false)
                    return
                end
                state.explanation = safe_explanation(text)
                if not question and not use_reference then
                    state.base_explanation = state.explanation
                end
                state.partial = nil
                state.status = 'ready'
                if not question and not use_reference then
                    cache.put(current_cache_key(state, route, false), state.explanation)
                end
                utils.run_event('BilayerDocumentExplainerFinished', {
                    workload = workload,
                    provider = route.provider,
                    model = route.model,
                    effort = route.effort,
                    cache_hit = false,
                    output_chars = vim.fn.strchars(state.explanation or ''),
                })
                render_current(state, state.mode == 'explanation')
            end)
            return
        end
        if not question and not use_reference then
            local key = current_cache_key(state, route, false)
            local cached = cache.get(key)
            if cached then
                state.explanation = cached
                state.base_explanation = cached
                state.partial = nil
                state.status = 'ready'
                state.cache_hit = true
                utils.run_event('BilayerDocumentExplainerFinished', {
                    workload = workload,
                    provider = route.provider,
                    model = route.model,
                    cache_hit = true,
                    output_chars = vim.fn.strchars(cached),
                })
                render_current(state, false)
                return
            end
        end
        options.body.messages = { { role = 'user', content = prompt } }
        local data_file = utils.make_tmp_file(options.body)
        if not data_file then
            state.partial = '无法创建 Document Explainer 请求。'
            render_current(state, false)
            return
        end
        local args = utils.make_curl_args(
            options.endpoint,
            options.headers,
            data_file,
            route.timeout and math.ceil(route.timeout / 1000) or nil
        )
        local reader = options.stream and utils.new_sse_reader(function(json)
            return json.choices and json.choices[1] and json.choices[1].delta
                and json.choices[1].delta.content
        end) or nil
        state.partial = ''
            state.status = options.stream and 'streaming' or 'preparing'
        state.cache_hit = false
        render_current(state, false)
        local handlers = {
            job_group = 'document',
            on_exit = function(_, result)
                if not state_is_current(state, generation) then
                    state.job = nil
                    pcall(vim.uv.fs_unlink, data_file)
                    return
                end
                state.job = nil
                if result.code ~= 0 then
                    pcall(vim.uv.fs_unlink, data_file)
                    if attempt < #route_candidates then
                        utils.run_event('BilayerDocumentExplainerRouteFallback', {
                            workload = workload,
                            failed_provider = route.provider,
                            failed_model = route.model,
                            reason = result.code == 28 and 'timeout' or ('exit_' .. tostring(result.code)),
                        })
                        vim.schedule(start_attempt)
                        return
                    end
                    state.status = 'error'
                    state.partial = state.partial ~= '' and state.partial
                        or ('请求失败（curl exit ' .. result.code .. '）。')
                    render_current(state, false)
                    return
                end
                local text
                if reader then
                    pcall(vim.uv.fs_unlink, data_file)
                    text = reader.text()
                    local stream_error = reader.error and reader.error()
                    if stream_error and text == '' then
                        text = ''
                        if attempt < #route_candidates then
                            utils.run_event('BilayerDocumentExplainerRouteFallback', {
                                workload = workload,
                                failed_provider = route.provider,
                                failed_model = route.model,
                                reason = 'stream_error',
                            })
                            vim.schedule(start_attempt)
                            return
                        end
                        state.status = 'error'
                        state.partial = '模型流式请求失败：' .. limit_text(stream_error, 500)
                        render_current(state, false)
                        return
                    end
                else
                    text = utils.no_stream_decode(result, data_file, 'Document Explainer', function(json)
                        return json.choices and json.choices[1] and json.choices[1].message
                            and json.choices[1].message.content
                    end)
                end
                text = safe_explanation(text)
                if text == '' then
                    if attempt < #route_candidates then
                        utils.run_event('BilayerDocumentExplainerRouteFallback', {
                            workload = workload,
                            failed_provider = route.provider,
                            failed_model = route.model,
                            reason = 'empty_response',
                        })
                        vim.schedule(start_attempt)
                        return
                    end
                    state.status = 'error'
                    state.partial = state.partial ~= '' and state.partial or '模型没有返回可显示的解释。'
                    render_current(state, false)
                    return
                elseif question and state.explanation then
                    if rewrite_requested(question) then
                        state.explanation = text
                    else
                        state.explanation = state.explanation .. '\n\n## 追问\n' .. text
                    end
                    state.partial = nil
                else
                    state.explanation = text
                    if not question then
                        state.base_explanation = text
                        cache.put(current_cache_key(state, route, use_reference), text)
                    end
                    state.partial = nil
                end
                state.status = 'ready'
                utils.run_event('BilayerDocumentExplainerFinished', {
                    workload = workload,
                    provider = route.provider,
                    model = route.model,
                    effort = route.effort,
                    cache_hit = false,
                    output_chars = vim.fn.strchars(state.explanation or text or ''),
                })
                render_current(state, state.mode == 'explanation')
            end,
            on_spawn_error = function()
                pcall(vim.uv.fs_unlink, data_file)
                if not state_is_current(state, generation) then
                    return
                end
                state.job = nil
                if attempt < #route_candidates then
                    utils.run_event('BilayerDocumentExplainerRouteFallback', {
                        workload = workload,
                        failed_provider = route.provider,
                        failed_model = route.model,
                        reason = 'spawn_failed',
                    })
                    vim.schedule(start_attempt)
                    return
                end
                state.status = 'error'
                state.partial = '无法启动 curl。'
                render_current(state, false)
            end,
        }
        if reader then
            handlers.on_stdout = function(chunk)
                if not state_is_current(state, generation) then
                    return
                end
                reader.push(chunk)
                state.partial = limit_text(reader.text(), config().max_output_chars)
                state.status = 'streaming'
                if not state.first_chunk_at then
                    state.first_chunk_at = vim.uv.now()
                    utils.run_event('BilayerDocumentExplainerFirstChunk', {
                        workload = workload,
                        provider = route.provider,
                        model = route.model,
                        output_chars = vim.fn.strchars(state.partial),
                    })
                end
                if state.mode == 'explanation' then
                    render_current(state, false)
                end
            end
        end
        state.job = common.start_job(config_root.curl_cmd, args, handlers)
        if not state.job then
            pcall(vim.uv.fs_unlink, data_file)
        end
    end
    start_attempt()
end

function M.open_or_toggle(bufnr)
    if not config() or config().enable == false or config().enabled == false then
        return
    end
    bufnr = bufnr or api.nvim_get_current_buf()
    local state = state_by_buf[bufnr]
    local win = api.nvim_get_current_win()
    local cursor = api.nvim_win_get_cursor(win)
    if state
        and (not api.nvim_buf_is_valid(bufnr)
            or api.nvim_buf_get_changedtick(bufnr) ~= state.changedtick
            or cursor[1] ~= state.origin_cursor[1]
            or cursor[2] ~= state.origin_cursor[2])
    then
        close(state, false)
        state_by_buf[bufnr] = nil
        state = nil
    end
    if state and state.winid and api.nvim_win_is_valid(state.winid) then
        if state.mode == 'original' then
            show_explanation(state, true)
        else
            show_original(state)
        end
        install_float_maps(state)
        return
    end

    local original, err = hover_text(bufnr, cursor[1] - 1, cursor[2], win)
    if original == '' then
        if err ~= 'no_lsp_client' then
            utils.notify('Document Explainer: ' .. tostring(err), 'warn', vim.log.levels.WARN)
        end
        run_fallback(bufnr, config().keymap or 'K')
        return
    end
    state = {
        source_buf = bufnr,
        source_win = win,
        origin_cursor = cursor,
        original = limit_text(original, config().max_hover_chars or 12000),
        history = {},
        mode = 'original',
        generation = 1,
        request_generation = 0,
        reference_used = false,
        closed = false,
        changedtick = api.nvim_buf_get_changedtick(bufnr),
        config_generation = config_generation,
        diagnostic_requested = false,
        status = 'idle',
    }
    state.diagnostic_text, state.diagnostic_fingerprint = collect_diagnostics(bufnr, cursor[1] - 1)
    state.has_diagnostics = state.diagnostic_text ~= ''
    state_by_buf[bufnr] = state
    show_original(state)
    install_float_maps(state)
    if config().first_k ~= 'original_only' then
        M.request(state)
    end
end

function M.setup()
    config_generation = config_generation + 1
    for bufnr, state in pairs(state_by_buf) do
        close(state, false)
        state_by_buf[bufnr] = nil
    end
    local cfg = config()
    if not cfg or cfg.enable == false or cfg.enabled == false then
        return
    end
    local group = api.nvim_create_augroup('BilayerDocumentExplainer', { clear = true })
    api.nvim_create_autocmd('BufWipeout', {
        group = group,
        callback = function(args)
            local state = state_by_buf[args.buf]
            if state then
                close(state, false)
                state_by_buf[args.buf] = nil
            end
            fallback_by_buf[args.buf] = nil
            owned_by_buf[args.buf] = nil
        end,
    })
    api.nvim_create_autocmd('WinClosed', {
        group = group,
        callback = function(args)
            local closed_win = tonumber(args.match)
            for bufnr, state in pairs(state_by_buf) do
                if state.winid == closed_win then
                    close(state, false)
                    state_by_buf[bufnr] = nil
                    break
                end
            end
        end,
    })
    local function map_buffer(bufnr)
        if not cfg.keymap or cfg.keymap == '' then
            return
        end
        if not api.nvim_buf_is_valid(bufnr) then
            return
        end
        local filetype = vim.bo[bufnr].filetype
        if vim.tbl_contains(cfg.disabled_filetypes or {}, filetype) then
            return
        end
        if #vim.lsp.get_clients { bufnr = bufnr } == 0 then
            return
        end
        if fallback_by_buf[bufnr] == nil then
            fallback_by_buf[bufnr] = vim.fn.maparg(cfg.keymap, 'n', false, true)
        end
        local callback = function()
            M.open_or_toggle(bufnr)
        end
        vim.keymap.set('n', cfg.keymap, callback, { buffer = bufnr, silent = true, desc = 'Open Document Explainer' })
        owned_by_buf[bufnr] = callback
    end
    api.nvim_create_autocmd('FileType', {
        group = group,
        callback = function(args)
            map_buffer(args.buf)
        end,
    })
    api.nvim_create_autocmd('LspAttach', {
        group = group,
        callback = function(args)
            -- Other LSP plugins may refresh their buffer mappings shortly after
            -- this event. Apply this mapping after that refresh has completed.
            vim.defer_fn(function()
                if api.nvim_buf_is_valid(args.buf) then
                    map_buffer(args.buf)
                end
            end, 150)
        end,
    })
    map_buffer(api.nvim_get_current_buf())
end

function M.state(bufnr)
    return state_by_buf[bufnr or api.nvim_get_current_buf()]
end

return M
