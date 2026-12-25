local M = {}

function M.setup(config)
    local default_config = require 'bilayer.config'

    M.presets = config.presets or {}
    M.presets.original = config

    if config.enabled then
        vim.deprecate('bilayer.config.enabled', 'bilayer.config.enable_predicates', 'next release', 'bilayer', false)
        config.enable_predicates = config.enable_predicates or config.enabled
    end

    config.presets = nil

    -- Migrate deprecated flat LSP keys into nested lsp.completion.*
    if config.lsp then
        local flat_to_nested = {
            enabled_auto_trigger_ft = 'enabled_auto_trigger_ft',
            disabled_auto_trigger_ft = 'disabled_auto_trigger_ft',
            warn_on_blink_or_cmp = 'warn_on_blink_or_cmp',
            adjust_indentation = 'adjust_indentation',
        }
        for flat_key, nested_key in pairs(flat_to_nested) do
            if config.lsp[flat_key] ~= nil then
                config.lsp[flat_key] = nil
                vim.deprecate(
                    'bilayer.config.lsp.' .. flat_key,
                    'bilayer.config.lsp.completion.' .. nested_key,
                    'next release',
                    'bilayer',
                    false
                )
            end
        end
    end

    M.config = vim.tbl_deep_extend('force', default_config, config or {})

    local has_cmp = pcall(require, 'cmp')

    if has_cmp then
        require('cmp').register_source('bilayer', require('bilayer.cmp'):new())
    end

    require('bilayer.interweave').setup()
    require('bilayer.next_edit').setup()
    require('bilayer.virtualtext').setup()
    require('bilayer.lsp').setup()
    require('bilayer.document_explainer').setup()
    if M.config.context_providers and M.config.context_providers.repo and M.config.context_providers.repo.enable then
        local group = vim.api.nvim_create_augroup('BilayerRepoWarm', { clear = true })
        vim.api.nvim_create_autocmd('BufEnter', {
            group = group,
            callback = function(args)
                vim.defer_fn(function()
                    if vim.api.nvim_buf_is_valid(args.buf) then
                        require('bilayer.context.repo').warm(args.buf)
                    end
                end, 150)
            end,
        })
    end
    require 'bilayer.deprecate'
end

function M.make_cmp_map()
    local cmp = require 'cmp'
    return cmp.mapping(cmp.mapping.complete {
        config = {
            ---@diagnostic disable-next-line: redundant-parameter
            sources = cmp.config.sources {
                { name = 'bilayer' },
            },
        },
    })
end

function M.make_blink_map()
    return {
        function(cmp)
            cmp.show { providers = { 'bilayer' } }
        end,
    }
end

local function complete_change_model_options()
    local modelcard = require 'bilayer.modelcard'
    local choices = {}

    -- Build the list of available models
    for provider, models in pairs(modelcard.models) do
        if provider == 'openai_compatible' or provider == 'openai_fim_compatible' then
            -- Handle subproviders for compatible APIs
            local subprovider = M.config.provider_options[provider]
                and string.lower(M.config.provider_options[provider].name)
            if subprovider and models[subprovider] then
                for _, model in ipairs(models[subprovider]) do
                    table.insert(choices, provider .. ':' .. model)
                end
            end
        elseif type(models) == 'table' then
            -- Handle regular providers
            for _, model in ipairs(models) do
                table.insert(choices, provider .. ':' .. model)
            end
        end
    end

    return choices
end

function M.change_model(provider_model)
    if not M.config then
        vim.notify 'Bilayer config is not set up yet, please call the setup function firstly.'
        return
    end

    -- If no provider_model is provided, use vim.ui.select to choose one
    if not provider_model then
        local choices = complete_change_model_options()

        vim.ui.select(choices, {
            prompt = 'Select a model:',
            format_item = function(item)
                return item
            end,
        }, function(choice)
            if choice then
                M.change_model(choice)
            end
        end)
        return
    end

    local provider, model = provider_model:match '([^:]+):(.+)'
    if not provider or not model then
        vim.notify('Invalid format. Use format provider:model (e.g., openai:gpt-4o)', vim.log.levels.ERROR)
        return
    end

    if not M.config.provider_options[provider] then
        vim.notify(
            'The provider is not supported, please refer to bilayer.nvim document for more information.',
            vim.log.levels.ERROR
        )
        return
    end

    M.config.provider = provider
    M.config.provider_options[provider].model = model
    vim.notify(string.format('Bilayer model changed to: %s (%s)', model, provider), vim.log.levels.INFO)
end

function M.change_provider(provider)
    if not M.config then
        vim.notify 'Bilayer config is not set up yet, please call the setup function firstly.'
        return
    end

    if not M.config.provider_options[provider] then
        vim.notify(
            'The provider is not supported, please refer to bilayer.nvim document for more information.',
            vim.log.levels.ERROR
        )
        return
    end

    M.config.provider = provider
    vim.notify('Bilayer Provider changed to: ' .. provider, vim.log.levels.INFO)
