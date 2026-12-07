---Local CLI agent backend for `bilayer.duet` (e.g. `gemini`, `opencode`, `codex`).
local cli_runner = require 'bilayer.cli_runner'
local utils = require 'bilayer.duet.utils'

local M = {}

---@param context bilayer.DuetContext
---@param callback fun(text: string?)
function M.complete(context, callback)
    local root_config = require('bilayer').config
    local duet_config = root_config.duet
    local options = vim.deepcopy((duet_config.provider_options and duet_config.provider_options.cli) or {})

    local system = utils.make_system_prompt(options.system)
    local shot = utils.make_duet_llm_shot(context, options.chat_input)
    local prompt = system .. '\n\n' .. shot

    utils.run_event('BilayerDuetRequestStartedPre', {
        provider = 'cli',
        name = options.preset or 'cli',
        model = options.model or options.preset or 'cli',
        n_requests = 1,
        timestamp = os.time(),
    })

    cli_runner.run(prompt, options, function(stdout, err)
        if err or not stdout or stdout == '' then
            if err then
                utils.notify('Bilayer duet CLI failed: ' .. err, 'warn', vim.log.levels.WARN)
            end
            callback(nil)
            return
        end
        callback(cli_runner.strip_code_fence(stdout))
    end)
end

return M
