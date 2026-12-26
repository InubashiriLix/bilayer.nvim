local base = require 'bilayer.backends.openai_base'
local utils = require 'bilayer.utils'
local routes = require 'bilayer.ai_routes'

local M = {}

M.returns_multiple = true

M.is_available = function()
    local config = require('bilayer').config
    return utils.get_api_key(config.provider_options.openai.api_key) and true or false
end

if not M.is_available() then
    utils.notify('OpenAI API key is not set', 'error', vim.log.levels.ERROR)
end

M.complete = function(context, callback)
    local config = require('bilayer').config
    local options = routes.options_for(context.request and context.request.route, config.provider_options.openai)
    options.name = 'OpenAI'

    base.complete_openai_base(options, context, callback)
end

return M
