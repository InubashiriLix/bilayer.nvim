local api = vim.api
local situation = require 'bilayer.next_edit.situation'
local routes = require 'bilayer.ai_routes'
local M = {}
local pending
local timer
local idle_job
local generation = 0
local accepted
local active_cross_file
local pending_file_targets = {}
local active_queue
local applying_hunk = false
local last_applied
local insert_enter_ticks = {}
local dismissed_signatures = {}
local consecutive_dismisses = 0
local jumping = false
local last_diagnostic_at = 0
local registered_keymaps = {}
local phase = 'idle'
local activity_ns = api.nvim_create_namespace 'bilayer.next_edit.activity'
local activity_state = {
    timer = nil,
    bufnr = nil,
    extmark_id = nil,
    visible = false,
}

local function emit_state_changed()
    pcall(api.nvim_exec_autocmds, 'User', { pattern = 'BilayerNextEditChanged', modeline = false })
end

local function clear_activity_hint()
    if activity_state.timer then
        if not activity_state.timer:is_closing() then
            activity_state.timer:stop()
            activity_state.timer:close()
        end
        activity_state.timer = nil
    end
    if activity_state.bufnr and activity_state.extmark_id and api.nvim_buf_is_valid(activity_state.bufnr) then
        pcall(api.nvim_buf_del_extmark, activity_state.bufnr, activity_ns, activity_state.extmark_id)
    end
    activity_state.bufnr = nil
    activity_state.extmark_id = nil
    activity_state.visible = false
end

---@param bufnr integer
---@param label string
local function render_activity_hint(bufnr, label)
    if bufnr ~= api.nvim_get_current_buf() or not api.nvim_buf_is_loaded(bufnr) then
        return
    end
    local cursor = api.nvim_win_get_cursor(0)
    local row0 = math.max(0, cursor[1] - 1)
    activity_state.bufnr = bufnr
    activity_state.extmark_id = api.nvim_buf_set_extmark(bufnr, activity_ns, row0, 0, {
        id = activity_state.extmark_id,
        virt_text = { { ('  ✦✧· %s…'):format(label), 'Comment' } },
        virt_text_pos = 'eol',
        hl_mode = 'combine',
    })
    activity_state.visible = true
end

---@param bufnr integer
---@param label string
---@param opts table
local function arm_activity_hint(bufnr, label, opts)
    clear_activity_hint()
    local cfg = opts.ui and opts.ui.inline_activity
    if cfg and cfg.enable == false then
        return
    end
    local delay = (cfg and cfg.delay_ms) or 250
    activity_state.bufnr = bufnr
    activity_state.timer = vim.defer_fn(function()
        activity_state.timer = nil
        if pending and pending.snapshot and pending.snapshot.bufnr == bufnr then
            local cur_label = phase == 'think' and 'NE think' or label
            render_activity_hint(bufnr, cur_label)
        end
    end, delay)
end

local function record_dismissed(sig)
    if not sig then
        return
    end
    local count = 0
    for _ in pairs(dismissed_signatures) do
        count = count + 1
        if count >= 128 then
            dismissed_signatures = {}
            break
        end
    end
    dismissed_signatures[sig] = true
end

---@param path string
---@param edit table?
---@return string?
local function edit_signature(path, edit)
    if type(edit) ~= 'table' then
        return nil
    end
    local key = edit.old or edit.anchor or ''
    local val = edit.new or edit.text or ''
    return ('%s\0%s\0%s\0%s'):format(path or '', edit.op or '', key, val)
end

---@param bufnr integer
---@param prediction table
---@param opts table
---@param queue_info? { index: integer, total: integer }
local function maybe_render_jump_cue(bufnr, prediction, opts, queue_info)
    local cue_cfg = opts.ui and opts.ui.jump_cue
    if not cue_cfg or cue_cfg.enable == false or not prediction.first_row then
        return
    end
    local win = vim.fn.bufwinid(bufnr)
    if win == -1 then
        return
    end
    local cur_row = api.nvim_win_get_cursor(win)[1]
    local min_dist = cue_cfg.min_distance or 5
    local top = vim.fn.line('w0', win)
    local bot = vim.fn.line('w$', win)
    local offscreen = prediction.first_row < top or prediction.first_row > bot
    if math.abs(cur_row - prediction.first_row) >= min_dist or offscreen then
        local km = opts.keymap or {}
        local key_label = (type(km.jump) == 'string' and km.jump)
            or (type(km.accept_or_jump) == 'string' and km.accept_or_jump)
            or nil
        if queue_info and queue_info.total > 1 then
            key_label = ('%d/%d%s'):format(
                queue_info.index,
                queue_info.total,
                key_label and (' · ' .. key_label) or ''
            )
        end
        require('bilayer.interweave').render_jump_cue(bufnr, prediction.first_row, key_label, cue_cfg.icon)
    end
end
---@class bilayer.NextEditLastRequest
---@field bufnr integer
---@field name string
---@field path string
---@field root string
---@field changedtick integer
---@field history_version integer
---@field row integer
---@field col integer
---@field at number `vim.uv.hrtime()` when the request was sent
---@field failed? boolean Whether the transport returned an error.
local stats = {
    requests = 0,
    cancelled = 0,
    shown = 0,
    accepted = 0,
    undone = 0,
    dismissed = 0,
    stale = 0,
    abstained = 0,
    revert_rejected = 0,
    no_edit = 0,
    fast_path_hits = 0,
    total_latency_ms = 0,
    completed_count = 0,
}
local group = api.nvim_create_augroup('BilayerNextEdit', { clear = true })

---@type bilayer.NextEditLastRequest?
local last_request

local function config()
    return require('bilayer').config.next_edit
end

---Whether the situation gate holds a prediction, recording the reason in stats.
---@param bufnr integer
---@param opts table
---@return boolean
local function situation_holds(bufnr, opts)
    local hold, reason = situation.should_hold(bufnr, opts)
    if hold then
        stats.reason = 'situation:' .. (reason or 'held')
        emit_state_changed()
    end
    return hold
end

---Whether a cursor hold may start a prediction in this buffer.
---@param bufnr integer
---@return boolean
local function prefetch_allowed(bufnr)
    local opts = config()
    if
        not opts.enable
        or not opts.prefetch_on_cursor_hold
        or bufnr ~= api.nvim_get_current_buf()
        or not api.nvim_buf_is_valid(bufnr)
        or not api.nvim_buf_is_loaded(bufnr)
        or vim.bo[bufnr].buftype ~= ''
        or not vim.bo[bufnr].modifiable
        or api.nvim_buf_get_name(bufnr) == ''
    then
        return false
    end
    local cursor = api.nvim_win_get_cursor(0)
    local changedtick = api.nvim_buf_get_changedtick(bufnr)
    if
        last_request
        and last_request.bufnr == bufnr
        and last_request.name == api.nvim_buf_get_name(bufnr)
        and last_request.changedtick == changedtick
        and last_request.history_version == require('bilayer.history').version(last_request.root)
        and last_request.row == cursor[1]
        and last_request.col == cursor[2]
        and not last_request.failed
    then
        local identity = require('bilayer.next_edit.policy').check(bufnr, opts)
        if not identity or (identity.root == last_request.root and identity.path == last_request.path) then
            return false
        end
    end
    local sa = opts.smart_abstain
    if sa and sa.enable and sa.require_signal_on_idle ~= false then
        local diags = vim.diagnostic.get(bufnr, {
            severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
        })
        if #diags == 0 then
            local identity = require('bilayer.next_edit.policy').check(bufnr, opts)
            if not identity then
                return false
            end
            local events = require('bilayer.history').recent({ root = identity.root }, opts.history)
            if not require('bilayer.next_edit.protocol').has_meaningful_history(events) then
                return false
            end
        end
    end
    return last_request == nil or (vim.uv.hrtime() - last_request.at) / 1e6 >= (opts.prefetch_cooldown_ms or 0)
