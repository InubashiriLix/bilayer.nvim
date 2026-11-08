local api = vim.api
local context = require 'bilayer.duet.context'
local edits = require 'bilayer.duet.edits'
local preview = require 'bilayer.duet.preview'
local utils = require 'bilayer.duet.utils'
local shared_utils = require 'bilayer.utils'

local M = {}

M.augroup = api.nvim_create_augroup('BilayerDuet', { clear = true })

local internal = {
    states = {},
    request_seq = 0,
    timer = nil,
    repair_in_flight = false,
}

local function stop_timer()
    if internal.timer and not internal.timer:is_closing() then
        internal.timer:stop()
        internal.timer:close()
        internal.timer = nil
    end
end

local function get_state(bufnr)
    local state = internal.states[bufnr]
    if not state then
        state = {}
        internal.states[bufnr] = state
    end

    return state
end

local function clear_state(bufnr, state)
    state = state or get_state(bufnr)
    preview.clear(bufnr, state)
    state.pending_seq = nil
    state.changedtick = nil
    state.range = nil
    state.original_lines = nil
    state.proposed_lines = nil
    state.proposed_cursor = nil
end

local function current_provider()
    return require('bilayer').config.duet.provider
end

---@param opts? { flush_timeout?: integer, context_lines?: integer, diagnostic?: vim.Diagnostic, on_done?: fun() } flush_timeout bounds the recent-edits wait in milliseconds; defaults to recent_edits.flush_timeout. The other fields are passed to the context builder. on_done runs once the request settles, whether or not it produced a preview.
local function predict(opts)
    stop_timer()

    local bufnr = api.nvim_get_current_buf()
    local state = get_state(bufnr)

    clear_state(bufnr, state)

    -- With recent_edits.enabled = 'lazy' the recorder is set up on the first
    -- prediction rather than at plugin setup, so users who never invoke duet
    -- pay nothing for it. No-op when already set up or disabled.
    edits.ensure_setup()

    -- Record edits made since the last idle flush so the freshest burst is
    -- part of the prompt's recent-edits history; wait (bounded) for the
    -- in-flight diffs so the history is as fresh as possible.
    edits.flush(bufnr, { wait = true, timeout = opts and opts.flush_timeout })

    local current_context = context.build(bufnr, opts)
    local provider_name = current_provider()
    local ok, backend = pcall(require, 'bilayer.duet.backends.' .. provider_name)

    if not ok then
        utils.notify('Bilayer duet provider is not supported: ' .. provider_name, 'error', vim.log.levels.ERROR)
        return
    end

    internal.request_seq = internal.request_seq + 1
    local request_seq = internal.request_seq
    state.pending_seq = request_seq

    utils.notify('Bilayer duet started', 'verbose', vim.log.levels.INFO)

    backend.complete(current_context, function(text)
        vim.schedule(function()
            local function apply_result()
                if not api.nvim_buf_is_loaded(bufnr) or state.pending_seq ~= request_seq then
                    return
                end

                state.pending_seq = nil

                if not text then
                    return
                end

                if utils.get_changedtick(bufnr) ~= current_context.changedtick then
                    utils.notify(
                        'Bilayer duet result arrived after the buffer changed; discarded stale preview.',
                        'verbose',
                        vim.log.levels.INFO
                    )
                    return
                end

                local parsed, err = utils.parse_duet_response(text, current_context)
                if not parsed then
                    utils.notify('Bilayer duet returned invalid output: ' .. err, 'warn', vim.log.levels.WARN)
                    return
                end

                state.changedtick = current_context.changedtick
                state.range = current_context.range
                state.original_lines = current_context.original_lines
                state.proposed_lines = parsed.lines
                state.proposed_cursor = parsed.cursor

                preview.render(bufnr, state)
            end

            apply_result()

            if opts and opts.on_done then
                opts.on_done()
            end
        end)
    end)
end

