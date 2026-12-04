local M = {}

---@class bilayer.ModelPricing
---@field input number Price per 1M uncached input tokens.
---@field cache_hit? number Price per 1M cached input tokens.
---@field output number Price per 1M output tokens.
---@field currency? string ISO currency code (e.g. `'USD'`, `'CNY'`). Defaults to `'USD'` for built-ins or the active billing currency for user overrides.

---@class bilayer.CurrencySpec
---@field code string ISO currency code (e.g. `'USD'`, `'CNY'`, `'EUR'`, `'JPY'`).
---@field symbol string Display symbol (e.g. `'$'`, `'¥'`, `'€'`).
---@field rate_from_usd number Units of this currency per 1 USD.

---@class bilayer.TokenUsage
---@field prompt_tokens integer
---@field completion_tokens integer
---@field cache_hit_tokens integer
---@field estimated boolean

---@class bilayer.StatsState
---@field status 'idle' | 'fetching' | 'streaming' | 'ready' | 'error'
---@field provider? string
---@field name? string
---@field model? string
---@field n_requests integer
---@field n_finished_requests integer
---@field active_timestamp? number
---@field started_at_ms? integer
---@field first_token_at_ms? integer
---@field last_latency_ms? integer
---@field last_ttft_ms? integer
---@field ema_latency_ms? number
---@field last_error? string
---@field last_error_at_ms? integer
---@field last_accept_at_ms? integer
---@field requests integer
---@field errors integer
---@field shown integer
---@field accepted integer
---@field prompt_tokens integer
---@field cache_hit_tokens integer
---@field completion_tokens integer
---@field currency string
---@field total_cost number
---@field total_cost_usd number
---@field usage_estimated boolean

---@type table<string, bilayer.CurrencySpec>
M.currencies = {
    USD = { code = 'USD', symbol = '$', rate_from_usd = 1.0 },
    CNY = { code = 'CNY', symbol = '¥', rate_from_usd = 7.2 },
    RMB = { code = 'CNY', symbol = '¥', rate_from_usd = 7.2 },
    EUR = { code = 'EUR', symbol = '€', rate_from_usd = 0.92 },
    GBP = { code = 'GBP', symbol = '£', rate_from_usd = 0.79 },
    JPY = { code = 'JPY', symbol = '¥', rate_from_usd = 152.0 },
    HKD = { code = 'HKD', symbol = 'HK$', rate_from_usd = 7.78 },
    TWD = { code = 'TWD', symbol = 'NT$', rate_from_usd = 32.5 },
    KRW = { code = 'KRW', symbol = '₩', rate_from_usd = 1380.0 },
}

local SYMBOL_TO_CODE = {
    ['$'] = 'USD',
    ['¥'] = 'CNY',
    ['￥'] = 'CNY',
    ['€'] = 'EUR',
    ['£'] = 'GBP',
    ['₩'] = 'KRW',
}