end

local function stop_timer()
    if timer then
        if not timer:is_closing() then
            timer:stop()
            timer:close()
        end
        timer = nil
    end
end

---Invalidate any queued or running prediction.
---@param keep_last_request? boolean
---@param keep_idle_job? boolean
function M.cancel(keep_last_request, keep_idle_job)
    generation = generation + 1
    accepted = nil
    phase = 'idle'
    clear_activity_hint()
    if not keep_last_request then
        last_request = nil
    end
    if idle_job and not keep_idle_job then
        pcall(idle_job.cancel, idle_job)
        idle_job = nil
    end
    stop_timer()
    local active = pending
    pending = nil
    if active then
        if active.timeout and not active.timeout:is_closing() then
            active.timeout:stop()
            active.timeout:close()
        end
        if active.cancel_retrieval then
            pcall(active.cancel_retrieval)
        end
        if active.cancel_lsp_refs then
            pcall(active.cancel_lsp_refs)
        end
        if active.cancel_request then
            pcall(active.cancel_request)
        end
        stats.cancelled = stats.cancelled + 1
        emit_state_changed()
    end
end

---@param bufnr integer
---@param opts table
---@return boolean
local function should_abstain_auto(bufnr, opts)
    local sa = opts.smart_abstain
    if not sa or not sa.enable then
        return false
    end
    if sa.skip_comment_only == false or bufnr ~= api.nvim_get_current_buf() or not api.nvim_buf_is_loaded(bufnr) then
        return false
    end
    local diags = vim.diagnostic.get(bufnr, {
        severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
    })
    if #diags > 0 then
        return false
    end
    local row = api.nvim_win_get_cursor(0)[1]
    local line = api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ''
    local trimmed = vim.trim(line)
    if trimmed == '' then
        return true
    end
    local cs = vim.bo[bufnr].commentstring or ''
    local prefix = vim.trim(cs:match '^(.-)%%s' or '')
    if prefix ~= '' then
        return vim.startswith(trimmed, prefix)
    end
    return trimmed:match '^%-%-' ~= nil
        or trimmed:match '^//' ~= nil
        or trimmed:match '^/%*' ~= nil
        or trimmed:match '^;;' ~= nil
end

---@param bufnr integer
---@param cursor_hold? boolean
---@param sched_opts? { fast?: boolean, delay_ms?: integer }
local function schedule(bufnr, cursor_hold, sched_opts)
    if cursor_hold and not prefetch_allowed(bufnr) then
        return
    end
    local follow_up = accepted
        and accepted.bufnr == bufnr
        and api.nvim_buf_is_loaded(bufnr)
        and accepted.changedtick == api.nvim_buf_get_changedtick(bufnr)
        and accepted
    local opts = config()
    local keep_inflight = pending ~= nil
        and not cursor_hold
        and opts.tolerant_stale ~= false
        and pending.snapshot
        and pending.snapshot.bufnr == bufnr
    if keep_inflight then
        stop_timer()
    else
        M.cancel(nil, cursor_hold)
    end
    if not opts.enable or not (opts.auto_trigger or follow_up or cursor_hold) then
        return
    end
    local is_fast = sched_opts and sched_opts.fast == true
    if not follow_up and not cursor_hold and not is_fast and should_abstain_auto(bufnr, opts) then
        stats.abstained = stats.abstained + 1
        stats.reason = 'abstained'
        return
    end
    local delay = (is_fast and (sched_opts.delay_ms or 60)) or opts.debounce or 600
    if not is_fast and not follow_up and opts.adaptive_tuning ~= false then
        if stats.requests >= 5 and (stats.stale / stats.requests) > 0.4 then
            delay = math.max(200, delay - 150)
        elseif stats.shown >= 5 and (math.max(0, stats.accepted - stats.undone) / stats.shown) < 0.15 then
            delay = delay + 400
        end
    end
    local sa = opts.smart_abstain
    if not follow_up and not is_fast and sa and sa.enable and consecutive_dismisses >= 2 then
        local backoff = (sa.dismiss_backoff_ms or 2000) * (consecutive_dismisses - 1)
        delay = delay + math.min(sa.max_backoff_ms or 8000, backoff)
    end
    accepted = follow_up
    local ticket = generation
    timer = vim.defer_fn(function()
        if ticket ~= generation then
            return
        end
        timer = nil
        if bufnr == api.nvim_get_current_buf() then
            M.predict()
        end
    end, delay)
end

---Check the source snapshot and all retrieved evidence.
---@param snapshot table
---@return boolean
function M.current(snapshot)
    if
        not config().enable
        or (snapshot.runtime_generation ~= nil and snapshot.runtime_generation ~= generation)
        or not require('bilayer.next_edit.protocol').current(snapshot, config())
    then
        return false
    end
    local has_history = snapshot.history_events and #snapshot.history_events > 0
    local has_evidence = snapshot.evidence and #snapshot.evidence > 0
    local has_attention = snapshot.attention_context ~= nil
    if has_history then
        local visible = require('bilayer.history').recent(snapshot, config().history)
        local by_seq = {}
        for _, event in ipairs(visible) do
            by_seq[event.seq] = event
        end
        for _, event in ipairs(snapshot.history_events) do
            if not vim.deep_equal(by_seq[event.seq], event) then
                return false
            end
        end
    end
    if has_evidence then
        local ok, retrieval = pcall(require, 'bilayer.next_edit.retrieval')
        if not ok or not retrieval.current(snapshot.evidence, config()) then
            return false
        end
    end
    if
        has_attention
        and not require('bilayer.next_edit.attention').current(snapshot.attention_context, snapshot, config())
    then
        return false
    end
    -- Recheck the source after validating dependent buffers or files.
    if
        (has_history or has_evidence or has_attention)
        and not require('bilayer.next_edit.protocol').current(snapshot, config())
    then
        return false
    end
    return config().enable and (snapshot.runtime_generation == nil or snapshot.runtime_generation == generation)
end

---@param opts table
---@return boolean
local function present_next_file_target(opts)
    if #pending_file_targets == 0 then
        return false
    end
    local next_target = table.remove(pending_file_targets, 1)
    if next_target and next_target.cross_file then
        local box = require 'bilayer.next_edit.cross_file_box'
        local box_opts = vim.deepcopy((opts.ui and opts.ui.cross_file_box) or {})
        local km = opts.keymap or {}
        box_opts.jump_key = (type(km.jump) == 'string' and km.jump)
            or (type(km.accept_or_jump) == 'string' and km.accept_or_jump)
            or '<A-a>'
        box_opts.dismiss_key = (type(km.dismiss) == 'string' and km.dismiss) or '<A-x>'
        if box.show(next_target, box_opts) then
            active_cross_file = next_target
            stats.shown = stats.shown + 1
            situation.note_shown()
            stats.reason = 'cross_file_preview'
            emit_state_changed()
            return true
        end
    end
    return false
end

