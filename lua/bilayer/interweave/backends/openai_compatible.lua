local base = require 'bilayer.interweave.backends.openai_base'
local utils = require 'bilayer.interweave.utils'
local routes = require 'bilayer.ai_routes'

local M = {}

local notified_on_endpoint = false

function M.complete(context, callback)
    local options = routes.options_for(
        context.request and context.request.route,
        require('bilayer').config.interweave.provider_options.openai_compatible
    )
    local api_key = utils.get_api_key(options.api_key)

    if not api_key then
        utils.notify(
            'Bilayer interweave OpenAI-compatible API key is not set, or the configured environment variable is missing.',
            'error',
            vim.log.levels.ERROR
        )
        callback(nil)
        return
    end

    if not notified_on_endpoint and not options.end_point:find 'chat' then
        utils.notify('Bilayer interweave expects an OpenAI-compatible chat endpoint.', 'warn', vim.log.levels.WARN)
        notified_on_endpoint = true
    end

    options.provider = 'openai_compatible'
    options.name = options.name or 'OpenAI Compatible'

    base.complete_openai_base(options, context, callback)
end

return M
