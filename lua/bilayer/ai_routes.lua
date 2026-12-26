local M = {}

local VALID_EFFORTS = {
    low = true,
    medium = true,
    high = true,
}

local function copy(value)
    return vim.deepcopy(value)
end

local function profile_capabilities(profile)
    return type(profile.capabilities) == 'table' and profile.capabilities or {}
end

local function legacy_route(config, workload, provider_override)
    local provider
    local options
    local nested
    if workload == 'interweave' then
        nested = config.interweave or {}
        provider = provider_override or nested.provider
        options = nested.provider_options and nested.provider_options[provider] or nil
    elseif workload == 'next_edit' then
        nested = config.next_edit or {}
        provider = provider_override or 'next_edit'
        options = nested.provider
    else
        provider = provider_override or config.provider
        options = config.provider_options and config.provider_options[provider] or nil
    end
    if type(provider) ~= 'string' or provider == '' or type(options) ~= 'table' then
        return nil
    end
    return {
        workload = workload,
        provider = provider,
        transport = 'legacy',
        model = options.model or options.name or provider,
        effort = nil,
        capabilities = { chat = true, fim = true },
        timeout = config.request_timeout and config.request_timeout * 1000 or nil,
        profile = vim.deepcopy(options),
        legacy = true,
        backend = workload == 'next_edit' and 'next_edit' or provider,
    }
end

local function supports_effort(profile, effort)
    if effort == nil then
        return true
    end
    local declared = profile_capabilities(profile).effort
    if type(declared) ~= 'table' then
        return false
    end
    return vim.tbl_contains(declared, effort)
end

local function resolve_entry(config, workload, entry)
    local override
    if type(entry) == 'string' then
        override = { provider = entry }
    elseif type(entry) == 'table' then
        override = entry
    else
        return nil, 'invalid_route_entry'
    end

    local inherited_from = override.inherit
    local provider = override.provider
    if provider == nil and override.inherit then
        local inherited = (config.ai_routes.workloads or {})[override.inherit]
        if type(inherited) == 'table' then
            local merged = copy(inherited)
            for key, value in pairs(override) do
                if key ~= 'inherit' then
                    merged[key] = value
                end
            end
            override = merged
            provider = override.provider
        end
    end
    if type(provider) ~= 'string' or provider == '' then
        return nil, 'missing_provider'
    end
    local profile = (config.ai_routes.profiles or {})[provider]
    if type(profile) ~= 'table' then
        local legacy = legacy_route(config, workload, provider)
        if legacy then
            if override.model ~= nil then
                legacy.model = override.model
            end
            if override.effort ~= nil then
                legacy.effort = override.effort
            end
            legacy.inherited_from = inherited_from
            return legacy
        end
        return nil, 'unknown_provider:' .. provider
    end

    local model = override.model
    if model == nil then
        model = profile.model
    end
    if type(model) ~= 'string' or model == '' then
        return nil, 'missing_model:' .. provider
    end

    local effort = override.effort
    if effort ~= nil and not VALID_EFFORTS[effort] then
        return nil, 'invalid_effort:' .. tostring(effort)
    end
    if not supports_effort(profile, effort) then
        return nil, 'unsupported_effort:' .. provider .. ':' .. model
    end

    local route = {
        workload = workload,
        provider = provider,
        transport = profile.transport,
        model = model,
        effort = effort,
        capabilities = copy(profile_capabilities(profile)),
        timeout = profile.timeout_ms or (config.request_timeout or 20) * 1000,
        profile = copy(profile),
        inherited_from = inherited_from,
    }
    return route
end

---@param route table
---@param requirements table?
---@return boolean ok
---@return string? error
function M.preflight(route, requirements)
    requirements = requirements or {}
    local capabilities = route and route.capabilities or {}
    if requirements.chat and capabilities.chat == false then
        return false, 'route_does_not_support_chat:' .. tostring(route.provider) .. ':' .. tostring(route.model)
    end
    if requirements.fim and capabilities.fim ~= true then
        return false, 'route_does_not_support_fim:' .. tostring(route.provider) .. ':' .. tostring(route.model)
    end
    if requirements.streaming and route.profile and route.profile.stream == false then
        return false, 'route_does_not_support_streaming:' .. tostring(route.provider) .. ':' .. tostring(route.model)
    end
    if requirements.transport and route.transport ~= requirements.transport then
        return false, 'unsupported_transport:' .. tostring(route.transport)
    end
    return true
end

---@param config table
---@param workload string
---@return table? route
---@return string? error
function M.resolve(config, workload)
    if type(config) ~= 'table' or type(config.ai_routes) ~= 'table' then
        return nil, 'ai_routes_not_configured'
    end
    local routes = config.ai_routes.workloads or {}
    local requested = routes[workload]
    if requested == nil then
        local fallback = legacy_route(config, workload)
        if fallback then
            return fallback
        end
        return nil, 'workload_not_configured:' .. workload
    end
    return resolve_entry(config, workload, requested)
end

