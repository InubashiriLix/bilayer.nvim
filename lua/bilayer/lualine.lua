local has_lualine, Component = pcall(require, 'lualine.component')
local M
if has_lualine then
    M = Component:extend()
else
    -- Minimal fallback so the component can be loaded and unit-tested without lualine on rtp.
    M = {}
    M.__index = M
    M.super = {
        init = function(self, options)
            self.options = options or {}
        end,
    }
    function M:new(options)
        local obj = setmetatable({}, self)
        obj:init(options)
        return obj
    end
end

local stats = require 'bilayer.stats'

local SPINNER_PRESETS = {
    braille = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' },
    dots = { '⣾', '⣽', '⣻', '⢿', '⡿', '⣟', '⣯', '⣷' },
    orbit = { '◐', '◓', '◑', '◒' },
    spark = { '✦', '✧', '✶', '✷', '✸', '✹', '✸', '✷', '✶', '✧' },
    wave = { '▁', '▂', '▃', '▄', '▅', '▆', '▇', '█', '▇', '▆', '▅', '▄', '▃', '▂' },
    pulse = { '▪▫▫', '▪▪▫', '▫▪▪', '▫▫▪', '▫▪▪', '▪▪▫' },
    knight = {
        '▰▱▱▱',
        '▰▰▱▱',
        '▱▰▰▱',
        '▱▱▰▰',
        '▱▱▱▰',
        '▱▱▰▰',
        '▱▰▰▱',
        '▰▰▱▱',
    },
    equalizer = {
        '▁▃▆',
        '▂▅▇',
        '▃▆█',
        '▅▇▆',
        '▆█▅',
        '▇▆▃',
        '▆▅▂',
        '▅▃▁',
        '▃▂▃',
        '▂▃▅',
    },
    shimmer = { '✦✧·', '✧✦✧', '·✧✦', '✧✦✧' },
    comet = {
        '⠁⠀',
        '⠉⠁',
        '⠋⠉',
        '⠙⠋',
        '⠸⠙',
        '⢰⠸',
        '⣠⢰',
        '⣀⣠',
        '⣄⣀',
        '⡆⣄',
        '⠇⡆',
        '⠏⠇',
    },
}

local STREAM_WAVE = { '▁', '▂', '▃', '▄', '▅', '▆', '▇', '█', '▇', '▆', '▅', '▄', '▃', '▂' }

local STREAM_PRESETS = {
    wave = STREAM_WAVE,
    equalizer = SPINNER_PRESETS.equalizer,
    pulse = SPINNER_PRESETS.pulse,
    knight = SPINNER_PRESETS.knight,
    shimmer = SPINNER_PRESETS.shimmer,
    comet = SPINNER_PRESETS.comet,
}

local THEME_HL_FALLBACKS = {
    idle = { 'Special', 'Function', 'Identifier' },
    fetching = { 'DiagnosticWarn', 'WarningMsg', 'Constant' },
    streaming = { 'DiagnosticInfo', 'DiagnosticHint', 'Type' },
    ready = { 'DiagnosticOk', 'String', 'DiffAdd' },
    accepted = { 'DiagnosticOk', 'String', 'DiffAdd' },
    error = { 'DiagnosticError', 'ErrorMsg' },
    disabled = { 'Comment', 'NonText' },
}

---Read the resolved hex foreground color from the first highlight group that defines one.
---@param groups string | string[]
---@return string?
local function resolve_hl_fg(groups)
    local list = type(groups) == 'table' and groups or { groups }
    for _, name in ipairs(list) do
        local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
        if ok and type(hl) == 'table' and type(hl.fg) == 'number' then
            return string.format('#%06x', hl.fg)
        end
    end
    return nil
end