end

function M.change_preset(preset)
    if not M.config then
        vim.notify 'Bilayer config is not set up yet, please call the setup function firstly.'
        return
    end

    if not M.presets[preset] then
        vim.notify('The preset is not supported.', vim.log.levels.ERROR)
        return
    end

    local preset_config = M.presets[preset]

    -- deep extend the config with preset_config
    M.config = vim.tbl_deep_extend('force', M.config, preset_config)
    vim.notify('Bilayer Preset changed to: ' .. preset, vim.log.levels.INFO)
end

local function bilayer_complete(arglead, cmdline, _)
    if not M.config then
        vim.notify 'Bilayer config is not set up yet, please call the setup function firstly.'
        return
    end

    local completions = {
        cmp = { enable = true, disable = true, toggle = true },
        blink = { enable = true, disable = true, toggle = true },
        interweave = {
            predict = true,
            apply = true,
            dismiss = true,
            repair = true,
            enable = true,
            disable = true,
            toggle = true,
        },
        next_edit = {
            predict = true,
            apply = true,
            apply_all = true,
            jump = true,
            accept_or_jump = true,
            next_hunk = true,
            prev_hunk = true,
            dismiss = true,
            dismiss_all = true,
            enable = true,
            disable = true,
        },
        virtualtext = { enable = true, disable = true, toggle = true },
        stats = { show = true, reset = true },
        status = true,
        lsp = {
            attach = true,
            detach = true,
            completion = { enable_auto_trigger = true, disable_auto_trigger = true },
            inline_completion = { enable_auto_trigger = true, disable_auto_trigger = true },
        },
        document_explainer = { open = true },
        change_model = complete_change_model_options,
        change_provider = function()
            local providers = {}
            for k, _ in pairs(M.config.provider_options) do
                table.insert(providers, k)
            end
            return providers
        end,
        change_preset = function()
            local presets = {}
            for k, _ in pairs(M.presets) do
                table.insert(presets, k)
            end
            return presets
        end,
    }

    cmdline = cmdline or ''
    local parts = vim.split(vim.trim(cmdline), '%s+')

    ---@type table|function
    local node = completions

    -- The current part may be partial, so keep `node` at the parent level
    -- and filter by prefix.
    local n_fully_typed_parts = #parts
    if arglead ~= '' and #parts > 0 then
        n_fully_typed_parts = n_fully_typed_parts - 1
    end

    for i = 2, n_fully_typed_parts do
        local part = parts[i]
        if type(node) ~= 'table' or node[part] == nil then
            return {}
        end
        node = node[part]
    end

    if type(node) == 'function' then
        return vim.tbl_filter(function(item)
            return vim.startswith(item, arglead)
        end, node())
    elseif type(node) == 'table' then
        return vim.tbl_filter(function(item)
            return vim.startswith(item, arglead)
        end, vim.tbl_keys(node))
    end

    return {}
end

