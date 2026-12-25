local M = {}

local api = vim.api
local common = require 'bilayer.backends.common'
local routes = require 'bilayer.ai_routes'
local utils = require 'bilayer.utils'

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
local state_by_buf = {}
local fallback_by_buf = {}
local owned_by_buf = {}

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
            parts[#parts + 1] = item.value
        end
    end
    return table.concat(parts, '\n')
end

local function first_hover(response)
    if type(response) ~= 'table' then
        return ''
    end
    for _, item in pairs(response) do
        local result = type(item) == 'table' and item.result or nil
        local text = trim_markdown(flatten_hover(result and result.contents))
        if text ~= '' then
            return text
        end
    end
    return ''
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
    local text = first_hover(result)
    if text == '' then
        return '', 'no_hover'
    end
    return text
end

local function current_diagnostics(bufnr, row)
    local lines = {}
    for _, diagnostic in ipairs(vim.diagnostic.get(bufnr, { lnum = row })) do
        local message = vim.trim((diagnostic.message or ''):gsub('\n.*', ''))
        if message ~= '' then
            lines[#lines + 1] = ('- %s'):format(message)
        end
    end
    if #lines == 0 then
        return ''
    end
    return '\n\n## 当前诊断\n' .. table.concat(lines, '\n')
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
    state.request_generation = state.request_generation + 1
    if state.job and state.job.pid then
        pcall(state.job.kill, state.job, 'sigterm')
        state.job = nil
    end
    local origin = state.source_win
    close_window(state)
    if restore_focus and origin and api.nvim_win_is_valid(origin) then
        api.nvim_set_current_win(origin)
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
        M.request(state, nil, true)
    end, opts)
    vim.keymap.set('n', clear_key, function()
        state.history = {}
        state.partial = nil
        if state.explanation then
            show_explanation(state, true)
        end
    end, opts)
    vim.keymap.set('n', 'q', function()
        close(state, false)
    end, opts)
    vim.keymap.set('n', '<Esc>', function()
        close(state, true)
    end, opts)
end

local function build_prompt(state, question, use_reference)
    local bufnr = state.source_buf
    local row = state.origin_cursor[1] - 1
    local line = api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
    local before = line:sub(1, state.origin_cursor[2])
    local after = line:sub(state.origin_cursor[2] + 1)
    local prompt = table.concat({
        config().style_prompt or '',
        config().task_prompt or '',
        '\n## Symbol\n' .. word_at_cursor(bufnr, row, state.origin_cursor[2]),
        '\n## Original LSP Markdown\n' .. limit_text(state.original, config().max_context_chars),
    }, '\n')
    if use_reference then
        prompt = prompt .. '\n\n## Reference code\n```' .. (vim.bo[bufnr].filetype or '') .. '\n'
            .. limit_text(before .. '<cursor>\n' .. after, config().max_context_chars) .. '\n```'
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
        prompt = prompt .. '\nAnswer the latest question as a new `## 追问` section:\n' .. question
    end
    prompt = prompt .. current_diagnostics(bufnr, row)
    return limit_text(prompt, (config().max_context_chars or 2400) * 3)
end

local function route_options(route)
    local profile = route.profile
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
    if profile.stream ~= false and profile.capabilities and profile.capabilities.streaming == false then
        return nil, 'route_does_not_support_streaming:' .. route.provider .. ':' .. route.model
    end
    local headers = {
        ['Content-Type'] = 'application/json',
        ['Authorization'] = 'Bearer ' .. key,
    }
    for name, value in pairs(profile.headers or {}) do
        headers[name] = value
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
        body.reasoning_effort = route.effort
    end
    return { endpoint = endpoint, headers = headers, body = body, stream = body.stream }
end

---@param state bilayer.DocumentExplainerState
---@param question string?
---@param use_reference boolean?
function M.request(state, question, use_reference)
    state.closed = false
    state.request_generation = state.request_generation + 1
    local generation = state.request_generation
    if state.job and state.job.pid then
        pcall(state.job.kill, state.job, 'sigterm')
        state.job = nil
    end

    local config_root = require('bilayer').config
    local fallback = config_root.ai_routes
        and config_root.ai_routes.fallback
        and config_root.ai_routes.fallback.document_explainer
    local route_candidates, route_err = routes.resolve_candidates(
        config_root,
        'document_explainer',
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
        if state.closed or generation ~= state.request_generation
            or not api.nvim_buf_is_valid(state.source_buf)
            or api.nvim_buf_get_changedtick(state.source_buf) ~= state.changedtick
        then
            return
        end
        attempt = attempt + 1
        local route = route_candidates[attempt]
        if not route then
            state.partial = state.partial ~= '' and state.partial or '所有 Document Explainer 路由都失败了。'
            render_current(state, false)
            return
        end
        local options, options_err = route_options(route)
        if not options then
            state.partial = '路由 ' .. route.provider .. ' 不可用：' .. options_err
            if attempt < #route_candidates then
                vim.schedule(start_attempt)
            else
                render_current(state, false)
            end
            return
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
        render_current(state, false)
        local handlers = {
            on_exit = function(_, result)
                if state.closed or generation ~= state.request_generation
                    or not api.nvim_buf_is_valid(state.source_buf)
                    or api.nvim_buf_get_changedtick(state.source_buf) ~= state.changedtick
                then
                    state.job = nil
                    pcall(vim.uv.fs_unlink, data_file)
                    return
                end
                state.job = nil
                if result.code ~= 0 then
                    pcall(vim.uv.fs_unlink, data_file)
                    if attempt < #route_candidates then
                        vim.schedule(start_attempt)
                        return
                    end
                    state.partial = state.partial ~= '' and state.partial
                        or ('请求失败（curl exit ' .. result.code .. '）。')
                    render_current(state, false)
                    return
                end
                local text
                if reader then
                    pcall(vim.uv.fs_unlink, data_file)
                    text = reader.text()
                else
                    text = utils.no_stream_decode(result, data_file, 'Document Explainer', function(json)
                        return json.choices and json.choices[1] and json.choices[1].message
                            and json.choices[1].message.content
                    end)
                end
                text = limit_text(trim_markdown(text), config().max_output_chars)
                if text == '' then
                    if attempt < #route_candidates then
                        vim.schedule(start_attempt)
                        return
                    end
                    state.partial = '模型没有返回可显示的解释。'
                elseif question and state.explanation then
                    state.explanation = state.explanation .. '\n\n## 追问\n' .. text
                    state.partial = nil
                else
                    state.explanation = text
                    state.partial = nil
                end
                render_current(state, state.mode == 'explanation')
            end,
            on_spawn_error = function()
                pcall(vim.uv.fs_unlink, data_file)
                if state.closed or generation ~= state.request_generation then
                    return
                end
                state.job = nil
                if attempt < #route_candidates then
                    vim.schedule(start_attempt)
                    return
                end
                state.partial = '无法启动 curl。'
                render_current(state, false)
            end,
        }
        if reader then
            handlers.on_stdout = function(chunk)
                if state.closed or generation ~= state.request_generation
                    or not api.nvim_buf_is_valid(state.source_buf)
                    or api.nvim_buf_get_changedtick(state.source_buf) ~= state.changedtick
                then
                    return
                end
                reader.push(chunk)
                state.partial = limit_text(reader.text(), config().max_output_chars)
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
    if not config() or config().enable == false then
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
        utils.notify('Document Explainer: ' .. tostring(err), 'warn', vim.log.levels.WARN)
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
    }
    state_by_buf[bufnr] = state
    show_original(state)
    install_float_maps(state)
    if config().first_k ~= 'original_only' then
        M.request(state)
    end
end

function M.setup()
    local cfg = config()
    if not cfg or cfg.enable == false then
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
    map_buffer(api.nvim_get_current_buf())
end

function M.state(bufnr)
    return state_by_buf[bufnr or api.nvim_get_current_buf()]
end

return M
