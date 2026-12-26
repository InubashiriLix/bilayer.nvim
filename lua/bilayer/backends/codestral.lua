local utils = require 'bilayer.utils'
local base = require 'bilayer.backends.openai_base'
local routes = require 'bilayer.ai_routes'

local M = {}

M.returns_multiple = true

M.is_available = function()
    local config = require('bilayer').config
    return utils.get_api_key(config.provider_options.codestral.api_key) and true or false
end

if not M.is_available() then
    utils.notify('Codestral API key is not set', 'error', vim.log.levels.ERROR)
end

function M.get_text_fn_no_stream(json)
    return json.choices[1].message.content
end

function M.get_text_fn_stream(json)
    return json.choices[1].delta.content
end

M.complete = function(context, callback)
    local config = require('bilayer').config

    local options = routes.options_for(context.request and context.request.route, config.provider_options.codestral)

    options.name = 'Codestral'

    local get_text_fn = options.stream and M.get_text_fn_stream or M.get_text_fn_no_stream

    if options.get_text_fn.stream and options.stream then
        get_text_fn = options.get_text_fn.stream
    elseif options.get_text_fn.no_stream and not options.stream then
        get_text_fn = options.get_text_fn.no_stream
    end

    base.complete_openai_fim_base(options, get_text_fn, context, callback)
end

return M
