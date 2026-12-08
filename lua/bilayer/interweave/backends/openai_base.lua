local common = require 'bilayer.interweave.backends.common'
local utils = require 'bilayer.interweave.utils'

local M = {}

function M.openai_get_text_fn_stream(json)
    return json.choices[1].delta.content
end

function M.complete_openai_base(options, context, callback)
    local root_config = require('bilayer').config
    local interweave_config = root_config.interweave

    common.terminate_all_jobs()

    local system = utils.make_system_prompt(options.system)
    local prompt = utils.make_interweave_llm_shot(context, options.chat_input)
    local messages = vim.deepcopy(utils.get_or_eval_value(options.few_shots) or {})

    table.insert(messages, 1, { role = 'system', content = system })
    table.insert(messages, { role = 'user', content = prompt })

    local data = {
        model = options.model,
        messages = messages,
        stream = true,
    }

    data = vim.tbl_deep_extend('force', data, options.optional or {})

    local headers = {
        ['Content-Type'] = 'application/json',
        ['Authorization'] = 'Bearer ' .. utils.get_api_key(options.api_key),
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
        provider = options.provider,
        name = options.name,
        model = options.model,
        n_requests = 1,
        timestamp = timestamp,
    })

    local job = common.start_job(root_config.curl_cmd, args, {
        on_exit = function(_, result)
            utils.run_event('BilayerInterweaveRequestFinished', {
                provider = options.provider,
                name = options.name,
                model = options.model,
                n_requests = 1,
                request_idx = 1,
                timestamp = timestamp,
            })

            local text = utils.stream_decode(result, data_file, options.name, M.openai_get_text_fn_stream)
            callback(text)
        end,
        on_spawn_error = function()
            vim.uv.fs_unlink(data_file)
            utils.run_event('BilayerInterweaveRequestFinished', {
                provider = options.provider,
                name = options.name,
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
        provider = options.provider,
        name = options.name,
        model = options.model,
        n_requests = 1,
        request_idx = 1,
        timestamp = timestamp,
    })
end

return M
