local base = require 'bilayer.interweave.backends.openai_base'
local utils = require 'bilayer.interweave.utils'
local routes = require 'bilayer.ai_routes'

local M = {}

function M.complete(context, callback)
    local options = routes.options_for(
        context.request and context.request.route,
        require('bilayer').config.interweave.provider_options.openai
    )
    local api_key = utils.get_api_key(options.api_key)

    if not api_key then
        utils.notify('Bilayer interweave OpenAI API key is not set.', 'error', vim.log.levels.ERROR)
        callback(nil)
        return
    end

    options.provider = 'openai'
    options.name = 'OpenAI'

    base.complete_openai_base(options, context, callback)
end

return M