---@class bilayer.LualineAnimationOptions
---@field enable? boolean Enable timer-driven animation while active (default true).
---@field style? 'braille' | 'dots' | 'orbit' | 'spark' | 'wave' | 'pulse' | 'knight' | 'equalizer' | 'shimmer' | 'comet'
---@field stream_style? 'wave' | 'equalizer' | 'pulse' | 'knight' | 'shimmer' | 'comet'
---@field next_edit_style? 'shimmer' | 'pulse' | 'knight' | 'equalizer' | 'comet' | 'braille' | 'dots' | 'orbit' | 'spark' | 'wave'
---@field interval_ms? integer Frame interval in milliseconds (default 80).
---@field accept_flash_ms? integer Duration of the post-accept checkmark flash (default 600).
---@field error_flash_ms? integer Duration of the error state highlight (default 3000).

---@class bilayer.LualineOptions
---@field show? string[] Ordered segments: `'status'`, `'name'`, `'latency'`, `'tokens'`, `'cost'`, `'cache'`, `'accepts'`.
---@field compact_show? string[] Segments shown when window width is below `compact_width`.
---@field compact_width? integer Collapse to `compact_show` when `vim.o.columns` is below this (default 100).
---@field stable_width? boolean Pad segments and lock component width monotonically to prevent statusline jitter (default true).
---@field min_width? integer Optional fixed minimum display width for the component.
---@field metric_separator? string Separator between metric segments (default `' · '`).
---@field display_name? 'provider' | 'model' | 'both' | 'none'
---@field provider_model_separator? string
---@field display_on_idle? boolean Show component when idle (default true).
---@field spinner_symbols? string[] Custom spinner frames (overrides `animation.style`).
---@field stream_symbols? string[] Custom frames while tokens are streaming.
---@field icons? table<string, string> Per-state icons (`idle`, `ready`, `accepted`, `error`, `disabled`).
---@field animation? bilayer.LualineAnimationOptions
---@field latency? { mode?: 'last' | 'ttft' | 'ema' | 'both' }
---@field tokens? { detail?: boolean }
---@field cost? { currency?: string, symbol?: string, rate?: number, precision?: integer }
---@field accepts? { show_rate?: boolean }
---@field pricing? bilayer.ModelPricing | table<string, bilayer.ModelPricing>
---@field colors? table<string, string | table> Per-state lualine colors.

local default_options = {
    show = { 'status', 'name', 'latency', 'cost' },
    compact_show = { 'status', 'latency' },
    compact_width = 100,
    stable_width = true,
    min_width = 0,
    metric_separator = ' · ',
    display_name = 'provider',
    provider_model_separator = ':',
    display_on_idle = true,
    spinner_symbols = nil,
    stream_symbols = nil,
    icons = {
        idle = '✦',
        ready = '◈',
        accepted = '✓',
        error = '✗',
        disabled = '○',
    },
    animation = {
        enable = true,
        style = 'braille',
        stream_style = 'wave',
        next_edit_style = 'shimmer',
        interval_ms = 80,
        accept_flash_ms = 600,
        error_flash_ms = 3000,
    },
    latency = {
        mode = 'last',
    },
    tokens = {
        detail = false,
    },
    cost = {
        currency = 'USD',
    },
    accepts = {
        show_rate = false,
    },
    pricing = nil,
    -- Default 'auto' adapts to the active Neovim colorscheme (and updates on :colorscheme).
    -- Each state also accepts a highlight group name (e.g. 'DiagnosticWarn'), a hex color
    -- ('#e0af68'), or a lualine color table ({ fg = ..., bg = ..., gui = ..., hl = ... }).
    colors = {
        idle = 'auto',
        fetching = 'auto',
        streaming = 'auto',
        ready = 'auto',
        accepted = { hl = 'auto', gui = 'bold' },
        error = 'auto',
        disabled = 'auto',
    },
}

---Resolve configured provider and model names before any request has run.
---@return string?, string?
local function configured_identity()
    local ok, bilayer = pcall(require, 'bilayer')
    if not ok or type(bilayer) ~= 'table' or type(bilayer.config) ~= 'table' then
        return nil, nil
    end
    local provider = bilayer.config.provider
    local opts = provider and bilayer.config.provider_options and bilayer.config.provider_options[provider]
    if type(opts) ~= 'table' then
        return provider, nil
    end
    return opts.name or provider, opts.model
end