-- USD per 1M tokens (approximate list prices; users can override via `pricing`).
---@type table<string, bilayer.ModelPricing>
M.default_pricing = {
    ['deepseek-chat'] = { input = 0.28, cache_hit = 0.028, output = 0.42, currency = 'USD' },
    ['deepseek-reasoner'] = { input = 0.28, cache_hit = 0.028, output = 0.42, currency = 'USD' },
    ['deepseek-v3'] = { input = 0.28, cache_hit = 0.028, output = 0.42, currency = 'USD' },
    ['codestral'] = { input = 0.30, cache_hit = 0.30, output = 0.90, currency = 'USD' },
    ['gpt-4o-mini'] = { input = 0.15, cache_hit = 0.075, output = 0.60, currency = 'USD' },
    ['gpt-4.1-nano'] = { input = 0.10, cache_hit = 0.025, output = 0.40, currency = 'USD' },
    ['gpt-4.1-mini'] = { input = 0.40, cache_hit = 0.10, output = 1.60, currency = 'USD' },
    ['gpt-4.1'] = { input = 2.00, cache_hit = 0.50, output = 8.00, currency = 'USD' },
    ['gpt-5-nano'] = { input = 0.05, cache_hit = 0.005, output = 0.40, currency = 'USD' },
    ['gpt-5-mini'] = { input = 0.25, cache_hit = 0.025, output = 2.00, currency = 'USD' },
    ['gpt-5.4-nano'] = { input = 0.05, cache_hit = 0.005, output = 0.40, currency = 'USD' },
    ['gpt-5.4-mini'] = { input = 0.25, cache_hit = 0.025, output = 2.00, currency = 'USD' },
    ['claude-3-5-haiku'] = { input = 0.80, cache_hit = 0.08, output = 4.00, currency = 'USD' },
    ['claude-haiku-4-5'] = { input = 1.00, cache_hit = 0.10, output = 5.00, currency = 'USD' },
    ['claude-3-5-sonnet'] = { input = 3.00, cache_hit = 0.30, output = 15.00, currency = 'USD' },
    ['claude-sonnet-4'] = { input = 3.00, cache_hit = 0.30, output = 15.00, currency = 'USD' },
    ['gemini-2.0-flash-lite'] = { input = 0.075, cache_hit = 0.019, output = 0.30, currency = 'USD' },
    ['gemini-2.0-flash'] = { input = 0.10, cache_hit = 0.025, output = 0.40, currency = 'USD' },
    ['gemini-2.5-flash-lite'] = { input = 0.10, cache_hit = 0.025, output = 0.40, currency = 'USD' },
    ['gemini-2.5-flash'] = { input = 0.30, cache_hit = 0.075, output = 2.50, currency = 'USD' },
    ['gemini-2.5-pro'] = { input = 1.25, cache_hit = 0.31, output = 10.00, currency = 'USD' },
}

-- Native regional price tables (per 1M tokens in the local currency) for providers
-- that publish distinct regional rates instead of a flat FX conversion from USD.
---@type table<string, table<string, bilayer.ModelPricing>>
M.regional_pricing = {
    CNY = {
        ['deepseek-chat'] = { input = 2.0, cache_hit = 0.2, output = 3.0, currency = 'CNY' },
        ['deepseek-reasoner'] = { input = 2.0, cache_hit = 0.2, output = 3.0, currency = 'CNY' },
        ['deepseek-v3'] = { input = 2.0, cache_hit = 0.2, output = 3.0, currency = 'CNY' },
        ['qwen-turbo'] = { input = 0.3, cache_hit = 0.06, output = 0.6, currency = 'CNY' },
        ['qwen-plus'] = { input = 0.8, cache_hit = 0.16, output = 2.0, currency = 'CNY' },
        ['qwen-max'] = { input = 2.4, cache_hit = 0.48, output = 9.6, currency = 'CNY' },
        ['qwen2.5-coder-32b-instruct'] = { input = 1.26, cache_hit = 1.26, output = 1.26, currency = 'CNY' },
        ['glm-4-flash'] = { input = 0, cache_hit = 0, output = 0, currency = 'CNY' },
    },
}

local LOCAL_PROVIDERS = {
    ollama = true,
    llamacpp = true,
    ['llama.cpp'] = true,
    vllm = true,
    lmstudio = true,
}

---@type table<string, bilayer.ModelPricing>
local custom_pricing = {}

---@type bilayer.CurrencySpec
local active_currency = vim.deepcopy(M.currencies.USD)

---Resolve a currency code, symbol, or custom spec table into a normalized CurrencySpec.
---@param spec? string | { code?: string, symbol?: string, rate?: number, rate_from_usd?: number }
---@return bilayer.CurrencySpec
function M.resolve_currency(spec)
    if type(spec) == 'table' then
        local base = M.resolve_currency(spec.code or spec.symbol)
        local code = base.code
        if spec.code and not SYMBOL_TO_CODE[spec.code] and not M.currencies[string.upper(spec.code)] then
            code = string.upper(spec.code)
        end
        return {
            code = code,
            symbol = spec.symbol or base.symbol,
            rate_from_usd = spec.rate or spec.rate_from_usd or base.rate_from_usd,
        }
    end
    if type(spec) == 'string' and spec ~= '' then
        local upper = string.upper(spec)
        if M.currencies[upper] then
            return vim.deepcopy(M.currencies[upper])
        end
        local mapped = SYMBOL_TO_CODE[spec]
        if mapped and M.currencies[mapped] then
            return vim.deepcopy(M.currencies[mapped])
        end
        return { code = upper, symbol = spec, rate_from_usd = 1.0 }
    end
    return vim.deepcopy(active_currency)
