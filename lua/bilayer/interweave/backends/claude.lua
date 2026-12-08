local common = require 'bilayer.interweave.backends.common'
local utils = require 'bilayer.interweave.utils'

local M = {}

local function get_text_fn_stream(json)
    return json.delta.text
end

function M.complete(context, callback)
    local root_config = require('bilayer').config
    local interweave_config = root_config.interweave
    local options = vim.deepcopy(interweave_config.provider_options.claude)
    local api_key = utils.get_api_key(options.api_key)

    if not api_key then
        utils.notify('Bilayer interweave Anthropic API key is not set.', 'error', vim.log.levels.ERROR)
        callback(nil)
        return
    end

    common.terminate_all_jobs()

    local prompt = utils.make_interweave_llm_shot(context, options.chat_input)
    local messages = vim.deepcopy(utils.get_or_eval_value(options.few_shots) or {})
    table.insert(messages, { role = 'user', content = prompt })

    local data = {
        model = options.model,
        max_tokens = options.max_tokens,
        system = utils.make_system_prompt(options.system),
        messages = messages,
        stream = true,
    }

    data = vim.tbl_deep_extend('force', data, options.optional or {})

    local headers = {
        ['Content-Type'] = 'application/json',
        ['x-api-key'] = api_key,
        ['anthropic-version'] = '2023-06-01',
    }

    local transformed_data = common.apply_transforms(options.transform, options.end_point, headers, data)
    local data_file = utils.make_tmp_file(transformed_data.body)

    if not data_file then
        callback(nil)
        return
    end

    local args = utils.make_curl_args(
        transformed_data.end_point,
        transformed_data.headers,
        data_file,
        interweave_config.request_timeout
    )

    local timestamp = os.time()
    utils.run_event('BilayerInterweaveRequestStartedPre', {
        provider = 'claude',
        name = 'Claude',
        model = options.model,
        n_requests = 1,
        timestamp = timestamp,
    })

    local job = common.start_job(root_config.curl_cmd, args, {
        on_exit = function(_, result)
            utils.run_event('BilayerInterweaveRequestFinished', {
                provider = 'claude',
                name = 'Claude',
                model = options.model,
                n_requests = 1,
                request_idx = 1,
                timestamp = timestamp,
            })

            local text = utils.stream_decode(result, data_file, 'Claude', get_text_fn_stream)
            callback(text)
        end,
        on_spawn_error = function()
            vim.uv.fs_unlink(data_file)
            utils.run_event('BilayerInterweaveRequestFinished', {
                provider = 'claude',
                name = 'Claude',
                model = options.model,
                n_requests = 1,
                request_idx = 1,
                timestamp = timestamp,
            })
            callback(nil)
        end,
    })

    if not job then
        return
    end

    utils.run_event('BilayerInterweaveRequestStarted', {
        provider = 'claude',
        name = 'Claude',
        model = options.model,
        n_requests = 1,
        request_idx = 1,
        timestamp = timestamp,
    })
end

return M