---Predict a bounded edit for the current file without applying it.
function M.predict()
    active_queue = nil
    pending_file_targets = {}
    M.cancel()
    local opts = config()
    if not opts.enable or require('bilayer.utils').completion_menu_visible() then
        return
    end
    local bufnr = api.nvim_get_current_buf()
    if situation_holds(bufnr, opts) then
        return
    end

    local protocol = require 'bilayer.next_edit.protocol'
    local history = require 'bilayer.history'
    history.attach(bufnr)
    history.flush(bufnr)
    local snapshot, err = protocol.snapshot(bufnr, opts)
    if not snapshot then
        stats.reason = err
        return
    end
    if opts.triggers and opts.triggers.include_diagnostics ~= false then
        local raw_diags = vim.diagnostic.get(bufnr, {
            severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
        })
        if #raw_diags > 0 then
            table.sort(raw_diags, function(a, b)
                if a.severity ~= b.severity then
                    return a.severity < b.severity
                end
                return a.lnum < b.lnum
            end)
            local max_d = opts.triggers.max_diagnostics or 8
            local diags_out = {}
            for i = 1, math.min(#raw_diags, max_d) do
                local d = raw_diags[i]
                local msg_lines = vim.split(d.message or '', '\n', { plain = true })
                local kept = {}
                for _, l in ipairs(msg_lines) do
                    local t = vim.trim(l)
                    if t ~= '' then
                        kept[#kept + 1] = t
                        if #kept >= 4 then
                            break
                        end
                    end
                end
                diags_out[#diags_out + 1] = {
                    line = d.lnum + 1,
                    severity = d.severity == vim.diagnostic.severity.ERROR and 'error' or 'warn',
                    message = vim.fn.strcharpart(table.concat(kept, ' | '), 0, 400),
                }
            end
            snapshot.diagnostics = diags_out
        end
    end

    require('bilayer.next_edit.cross_file_box').hide()
    active_cross_file = nil
    require('bilayer.interweave').action.dismiss()
    require('bilayer.interweave.backends.common').terminate_all_jobs()
    local ticket = generation
    snapshot.runtime_generation = ticket
    local started = vim.uv.hrtime()
    local events = history.recent(snapshot, opts.history)
    if opts.fast_path and opts.fast_path.enable then
        local ok_fp, fast_path = pcall(require, 'bilayer.next_edit.fast_path')
        if ok_fp then
            local fp_pred = fast_path.predict(snapshot, events, opts)
            fp_pred = fp_pred and protocol.sanitize_prediction(fp_pred, snapshot) or nil
            if fp_pred and not protocol.reverts_recent_history(fp_pred, snapshot) then
                local queue_edits = fp_pred.ordered_edits or fp_pred.edits
                if opts.ui and opts.ui.hunk_queue ~= false and type(queue_edits) == 'table' and #queue_edits > 1 then
                    local filtered = {}
                    for _, edit in ipairs(queue_edits) do
                        local single = protocol.build_single_edit(snapshot.lines, snapshot.cursor, edit, opts)
                        single = single and protocol.sanitize_prediction(single, snapshot) or nil
                        local sig = edit_signature(snapshot.path, edit)
                        if single and (not sig or not dismissed_signatures[sig]) then
                            filtered[#filtered + 1] = edit
                        end
                    end
                    if #filtered > 1 then
                        active_queue = {
                            bufnr = bufnr,
                            path = snapshot.path,
                            edits = filtered,
                            index = 1,
                            total = #filtered,
                        }
                        if M._present_queue_item() then
                            stats.fast_path_hits = stats.fast_path_hits + 1
                            stats.elapsed_ms = (vim.uv.hrtime() - started) / 1e6
                            stats.reason = 'fast_path'
                            emit_state_changed()
                            return
                        end
                        active_queue = nil
                    elseif #filtered == 1 then
                        queue_edits = filtered
                    else
                        queue_edits = {}
                    end
                end
                if type(queue_edits) == 'table' and #queue_edits == 1 then
                    local single_pred =
                        protocol.build_single_edit(snapshot.lines, snapshot.cursor, queue_edits[1], opts)
                    single_pred = single_pred and protocol.sanitize_prediction(single_pred, snapshot) or nil
                    local sig = edit_signature(snapshot.path, queue_edits[1])
                    if single_pred and (not sig or not dismissed_signatures[sig]) then
                        local before_lines = vim.deepcopy(snapshot.lines)
                        local shown = require('bilayer.interweave').present(snapshot, single_pred, function()
                            consecutive_dismisses = 0
                            stats.accepted = stats.accepted + 1
                            situation.note_accepted()
                            last_applied = { bufnr = bufnr, before = before_lines, sig = sig }
                            history.flush(bufnr)
                            emit_state_changed()
                        end)
                        if shown then
                            maybe_render_jump_cue(bufnr, single_pred, opts)
                            stats.fast_path_hits = stats.fast_path_hits + 1
                            stats.shown = stats.shown + 1
                            situation.note_shown()
                            stats.elapsed_ms = (vim.uv.hrtime() - started) / 1e6
                            stats.reason = 'fast_path'
                            emit_state_changed()
                            return
                        end
                    end
                end
            end
        end
    end
    snapshot.history_seq = 0
    for _, event in ipairs(events) do
        snapshot.history_seq = math.max(snapshot.history_seq, event.seq)
    end
    local priority_paths
    if opts.working_set and opts.working_set.enable then
        local ok, selection = pcall(function()
            local attention = require 'bilayer.next_edit.attention'
            local recent = opts.attention and opts.attention.enable and attention.collect(snapshot, opts) or nil
            return require('bilayer.next_edit.working_set').select(snapshot, events, recent, opts)
        end)
        if ok and type(selection) == 'table' and selection.state == 'ready' then
            priority_paths = selection.files
        end
    end
    pending = { snapshot = snapshot }
    phase = 'scan'
    arm_activity_hint(bufnr, 'NE scan', opts)
    local active = pending
    active.timeout = vim.defer_fn(function()
        if pending == active then
            if
                last_request
                and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick
            then
                last_request.failed = true
            end
            M.cancel(true)
            stats.reason = 'prediction timed out'
        end
    end, opts.timeout_ms)

    local function complete(text, request_err, metadata)
        if ticket ~= generation or pending ~= active then
            return
        end
        if active.timeout and not active.timeout:is_closing() then
            active.timeout:stop()
            active.timeout:close()
        end
        pending = nil
        phase = 'idle'
        clear_activity_hint()
        stats.elapsed_ms = (vim.uv.hrtime() - started) / 1e6
        stats.total_latency_ms = stats.total_latency_ms + stats.elapsed_ms
        stats.completed_count = stats.completed_count + 1
        stats.metadata = metadata
        if request_err then
            if
                last_request
                and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick
            then
                last_request.failed = true
            end
            stats.reason = request_err
            emit_state_changed()
            return
        end
        local prediction, parse_err
        if api.nvim_get_current_buf() ~= bufnr then
            if
                last_request
                and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick
            then
                last_request.failed = true
            end
            stats.stale = stats.stale + 1
            stats.reason = 'stale prediction'
            emit_state_changed()
            return
        end
        if not M.current(snapshot) then
            if opts.tolerant_stale ~= false then
                local live_snap = protocol.snapshot(bufnr, opts)
                if live_snap then
                    live_snap.history_events = snapshot.history_events
                    live_snap.evidence = snapshot.evidence
                    live_snap.runtime_generation = snapshot.runtime_generation
                    local live_pred = protocol.parse(text, live_snap, opts)
                    live_pred = live_pred and protocol.sanitize_prediction(live_pred, live_snap) or nil
                    if
                        live_pred
                        and not live_pred.none
                        and (live_pred.cross_file or live_pred.first_row ~= live_snap.cursor[1])
                    then
                        snapshot = live_snap
                        prediction = live_pred
                    end
                end
            end
            if not prediction then
                if
                    last_request
                    and last_request.bufnr == snapshot.bufnr
                    and last_request.changedtick == snapshot.changedtick
                then
                    last_request.failed = true
                end
                stats.stale = stats.stale + 1
                stats.reason = 'stale prediction'
                emit_state_changed()
                return
            end
        else
            prediction, parse_err = protocol.parse(text, snapshot, opts)
        end
        if not prediction then
            if
                last_request
                and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick
            then
                last_request.failed = true
            end
            stats.reason = parse_err
            emit_state_changed()
            return
        end
        if prediction.none then
            stats.no_edit = stats.no_edit + 1
            stats.reason = 'no follow-up edit'
            emit_state_changed()
            return
        end
        local sanitize_err
        prediction, sanitize_err = protocol.sanitize_prediction(prediction, snapshot)
        if not prediction then
            stats.no_edit = stats.no_edit + 1
            stats.reason = sanitize_err or 'trivial_edit'
            emit_state_changed()
            return
        end
        if protocol.reverts_recent_history(prediction, snapshot) then
            stats.revert_rejected = stats.revert_rejected + 1
            stats.reason = 'revert_rejected'
            emit_state_changed()
            return
        end
        if situation_holds(bufnr, opts) then
            if
                last_request
                and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick
            then
                last_request.failed = true
            end
            return
        end
        if type(prediction.queued_targets) == 'table' and #prediction.queued_targets > 0 then
            pending_file_targets = vim.deepcopy(prediction.queued_targets)
        end
        if prediction.cross_file then
            local box = require 'bilayer.next_edit.cross_file_box'
            local box_opts = vim.deepcopy((opts.ui and opts.ui.cross_file_box) or {})
            local km = opts.keymap or {}
            box_opts.jump_key = (type(km.jump) == 'string' and km.jump)
                or (type(km.accept_or_jump) == 'string' and km.accept_or_jump)
                or '<A-a>'
            box_opts.dismiss_key = (type(km.dismiss) == 'string' and km.dismiss) or '<A-x>'
            if not box.show(prediction, box_opts) then
                stats.stale = stats.stale + 1
                stats.reason = 'stale prediction'
                emit_state_changed()
                return
            end
            active_cross_file = prediction
            stats.shown = stats.shown + 1
            situation.note_shown()
            stats.reason = 'cross_file_preview'
            emit_state_changed()
            return
        end
        local interweave = require 'bilayer.interweave'
        local queue_edits = prediction.ordered_edits or prediction.edits
        if opts.ui and opts.ui.hunk_queue ~= false and type(queue_edits) == 'table' and #queue_edits > 1 then
            local filtered = {}
            local any_valid = false
            for _, edit in ipairs(queue_edits) do
                local single = protocol.build_single_edit(snapshot.lines, snapshot.cursor, edit, opts)
                single = single and protocol.sanitize_prediction(single, snapshot) or nil
                if single then
                    any_valid = true
                    local sig = edit_signature(snapshot.path, edit)
                    if not sig or not dismissed_signatures[sig] then
                        filtered[#filtered + 1] = edit
                    end
                end
            end
            if not any_valid then
                stats.no_edit = stats.no_edit + 1
                stats.reason = 'trivial_edit'
                emit_state_changed()
                return
            end
            if #filtered == 0 then
                stats.reason = 'dismissed_cooldown'
                emit_state_changed()
                return
            end
            if #filtered == 1 then
                local single_only = protocol.build_single_edit(snapshot.lines, snapshot.cursor, filtered[1], opts)
                single_only = single_only and protocol.sanitize_prediction(single_only, snapshot) or nil
                if not single_only then
                    stats.no_edit = stats.no_edit + 1
                    stats.reason = 'trivial_edit'
                    emit_state_changed()
                    return
                end
                prediction = single_only
                queue_edits = filtered
            else
                local error_rows = {}
                for _, d in ipairs(vim.diagnostic.get(bufnr, { severity = vim.diagnostic.severity.ERROR })) do
                    error_rows[d.lnum + 1] = true
                end
                local cur_row = snapshot.cursor[1]
                local ranked = {}
                for pos_idx, edit in ipairs(filtered) do
                    local single = protocol.build_single_edit(snapshot.lines, snapshot.cursor, edit, opts)
                    local row = (single and single.first_row) or cur_row
                    local has_err = error_rows[row] or error_rows[row - 1] or error_rows[row + 1] or false
                    ranked[#ranked + 1] = {
                        edit = edit,
                        has_err = has_err,
                        dist = math.abs(row - cur_row),
                        pos_idx = pos_idx,
                    }
                end
                table.sort(ranked, function(a, b)
                    if a.has_err ~= b.has_err then
                        return a.has_err
                    end
                    if a.dist ~= b.dist then
                        return a.dist < b.dist
                    end
                    return a.pos_idx < b.pos_idx
                end)
                for idx, item in ipairs(ranked) do
                    filtered[idx] = item.edit
                end
                active_queue = {
                    bufnr = bufnr,
                    path = snapshot.path,
                    edits = filtered,
                    index = 1,
                    total = #filtered,
                }
                if M._present_queue_item() then
                    stats.reason = 'preview'
                    emit_state_changed()
                    return
                end
                active_queue = nil
            end
        end

        local single_sig = edit_signature(snapshot.path, queue_edits and queue_edits[1])
        if single_sig and dismissed_signatures[single_sig] then
            stats.reason = 'dismissed_cooldown'
            emit_state_changed()
            return
        end
        local before_lines = vim.deepcopy(snapshot.lines)
        local shown = interweave.present(snapshot, prediction, function()
            consecutive_dismisses = 0
            stats.accepted = stats.accepted + 1
            situation.note_accepted()
            if single_sig then
                last_applied = { bufnr = bufnr, before = before_lines, sig = single_sig }
            end
            history.flush(bufnr)
            if present_next_file_target(opts) then
                return
            end
            if config().enable then
                accepted = { bufnr = bufnr, changedtick = api.nvim_buf_get_changedtick(bufnr) }
                schedule(bufnr)
            end
            emit_state_changed()
        end)
        if not shown then
            if
                last_request
                and last_request.bufnr == snapshot.bufnr
                and last_request.changedtick == snapshot.changedtick
            then
                last_request.failed = true
            end
            stats.reason = 'stale prediction'
            emit_state_changed()
            return
        end
        maybe_render_jump_cue(bufnr, prediction, opts)
        stats.shown = stats.shown + 1
        situation.note_shown()
        stats.reason = 'preview'
        emit_state_changed()
    end

    local function send(evidence)
        if ticket ~= generation or pending ~= active then
            return
        end
        -- Keep the original cutoff while rechecking current history policy.
        local visible = history.recent(snapshot, opts.history)
        local by_seq = {}
        for _, event in ipairs(visible) do
            by_seq[event.seq] = event
        end
        local safe_events = {}
        for _, event in ipairs(events) do
            if by_seq[event.seq] and vim.deep_equal(by_seq[event.seq], event) then
                safe_events[#safe_events + 1] = event
            end
        end
        local selected = evidence
        if opts.working_set and opts.working_set.enable then
            local ok, candidates = pcall(function()
                return require('bilayer.next_edit.sites').select(
                    snapshot,
                    safe_events,
                    require 'bilayer.next_edit.workspace_index',
                    opts
                )
            end)
            if ok and type(candidates) == 'table' and #candidates > 0 then
                local max_items = tonumber(opts.retrieval and opts.retrieval.max_items)
                local max_chars = tonumber(opts.retrieval and opts.retrieval.max_chars)
                local max_sites = tonumber(opts.working_set.max_candidates)
                local site_chars = tonumber(opts.working_set.max_chars)
                if not max_items or max_items ~= max_items then
                    max_items = 6
                end
                if not max_chars or max_chars ~= max_chars then
                    max_chars = 6000
                end
                if not max_sites or max_sites ~= max_sites then
                    max_sites = 3
                end
                if not site_chars or site_chars ~= site_chars then
                    site_chars = 3000
                end
                max_items = math.max(0, math.floor(math.min(32, max_items)))
                max_chars = math.max(0, math.floor(math.min(60000, max_chars)))
                local candidate_limit = math.max(0, math.floor(math.min(2, max_sites, max_items)))
                local candidate_bytes = math.max(0, math.floor(math.min(site_chars, max_chars / 3)))
                local count, bytes, seen = 0, 0, {}
                selected = {}
                for _, item in ipairs(candidates) do
                    if count >= candidate_limit then
                        break
                    end
                    if
                        type(item.path) == 'string'
                        and type(item.text) == 'string'
                        and bytes + #item.text <= candidate_bytes
                    then
                        selected[#selected + 1] = item
                        bytes = bytes + #item.text
                        count = count + 1
                        seen[item.path .. '\000' .. item.text] = true
                    end
                end
                for _, item in ipairs(evidence) do
                    if #selected >= max_items then
                        break
                    end
                    if
                        type(item.path) == 'string'
                        and type(item.text) == 'string'
                        and bytes + #item.text <= max_chars
                    then
                        local key = item.path .. '\000' .. item.text
                        if not seen[key] then
                            selected[#selected + 1] = item
                            bytes = bytes + #item.text
                            seen[key] = true
                        end
                    end
                end
            end
        end
        snapshot.history_events = safe_events
        snapshot.evidence = selected
        if not M.current(snapshot) then
            if ticket == generation and pending == active then
                M.cancel()
                stats.reason = 'stale prediction'
            end
            return
        end
        if ticket ~= generation or pending ~= active then
            return
        end
        local request = require 'bilayer.next_edit.request'
        local ok, cancel_or_error = pcall(function()
            local attention = require 'bilayer.next_edit.attention'
            local attention_ctx = opts.attention and opts.attention.enable and attention.collect(snapshot, opts) or nil
            snapshot.attention_context = attention_ctx
            local request_opts = vim.deepcopy(opts)
            local route = routes.resolve(require('bilayer').config, 'next_edit')
            if route and not route.legacy then
                request_opts.provider = routes.options_for(route, opts.provider)
                if route.transport == 'codex_cli' then
                    request_opts.provider.transport = 'cli'
                end
            end
            local body = request.build(snapshot, safe_events, selected, request_opts, attention_ctx)
            if ticket ~= generation or pending ~= active then
                return nil
            end
            stats.requests = stats.requests + 1
            phase = 'think'
            if activity_state.visible then
                render_activity_hint(bufnr, 'NE think')
            end
            emit_state_changed()
            last_request = {
                bufnr = snapshot.bufnr,
                name = api.nvim_buf_get_name(snapshot.bufnr),
                path = snapshot.path,
                root = snapshot.root,
                changedtick = snapshot.changedtick,
                history_version = history.version(snapshot.root),
                row = snapshot.cursor[1],
                col = snapshot.cursor[2],
                at = vim.uv.hrtime(),
            }
            return request.start(body, request_opts, complete, nil, function()
                return ticket == generation
                    and pending == active
                    and api.nvim_get_current_buf() == bufnr
                    and M.current(snapshot)
            end)
        end)
        if ok then
            if ticket ~= generation or pending ~= active then
                if type(cancel_or_error) == 'function' then
                    pcall(cancel_or_error)
                end
            else
                active.cancel_request = cancel_or_error
            end
        else
            complete(nil, 'could not build request')
        end
    end

    local function collect_and_send(retrieval_items)
        if ticket ~= generation or pending ~= active then
            return
        end
        local cf = opts.cross_file
        local engine = opts.engine or 'auto'
        local rust_items = {}
        if cf and cf.enable and (engine == 'rust' or engine == 'auto') then
            local ok_core, core = pcall(require, 'bilayer.core_client')
            if ok_core and core.is_running() then
                local q_parts = { snapshot.lines[snapshot.cursor[1]] or '' }
                for _, ev in ipairs(events) do
                    if type(ev.after_lines) == 'table' then
                        q_parts[#q_parts + 1] = table.concat(ev.after_lines, ' ')
                    end
                end
                local done_ws = false
                core.workspace_search({
                    root = snapshot.root,
                    query = table.concat(q_parts, ' '),
                    max_items = 3,
                    max_chars = 2000,
                    exclude_path = snapshot.path,
                }, function(res)
                    if type(res) == 'table' and type(res.hits) == 'table' then
                        for _, h in ipairs(res.hits) do
                            local canon_root = vim.uv.fs_realpath(snapshot.root) or snapshot.root
                            local stat = vim.uv.fs_stat(h.path)
                            if stat and stat.type == 'file' then
                                rust_items[#rust_items + 1] = {
                                    path = h.path,
                                    range = { start_row = h.start_row, end_row = h.end_row },
                                    version = {
                                        kind = 'disk',
                                        root = canon_root,
                                        size = stat.size,
                                        ino = stat.ino,
                                        dev = stat.dev,
                                        mtime_sec = stat.mtime.sec,
                                        mtime_nsec = stat.mtime.nsec,
                                        ctime_sec = stat.ctime.sec,
                                        ctime_nsec = stat.ctime.nsec,
                                    },
                                    reason = 'rust_workspace_search',
                                    source = 'rust_core',
                                    text = h.text,
                                    length = #h.text,
                                }
                            end
                        end
                    end
                    done_ws = true
                end)
                vim.wait(40, function()
                    return done_ws
                end, 2)
            end
        end
        if cf and cf.enable and cf.lsp_references ~= false then
            local ok_lsp, lsp_refs = pcall(require, 'bilayer.next_edit.lsp_refs')
            if ok_lsp then
                local ok_req, cancel_lsp = pcall(lsp_refs.collect, snapshot, opts, function(lsp_items)
                    if ticket ~= generation or pending ~= active then
                        return
                    end
                    local merged = {}
                    local seen_keys = {}
                    for _, list in ipairs { lsp_items or {}, rust_items, retrieval_items or {} } do
                        for _, item in ipairs(list) do
                            if
                                type(item) == 'table'
                                and type(item.path) == 'string'
                                and type(item.text) == 'string'
                            then
                                local k = item.path .. '\0' .. item.text
                                if not seen_keys[k] then
                                    seen_keys[k] = true
                                    merged[#merged + 1] = item
                                end
                            end
                        end
                    end
                    send(merged)
                end)
                if ok_req then
                    active.cancel_lsp_refs = cancel_lsp
                    return
                end
            end
        end
        send(retrieval_items or {})
    end

    emit_state_changed()
    local available, retrieval = pcall(require, 'bilayer.next_edit.retrieval')
    if opts.retrieval.enable and available then
        local ok, cancel_or_error = pcall(retrieval.collect, snapshot, events, opts, collect_and_send, priority_paths)
        if ok then
            if ticket ~= generation or pending ~= active then
                if type(cancel_or_error) == 'function' then
                    pcall(cancel_or_error)
                end
            else
                active.cancel_retrieval = cancel_or_error
            end
        else
            complete(nil, 'could not collect evidence')
        end
    else
        collect_and_send {}
    end
end

---@return table
function M.status()
    return vim.tbl_extend('force', vim.deepcopy(stats), { pending = pending ~= nil, phase = phase })
end

---@return table
function M.metrics()
    local survived = math.max(0, stats.accepted - stats.undone)
    return vim.tbl_extend('force', vim.deepcopy(stats), {
        pending = pending ~= nil,
        phase = phase,
        accept_rate = stats.shown > 0 and (stats.accepted / stats.shown) or nil,
        survival_rate = stats.accepted > 0 and (survived / stats.accepted) or nil,
        stale_rate = stats.requests > 0 and (stats.stale / stats.requests) or nil,
        avg_latency_ms = stats.completed_count > 0 and (stats.total_latency_ms / stats.completed_count) or nil,
    })
end

---@return { state: 'pending'|'repairing'|'repair_ready'|'cross_file'|'same_file'|'idle', phase?: string, label: string }
function M.lualine_state()
    if pending ~= nil then
        local p = phase == 'think' and 'think' or 'scan'
        return { state = 'pending', phase = p, label = 'NE ' .. p }
    end
    local interweave = require 'bilayer.interweave'
    if interweave.is_repairing and interweave.is_repairing() then
        return { state = 'repairing', label = 'FIX' }
    end
    local box = require 'bilayer.next_edit.cross_file_box'
    if box.is_open() then
        local pred = box.current()
        local name = pred and vim.fs.basename(pred.rel_path or pred.target_path or '') or 'file'
        return { state = 'cross_file', label = ('NE %s:%d'):format(name, (pred and pred.first_row) or 1) }
    end
    if interweave.action.is_visible() then
        if interweave.is_repair_visible and interweave.is_repair_visible() then
            return { state = 'repair_ready', label = 'FIX ready' }
        end
        local row = interweave.first_hunk_row() or 1
        local q = ''
        if active_queue and active_queue.total > 1 then
            q = (' %d/%d'):format(active_queue.index, active_queue.total)
        end
        return { state = 'same_file', label = ('NE L%d%s'):format(row, q) }
    end
    return { state = 'idle', label = '' }
end

---@return boolean
function M._present_queue_item()
    if not active_queue or active_queue.index > active_queue.total then
        return false
    end
    local q = active_queue
    local bufnr = q.bufnr
    if bufnr ~= api.nvim_get_current_buf() or not api.nvim_buf_is_loaded(bufnr) then
        return false
    end
    local opts = config()
    local protocol = require 'bilayer.next_edit.protocol'
    local snap, err = protocol.snapshot(bufnr, opts)
    if not snap then
        stats.reason = err
        return false
    end
    local edit = q.edits[q.index]
    local single_pred, perr = protocol.build_single_edit(snap.lines, snap.cursor, edit, opts)
    if single_pred then
        single_pred, perr = protocol.sanitize_prediction(single_pred, snap)
    end
    if not single_pred then
        if q.index < q.total then
            q.index = q.index + 1
            return M._present_queue_item()
        end
        stats.reason = perr
        return false
    end
    local sig = edit_signature(q.path, edit)
    local before_lines = vim.deepcopy(snap.lines)
    local history = require 'bilayer.history'
    local interweave = require 'bilayer.interweave'
    local shown = interweave.present(snap, single_pred, function()
        consecutive_dismisses = 0
        stats.accepted = stats.accepted + 1
        situation.note_accepted()
        if sig then
            last_applied = { bufnr = bufnr, before = before_lines, sig = sig }
        end
        history.flush(bufnr)
        if active_queue == q and q.index < q.total then
            q.index = q.index + 1
            if M._present_queue_item() then
                emit_state_changed()
                return
            end
        end
        active_queue = nil
        if present_next_file_target(config()) then
            return
        end
        if config().enable then
            accepted = { bufnr = bufnr, changedtick = api.nvim_buf_get_changedtick(bufnr) }
            schedule(bufnr)
        end
        emit_state_changed()
    end)
    if not shown then
        return false
    end
    local other_rows = {}
    for i, item in ipairs(q.edits) do
        if i ~= q.index then
            local p = protocol.build_single_edit(snap.lines, snap.cursor, item, opts)
            if p and p.first_row then
                other_rows[#other_rows + 1] = p.first_row
            end
        end
    end
    interweave.render_queued_signs(bufnr, other_rows, opts.ui and opts.ui.sign)
    maybe_render_jump_cue(bufnr, single_pred, opts, { index = q.index, total = q.total })
    if q.index == 1 and not q.counted then
        q.counted = true
        stats.shown = stats.shown + 1
        situation.note_shown()
    end
    emit_state_changed()
    return true
end

function M.setup()
    M.cancel()
    require('bilayer.context.edits').reset()
    api.nvim_clear_autocmds { group = group }
    local history = require 'bilayer.history'
    history.setup(config())
    require('bilayer.next_edit.attention').setup(config())
    situation.setup(config())
    local working = config().working_set
    if config().enable and working and working.enable then
        local index = require 'bilayer.next_edit.workspace_index'
        index.setup(config())
        if working.idle_prepare ~= false then
            api.nvim_create_autocmd('CursorHold', {
                group = group,
                callback = function(info)
                    if
                        pending
                        or info.buf ~= api.nvim_get_current_buf()
                        or api.nvim_get_mode().mode ~= 'n'
                        or not config().enable
                    then
                        return
                    end
                    local opts = config()
                    local snapshot = require('bilayer.next_edit.protocol').snapshot(info.buf, opts)
                    if not snapshot then
                        return
                    end
                    history.attach(info.buf)
                    history.flush(info.buf)
                    local events = history.recent(snapshot, opts.history)
                    if opts.fast_path and opts.fast_path.enable then
                        local ok_fp, fast_path = pcall(require, 'bilayer.next_edit.fast_path')
                        if ok_fp then
                            local fp_pred = fast_path.predict(snapshot, events, opts)
                            if fp_pred and not protocol.reverts_recent_history(fp_pred, snapshot) then
                                local queue_edits = fp_pred.ordered_edits or fp_pred.edits
                                if
                                    opts.ui
                                    and opts.ui.hunk_queue ~= false
                                    and type(queue_edits) == 'table'
                                    and #queue_edits > 1
                                then
                                    local filtered = {}
                                    for _, edit in ipairs(queue_edits) do
                                        local sig = edit_signature(snapshot.path, edit)
                                        if not sig or not dismissed_signatures[sig] then
                                            filtered[#filtered + 1] = edit
                                        end
                                    end
                                    if #filtered > 0 then
                                        active_queue = {
                                            bufnr = bufnr,
                                            path = snapshot.path,
                                            edits = filtered,
                                            index = 1,
                                            total = #filtered,
                                        }
                                        if M._present_queue_item() then
                                            stats.fast_path_hits = stats.fast_path_hits + 1
                                            stats.elapsed_ms = (vim.uv.hrtime() - started) / 1e6
                                            stats.reason = 'fast_path'
                                            emit_state_changed()
                                            return
                                        end
                                        active_queue = nil
                                    end
                                elseif type(queue_edits) == 'table' and #queue_edits == 1 then
                                    local sig = edit_signature(snapshot.path, queue_edits[1])
                                    if not sig or not dismissed_signatures[sig] then
                                        local before_lines = vim.deepcopy(snapshot.lines)
                                        local shown = require('bilayer.interweave').present(
                                            snapshot,
                                            fp_pred,
                                            function()
                                                consecutive_dismisses = 0
                                                stats.accepted = stats.accepted + 1
                                                last_applied = { bufnr = bufnr, before = before_lines, sig = sig }
                                                history.flush(bufnr)
                                                emit_state_changed()
                                            end
                                        )
                                        if shown then
                                            maybe_render_jump_cue(bufnr, fp_pred, opts)
                                            stats.fast_path_hits = stats.fast_path_hits + 1
                                            stats.shown = stats.shown + 1
                                            stats.elapsed_ms = (vim.uv.hrtime() - started) / 1e6
                                            stats.reason = 'fast_path'
                                            emit_state_changed()
                                            return
                                        end
                                    end
                                end
                            end
                        end
                    end
                    local attention = require 'bilayer.next_edit.attention'
                    local recent = opts.attention and opts.attention.enable and attention.collect(snapshot, opts) or nil
                    local ok, selection =
                        pcall(require('bilayer.next_edit.working_set').select, snapshot, events, recent, opts)
                    if idle_job then
                        pcall(idle_job.cancel, idle_job)
                        idle_job = nil
                    end
                    if ok and type(selection) == 'table' then
                        local staged, job = pcall(index.stage, snapshot, selection.files or {}, opts)
                        if staged then
                            idle_job = job
                        end
                    end
                end,
            })
        end
    else
        local index = package.loaded['bilayer.next_edit.workspace_index']
        if index then
            index.reset()
        end
    end
    local triggers = config().triggers or {}
    if triggers.on_edit ~= false then
        api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, {
            group = group,
            callback = function(info)
                if applying_hunk then
                    return
                end
                if last_applied and last_applied.bufnr == info.buf then
                    local cur = api.nvim_buf_get_lines(info.buf, 0, -1, false)
                    if vim.deep_equal(cur, last_applied.before) and last_applied.sig then
                        stats.undone = stats.undone + 1
                        record_dismissed(last_applied.sig)
                    end
                    last_applied = nil
                end
                active_queue = nil
                local t_cfg = config().triggers
                if info.event ~= 'TextChanged' and t_cfg and t_cfg.on_insert_edit == false then
                    return
                end
                schedule(info.buf)
            end,
        })
    end
    if triggers.on_insert_leave then
        api.nvim_create_autocmd('InsertEnter', {
            group = group,
            callback = function(info)
                insert_enter_ticks[info.buf] = api.nvim_buf_get_changedtick(info.buf)
            end,
        })
        api.nvim_create_autocmd('InsertLeave', {
            group = group,
            callback = function(info)
                if not config().enable or not config().auto_trigger or info.buf ~= api.nvim_get_current_buf() then
                    return
                end
                local tick = api.nvim_buf_get_changedtick(info.buf)
                local entered_tick = insert_enter_ticks[info.buf]
                insert_enter_ticks[info.buf] = nil
                if entered_tick and tick == entered_tick then
                    return
                end
                if last_request and last_request.bufnr == info.buf and last_request.changedtick == tick then
                    return
                end
                local opts = config()
                local diags = vim.diagnostic.get(info.buf, {
                    severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
                })
                if #diags == 0 then
                    local protocol = require 'bilayer.next_edit.protocol'
                    local snap = protocol.snapshot(info.buf, opts)
                    if snap then
                        history.attach(info.buf)
                        history.flush(info.buf)
                        local events = history.recent(snap, opts.history)
                        if not protocol.has_meaningful_history(events) then
                            return
                        end
                    end
                end
                schedule(info.buf, false, {
                    fast = true,
                    delay_ms = triggers.insert_leave_delay_ms or 60,
                })
            end,
        })
    end
    if triggers.on_diagnostic then
        api.nvim_create_autocmd('DiagnosticChanged', {
            group = group,
            callback = function(info)
                if not config().enable or not config().auto_trigger or info.buf ~= api.nvim_get_current_buf() then
                    return
                end
                local now_ms = vim.uv.hrtime() / 1e6
                local cooldown = triggers.diagnostic_cooldown_ms or 2500
                if now_ms - last_diagnostic_at < cooldown then
                    return
                end
                local diags = vim.diagnostic.get(info.buf, {
                    severity = { vim.diagnostic.severity.ERROR, vim.diagnostic.severity.WARN },
                })
                if #diags > 0 then
                    last_diagnostic_at = now_ms
                    schedule(info.buf)
                end
            end,
        })
    end
    if config().prefetch_on_cursor_hold then
        api.nvim_create_autocmd({ 'CursorHold', 'CursorHoldI' }, {
            group = group,
            callback = function(info)
                local t_cfg = config().triggers
                if info.event == 'CursorHoldI' and t_cfg and t_cfg.on_insert_edit == false then
                    return
                end
                schedule(info.buf, true)
            end,
        })
    end
    api.nvim_create_autocmd({ 'BufLeave', 'BufUnload', 'BufWipeout' }, {
        group = group,
        callback = function(info)
            if last_applied and last_applied.bufnr == info.buf and info.event ~= 'BufLeave' then
                last_applied = nil
            end
            if jumping then
                return
            end
            require('bilayer.next_edit.cross_file_box').hide()
            active_cross_file = nil
            M.cancel()
        end,
    })

    for _, binding in ipairs(registered_keymaps) do
        pcall(vim.keymap.del, binding.mode, binding.lhs)
    end
    registered_keymaps = {}

    local function bind_guarded(mode, lhs, fn, desc, extra_guard)
        if type(lhs) ~= 'string' or lhs == '' then
            return
        end
        local fallback = api.nvim_replace_termcodes(lhs, true, true, true)
        vim.keymap.set(mode, lhs, function()
            if M.action.is_visible() and (not extra_guard or extra_guard()) then
                vim.schedule(fn)
                return ''
            end
            return fallback
        end, { expr = true, silent = true, desc = desc })
        registered_keymaps[#registered_keymaps + 1] = { mode = mode, lhs = lhs }
    end

    if config().enable then
        local km = config().keymap or {}
        local vt_km = (require('bilayer').config.virtualtext or {}).keymap or {}
        local function has_multi_hunk_queue()
            return active_queue ~= nil and active_queue.total > 1
        end
        local function is_pum_cycle_key(lhs)
            if type(lhs) ~= 'string' then
                return false
            end
            local low = lhs:lower()
            return low == '<c-n>' or low == '<c-p>'
        end
        local function is_ctrl_g(lhs)
            return type(lhs) == 'string' and lhs:lower() == '<c-g>'
        end

        for _, mode in ipairs { 'n', 'i' } do
            if mode == 'n' or km.accept_or_jump ~= vt_km.accept then
                bind_guarded(mode, km.accept_or_jump, function()
                    M.action.accept_or_jump()
                end, '[bilayer.next_edit] jump to or apply prediction')
            end
            bind_guarded(mode, km.jump, function()
                M.action.jump()
            end, '[bilayer.next_edit] jump to prediction')
            bind_guarded(mode, km.apply, function()
                M.action.apply()
            end, '[bilayer.next_edit] apply prediction')
            if mode == 'n' or not is_pum_cycle_key(km.next_hunk) then
                bind_guarded(
                    mode,
                    km.next_hunk,
                    function()
                        M.action.next_hunk()
                    end,
                    '[bilayer.next_edit] next queued hunk',
                    is_pum_cycle_key(km.next_hunk) and has_multi_hunk_queue or nil
                )
            end
            if mode == 'n' or not is_pum_cycle_key(km.prev_hunk) then
                bind_guarded(
                    mode,
                    km.prev_hunk,
                    function()
                        M.action.prev_hunk()
                    end,
                    '[bilayer.next_edit] previous queued hunk',
                    is_pum_cycle_key(km.prev_hunk) and has_multi_hunk_queue or nil
                )
            end
            if mode == 'n' or not is_ctrl_g(km.apply_all) then
                bind_guarded(mode, km.apply_all, function()
                    M.action.apply_all()
                end, '[bilayer.next_edit] apply all queued hunks')
            end
            if mode == 'n' or km.dismiss ~= vt_km.dismiss then
                bind_guarded(mode, km.dismiss, function()
                    M.action.dismiss()
                end, '[bilayer.next_edit] dismiss prediction')
            end
            bind_guarded(mode, km.dismiss_all, function()
                M.action.dismiss_all()
            end, '[bilayer.next_edit] dismiss entire prediction queue')
        end
        if type(km.predict) == 'string' and km.predict ~= '' then
            local predict_modes = { 'n' }
            if not require('bilayer.utils').starts_with_typed_char(km.predict) then
                predict_modes[#predict_modes + 1] = 'i'
            end
            for _, mode in ipairs(predict_modes) do
                vim.keymap.set(mode, km.predict, function()
                    M.predict()
                end, { silent = true, desc = '[bilayer.next_edit] predict next edit' })
                registered_keymaps[#registered_keymaps + 1] = { mode = mode, lhs = km.predict }
            end
        end
    end
end

---Trigger a follow-up next-edit prediction after a FIM suggestion is accepted.
---@param bufnr? integer
function M.on_fim_accepted(bufnr)
    bufnr = bufnr or api.nvim_get_current_buf()
    local opts = config()
    if not opts.enable or not (opts.triggers and opts.triggers.after_fim_accept) then
        return
    end
    if bufnr ~= api.nvim_get_current_buf() or not api.nvim_buf_is_loaded(bufnr) then
        return
    end
    accepted = { bufnr = bufnr, changedtick = api.nvim_buf_get_changedtick(bufnr) }
    schedule(bufnr)
end

M.action = {
    predict = M.predict,
    is_visible = function()
        return require('bilayer.next_edit.cross_file_box').is_open()
            or require('bilayer.interweave').action.is_visible()
    end,
    jump = function()
        local box = require 'bilayer.next_edit.cross_file_box'
        local interweave = require 'bilayer.interweave'
        if box.is_open() and active_cross_file then
            local pred = active_cross_file
            box.hide()
            active_cross_file = nil
            jumping = true
            local ok_jump, jump_res = pcall(function()
                local target_buf = vim.fn.bufnr(pred.target_path, true)
                if not api.nvim_buf_is_loaded(target_buf) then
                    vim.fn.bufload(target_buf)
                end
                if api.nvim_get_current_buf() ~= target_buf then
                    api.nvim_set_current_buf(target_buf)
                end
                local cur_lines = api.nvim_buf_get_lines(target_buf, 0, -1, false)
                if not vim.deep_equal(cur_lines, pred.original_lines) then
                    vim.notify('Bilayer next-edit target file changed; prediction discarded.', vim.log.levels.INFO)
                    return false
                end
                local row = math.max(1, math.min(pred.first_row or 1, #cur_lines))
                api.nvim_win_set_cursor(0, { row, 0 })
                pcall(vim.cmd, 'normal! zz')
                local snap = require('bilayer.next_edit.protocol').snapshot(target_buf, config())
                if not snap then
                    return false
                end
                local history = require 'bilayer.history'
                history.attach(target_buf)
                history.flush(target_buf)
                return interweave.present(snap, pred, function()
                    history.flush(target_buf)
                    if config().enable then
                        accepted = { bufnr = target_buf, changedtick = api.nvim_buf_get_changedtick(target_buf) }
                        schedule(target_buf)
                    end
                end)
            end)
            jumping = false
            return ok_jump and jump_res == true
        end
        if interweave.action.is_visible() then
            local bufnr = api.nvim_get_current_buf()
            local target_row = interweave.first_hunk_row(bufnr)
            if target_row then
                local line_count = api.nvim_buf_line_count(bufnr)
                api.nvim_win_set_cursor(0, { math.max(1, math.min(target_row, line_count)), 0 })
                pcall(vim.cmd, 'normal! zz')
            end
            interweave.clear_jump_cue(bufnr)
            return true
        end
        return false
    end,
    accept_or_jump = function()
        local box = require 'bilayer.next_edit.cross_file_box'
        local interweave = require 'bilayer.interweave'
        if box.is_open() then
            return M.action.jump()
        end
        if interweave.action.is_visible() then
            local bufnr = api.nvim_get_current_buf()
            local target_row = interweave.first_hunk_row(bufnr)
            if target_row then
                local cur_row = api.nvim_win_get_cursor(0)[1]
                local cue_cfg = config().ui and config().ui.jump_cue
                local min_dist = (cue_cfg and cue_cfg.min_distance) or 5
                local top = vim.fn.line 'w0'
                local bot = vim.fn.line 'w$'
                local offscreen = target_row < top or target_row > bot
                if math.abs(cur_row - target_row) >= min_dist or offscreen then
                    return M.action.jump()
                end
            end
            interweave.clear_jump_cue(bufnr)
            applying_hunk = true
            pcall(interweave.action.apply)
            applying_hunk = false
            return true
        end
        return false
    end,
    apply = function()
        local interweave = require 'bilayer.interweave'
        interweave.clear_jump_cue()
        applying_hunk = true
        pcall(interweave.action.apply)
        applying_hunk = false
    end,
    next_hunk = function()
        if not active_queue or active_queue.total <= 1 then
            return false
        end
        active_queue.index = (active_queue.index % active_queue.total) + 1
        return M._present_queue_item()
    end,
    prev_hunk = function()
        if not active_queue or active_queue.total <= 1 then
            return false
        end
        active_queue.index = ((active_queue.index - 2) % active_queue.total) + 1
        return M._present_queue_item()
    end,
    apply_all = function()
        local interweave = require 'bilayer.interweave'
        if not active_queue or active_queue.index > active_queue.total then
            if interweave.action.is_visible() then
                M.action.apply()
                return true
            end
            return false
        end
        local q = active_queue
        local bufnr = q.bufnr
        if bufnr ~= api.nvim_get_current_buf() or not api.nvim_buf_is_loaded(bufnr) then
            return false
        end
        local opts = config()
        local protocol = require 'bilayer.next_edit.protocol'
        local snap = protocol.snapshot(bufnr, opts)
        if not snap then
            return false
        end
        local remaining = {}
        for i = q.index, q.total do
            remaining[#remaining + 1] = q.edits[i]
        end
        local batch_pred = protocol.build_edits(snap.lines, snap.cursor, remaining, opts)
        if not batch_pred then
            return false
        end
        local history = require 'bilayer.history'
        local shown = interweave.present(snap, batch_pred, function()
            consecutive_dismisses = 0
            active_queue = nil
            history.flush(bufnr)
            if present_next_file_target(opts) then
                return
            end
            if config().enable then
                accepted = { bufnr = bufnr, changedtick = api.nvim_buf_get_changedtick(bufnr) }
                schedule(bufnr)
            end
            emit_state_changed()
        end)
        if not shown then
            return false
        end
        applying_hunk = true
        pcall(interweave.action.apply)
        applying_hunk = false
        return true
    end,
    dismiss = function()
        -- A dismiss that only walks the hunk queue is navigation; only a dismiss
        -- that removes the visible prediction without accepting it is an ignore.
        local ignored = active_queue == nil and M.action.is_visible()
        consecutive_dismisses = consecutive_dismisses + 1
        stats.dismissed = stats.dismissed + 1
        if active_queue and active_queue.index <= active_queue.total then
            local skipped = active_queue.edits[active_queue.index]
            local sig = edit_signature(active_queue.path, skipped)
            if sig then
                record_dismissed(sig)
            end
            if active_queue.index < active_queue.total then
                active_queue.index = active_queue.index + 1
                if M._present_queue_item() then
                    return
                end
            end
        end
        active_queue = nil
        M.cancel()
        require('bilayer.next_edit.cross_file_box').hide()
        active_cross_file = nil
        require('bilayer.interweave').action.dismiss()
        if ignored then
            situation.note_ignored()
        end
        if present_next_file_target(config()) then
            return
        end
        emit_state_changed()
    end,
    dismiss_all = function()
        local ignored = M.action.is_visible()
        consecutive_dismisses = consecutive_dismisses + 1
        stats.dismissed = stats.dismissed + 1
        active_queue = nil
        pending_file_targets = {}
        M.cancel()
        require('bilayer.next_edit.cross_file_box').hide()
        active_cross_file = nil
        require('bilayer.interweave').action.dismiss()
        if ignored then
            situation.note_ignored()
        end
        emit_state_changed()
    end,
    enable = function()
        active_queue = nil
        dismissed_signatures = {}
        consecutive_dismisses = 0
        config().enable = true
        M.setup()
        require('bilayer.interweave.edits').setup()
    end,
    disable = function()
        active_queue = nil
        pending_file_targets = {}
        dismissed_signatures = {}
        config().enable = false
        M.cancel()
        require('bilayer.interweave').action.dismiss()
        require('bilayer.history').reset()
        require('bilayer.next_edit.attention').disable()
        local index = package.loaded['bilayer.next_edit.workspace_index']
        if index then
            index.reset()
        end
        require('bilayer.context.edits').reset()
        require('bilayer.interweave.edits').setup()
    end,
}

return M