end

---Set the active billing and display currency (e.g. `'CNY'`, `'USD'`, `'EUR'`, `'JPY'`, or `{ code, symbol, rate }`).
---@param spec? string | { code?: string, symbol?: string, rate?: number, rate_from_usd?: number }
---@return bilayer.CurrencySpec
function M.set_currency(spec)
    active_currency = M.resolve_currency(spec)
    if M.state then
        M.state.currency = active_currency.code
    end
    return vim.deepcopy(active_currency)
end

---Return the active billing currency specification.
---@return bilayer.CurrencySpec
function M.get_currency()
    return vim.deepcopy(active_currency)
end

---@return bilayer.StatsState
local function new_state()
    return {
        status = 'idle',
        provider = nil,
        name = nil,
        model = nil,
        n_requests = 0,
        n_finished_requests = 0,
        active_timestamp = nil,
        started_at_ms = nil,
        first_token_at_ms = nil,
        last_latency_ms = nil,
        last_ttft_ms = nil,
        ema_latency_ms = nil,
        last_error = nil,
        last_error_at_ms = nil,
        last_accept_at_ms = nil,
        requests = 0,
        errors = 0,
        shown = 0,
        accepted = 0,
        prompt_tokens = 0,
        cache_hit_tokens = 0,
        completion_tokens = 0,
        currency = active_currency.code,
        total_cost = 0,
        total_cost_usd = 0,
        usage_estimated = false,
    }
end

---@type bilayer.StatsState
M.state = new_state()

---Reset all session statistics.
function M.reset()
    M.state = new_state()
end

---Register user pricing overrides (per 1M tokens).
---Accepts either a single `{ input, cache_hit, output, currency? }` table applied to
---every model or a map of `{ [model_name] = { input, cache_hit, output, currency? } }`.
---When `currency` is omitted, overrides are interpreted in the active billing currency.
---@param overrides? bilayer.ModelPricing | table<string, bilayer.ModelPricing>
function M.set_pricing(overrides)
    custom_pricing = {}
    if type(overrides) ~= 'table' then
        return
    end
    if type(overrides.input) == 'number' or type(overrides.output) == 'number' then
        custom_pricing['*'] = {
            input = overrides.input or 0,
            cache_hit = overrides.cache_hit,
            output = overrides.output or 0,
            currency = overrides.currency,
        }
        return
    end
    for k, v in pairs(overrides) do
        if type(v) == 'table' then
            custom_pricing[string.lower(k)] = v
        end
    end
end

