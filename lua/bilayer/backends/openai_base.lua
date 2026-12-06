local M = {}
local common = require 'bilayer.backends.common'
local utils = require 'bilayer.utils'

---Whether one request can bring several answers.
M.returns_multiple = true

function M.openai_get_text_fn_no_stream(json)
    return json.choices[1].message.content
end

function M.openai_get_text_fn_stream(json)
    return json.choices[1].delta.content
end

local function prepare_fim_items(items, context)
    local filtered_items = common.filter_context_sequences_in_items(items, context)
    local non_empty_items = vim.tbl_filter(function(x)
        return type(x) == 'string' and x:find '%S' ~= nil
    end, filtered_items)
    return non_empty_items
end

---@class bilayer.OpenAIRequest
---@field end_point string
---@field headers table<string, string>
---@field body table

--- Build a chat request, including provider transforms.
---@param options table
---@param context table
---@return bilayer.OpenAIRequest
---@return boolean? stream Response decoding mode before body overrides and transforms.
function M.build_chat_request(options, context)
    local config = require('bilayer').config
    local ctx = utils.make_chat_llm_shot(context, options.chat_input)
    ctx = common.create_chat_messages_from_list(ctx)

    local few_shots = vim.deepcopy(utils.get_or_eval_value(options.few_shots))

    local system = utils.make_system_prompt(options.system, config.n_completions)

    table.insert(few_shots, 1, { role = 'system', content = system })
    vim.list_extend(few_shots, ctx)

    -- Fields that apply to this request only, such as asking for several
    -- answers at once.
    local request = context.request or {}
    local stream = request.stream
    if stream == nil then
        stream = options.stream
    end

    local data = {
        model = options.model,
        messages = few_shots,
        stream = stream,
    }

    data = vim.tbl_deep_extend('force', data, options.optional or {})
    data = vim.tbl_deep_extend('force', data, request.body or {})

    local headers = {
        ['Content-Type'] = 'application/json',
        ['Authorization'] = 'Bearer ' .. utils.get_api_key(options.api_key),
    }
    return common.apply_transforms(options.transform, options.end_point, headers, data), stream
end

function M.complete_openai_base(options, context, callback)
    local config = require('bilayer').config

    common.terminate_all_jobs()

    local transformed_data, stream = M.build_chat_request(options, context)
    local request = context.request or {}
    local data_file = utils.make_tmp_file(transformed_data.body)

    if data_file == nil then
        callback()
        return
    end

    local args = utils.make_curl_args(transformed_data.end_point, transformed_data.headers, data_file)

    local provider_name = 'openai_compatible'
    local timestamp = os.time()
    local started_at = vim.uv.now()
    local prompt_chars = 0
    for _, msg in ipairs(transformed_data.body.messages or {}) do
        if type(msg.content) == 'string' then
            prompt_chars = prompt_chars + #msg.content
        end
    end

    utils.run_event('BilayerRequestStartedPre', {
        provider = provider_name,
        name = options.name,
        model = options.model,
        n_requests = 1,
        timestamp = timestamp,
    })

    local new_job = common.start_job(config.curl_cmd, args, {
        on_exit = function(job, result)
            local aborted = common.consume_aborted(job)
            local items = {}
            ---@type bilayer.TokenUsage?
            local usage = nil
            local output_chars = 0

            if not stream and request.all_candidates then
                local texts
                texts, usage = utils.decode_all_choices(result, data_file, options.name, M.openai_get_text_fn_no_stream)
                for _, text in ipairs(texts or {}) do
                    output_chars = output_chars + #text
                    vim.list_extend(items, common.parse_completion_items(text, options.name))
                end
            else
                local items_raw

                if stream then
                    items_raw, usage = utils.stream_decode(result, data_file, options.name, M.openai_get_text_fn_stream)
                else
                    items_raw, usage =
                        utils.no_stream_decode(result, data_file, options.name, M.openai_get_text_fn_no_stream)
                end

                if items_raw then
                    output_chars = #items_raw
                    items = common.parse_completion_items(items_raw, options.name)
                end
            end

            local err_kind = nil
            if not aborted and result.code ~= 0 then
                err_kind = result.code == 28 and 'timeout' or 'http'
            end

            utils.run_event('BilayerRequestFinished', {
                provider = provider_name,
                model = options.model,
                name = options.name,
                n_requests = 1,
                request_idx = 1,
                timestamp = timestamp,
                latency_ms = math.max(0, vim.uv.now() - started_at),
                usage = usage,
                prompt_chars = prompt_chars,
                output_chars = output_chars,
                aborted = aborted,
                error = err_kind,
            })

            if #items == 0 then
                callback()
                return
            end

            items = common.filter_context_sequences_in_items(items, context)

            items = utils.trim_completion_items(items)

            callback(items)
        end,
        on_spawn_error = function()
            vim.uv.fs_unlink(data_file)
            utils.run_event('BilayerRequestFinished', {
                provider = provider_name,
                model = options.model,
                name = options.name,
                n_requests = 1,
                request_idx = 1,
                timestamp = timestamp,
                error = 'spawn',
            })
            callback()
        end,
    })

    if not new_job then
        return
    end

    utils.run_event('BilayerRequestStarted', {
        provider = provider_name,
        name = options.name,
        model = options.model,
        n_requests = 1,
        request_idx = 1,
        timestamp = timestamp,
    })