local function apply()
    local bufnr = api.nvim_get_current_buf()
    local state = get_state(bufnr)

    if not state.proposed_lines or not state.range or not state.proposed_cursor then
        utils.notify('No Bilayer duet prediction to apply.', 'warn', vim.log.levels.WARN)
        return
    end

    if utils.get_changedtick(bufnr) ~= state.changedtick then
        clear_state(bufnr, state)
        utils.notify('Bilayer duet prediction is stale and has been discarded.', 'warn', vim.log.levels.WARN)
        return
    end

    api.nvim_buf_set_lines(bufnr, state.range.start_row, state.range.end_row, false, state.proposed_lines)

    local target_row = state.range.start_row + state.proposed_cursor.row_offset + 1
    local target_line = api.nvim_buf_get_lines(bufnr, target_row - 1, target_row, false)[1] or ''
    local target_col = math.min(state.proposed_cursor.col, #target_line)

    api.nvim_win_set_cursor(0, { target_row, target_col })

    clear_state(bufnr, state)
end

local function dismiss()
    stop_timer()
    local bufnr = api.nvim_get_current_buf()
    clear_state(bufnr, get_state(bufnr))
end

--- Repair the diagnostic on the cursor line, or the nearest one in the buffer.
local function repair()
    local config = require('bilayer').config.duet
    if not config.repair.enable then
        utils.notify('Bilayer duet repair is disabled.', 'warn', vim.log.levels.WARN)
        return
    end

    if internal.repair_in_flight then
        utils.notify('Bilayer duet is already repairing a diagnostic.', 'warn', vim.log.levels.WARN)
        return
    end

    local bufnr = api.nvim_get_current_buf()
    local cursor_line = api.nvim_win_get_cursor(0)[1] - 1
    local diagnostics = vim.diagnostic.get(bufnr, {
        severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
    })

    local target
    local nearest
    local nearest_distance
    for _, diagnostic in ipairs(diagnostics) do
        if diagnostic.lnum <= cursor_line and cursor_line <= diagnostic.end_lnum then
            target = diagnostic
            break
        end

        local distance
        if diagnostic.end_lnum < cursor_line then
            distance = cursor_line - diagnostic.end_lnum
        else
            distance = diagnostic.lnum - cursor_line
        end

        if
            not nearest_distance
            or distance < nearest_distance
            or (distance == nearest_distance and diagnostic.lnum > cursor_line and nearest.lnum < cursor_line)
        then
            nearest = diagnostic
            nearest_distance = distance
        end
    end

    target = target or nearest
    if not target then
        utils.notify('Bilayer duet found no diagnostic to repair.', 'warn', vim.log.levels.WARN)
        return
    end

    internal.repair_in_flight = true
    api.nvim_echo({ { 'Bilayer: repairing diagnostics…', 'WarningMsg' } }, false, {})

    -- A backend that never answers would keep the echo on screen and leave the
    -- repair key ignored for the rest of the session.
    local unanswered = vim.defer_fn(function()
        if not internal.repair_in_flight then
            return
        end

        internal.repair_in_flight = false
        api.nvim_echo({ { '' } }, false, {})
        utils.notify('Bilayer duet stopped waiting for an answer', 'warn', vim.log.levels.WARN)
    end, require('bilayer').config.unanswered_timeout_ms)

    predict {
        diagnostic = target,
        on_done = function()
            if unanswered and not unanswered:is_closing() then
                unanswered:stop()
                unanswered:close()
            end

            internal.repair_in_flight = false
            api.nvim_echo({ { '' } }, false, {})
        end,
    }
end

---Debounced automatic prediction: each text change restarts the timer, so a
---prediction only fires after the configured idle gap. The guards run at
---fire time because the buffer, mode, or completion menu may have changed
---during the delay.
---@param bufnr integer
local function schedule(bufnr)
    stop_timer()

    local config = require('bilayer').config

    internal.timer = vim.defer_fn(function()
        if
            bufnr ~= api.nvim_get_current_buf()
            or not api.nvim_buf_is_loaded(bufnr)
            or vim.bo[bufnr].buftype ~= ''
            or not vim.bo[bufnr].modifiable
            or shared_utils.completion_menu_visible()
            or not shared_utils.run_hooks_until_failure(config.duet.auto_trigger.enable_predicates)
        then
            return
        end

        predict { flush_timeout = config.duet.auto_trigger.flush_timeout }
    end, config.duet.auto_trigger.debounce)
end

---@param info { buf: integer }
local function on_text_changed(info)
    local state = internal.states[info.buf]
    if state then
        clear_state(info.buf, state)
    end

    if vim.b[info.buf].bilayer_duet_auto_trigger then
        schedule(info.buf)
    end
end

local action = {
    predict = predict,
    apply = apply,
    dismiss = dismiss,
    repair = repair,
    is_visible = function()
        local bufnr = api.nvim_get_current_buf()
        local state = get_state(bufnr)
        return preview.is_visible(bufnr, state)
    end,
    enable_auto_trigger = function()
        vim.b.bilayer_duet_auto_trigger = true
        vim.notify('Bilayer Duet auto trigger enabled', vim.log.levels.INFO)
    end,
    disable_auto_trigger = function()
        vim.b.bilayer_duet_auto_trigger = false
        vim.notify('Bilayer Duet auto trigger disabled', vim.log.levels.INFO)
    end,
    toggle_auto_trigger = function()
        vim.b.bilayer_duet_auto_trigger = not vim.b.bilayer_duet_auto_trigger
        vim.notify(
            'Bilayer Duet auto trigger ' .. (vim.b.bilayer_duet_auto_trigger and 'enabled' or 'disabled'),
            vim.log.levels.INFO
        )
    end,
}

M.action = action

--- Return a short statusline hint for the current buffer, or an empty string.
---@return string
function M.hint()
    local repair = require('bilayer').config.duet.repair
    if not repair.enable or not repair.hint then
        return ''
    end

    local diagnostics = vim.diagnostic.get(api.nvim_get_current_buf(), {
        severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
    })
    if #diagnostics == 0 then
        return ''
    end
    return ('%d error%s'):format(#diagnostics, #diagnostics == 1 and '' or 's')
end

---Whether the key starts with a character people type in insert mode.
---
---Such a key waits for the rest of the mapping before the character itself
---reaches the buffer, so it is bound in normal mode only.
---@param key string
---@return boolean
local function starts_with_typed_char(key)
    local expanded = key:gsub('<[Ll]eader>', function()
        return vim.g.mapleader or '\\'
    end)
    expanded = expanded:gsub('<[Ll]ocal[Ll]eader>', function()
        return vim.g.maplocalleader or '\\'
    end)

    return expanded:sub(1, 1) ~= '<'
end

function M.setup()
    api.nvim_clear_autocmds { group = M.augroup }

    local config = require('bilayer').config

    if type(config.duet.repair.keymap) == 'string' then
        vim.keymap.set('n', config.duet.repair.keymap, repair, {
            desc = 'Bilayer duet repair',
        })

        -- The key works from insert mode too, where the error worth repairing
        -- is usually noticed. A key that starts with a character people type
        -- stays out of insert mode, where it would hold that character back
        -- while the editor waits for the rest of the mapping.
        if not starts_with_typed_char(config.duet.repair.keymap) then
            vim.keymap.set('i', config.duet.repair.keymap, repair, {
                desc = 'Bilayer duet repair',
            })
        end
    end

    if #config.duet.auto_trigger.auto_trigger_ft > 0 then
        api.nvim_create_autocmd('FileType', {
            pattern = config.duet.auto_trigger.auto_trigger_ft,
            callback = function()
                if not vim.tbl_contains(config.duet.auto_trigger.auto_trigger_ignore_ft, vim.bo.ft) then
                    vim.b.bilayer_duet_auto_trigger = true
                end
            end,
            group = M.augroup,
            desc = '[bilayer.duet] filetype auto trigger',
        })
    end

    api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, {
        group = M.augroup,
        callback = on_text_changed,
        desc = '[bilayer.duet] clear preview and schedule auto trigger on text change',
    })

    api.nvim_create_autocmd('BufLeave', {
        group = M.augroup,
        callback = function(info)
            preview.hide_hint()
            require('bilayer.virtualtext').show_current_line_blame('preview:' .. info.buf)
        end,
        desc = '[bilayer.duet] put the current-line blame back when the preview buffer is left',
    })

    api.nvim_create_autocmd('BufEnter', {
        group = M.augroup,
        callback = function(info)
            local state = internal.states[info.buf]
            if state and preview.is_visible(info.buf, state) then
                preview.render(info.buf, state)
            end
        end,
        desc = '[bilayer.duet] draw the preview again when its buffer comes back',
    })

    api.nvim_create_autocmd('BufWipeout', {
        group = M.augroup,
        callback = function(info)
            internal.states[info.buf] = nil
            preview.hide_hint()
            require('bilayer.virtualtext').show_current_line_blame('preview:' .. info.buf)
        end,
        desc = '[bilayer.duet] clear state on buf wipeout',
    })

    edits.setup()
end

return M
