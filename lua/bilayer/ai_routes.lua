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
        return nil, 'workload_not_configured:' .. workload
    end
    return resolve_entry(config, workload, requested)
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