---@param config table
---@param workload string
---@return table? route
---@return string? error
function M.resolve_workload(config, workload)
    return M.resolve(config, workload)
end

---@param config table
---@param workload string
---@param namespace? string
---@return string? backend
---@return table? route
---@return string? error
function M.backend_for(config, workload, namespace)
    local route, err = M.resolve(config, workload)
    if not route then
        return nil, nil, err
    end
    if route.legacy then
        return route.provider, route
    end
    if namespace == 'interweave' and route.transport == 'openai_compatible' then
        return 'openai_compatible', route
    end
    if namespace == 'interweave' and route.transport == 'codex_cli' then
        return 'cli', route
    end
    if namespace == 'completion' and route.transport == 'openai_fim_compatible' then
        return 'openai_fim_compatible', route
    end
    if namespace == 'completion' and route.transport == 'openai_compatible' then
        return 'openai_compatible', route
    end
    return nil, route, 'no_backend_adapter:' .. tostring(route.transport)
end

---@param route table
---@param base_options table
---@return table options
function M.options_for(route, base_options)
    local options = copy(base_options or {})
    if not route or route.legacy then
        if route and route.model then
            options.model = route.model
        end
        return options
    end

    local profile = route.profile or {}
    for key, value in pairs(profile) do
        options[key] = copy(value)
    end
    if profile.endpoint and not profile.end_point then
        options.end_point = profile.endpoint
    end
    options.model = route.model
    options.name = profile.name or route.provider
    if profile.optional then
        options.optional = vim.tbl_deep_extend('force', copy(base_options.optional or {}), copy(profile.optional))
    end
    if route.effort then
        options.optional = options.optional or {}
        options.optional[profile.effort_field or 'reasoning_effort'] = route.effort
    end
    return options
end

---@param config table
---@param workload string
---@return string label
function M.display_name(config, workload)
    local route = M.resolve(config, workload)
    if not route then
        return tostring(config.provider or workload)
    end
    if route.profile and route.profile.name then
        return route.profile.name
    end
    return tostring(route.provider or workload)
end

---@param config table
---@param workload string
---@param context table
---@param callback fun(data: string[]?)
---@return boolean ok
function M.complete(config, workload, context, callback)
    local backend, route, err = M.backend_for(config, workload, 'completion')
    if not backend then
        vim.notify('Bilayer route is not available: ' .. tostring(err), vim.log.levels.WARN)
        callback(nil)
        return false
    end
    context.request = context.request or {}
    context.request.route = route
    local ok, provider = pcall(require, 'bilayer.backends.' .. backend)
    if not ok or type(provider.complete) ~= 'function' then
        vim.notify('Bilayer backend is not available: ' .. tostring(backend), vim.log.levels.WARN)
        callback(nil)
        return false
    end
    provider.complete(context, callback)
    return true
end

---@param config table
---@param workload string
---@return boolean available
function M.is_available(config, workload)
    local backend, route = M.backend_for(config, workload, 'completion')
    if not backend then
        return false
    end
    if route and not route.legacy then
        if route.transport == 'codex_cli' then
            return false
        end
        local key_name = route.profile and route.profile.api_key
        if type(key_name) == 'string' and key_name ~= '' then
            local ok, utils = pcall(require, 'bilayer.utils')
            if ok and type(utils.get_api_key) == 'function' then
                return utils.get_api_key(key_name) ~= nil
            end
            return vim.env[key_name] ~= nil and vim.env[key_name] ~= ''
        end
        return true
    end
    local ok, provider = pcall(require, 'bilayer.backends.' .. backend)
    return ok and type(provider.is_available) == 'function' and provider.is_available() or false
end

---@param config table
---@param workload string
---@param fallback table[]?
---@return table? route
---@return string? error
function M.resolve_with_fallback(config, workload, fallback)
    local route, err = M.resolve(config, workload)
    if route then
        return route
    end
    if type(fallback) ~= 'table' then
        return nil, err
    end
    local errors = { err }
    for _, entry in ipairs(fallback) do
        route, err = resolve_entry(config, workload, entry)
        if route then
            return route
        end
        errors[#errors + 1] = err
    end
    return nil, table.concat(errors, ';')
end

---@param config table
---@param workload string
---@param fallback table[]?
---@return table[] routes
---@return string? error
function M.resolve_candidates(config, workload, fallback)
    local result = {}
    local errors = {}
    local route, err = M.resolve(config, workload)
    if route then
        result[#result + 1] = route
    elseif err then
        errors[#errors + 1] = err
    end
    for _, entry in ipairs(type(fallback) == 'table' and fallback or {}) do
        route, err = resolve_entry(config, workload, entry)
        if route then
            result[#result + 1] = route
        elseif err then
            errors[#errors + 1] = err
        end
    end
    if #result == 0 then
        return result, table.concat(errors, ';')
    end
    return result
end

---@param config table
---@param workload string
---@param override table
---@return table? route
---@return string? error
function M.resolve_override(config, workload, override)
    return resolve_entry(config, workload, override)
end

return M