---Whether virtualtext auto-trigger is currently disabled for the active buffer.
---@return boolean
local function is_auto_trigger_disabled()
    local vt = package.loaded['bilayer.virtualtext']
    if type(vt) == 'table' and type(vt.is_auto_trigger_enabled) == 'function' then
        local ok, enabled = pcall(vt.is_auto_trigger_enabled)
        if ok and enabled == false then
            return true
        end
    end
    return false
end

---Refresh lualine (or the statusline directly if lualine is not loaded).
local function refresh_statusline()
    local lualine = package.loaded.lualine
    if type(lualine) == 'table' and type(lualine.refresh) == 'function' then
        pcall(lualine.refresh, { place = { 'statusline' } })
    else
        pcall(vim.cmd.redrawstatus)
    end
end

---Resolve the current visual state taking transient flashes and disabled state into account.
---@param self table
---@param now? integer
---@return 'fetching' | 'streaming' | 'accepted' | 'error' | 'ready' | 'disabled' | 'idle'
function M:current_state(now)
    local s = stats.state
    now = now or vim.uv.now()

    if s.status == 'streaming' then
        return 'streaming'
    end
    if s.status == 'fetching' then
        return 'fetching'
    end

    local anim = self.options.animation or {}
    local accept_flash = anim.accept_flash_ms or 600
    if s.last_accept_at_ms and accept_flash > 0 and (now - s.last_accept_at_ms) < accept_flash then
        return 'accepted'
    end

    local error_flash = anim.error_flash_ms or 3000
    if s.status == 'error' and s.last_error_at_ms and (now - s.last_error_at_ms) < error_flash then
        return 'error'
    end

    if s.status == 'ready' then
        return 'ready'
    end

    if is_auto_trigger_disabled() then
        return 'disabled'
    end

    return 'idle'
end

---Whether the animation timer should stay active for `state`.
---@param state string
---@return boolean
local function next_edit_is_pending()
    local ok, ne = pcall(require, 'bilayer.next_edit')
    if not ok or type(ne.lualine_state) ~= 'function' then
        return false
    end
    local info = ne.lualine_state()
    return info ~= nil and (info.state == 'pending' or info.state == 'repairing')
end

---@return boolean
local function state_needs_timer(state)
    return state == 'fetching'
        or state == 'streaming'
        or state == 'accepted'
        or state == 'error'
        or next_edit_is_pending()
end

---Stop and release the animation timer.
function M:stop_timer()
    if self._timer then
        if not self._timer:is_closing() then
            self._timer:stop()
            self._timer:close()
        end
        self._timer = nil
    end
end

---Start the animation timer when active, or stop it immediately when idle.
function M:sync_timer()
    local anim = self.options.animation or {}
    local state = self:current_state()
    if not anim.enable or not state_needs_timer(state) then
        self:stop_timer()
        return
    end
    if self._timer and not self._timer:is_closing() then
        return
    end
    local interval = math.max(30, anim.interval_ms or 80)
    local timer = vim.uv.new_timer()
    if not timer then
        return
    end
    self._timer = timer
    timer:start(
        interval,
        interval,
        vim.schedule_wrap(function()
            local st = self:current_state()
            if not state_needs_timer(st) then
                self:stop_timer()
                refresh_statusline()
                return
            end
            self.spinner_index = self.spinner_index + 1
            refresh_statusline()
        end)
    )
end

---Build the display name from live state or configured provider/model.
---@return string?
function M:format_name()
    local mode = self.options.display_name
    if mode == 'none' or mode == false then
        return nil
    end
    local s = stats.state
    local cfg_provider, cfg_model = configured_identity()
    local provider = s.name or s.provider or cfg_provider
    local model = s.model or cfg_model

    if mode == 'model' then
        return model or provider
    elseif mode == 'provider' then
        return provider or model
    else
        if provider and model then
            return provider .. (self.options.provider_model_separator or ':') .. model
        end
        return provider or model
    end
end

---Left-pad `text` with spaces to reach at least `min_cols` display columns.
---@param text string
---@param min_cols integer
---@return string
local function pad_left(text, min_cols)
    local w = vim.fn.strdisplaywidth(text)
    if w >= min_cols then
        return text
    end
    return string.rep(' ', min_cols - w) .. text