---Look up token pricing for a model and provider, preferring user overrides and
---native regional pricing for `target_currency` before falling back to USD list prices.
---@param model? string
---@param provider_name? string
---@param overrides? bilayer.ModelPricing | table<string, bilayer.ModelPricing>
---@param target_currency? string
---@return bilayer.ModelPricing?
function M.lookup_pricing(model, provider_name, overrides, target_currency)
    local currency_code = target_currency and string.upper(target_currency) or active_currency.code
    local pname = provider_name and string.lower(provider_name) or ''
    if LOCAL_PROVIDERS[pname] then
        return { input = 0, cache_hit = 0, output = 0, currency = currency_code }
    end

    local raw = model and string.lower(model) or ''
    local short = raw:match '([^/]+)$' or raw

    local function find_in(tbl, default_currency)
        if type(tbl) ~= 'table' then
            return nil
        end
        local found = nil
        if type(tbl.input) == 'number' or type(tbl.output) == 'number' then
            found = tbl
        elseif tbl[raw] then
            found = tbl[raw]
        elseif tbl[short] then
            found = tbl[short]
        elseif tbl['*'] then
            found = tbl['*']
        else
            -- Match longest prefix so `claude-3-5-haiku-20241022` hits `claude-3-5-haiku`.
            local best_key, best_val = nil, nil
            for k, v in pairs(tbl) do
                if type(k) == 'string' and type(v) == 'table' then
                    local lk = string.lower(k)
                    if short:sub(1, #lk) == lk and (not best_key or #lk > #best_key) then
                        best_key, best_val = lk, v
                    end
                end
            end
            found = best_val
        end
        if not found then
            return nil
        end
        return {
            input = found.input or 0,
            cache_hit = found.cache_hit,
            output = found.output or 0,
            currency = (found.currency and string.upper(found.currency)) or default_currency,
        }
    end

    local regional = M.regional_pricing[currency_code]
    return find_in(overrides, currency_code)
        or find_in(custom_pricing, currency_code)
        or find_in(regional, currency_code)
        or find_in(M.default_pricing, 'USD')
end

---Extract token usage from a decoded OpenAI, DeepSeek, Claude, or Gemini JSON payload.
---@param json any
---@return bilayer.TokenUsage?
function M.extract_usage(json)
    if type(json) ~= 'table' then
        return nil
    end

    -- OpenAI / DeepSeek / OpenRouter / Codestral
    local u = type(json.usage) == 'table' and json.usage or nil
    if u and (type(u.prompt_tokens) == 'number' or type(u.completion_tokens) == 'number') then
        local cache_hit = u.prompt_cache_hit_tokens
        if type(cache_hit) ~= 'number' and type(u.prompt_tokens_details) == 'table' then
            cache_hit = u.prompt_tokens_details.cached_tokens
        end
        return {
            prompt_tokens = math.max(0, math.floor(u.prompt_tokens or 0)),
            completion_tokens = math.max(0, math.floor(u.completion_tokens or 0)),
            cache_hit_tokens = math.max(0, math.floor(type(cache_hit) == 'number' and cache_hit or 0)),
            estimated = false,
        }
    end

    -- Anthropic Claude (non-stream or message_start / message_delta)
    local cu = u or (type(json.message) == 'table' and type(json.message.usage) == 'table' and json.message.usage)
    if cu and (type(cu.input_tokens) == 'number' or type(cu.output_tokens) == 'number') then
        return {
            prompt_tokens = math.max(0, math.floor(cu.input_tokens or 0)),
            completion_tokens = math.max(0, math.floor(cu.output_tokens or 0)),
            cache_hit_tokens = math.max(0, math.floor(cu.cache_read_input_tokens or 0)),
            estimated = false,
        }
    end

    -- Google Gemini
    local gu = type(json.usageMetadata) == 'table' and json.usageMetadata or nil
    if gu and (type(gu.promptTokenCount) == 'number' or type(gu.candidatesTokenCount) == 'number') then
        return {
            prompt_tokens = math.max(0, math.floor(gu.promptTokenCount or 0)),
            completion_tokens = math.max(0, math.floor(gu.candidatesTokenCount or 0)),
            cache_hit_tokens = math.max(0, math.floor(gu.cachedContentTokenCount or 0)),
            estimated = false,
        }
    end

    return nil
end

---Estimate token usage from character counts when a provider omits `usage`.
---@param prompt_chars integer
---@param output_chars integer
---@return bilayer.TokenUsage
function M.estimate_usage(prompt_chars, output_chars)
    return {
        prompt_tokens = math.max(0, math.ceil((prompt_chars or 0) / 4)),
        completion_tokens = math.max(0, math.ceil((output_chars or 0) / 4)),
        cache_hit_tokens = 0,
        estimated = true,
    }
end

---Convert an amount between two currency codes using built-in or overridden USD rates.
---@param amount number
---@param from_code string
---@param to_spec bilayer.CurrencySpec
---@return number
local function convert_currency(amount, from_code, to_spec)
    from_code = string.upper(from_code or 'USD')
    if from_code == to_spec.code then
        return amount
    end
    local from_spec = M.currencies[from_code]
    local from_rate = (from_spec and from_spec.rate_from_usd) or 1.0
    local to_rate = to_spec.rate_from_usd or 1.0
    if from_rate <= 0 then
        return amount
    end
    return (amount / from_rate) * to_rate
end

---Calculate the cost for a single usage record in the requested (or active) currency.
---@param model? string
---@param usage? bilayer.TokenUsage
---@param provider_name? string
---@param overrides? bilayer.ModelPricing | table<string, bilayer.ModelPricing>
---@param target_currency? string | { code?: string, symbol?: string, rate?: number, rate_from_usd?: number }
---@return number amount Cost in the target currency.
---@return string currency_code ISO currency code of the returned amount.
function M.calculate_cost(model, usage, provider_name, overrides, target_currency)
    local target = M.resolve_currency(target_currency)
    if type(usage) ~= 'table' then
        return 0, target.code
    end
    local price = M.lookup_pricing(model, provider_name, overrides, target.code)
    if not price then
        return 0, target.code
    end
    local prompt = usage.prompt_tokens or 0
    local hit = math.min(usage.cache_hit_tokens or 0, prompt)
    local miss = math.max(0, prompt - hit)
    local out = usage.completion_tokens or 0
    local hit_rate = price.cache_hit or price.input or 0
    local raw_cost = (miss * (price.input or 0) + hit * hit_rate + out * (price.output or 0)) / 1e6
    local converted = convert_currency(raw_cost, price.currency or 'USD', target)
    return converted, target.code
end

---Record the start of a request batch (before jobs spawn).
---@param data table
function M.on_request_start_pre(data)
    local s = M.state
    s.provider = data.provider or s.provider
    s.name = data.name or data.provider or s.name
    s.model = data.model or s.model
    s.n_requests = data.n_requests or 1
    s.n_finished_requests = 0
    s.active_timestamp = data.timestamp
    s.first_token_at_ms = nil
end

---Record a request starting network I/O.
---@param data table
function M.on_request_start(data)
    local s = M.state
    s.provider = data.provider or s.provider
    s.name = data.name or data.provider or s.name
    s.model = data.model or s.model
    s.status = 'fetching'
    s.started_at_ms = vim.uv.now()
    s.first_token_at_ms = nil
end

---Record the first streamed text chunk arriving for the active request.
function M.on_first_token()
    local s = M.state
    if s.status ~= 'fetching' then
        return
    end
    local now = vim.uv.now()
    s.first_token_at_ms = now
    if s.started_at_ms then
        s.last_ttft_ms = math.max(0, now - s.started_at_ms)
    end
    s.status = 'streaming'
end

---Record a request finishing.
---@param data table
function M.on_request_finish(data)
    local s = M.state
    local now = vim.uv.now()

    -- Ignore late finishes from superseded request batches for status transitions,
    -- while still accounting for any real usage reported by the provider.
    local is_current = (not s.active_timestamp) or not data.timestamp or (data.timestamp == s.active_timestamp)

    local usage = data.usage
    if not usage and not data.aborted and not data.error and (data.prompt_chars or data.output_chars) then
        usage = M.estimate_usage(data.prompt_chars or 0, data.output_chars or 0)
    end

    if usage then
        s.prompt_tokens = s.prompt_tokens + (usage.prompt_tokens or 0)
        s.cache_hit_tokens = s.cache_hit_tokens + (usage.cache_hit_tokens or 0)
        s.completion_tokens = s.completion_tokens + (usage.completion_tokens or 0)
        if usage.estimated then
            s.usage_estimated = true
        end
        local req_cost = M.calculate_cost(data.model or s.model, usage, data.name or s.name, nil, active_currency)
        local req_cost_usd = M.calculate_cost(data.model or s.model, usage, data.name or s.name, nil, 'USD')
        s.currency = active_currency.code
        s.total_cost = s.total_cost + req_cost
        s.total_cost_usd = s.total_cost_usd + req_cost_usd
    end

    if not data.aborted then
        s.requests = s.requests + 1
        if data.error then
            s.errors = s.errors + 1
            s.last_error = data.error
            s.last_error_at_ms = now
        else
            local latency = data.latency_ms
            if not latency and is_current and s.started_at_ms then
                latency = math.max(0, now - s.started_at_ms)
            end
            if latency then
                s.last_latency_ms = latency
                if s.ema_latency_ms then
                    s.ema_latency_ms = s.ema_latency_ms * 0.7 + latency * 0.3
                else
                    s.ema_latency_ms = latency
                end
            end
            if data.ttft_ms then
                s.last_ttft_ms = data.ttft_ms
            end
            s.last_error = nil
        end
    end

    if is_current then
        s.n_finished_requests = s.n_finished_requests + 1
        if s.n_finished_requests >= math.max(s.n_requests, 1) then
            s.started_at_ms = nil
            if data.error and not data.aborted then
                s.status = 'error'
            else
                s.status = 'idle'
            end
        end
    end
end

---Update state when a virtualtext preview appears or disappears.
---@param visible boolean
---@param is_new? boolean
function M.on_preview_state(visible, is_new)
    local s = M.state
    local prev = s.status
    if visible then
        if is_new then
            s.shown = s.shown + 1
        end
        if s.status == 'idle' then
            s.status = 'ready'
        end
    elseif s.status == 'ready' then
        s.status = 'idle'
    end
    if s.status ~= prev then
        pcall(vim.api.nvim_exec_autocmds, 'User', { pattern = 'BilayerPreviewChanged', data = { visible = visible } })
    end
end

---Record that the user accepted a completion (full, line, or word).
function M.on_accept()
    local s = M.state
    s.accepted = s.accepted + 1
    s.last_accept_at_ms = vim.uv.now()
    if s.status == 'ready' then
        s.status = 'idle'
    end
end

---Format milliseconds concisely (e.g. `180ms`, `1.4s`).
---@param ms? number
---@return string
function M.format_latency(ms)
    if not ms then
        return ''
    end
    local rounded = math.floor(ms + 0.5)
    if rounded >= 1000 then
        return string.format('%.1fs', rounded / 1000)
    end
    return string.format('%dms', rounded)
end

---Format a token count concisely (e.g. `850`, `12.4k`, `1.2M`).
---@param count integer
---@return string
function M.format_tokens(count)
    count = math.max(0, math.floor(count or 0))
    if count >= 1000000 then
        return string.format('%.1fM', count / 1000000)
    elseif count >= 1000 then
        return string.format('%.1fk', count / 1000)
    end
    return tostring(count)
end

---Format a cost value with its currency symbol.
---When `opts.already_converted` is true, `amount` is already denominated in the
---target currency; otherwise `opts.rate` multiplies `amount` first.
---@param amount number
---@param opts? { currency?: string, symbol?: string, rate?: number, precision?: integer, estimated?: boolean, already_converted?: boolean }
---@return string
function M.format_cost(amount, opts)
    opts = opts or {}
    local spec = M.resolve_currency(opts.currency)
    local symbol = opts.symbol or spec.symbol
    local value = math.max(0, amount or 0)
    if not opts.already_converted and opts.rate then
        value = value * opts.rate
    end
    local prefix = opts.estimated and '~' or ''
    if value == 0 then
        return prefix .. symbol .. '0'
    end
    local precision = opts.precision
    if not precision then
        if value < 0.01 then
            precision = 4
        elseif value < 1 then
            precision = 3
        else
            precision = 2
        end
    end
    return string.format('%s%s%.' .. tostring(precision) .. 'f', prefix, symbol, value)
end

---Return a read-only summary table of current session telemetry.
---@return table
function M.snapshot()
    local s = vim.deepcopy(M.state)
    s.total_tokens = s.prompt_tokens + s.completion_tokens
    s.cache_hit_ratio = s.prompt_tokens > 0 and (s.cache_hit_tokens / s.prompt_tokens) or 0
    s.accept_rate = s.shown > 0 and (s.accepted / s.shown) or 0
    return s
end

return M