vim.api.nvim_create_user_command('Bilayer', function(args)
    if not M.config then
        vim.notify 'Bilayer config is not set up yet, please call the setup function firstly.'
        return
    end

    local fargs = args.fargs

    local actions = {}

    for _, complete_frontend in ipairs { 'blink', 'cmp' } do
        actions[complete_frontend] = {
            enable = function()
                M.config[complete_frontend].enable_auto_complete = true
                vim.notify('Bilayer ' .. complete_frontend .. ' enabled', vim.log.levels.INFO)
            end,
            disable = function()
                M.config[complete_frontend].enable_auto_complete = false
                vim.notify('Bilayer ' .. complete_frontend .. ' disabled', vim.log.levels.INFO)
            end,
            toggle = function()
                M.config[complete_frontend].enable_auto_complete = not M.config[complete_frontend].enable_auto_complete
                vim.notify('Bilayer ' .. complete_frontend .. ' toggled', vim.log.levels.INFO)
            end,
        }
    end

    actions.virtualtext = {
        enable = require('bilayer.virtualtext').action.enable_auto_trigger,
        disable = require('bilayer.virtualtext').action.disable_auto_trigger,
        toggle = require('bilayer.virtualtext').action.toggle_auto_trigger,
    }

    actions.lsp = require('bilayer.lsp').actions
    local document_explainer = require('bilayer.document_explainer')
    actions.document_explainer = {
        open = function()
            document_explainer.open_or_toggle()
        end,
    }
    actions.next_edit = require('bilayer.next_edit').action

    local interweave_action = require('bilayer.interweave').action
    actions.interweave = {
        predict = interweave_action.predict,
        apply = interweave_action.apply,
        dismiss = interweave_action.dismiss,
        repair = interweave_action.repair,
        enable = interweave_action.enable_auto_trigger,
        disable = interweave_action.disable_auto_trigger,
        toggle = interweave_action.toggle_auto_trigger,
    }

    actions.change_provider = setmetatable({}, {
        __index = function(_, key)
            return function()
                M.change_provider(key)
            end
        end,
    })

    local command = fargs[1]

    if command == 'change_model' then
        M.change_model(fargs[2])
    elseif command == 'change_preset' then
        M.change_preset(fargs[2])
    elseif command == 'status' then
        local core_ok, core = pcall(require, 'bilayer.core_client')
        local engine = (core_ok and core.is_running()) and 'Rust Core (running)' or 'Lua (Rust Core idle)'
        local fim = require('bilayer.stats').snapshot()
        local ne = require 'bilayer.next_edit'
        local ne_state = ne.lualine_state()
        local m = ne.metrics()
        local interweave = require 'bilayer.interweave'
        local repair_str = interweave.is_repairing() and 'repairing'
            or (interweave.is_repair_visible() and 'preview ready' or 'idle')
        local lines = {
            ('Bilayer Status [%s]'):format(engine),
            ('  FIM: %s | req=%d err=%d acc=%d%%'):format(
                fim.status or 'idle',
                fim.n_requests or 0,
                fim.n_errors or 0,
                math.floor((fim.accept_rate or 0) * 100 + 0.5)
            ),
            ('  Next Edit: %s (%s) | req=%d shown=%d acc=%s surv=%s stale=%s avg=%s'):format(
                ne_state.state,
                m.reason or '-',
                m.requests or 0,
                m.shown or 0,
                m.accept_rate and string.format('%d%%', math.floor(m.accept_rate * 100 + 0.5)) or '-',
                m.survival_rate and string.format('%d%%', math.floor(m.survival_rate * 100 + 0.5)) or '-',
                m.stale_rate and string.format('%d%%', math.floor(m.stale_rate * 100 + 0.5)) or '-',
                m.avg_latency_ms and string.format('%dms', math.floor(m.avg_latency_ms + 0.5)) or '-'
            ),
            ('  Next Edit Guards: abstained=%d revert_rejected=%d undone=%d'):format(
                m.abstained or 0,
                m.revert_rejected or 0,
                m.undone or 0
            ),
            ('  Repair: %s'):format(repair_str),
        }
        vim.notify(table.concat(lines, '\n'), vim.log.levels.INFO)
    elseif command == 'stats' then
        local stats = require 'bilayer.stats'
        if fargs[2] == 'reset' then
            stats.reset()
            vim.notify('Bilayer stats reset', vim.log.levels.INFO)
            return
        end
        local snap = stats.snapshot()
        local lines = {
            string.format('Bilayer Stats (%s:%s)', snap.name or snap.provider or M.config.provider, snap.model or '?'),
            string.format(
                '  Requests: %d (errors: %d)  |  Accepted: %d/%d (%.0f%%)',
                snap.requests,
                snap.errors,
                snap.accepted,
                snap.shown,
                snap.accept_rate * 100
            ),
            string.format(
                '  Latency: last %s  |  TTFT %s  |  EMA %s',
                snap.last_latency_ms and stats.format_latency(snap.last_latency_ms) or '-',
                snap.last_ttft_ms and stats.format_latency(snap.last_ttft_ms) or '-',
                snap.ema_latency_ms and stats.format_latency(snap.ema_latency_ms) or '-'
            ),
            string.format(
                '  Tokens: %s in (%s cached, %.0f%%) + %s out  |  Cost: %s',
                stats.format_tokens(snap.prompt_tokens),
                stats.format_tokens(snap.cache_hit_tokens),
                snap.cache_hit_ratio * 100,
                stats.format_tokens(snap.completion_tokens),
                stats.format_cost(snap.total_cost, {
                    currency = snap.currency,
                    estimated = snap.usage_estimated,
                    already_converted = true,
                })
                    .. ' ('
                    .. (snap.currency or 'USD')
                    .. ')'
            ),
        }
        vim.notify(table.concat(lines, '\n'), vim.log.levels.INFO)
    else
        local action_group = actions[command]
        if not action_group then
            vim.notify('Invalid Bilayer command: ' .. tostring(command), vim.log.levels.ERROR)
            return
        end

        -- For commands like `lsp`, the action_group may contain nested
        -- sub-groups (e.g. `lsp completion enable_auto_trigger`).
        -- Walk one level deeper when fargs[2] resolves to a table.
        local action_name = fargs[2]
        if type(action_group[action_name]) == 'table' then
            action_group = action_group[action_name]
            action_name = fargs[3]
        end

        local action_fn = action_group[action_name]
        if not action_fn then
            vim.notify('Bilayer ' .. command .. ' requires a valid action', vim.log.levels.ERROR)
            return
        end

        action_fn()
    end
end, {
    nargs = '+',
    complete = bilayer_complete,
})

return M
