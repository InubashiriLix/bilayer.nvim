local api = vim.api
local context = require 'bilayer.interweave.context'
local edits = require 'bilayer.interweave.edits'
local preview = require 'bilayer.interweave.preview'
local utils = require 'bilayer.interweave.utils'
local shared_utils = require 'bilayer.utils'
local routes = require 'bilayer.ai_routes'

local M = {}

---Write `proposed` over the range, skipping rows that already match.
---@param bufnr integer
---@param start_row integer 0-based, inclusive
---@param end_row integer 0-based, exclusive
---@param proposed string[]
---@return boolean applied
function M._apply_lines(bufnr, start_row, end_row, proposed)
    local current = api.nvim_buf_get_lines(bufnr, start_row, end_row, false)
    if vim.deep_equal(current, proposed) then
        return true
    end

    local prefix = 0
    while prefix < #current and prefix < #proposed and current[prefix + 1] == proposed[prefix + 1] do
        prefix = prefix + 1
    end
    local suffix = 0
    while
        suffix < #current - prefix
        and suffix < #proposed - prefix
        and current[#current - suffix] == proposed[#proposed - suffix]
    do
        suffix = suffix + 1
    end
    local replacement = {}
    for index = prefix + 1, #proposed - suffix do
        replacement[#replacement + 1] = proposed[index]
    end
    api.nvim_buf_set_lines(bufnr, start_row + prefix, end_row - suffix, false, replacement)

    local applied = api.nvim_buf_get_lines(bufnr, start_row, start_row + #proposed, false)
    if not vim.deep_equal(applied, proposed) then
        api.nvim_buf_set_lines(bufnr, start_row, start_row + #proposed, false, current)
        return false
    end
    return true
end

M.augroup = api.nvim_create_augroup('BilayerInterweave', { clear = true })

local internal = {
    states = {},
    request_seq = 0,
    timer = nil,
    repair_in_flight = false,
}

local function stop_timer()
    local timer = internal.timer
    internal.timer = nil
    if timer and not timer:is_closing() then
        timer:stop()
        timer:close()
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
    local had_repair = state.is_repair == true
    preview.clear(bufnr, state)
    state.pending_seq = nil
    state.changedtick = nil
    state.range = nil
    state.original_lines = nil
    state.proposed_lines = nil
    state.proposed_cursor = nil
    state.next_edit_snapshot = nil
    state.next_edit_sign = nil
    state.next_edit_inline_diff = nil
    state.is_repair = nil
    state.first_hunk_row = nil
    state.jump_cue_extmark_id = nil
    state.queued_sign_ids = nil
    state.on_accept = nil
    if had_repair then
        pcall(api.nvim_exec_autocmds, 'User', { pattern = 'BilayerNextEditChanged', modeline = false })
    end
end

local function current_provider()
    local config = require 'bilayer'
    local backend = routes.backend_for(config.config, 'interweave', 'interweave')
    return backend or config.config.interweave.provider
end

---@param opts? { flush_timeout?: integer, context_lines?: integer, diagnostic?: vim.Diagnostic, on_done?: fun() } flush_timeout bounds the recent-edits wait in milliseconds; defaults to recent_edits.flush_timeout. The other fields are passed to the context builder. on_done runs once the request settles, whether or not it produced a preview.
local function predict(opts)
    local next_edit = package.loaded['bilayer.next_edit']
    if next_edit then
        next_edit.cancel()
    end
    stop_timer()

    local bufnr = api.nvim_get_current_buf()
    local state = get_state(bufnr)

    clear_state(bufnr, state)

    -- With recent_edits.enabled = 'lazy' the recorder is set up on the first
    -- prediction rather than at plugin setup, so users who never invoke interweave
    -- pay nothing for it. No-op when already set up or disabled.
    edits.ensure_setup()

    -- Record edits made since the last idle flush so the freshest burst is
    -- part of the prompt's recent-edits history; wait (bounded) for the
    -- in-flight diffs so the history is as fresh as possible.
    edits.flush(bufnr, { wait = true, timeout = opts and opts.flush_timeout })

    local current_context = context.build(bufnr, opts)
    local route = opts and opts.provider and nil or routes.resolve(require('bilayer').config, 'interweave')
    current_context.request = current_context.request or {}
    current_context.request.route = route
    local provider_name = (opts and opts.provider) or current_provider()
    local ok, backend = pcall(require, 'bilayer.interweave.backends.' .. provider_name)

    if not ok then
        utils.notify('Bilayer interweave provider is not supported: ' .. provider_name, 'error', vim.log.levels.ERROR)
        return
    end

    internal.request_seq = internal.request_seq + 1
    local request_seq = internal.request_seq
    state.pending_seq = request_seq

    utils.notify('Bilayer interweave started', 'verbose', vim.log.levels.INFO)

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
                        'Bilayer interweave result arrived after the buffer changed; discarded stale preview.',
                        'verbose',
                        vim.log.levels.INFO
                    )
                    return
                end

                local parsed, err = utils.parse_interweave_response(text, current_context)
                if not parsed then
                    utils.notify('Bilayer interweave returned invalid output: ' .. err, 'warn', vim.log.levels.WARN)
                    return
                end

                state.changedtick = current_context.changedtick
                state.range = current_context.range
                state.original_lines = current_context.original_lines
                state.proposed_lines = parsed.lines
                state.proposed_cursor = parsed.cursor
                if opts and opts.diagnostic then
                    state.is_repair = true
                    state.next_edit_inline_diff = true
                    state.next_edit_sign = {
                        enable = true,
                        text = '✦',
                        hl_group = 'BilayerNextEditSign',
                        priority = 20,
                    }
                end

                preview.render(bufnr, state)
                if state.is_repair then
                    pcall(api.nvim_exec_autocmds, 'User', { pattern = 'BilayerNextEditChanged', modeline = false })
                end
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
        utils.notify('No Bilayer interweave prediction to apply.', 'warn', vim.log.levels.WARN)
        return
    end

    if utils.get_changedtick(bufnr) ~= state.changedtick then
        clear_state(bufnr, state)
        utils.notify('Bilayer interweave prediction is stale and has been discarded.', 'warn', vim.log.levels.WARN)
        return
    end

    if state.next_edit_snapshot then
        local valid = require('bilayer.next_edit').current(state.next_edit_snapshot)
        if not valid then
            clear_state(bufnr, state)
            utils.notify('Bilayer edit prediction is no longer valid.', 'warn', vim.log.levels.WARN)
            return
        end
    end

    local on_accept = state.on_accept
    local was_repair = state.is_repair == true
    local keep_cursor = state.next_edit_snapshot ~= nil
    if keep_cursor then
        -- Seal an undo boundary so each applied hunk can be undone in one step.
        pcall(function()
            vim.o.undolevels = vim.o.undolevels
        end)
    end
    if not M._apply_lines(bufnr, state.range.start_row, state.range.end_row, state.proposed_lines) then
        clear_state(bufnr, state)
        utils.notify('Bilayer could not apply the prediction cleanly, so it was discarded.', 'warn')
        return
    end

    if not keep_cursor then
        local target_row =
            math.min(state.range.start_row + state.proposed_cursor.row_offset + 1, api.nvim_buf_line_count(bufnr))
        local target_line = api.nvim_buf_get_lines(bufnr, target_row - 1, target_row, false)[1] or ''
        local target_col = math.min(state.proposed_cursor.col, #target_line)
        api.nvim_win_set_cursor(0, { target_row, target_col })
    end

    clear_state(bufnr, state)
    if on_accept then
        on_accept()
    elseif was_repair then
        local ne_cfg = require('bilayer').config.next_edit
        if ne_cfg and ne_cfg.enable then
            pcall(function()
                require('bilayer.next_edit').on_fim_accepted(bufnr)
            end)
        end
    end
end

local function dismiss()
    local next_edit = package.loaded['bilayer.next_edit']
    if next_edit then
        next_edit.cancel()
    end
    stop_timer()
    local bufnr = api.nvim_get_current_buf()
    clear_state(bufnr, get_state(bufnr))
end

--- Repair the diagnostic on the cursor line, or the nearest one in the buffer.
local function repair()
    local config = require('bilayer').config.interweave
    if not config.repair.enable then
        utils.notify('Bilayer interweave repair is disabled.', 'warn', vim.log.levels.WARN)
        return
    end

    if internal.repair_in_flight then
        utils.notify('Bilayer interweave is already repairing a diagnostic.', 'warn', vim.log.levels.WARN)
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
        utils.notify('Bilayer interweave found no diagnostic to repair.', 'warn', vim.log.levels.WARN)
        return
    end

    internal.repair_in_flight = true
    api.nvim_echo({ { 'Bilayer: repairing diagnostics…', 'WarningMsg' } }, false, {})
    pcall(api.nvim_exec_autocmds, 'User', { pattern = 'BilayerNextEditChanged', modeline = false })

    -- A backend that never answers would keep the echo on screen and leave the
    -- repair key ignored for the rest of the session.
    local unanswered = vim.defer_fn(function()
        if not internal.repair_in_flight then
            return
        end

        internal.repair_in_flight = false
        api.nvim_echo({ { '' } }, false, {})
        pcall(api.nvim_exec_autocmds, 'User', { pattern = 'BilayerNextEditChanged', modeline = false })
        utils.notify('Bilayer interweave stopped waiting for an answer', 'warn', vim.log.levels.WARN)
    end, require('bilayer').config.unanswered_timeout_ms)

    predict {
        diagnostic = target,
        provider = require('bilayer').config.interweave.repair.provider,
        on_done = function()
            if unanswered and not unanswered:is_closing() then
                unanswered:stop()
                unanswered:close()
            end

            internal.repair_in_flight = false
            api.nvim_echo({ { '' } }, false, {})
            pcall(api.nvim_exec_autocmds, 'User', { pattern = 'BilayerNextEditChanged', modeline = false })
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

    local scheduled
    scheduled = vim.defer_fn(function()
        if internal.timer ~= scheduled then
            return
        end
        internal.timer = nil
        if
            bufnr ~= api.nvim_get_current_buf()
            or not api.nvim_buf_is_loaded(bufnr)
            or not vim.b[bufnr].bilayer_interweave_auto_trigger
            or vim.bo[bufnr].buftype ~= ''
            or not vim.bo[bufnr].modifiable
            or shared_utils.completion_menu_visible()
            or not shared_utils.run_hooks_until_failure(config.interweave.auto_trigger.enable_predicates)
        then
            return
        end

        predict { flush_timeout = config.interweave.auto_trigger.flush_timeout }
    end, config.interweave.auto_trigger.debounce)
    internal.timer = scheduled
end

---@param info { buf: integer }
local function on_text_changed(info)
    local state = internal.states[info.buf]
    if state then
        clear_state(info.buf, state)
    end

    local next_edit = require('bilayer').config.next_edit
    if
        vim.b[info.buf].bilayer_interweave_auto_trigger
        and not (next_edit and next_edit.enable and next_edit.auto_trigger)
    then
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
        vim.b.bilayer_interweave_auto_trigger = true
        vim.notify('Bilayer Interweave auto trigger enabled', vim.log.levels.INFO)
    end,
    disable_auto_trigger = function()
        vim.b.bilayer_interweave_auto_trigger = false
        stop_timer()
        vim.notify('Bilayer Interweave auto trigger disabled', vim.log.levels.INFO)
    end,
    toggle_auto_trigger = function()
        vim.b.bilayer_interweave_auto_trigger = not vim.b.bilayer_interweave_auto_trigger
        if not vim.b.bilayer_interweave_auto_trigger then
            stop_timer()
        end
        vim.notify(
            'Bilayer Interweave auto trigger ' .. (vim.b.bilayer_interweave_auto_trigger and 'enabled' or 'disabled'),
            vim.log.levels.INFO
        )
    end,
}

M.action = action

---Show a validated full-file edit prediction in the interweave preview.
---@param snapshot table
---@param prediction table
---@param on_accept? fun()
---@return boolean
function M.present(snapshot, prediction, on_accept)
    if
        prediction.none
        or snapshot.bufnr ~= api.nvim_get_current_buf()
        or not require('bilayer.next_edit').current(snapshot)
    then
        return false
    end

    stop_timer()
    local state = get_state(snapshot.bufnr)
    clear_state(snapshot.bufnr, state)
    state.changedtick = snapshot.changedtick
    state.range = prediction.range
    state.original_lines = prediction.original_lines
    state.proposed_lines = prediction.lines
    state.proposed_cursor = prediction.cursor
    state.next_edit_snapshot = snapshot
    local next_edit_ui = require('bilayer').config.next_edit and require('bilayer').config.next_edit.ui
    state.next_edit_sign = next_edit_ui and next_edit_ui.sign or nil
    state.next_edit_inline_diff = not (next_edit_ui and next_edit_ui.inline_diff == false)
    state.first_hunk_row = prediction.first_row
    state.on_accept = on_accept
    preview.render(snapshot.bufnr, state)
    return true
end

---@return boolean
function M.is_repairing()
    return internal.repair_in_flight == true
end

---@param bufnr? integer
---@return boolean
function M.is_repair_visible(bufnr)
    bufnr = bufnr or api.nvim_get_current_buf()
    local state = internal.states[bufnr]
    return state ~= nil and state.is_repair == true and preview.is_visible(bufnr, state)
end

---@param bufnr? integer
---@return integer?
function M.first_hunk_row(bufnr)
    bufnr = bufnr or api.nvim_get_current_buf()
    local state = internal.states[bufnr]
    if not state then
        return nil
    end
    return state.first_hunk_row or preview.first_hunk_row(state)
end

---@param bufnr? integer
---@param target_row integer
---@param key_label? string
---@param icon? string
function M.render_jump_cue(bufnr, target_row, key_label, icon)
    bufnr = bufnr or api.nvim_get_current_buf()
    local state = internal.states[bufnr]
    if state then
        preview.render_jump_cue(bufnr, state, target_row, key_label, icon)
    end
end

---@param bufnr? integer
function M.clear_jump_cue(bufnr)
    bufnr = bufnr or api.nvim_get_current_buf()
    local state = internal.states[bufnr]
    if state then
        preview.clear_jump_cue(bufnr, state)
    end
end

---@param bufnr? integer
---@param rows integer[]
---@param sign_cfg? table
function M.render_queued_signs(bufnr, rows, sign_cfg)
    bufnr = bufnr or api.nvim_get_current_buf()
    local state = internal.states[bufnr]
    if state then
        preview.render_queued_signs(bufnr, state, rows, sign_cfg)
    end
end

---@param bufnr? integer
function M.clear_queued_signs(bufnr)
    bufnr = bufnr or api.nvim_get_current_buf()
    local state = internal.states[bufnr]
    if state then
        preview.clear_queued_signs(bufnr, state)
    end
end

--- Return a short statusline hint for the current buffer, or an empty string.
---@return string
function M.hint()
    local repair = require('bilayer').config.interweave.repair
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

function M.setup()
    stop_timer()
    api.nvim_clear_autocmds { group = M.augroup }

    local config = require('bilayer').config

    if type(config.interweave.repair.keymap) == 'string' then
        vim.keymap.set('n', config.interweave.repair.keymap, repair, {
            desc = 'Bilayer interweave repair',
        })

        -- The key works from insert mode too, where the error worth repairing
        -- is usually noticed. A key that starts with a character people type
        -- stays out of insert mode, where it would hold that character back
        -- while the editor waits for the rest of the mapping.
        if not shared_utils.starts_with_typed_char(config.interweave.repair.keymap) then
            vim.keymap.set('i', config.interweave.repair.keymap, repair, {
                desc = 'Bilayer interweave repair',
            })
        end
    end

    if #config.interweave.auto_trigger.auto_trigger_ft > 0 then
        api.nvim_create_autocmd('FileType', {
            pattern = config.interweave.auto_trigger.auto_trigger_ft,
            callback = function()
                if not vim.tbl_contains(config.interweave.auto_trigger.auto_trigger_ignore_ft, vim.bo.ft) then
                    vim.b.bilayer_interweave_auto_trigger = true
                end
            end,
            group = M.augroup,
            desc = '[bilayer.interweave] filetype auto trigger',
        })
    end

    api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, {
        group = M.augroup,
        callback = on_text_changed,
        desc = '[bilayer.interweave] clear preview and schedule auto trigger on text change',
    })

    api.nvim_create_autocmd('BufLeave', {
        group = M.augroup,
        callback = function(info)
            preview.hide_hint()
            require('bilayer.virtualtext').show_current_line_blame('preview:' .. info.buf)
        end,
        desc = '[bilayer.interweave] put the current-line blame back when the preview buffer is left',
    })

    api.nvim_create_autocmd('BufEnter', {
        group = M.augroup,
        callback = function(info)
            local state = internal.states[info.buf]
            if
                state
                and state.next_edit_snapshot
                and not require('bilayer.next_edit').current(state.next_edit_snapshot)
            then
                clear_state(info.buf, state)
            elseif state and preview.is_visible(info.buf, state) then
                preview.render(info.buf, state)
            end
        end,
        desc = '[bilayer.interweave] draw the preview again when its buffer comes back',
    })

    api.nvim_create_autocmd('BufWipeout', {
        group = M.augroup,
        callback = function(info)
            internal.states[info.buf] = nil
            preview.hide_hint()
            require('bilayer.virtualtext').show_current_line_blame('preview:' .. info.buf)
        end,
        desc = '[bilayer.interweave] clear state on buf wipeout',
    })

    edits.setup()
end

return M
