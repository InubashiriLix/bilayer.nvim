local utils = require 'bilayer.utils'
local common = require 'bilayer.backends.common'

local M = {}

---Whether one request can bring several answers.
M.returns_multiple = false

M.is_available = function()
    local config = require('bilayer').config
    return utils.get_api_key(config.provider_options.claude.api_key) and true or false
end

if not M.is_available() then
    utils.notify('Anthropic API key is not set', 'error', vim.log.levels.ERROR)
end

local function make_request_data()
    local config = require('bilayer').config
    local options = vim.deepcopy(config.provider_options.claude)
    local system = utils.make_system_prompt(options.system, config.n_completions)

    local request_data = {
        system = system,
        max_tokens = options.max_tokens,
        model = options.model,
        stream = options.stream,
    }

    request_data = vim.tbl_deep_extend('force', request_data, options.optional or {})

    return options, request_data
end

function M.get_text_fn_no_steam(json)
    return json.content[1].text
end

function M.get_text_fn_stream(json)
    return json.delta.text
end

M.complete = function(context, callback)
    local config = require('bilayer').config
    common.terminate_all_jobs()

    local options, data = make_request_data()
    local ctx = utils.make_chat_llm_shot(context, options.chat_input)
    ctx = common.create_chat_messages_from_list(ctx)

    local few_shots = vim.deepcopy(utils.get_or_eval_value(options.few_shots))

    vim.list_extend(few_shots, ctx)

    data.messages = few_shots

    local headers = {
        ['Content-Type'] = 'application/json',
        ['x-api-key'] = utils.get_api_key(options.api_key),
        ['anthropic-version'] = '2023-06-01',
    }
    local transformed_data = common.apply_transforms(options.transform, options.end_point, headers, data)

    local data_file = utils.make_tmp_file(transformed_data.body)

    if data_file == nil then
        callback()
        return
    end

    local args = utils.make_curl_args(transformed_data.end_point, transformed_data.headers, data_file)

    local provider_name = 'Claude'
    local timestamp = os.time()
    local started_at = vim.uv.now()
    local prompt_chars = #(transformed_data.body.system or '')
    for _, msg in ipairs(transformed_data.body.messages or {}) do
        if type(msg.content) == 'string' then
            prompt_chars = prompt_chars + #msg.content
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
                items_raw, usage = utils.stream_decode(result, data_file, provider_name, M.get_text_fn_stream)
            else
                items_raw, usage = utils.no_stream_decode(result, data_file, provider_name, M.get_text_fn_no_steam)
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
        name = options.name,
        model = options.model,
        n_requests = 1,
        request_idx = 1,
        timestamp = timestamp,
    })
end

return M
