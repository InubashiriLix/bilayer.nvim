local utils = require 'bilayer.utils'
local common = require 'bilayer.backends.common'

local M = {}

---Whether one request can bring several answers.
M.returns_multiple = false

M.is_available = function()
    local config = require('bilayer').config
    return utils.get_api_key(config.provider_options.gemini.api_key) and true or false
end

if not M.is_available() then
    utils.notify('Gemini API key is not set', 'error', vim.log.levels.ERROR)
end

function M.get_text_fn(json)
    return json.candidates[1].content.parts[1].text
end

function M.transform_openai_chat_to_gemini_chat(chat)
    local new_chat = {}
    for _, message in ipairs(chat) do
        local gemini_message = {}
        if message.role == 'user' then
            gemini_message = {
                role = 'user',
                parts = {
                    { text = message.content },
                },
            }
        elseif message.role == 'assistant' then
            gemini_message = {
                role = 'model',
                parts = {
                    { text = message.content },
                },
            }
        end
        table.insert(new_chat, gemini_message)
    end
    return new_chat
end

local function make_request_data()
    local config = require('bilayer').config
    local options = vim.deepcopy(config.provider_options.gemini)

    local few_shots = utils.get_or_eval_value(options.few_shots)

    few_shots = M.transform_openai_chat_to_gemini_chat(few_shots)

    local system = utils.make_system_prompt(options.system, config.n_completions)

    local request_data = {
        system_instruction = {
            parts = {
                text = system,
            },
        },
        contents = few_shots,
    }

    request_data = vim.tbl_deep_extend('force', request_data, options.optional or {})

    return options, request_data
end

function M.complete(context, callback)
    local config = require('bilayer').config
    common.terminate_all_jobs()

    local options, data = make_request_data()

    local ctx = utils.make_chat_llm_shot(context, options.chat_input)
    ctx = common.create_chat_messages_from_list(ctx)
    ctx = M.transform_openai_chat_to_gemini_chat(ctx)

    vim.list_extend(data.contents, ctx)

    local end_point = string.format(
        '%s/%s:%s',
        options.end_point,
        options.model,
        options.stream and 'streamGenerateContent?alt=sse' or 'generateContent'
    )
    local headers = {
        ['Content-Type'] = 'application/json',
        ['x-goog-api-key'] = utils.get_api_key(options.api_key),
    }
    local transformed_data = common.apply_transforms(options.transform, end_point, headers, data)

    local data_file = utils.make_tmp_file(transformed_data.body)

    if data_file == nil then
        callback()
        return
    end

    local args = utils.make_curl_args(transformed_data.end_point, transformed_data.headers, data_file)

    local provider_name = 'Gemini'
    local timestamp = os.time()
    local started_at = vim.uv.now()
    local prompt_chars = 0
    for _, content in ipairs(transformed_data.body.contents or {}) do
        for _, part in ipairs(content.parts or {}) do
            if type(part.text) == 'string' then
                prompt_chars = prompt_chars + #part.text
            end
        end
    end

    utils.run_event('BilayerRequestStartedPre', {
        provider = provider_name,
        name = provider_name,
        model = options.model,
        n_requests = 1,
        timestamp = timestamp,
    })

    local new_job = common.start_job(config.curl_cmd, args, {
        on_exit = function(job, result)
            local aborted = common.consume_aborted(job)
            local items_raw, usage
            if options.stream then
                items_raw, usage = utils.stream_decode(result, data_file, provider_name, M.get_text_fn)
            else
                items_raw, usage = utils.no_stream_decode(result, data_file, provider_name, M.get_text_fn)
            end

            local err_kind = nil
            if not aborted and result.code ~= 0 then
                err_kind = result.code == 28 and 'timeout' or 'http'
            end

            utils.run_event('BilayerRequestFinished', {
                provider = provider_name,
                name = provider_name,
                model = options.model,
                n_requests = 1,
                request_idx = 1,
                timestamp = timestamp,
                latency_ms = math.max(0, vim.uv.now() - started_at),
                usage = usage,
                prompt_chars = prompt_chars,
                output_chars = items_raw and #items_raw or 0,
                aborted = aborted,
                error = err_kind,
            })

            if not items_raw then
                callback()
                return
            end

            local items = common.parse_completion_items(items_raw, provider_name)

            items = common.filter_context_sequences_in_items(items, context)

            items = utils.trim_completion_items(items)

            callback(items)
        end,
        on_spawn_error = function()
            vim.uv.fs_unlink(data_file)
            utils.run_event('BilayerRequestFinished', {
                provider = provider_name,
                name = provider_name,
                model = options.model,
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
        name = provider_name,
        model = options.model,
        n_requests = 1,
        request_idx = 1,
        timestamp = timestamp,
    })
end

return M