end

--- Prefix every line of the collected context with the buffer's comment leader.
---@param context string
---@return string
local function comment_context(context)
    local leader = vim.bo.commentstring:match '^(.-)%%s'
    leader = leader and leader:gsub('%s+$', '') or '//'
    if leader == '' then
        leader = '//'
    end

    local lines = {}
    for line in (context .. '\n'):gmatch '([^\n]*)\n' do
        lines[#lines + 1] = line == '' and leader or leader .. ' ' .. line
    end
    return table.concat(lines, '\n')
end

--- Place the rendered prompt and the collected context in the order each name asks for.
---@type table<string, fun(prompt: string, context: string): string>
local fim_placements = {
    top = function(prompt, context)
        return context .. '\n\n' .. prompt
    end,
    top_comment = function(prompt, context)
        return comment_context(context) .. '\n\n' .. prompt
    end,
    before_cursor = function(prompt, context)
        return prompt .. '\n\n' .. context
    end,
    before_cursor_comment = function(prompt, context)
        return prompt .. '\n\n' .. comment_context(context)
    end,
}

--- Build a fill-in-the-middle request, including provider transforms.
---@param options table
---@param context table
---@return bilayer.OpenAIRequest
---@return boolean? stream Response decoding mode before body overrides and transforms.
function M.build_fim_request(options, context)
    -- Fields that apply to this request only, such as asking for several
    -- answers at once.
    local request = context.request or {}
    local stream = request.stream
    if stream == nil then
        stream = options.stream
    end

    local data = {}

    data.model = options.model
    data.stream = stream
    local context_before_cursor = context.lines_before
    local context_after_cursor = context.lines_after
    local opts = context.opts

    data = vim.tbl_deep_extend('force', data, options.optional or {})
    data = vim.tbl_deep_extend('force', data, request.body or {})

    data.prompt = options.template.prompt(context_before_cursor, context_after_cursor, opts)
    ---@type string?
    local lsp_context = opts and opts.lsp_context
    if lsp_context and lsp_context ~= '' then
        ---@type string
        local placement = (opts and opts.lsp_placement) or 'top'
        local place = fim_placements[placement] or fim_placements.top
        data.prompt = place(data.prompt, lsp_context)
    end
    ---@type string?
    local repo_context = opts and opts.repo_context
    if repo_context and repo_context ~= '' then
        data.prompt = repo_context .. '\n\n' .. data.prompt
    end
    data.suffix = options.template.suffix and options.template.suffix(context_before_cursor, context_after_cursor, opts)
        or nil

    local end_point = options.end_point
    local headers = {
        ['Content-Type'] = 'application/json',
        ['Accept'] = 'application/json',
        ['Authorization'] = 'Bearer ' .. utils.get_api_key(options.api_key),
    }

    return common.apply_transforms(options.transform, end_point, headers, data), stream
end

---@param callback fun(items: string[]?, opts: { partial: boolean }?)
function M.complete_openai_fim_base(options, get_text_fn, context, callback)
    local config = require('bilayer').config

    common.terminate_all_jobs()

    local transformed_data, stream = M.build_fim_request(options, context)
    local request = context.request or {}
    local data_file = utils.make_tmp_file(transformed_data.body)

    if data_file == nil then
        callback {}
        return
    end

    local args = utils.make_curl_args(transformed_data.end_point, transformed_data.headers, data_file)

    local items = {}
    local n_completions = config.n_completions

    local provider_name = 'openai_fim_compatible'
    local timestamp = os.time()
    local started_at = vim.uv.now()
    local prompt_chars = #(transformed_data.body.prompt or '') + #(transformed_data.body.suffix or '')

    utils.run_event('BilayerRequestStartedPre', {
        provider = provider_name,
        name = options.name,
        model = options.model,
        n_requests = n_completions,
        timestamp = timestamp,
    })

    for idx = 1, n_completions do
        ---@type bilayer.SseReader?
        local reader = nil
        if stream and n_completions == 1 then
            reader = utils.new_sse_reader(get_text_fn)
        end

        local r = reader
        ---@type integer?
        local shown_at = nil
        ---@type integer?
        local ttft_ms = nil

        -- Show the text that has arrived so far.
        local function show_partial()
            if not r then
                return
            end

            local text = r.text()
            if not text:find '%S' then
                return
            end

            callback({ text }, { partial = true })
        end

        ---@type fun(chunk: string)?
        local on_stdout = nil
        if r then
            on_stdout = function(chunk)
                r.push(chunk)

                if not ttft_ms and r.text() ~= '' then
                    ttft_ms = math.max(0, vim.uv.now() - started_at)
                    vim.schedule(function()
                        utils.run_event('BilayerRequestFirstToken', {
                            provider = provider_name,
                            name = options.name,
                            model = options.model,
                            n_requests = n_completions,
                            request_idx = idx,
                            timestamp = timestamp,
                            ttft_ms = ttft_ms,
                        })
                    end)
                end

                local now = vim.uv.now()
                if shown_at and now - shown_at < 70 then
                    return
                end
                shown_at = now

                vim.schedule(show_partial)
            end
        end

        local new_job = common.start_job(config.curl_cmd, args, {
            on_stdout = on_stdout,
            on_exit = function(job, out)
                local aborted = common.consume_aborted(job)
                local result
                ---@type bilayer.TokenUsage?
                local usage = nil
                local output_chars = 0

                if reader then
                    -- A job with a chunk handler does not collect its output,
                    -- so the text comes from the reader instead.
                    vim.uv.fs_unlink(data_file)

                    if not aborted and out.code ~= 0 and out.code ~= 28 then
                        utils.notify(
                            string.format('Request failed with exit code %d', out.code),
                            'error',
                            vim.log.levels.ERROR
                        )
                    end

                    local text = reader.text()
                    usage = reader.usage()
                    if text ~= '' then
                        result = text
                        output_chars = #text
                    end
                elseif stream then
                    result, usage = utils.stream_decode(out, data_file, options.name, get_text_fn)
                    output_chars = result and #result or 0
                elseif request.all_candidates then
                    -- Every candidate of the reply is wanted, not only the
                    -- first one.
                    local texts
                    texts, usage = utils.decode_all_choices(out, data_file, options.name, get_text_fn)
                    for _, text in ipairs(texts or {}) do
                        output_chars = output_chars + #text
                    end
                    vim.list_extend(items, texts or {})
                else
                    result, usage = utils.no_stream_decode(out, data_file, options.name, get_text_fn)
                    output_chars = result and #result or 0
                end

                local err_kind = nil
                if not aborted and out.code ~= 0 then
                    err_kind = out.code == 28 and 'timeout' or 'http'
                end

                utils.run_event('BilayerRequestFinished', {
                    provider = provider_name,
                    name = options.name,
                    model = options.model,
                    n_requests = n_completions,
                    request_idx = idx,
                    timestamp = timestamp,
                    latency_ms = math.max(0, vim.uv.now() - started_at),
                    ttft_ms = ttft_ms,
                    usage = usage,
                    prompt_chars = prompt_chars,
                    output_chars = output_chars,
                    aborted = aborted,
                    error = err_kind,
                })

                if result then
                    table.insert(items, result)
                end

                callback(prepare_fim_items(items, context))
            end,
            on_spawn_error = function()
                vim.uv.fs_unlink(data_file)
                utils.run_event('BilayerRequestFinished', {
                    provider = provider_name,
                    name = options.name,
                    model = options.model,
                    n_requests = n_completions,
                    request_idx = idx,
                    timestamp = timestamp,
                    error = 'spawn',
                })
                callback(prepare_fim_items(items, context))
            end,
        })

        if new_job then
            utils.run_event('BilayerRequestStarted', {
                provider = provider_name,
                name = options.name,
                model = options.model,
                n_requests = n_completions,
                request_idx = idx,
                timestamp = timestamp,
            })
        end
    end
end

return M