end

---Right-pad `text` with spaces to reach at least `min_cols` display columns.
---@param text string
---@param min_cols integer
---@return string
local function pad_right(text, min_cols)
    local w = vim.fn.strdisplaywidth(text)
    if w >= min_cols then
        return text
    end
    return text .. string.rep(' ', min_cols - w)
end

---Format a single named segment for the current state.
---@param segment string
---@param state string
---@param now integer
---@return string?
function M:format_segment(segment, state, now)
    local s = stats.state
    local stable = self.options.stable_width ~= false

    if segment == 'status' then
        local icons = self.options.icons or {}
        if state == 'fetching' then
            local frames = self._spinner_frames
            return frames[(self.spinner_index % #frames) + 1]
        elseif state == 'streaming' then
            local frames = self._stream_frames
            return frames[(self.spinner_index % #frames) + 1]
        elseif state == 'accepted' then
            return icons.accepted or '✓'
        elseif state == 'error' then
            return icons.error or '✗'
        elseif state == 'ready' then
            return icons.ready or '◈'
        elseif state == 'disabled' then
            return icons.disabled or '○'
        end
        return icons.idle or '✦'
    end

    if segment == 'next_edit' then
        local ok, ne = pcall(require, 'bilayer.next_edit')
        if not ok or type(ne.lualine_state) ~= 'function' then
            return nil
        end
        local info = ne.lualine_state()
        if not info or info.state == 'idle' or not info.label or info.label == '' then
            return nil
        end
        if info.state == 'pending' then
            local frames = self._next_edit_frames or SPINNER_PRESETS.shimmer
            return frames[(self.spinner_index % #frames) + 1] .. ' ' .. info.label
        end
        if info.state == 'repairing' then
            local frames = self._spinner_frames
            return frames[(self.spinner_index % #frames) + 1] .. ' ' .. info.label
        end
        return '✦ ' .. info.label
    end

    if segment == 'name' then
        local name = self:format_name()
        if not name then
            return nil
        end
        if (state == 'fetching' or state == 'streaming') and s.n_requests > 1 then
            name = string.format('%s (%d/%d)', name, math.min(s.n_finished_requests + 1, s.n_requests), s.n_requests)
        elseif state == 'disabled' then
            return name .. ' off'
        end
        local ok_vt, vt = pcall(require, 'bilayer.virtualtext')
        if ok_vt and vt.action and type(vt.action.is_fim_focused) == 'function' and vt.action.is_fim_focused() then
            return name .. ' ⇄FIM'
        end
        return name
    end

    if segment == 'latency' then
        local function fmt_ms(ms)
            local raw = stats.format_latency(ms)
            return stable and pad_left(raw, 5) or raw
        end

        if state == 'fetching' or state == 'streaming' then
            if s.started_at_ms then
                return fmt_ms(math.max(0, now - s.started_at_ms))
            end
            return s.last_latency_ms and fmt_ms(s.last_latency_ms) or nil
        end
        if state == 'error' then
            local err = s.last_error == 'timeout' and 't/out' or (s.last_error or 'err')
            return stable and pad_left(err, 5) or err
        end
        local mode = (self.options.latency and self.options.latency.mode) or 'last'
        if mode == 'ttft' then
            local ms = s.last_ttft_ms or s.last_latency_ms
            return ms and fmt_ms(ms) or nil
        elseif mode == 'ema' then
            return s.ema_latency_ms and ('~' .. fmt_ms(s.ema_latency_ms)) or nil
        elseif mode == 'both' then
            if s.last_ttft_ms and s.last_latency_ms then
                return fmt_ms(s.last_ttft_ms) .. '/' .. fmt_ms(s.last_latency_ms)
            end
            return s.last_latency_ms and fmt_ms(s.last_latency_ms) or nil
        end
        return s.last_latency_ms and fmt_ms(s.last_latency_ms) or nil
    end

    if segment == 'tokens' then
        local total = s.prompt_tokens + s.completion_tokens
        if total == 0 then
            return nil
        end
        if self.options.tokens and self.options.tokens.detail then
            return string.format(
                '%s↑ %s↓',
                stats.format_tokens(s.prompt_tokens),
                stats.format_tokens(s.completion_tokens)
            )
        end
        local raw = stats.format_tokens(total) .. 't'
        return stable and pad_left(raw, 6) or raw
    end

    if segment == 'cost' then
        if s.prompt_tokens == 0 and s.completion_tokens == 0 and s.total_cost == 0 then
            return nil
        end
        local cfg_provider, cfg_model = configured_identity()
        local price = stats.lookup_pricing(s.model or cfg_model, s.name or cfg_provider, self.options.pricing)
        if price and (price.input or 0) == 0 and (price.output or 0) == 0 then
            return 'free'
        end
        local cur = stats.get_currency()
        local precision = self.options.cost and self.options.cost.precision
        if not precision and stable then
            precision = 4
        end
        return stats.format_cost(s.total_cost, {
            currency = cur.code,
            symbol = (self.options.cost and self.options.cost.symbol) or cur.symbol,
            precision = precision,
            estimated = s.usage_estimated,
            already_converted = true,
        })
    end

    if segment == 'cache' then
        if s.prompt_tokens == 0 or s.cache_hit_tokens == 0 then
            return nil
        end
        local pct = math.floor((s.cache_hit_tokens / s.prompt_tokens) * 100 + 0.5)
        return stable and string.format('⚡%3d%%', pct) or string.format('⚡%d%%', pct)
    end

    if segment == 'accepts' then
        if s.accepted == 0 and s.shown == 0 then
            return nil
        end
        if self.options.accepts and self.options.accepts.show_rate and s.shown > 0 then
            return string.format('✓%d/%d', s.accepted, s.shown)
        end
        return '✓' .. tostring(s.accepted)
    end

    return nil
end

---Resolve the lualine highlight table for a given visual state, adapting to the
---active Neovim colorscheme when configured as `'auto'` or a highlight group name.
---@param self table
---@param state? string
---@return table?
function M:state_color(state)
    state = state or self:current_state()
    if state == 'idle' then
        local ok, ne = pcall(require, 'bilayer.next_edit')
        if ok and type(ne.lualine_state) == 'function' then
            local info = ne.lualine_state()
            if info and (info.state == 'pending' or info.state == 'repairing') then
                state = 'fetching'
            elseif
                info and (info.state == 'same_file' or info.state == 'cross_file' or info.state == 'repair_ready')
            then
                state = 'ready'
            end
        end
    end
    if self._color_cache and self._color_cache[state] ~= nil then
        local cached = self._color_cache[state]
        return cached ~= false and cached or nil
    end

    local colors = self.options.colors or {}
    local entry = colors[state]
    if entry == nil then
        entry = colors.idle or 'auto'
    end

    local resolved = nil
    if entry == 'auto' then
        local fg = resolve_hl_fg(THEME_HL_FALLBACKS[state] or THEME_HL_FALLBACKS.idle)
        if fg then
            resolved = { fg = fg }
        end
    elseif type(entry) == 'string' then
        if entry:sub(1, 1) == '#' then
            resolved = { fg = entry }
        else
            local fg = resolve_hl_fg(entry)
            if fg then
                resolved = { fg = fg }
            end
        end
    elseif type(entry) == 'table' then
        if entry.hl then
            local fg = entry.hl == 'auto' and resolve_hl_fg(THEME_HL_FALLBACKS[state] or THEME_HL_FALLBACKS.idle)
                or resolve_hl_fg(entry.hl)
            resolved = { fg = fg or entry.fg, bg = entry.bg, gui = entry.gui }
            if not resolved.fg and not resolved.bg and not resolved.gui then
                resolved = nil
            end
        else
            resolved = entry
        end
    end

    self._color_cache = self._color_cache or {}
    self._color_cache[state] = resolved or false
    return resolved
end

---Initialize the lualine component.
---@param options? bilayer.LualineOptions
function M:init(options)
    local user_opts = options or {}
    -- Apply dynamic state color unless the user explicitly supplied their own `color`.
    if user_opts.color == nil or user_opts.on_click == nil then
        user_opts = vim.tbl_extend('force', {}, user_opts)
        if user_opts.color == nil then
            user_opts.color = function()
                return self:state_color()
            end
        end
        if user_opts.on_click == nil then
            user_opts.on_click = function(_, button)
                if button == 'l' then
                    pcall(vim.cmd, 'Bilayer stats')
                end
            end
        end
    end

    M.super.init(self, user_opts)
    self.options = vim.tbl_deep_extend('force', {}, default_options, self.options or {})

    if self.options.cost then
        local c = self.options.cost
        if c.currency or c.symbol or c.rate then
            stats.set_currency {
                code = c.currency,
                symbol = c.symbol,
                rate = c.rate,
            }
        end
    end

    if self.options.pricing then
        stats.set_pricing(self.options.pricing)
    end

    local anim = self.options.animation or {}
    local anim_style = anim.style or 'braille'
    local stream_style = anim.stream_style or 'wave'
    local ne_style = anim.next_edit_style or 'shimmer'
    self._spinner_frames = self.options.spinner_symbols or SPINNER_PRESETS[anim_style] or SPINNER_PRESETS.braille
    self._stream_frames = self.options.stream_symbols or STREAM_PRESETS[stream_style] or STREAM_WAVE
    self._next_edit_frames = SPINNER_PRESETS[ne_style] or SPINNER_PRESETS.shimmer
    self.spinner_index = 0
    self._timer = nil
    self._color_cache = {}
    self._stable_width = {}

    local group = vim.api.nvim_create_augroup('BilayerLualine', { clear = true })
    vim.api.nvim_create_autocmd('ColorScheme', {
        group = group,
        callback = function()
            self._color_cache = {}
            refresh_statusline()
        end,
    })
    vim.api.nvim_create_autocmd('VimResized', {
        group = group,
        callback = function()
            self._stable_width = {}
        end,
    })
    vim.api.nvim_create_autocmd('User', {
        pattern = {
            'BilayerRequestStartedPre',
            'BilayerRequestStarted',
            'BilayerRequestFirstToken',
            'BilayerRequestFinished',
            'BilayerSuggestionAccepted',
            'BilayerPreviewChanged',
            'BilayerNextEditChanged',
            'BilayerFocusChanged',
        },
        group = group,
        callback = function()
            self:sync_timer()
            refresh_statusline()
        end,
    })

    vim.api.nvim_create_autocmd('VimLeavePre', {
        group = group,
        callback = function()
            self:stop_timer()
        end,
    })
end

---Render the lualine status string.
---@return string?
function M:update_status()
    local now = vim.uv.now()
    local state = self:current_state(now)

    if state == 'idle' and not self.options.display_on_idle then
        self:stop_timer()
        return nil
    end

    self:sync_timer()

    local compact_width = self.options.compact_width or 100
    local is_compact = compact_width > 0 and vim.o.columns < compact_width and self.options.compact_show ~= nil
    local segments = (is_compact and self.options.compact_show) or self.options.show or default_options.show

    local lead = {}
    local metrics = {}

    for _, seg in ipairs(segments) do
        local text = self:format_segment(seg, state, now)
        if text and text ~= '' then
            if seg == 'status' or seg == 'name' then
                lead[#lead + 1] = text
            else
                metrics[#metrics + 1] = text
            end
        end
    end

    local head = table.concat(lead, ' ')
    local tail = table.concat(metrics, self.options.metric_separator or ' · ')

    local out
    if head ~= '' and tail ~= '' then
        out = head .. ' ' .. tail
    elseif head ~= '' then
        out = head
    elseif tail ~= '' then
        out = tail
    else
        return nil
    end

    if self.options.stable_width ~= false then
        local key = is_compact and 'compact' or 'full'
        local w = vim.fn.strdisplaywidth(out)
        local min_w = is_compact and 0 or (self.options.min_width or 0)
        local target = math.max(min_w, self._stable_width[key] or 0, w)
        self._stable_width[key] = target
        out = pad_right(out, target)
    end

    return out
end

return M
