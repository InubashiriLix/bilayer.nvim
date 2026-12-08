---Offline & Live A/B Next Edit (NES) Evaluation Harness for bilayer.nvim.
---
---Offline verification (0 API calls, 184 cases + Rust Core):
---  nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa
---
---Live LLM A/B evaluation (requires DEEPSEEK_API_KEY):
---  BENCH_LIVE=1 BENCH_ARM=baseline_raw nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa
---  BENCH_LIVE=1 BENCH_ARM=proactive_v1 nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa
local root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(root)
package.path = table.concat({
    root .. '/?.lua',
    root .. '/?/init.lua',
    root .. '/lua/?.lua',
    root .. '/lua/?/init.lua',
    root .. '/tests/?.lua',
    root .. '/bench/?.lua',
    package.path,
}, ';')

local helpers = require 'tests.helpers'
local dataset = require 'bench.nes_dataset'
local protocol = require 'bilayer.next_edit.protocol'
local fast_path = require 'bilayer.next_edit.fast_path'
local request = require 'bilayer.next_edit.request'
local interweave = require 'bilayer.interweave'
local preview = require 'bilayer.interweave.preview'

local is_live = vim.env.BENCH_LIVE == '1'
local arm = vim.env.BENCH_ARM or 'proactive_v1'
local bank_cases_limit = tonumber(vim.env.BENCH_BANK_CASES or '') or (is_live and 24 or 120)
local concurrency = math.max(1, tonumber(vim.env.BENCH_CONCURRENCY or '') or 8)
local model = (vim.env.BENCH_MODEL and vim.env.BENCH_MODEL ~= '') and vim.env.BENCH_MODEL or 'deepseek-chat'
local end_point = (vim.env.BENCH_ENDPOINT and vim.env.BENCH_ENDPOINT ~= '') and vim.env.BENCH_ENDPOINT
    or 'https://api.deepseek.com/chat/completions'
local cat_filter_raw = vim.env.BENCH_CATEGORIES

local arm_profiles = {
    baseline_raw = {
        prompt_variant = nil,
        use_fast_path = false,
        use_sanitize = false,
        use_abstain_gates = false,
        use_revert_guard = false,
    },
    legacy = {
        prompt_variant = nil,
        use_fast_path = true,
        use_sanitize = true,
        use_abstain_gates = true,
        use_revert_guard = true,
    },
    grounded_v1 = {
        prompt_variant = 'grounded_v1',
        use_fast_path = true,
        use_sanitize = true,
        use_abstain_gates = true,
        use_revert_guard = true,
    },
    proactive_v1 = {
        prompt_variant = 'proactive_v1',
        use_fast_path = true,
        use_sanitize = true,
        use_abstain_gates = true,
        use_revert_guard = true,
    },
}
local profile = assert(arm_profiles[arm], 'Unknown BENCH_ARM: ' .. tostring(arm))

---@param sorted number[]
---@param p number
---@return number
local function percentile(sorted, p)
    if #sorted == 0 then
        return 0
    end
    local idx = math.max(1, math.min(#sorted, math.ceil(#sorted * p)))
    return sorted[idx]
end

---@param lines string[]
---@return string
local function trim_join(lines)
    local out = {}
    for _, l in ipairs(lines or {}) do
        out[#out + 1] = vim.trim(l)
    end
    return table.concat(out, '\n')
end

---Compute changed-line F1 between `(base -> oracle)` and `(base -> pred)`.
---@param base string[]
---@param oracle string[]
---@param pred string[]
---@return number f1
local function diff_line_f1(base, oracle, pred)
    ---@diagnostic disable-next-line: deprecated
    local diff = (vim.text and vim.text.diff) or vim.diff
    local base_s = #base > 0 and (table.concat(base, '\n') .. '\n') or ''
    local ora_s = #oracle > 0 and (table.concat(oracle, '\n') .. '\n') or ''
    local pred_s = #pred > 0 and (table.concat(pred, '\n') .. '\n') or ''

    local function extract_changes(target_lines, target_s)
        local hunks = diff(base_s, target_s, { result_type = 'indices', algorithm = 'histogram', linematch = true })
        local bag = {}
        for _, h in ipairs(type(hunks) == 'table' and hunks or {}) do
            local os, oc, ps, pc = unpack(h)
            for i = 0, oc - 1 do
                local key = '-:' .. vim.trim(base[os + i] or '')
                bag[key] = (bag[key] or 0) + 1
            end
            for i = 0, pc - 1 do
                local key = '+:' .. vim.trim(target_lines[ps + i] or '')
                bag[key] = (bag[key] or 0) + 1
            end
        end
        return bag
    end

    local ora_bag = extract_changes(oracle, ora_s)
    local pred_bag = extract_changes(pred, pred_s)
    local tp, ora_total, pred_total = 0, 0, 0
    for _, c in pairs(ora_bag) do
        ora_total = ora_total + c
    end
    for k, c in pairs(pred_bag) do
        pred_total = pred_total + c
        tp = tp + math.min(c, ora_bag[k] or 0)
    end
    if ora_total == 0 and pred_total == 0 then
        return 1
    end
    if tp == 0 then
        return 0
    end
    local prec = tp / pred_total
    local rec = tp / ora_total
    return (2 * prec * rec) / (prec + rec)
end

---@param base_lines string[]
---@param pred_lines string[]
---@return boolean
local function is_whitespace_only_diff(base_lines, pred_lines)
    local a = table.concat(base_lines or {}, ''):gsub('%s+', '')
    local b = table.concat(pred_lines or {}, ''):gsub('%s+', '')
    return a == b
end

---@param c bilayer.NesBenchCase
---@return string base_dir, string ws, integer bufnr
local function mount_case(c)
    local base_dir = vim.fn.tempname()
    local ws = base_dir .. '/ws'
    vim.fn.mkdir(ws, 'p')
    ws = vim.uv.fs_realpath(ws) or ws

    local full_cur = ws .. '/' .. c.path
    vim.fn.mkdir(vim.fs.dirname(full_cur), 'p')
    vim.fn.writefile(c.current_lines, full_cur)
    for rel, flines in pairs(c.files or {}) do
        local fp = ws .. '/' .. rel
        vim.fn.mkdir(vim.fs.dirname(fp), 'p')
        vim.fn.writefile(flines, fp)
    end

    helpers.setup_root_config {
        next_edit = {
            enable = true,
            root = ws,
            prompt_variant = profile.prompt_variant,
            max_edits = 6,
            cross_file = { enable = true },
            fast_path = { enable = profile.use_fast_path, rename_propagation = true, min_ident_len = 3 },
            smart_abstain = {
                enable = profile.use_abstain_gates,
                skip_comment_only = true,
                require_signal_on_idle = true,
            },
            ui = { hunk_queue = true },
            provider = {
                end_point = end_point,
                model = model,
                api_key = 'DEEPSEEK_API_KEY',
                optional = { temperature = 0, max_tokens = 1024 },
            },
        },
    }
    local bufnr = helpers.create_buffer(c.current_lines, c.cursor or { 1, 0 })
    vim.bo[bufnr].buftype = ''
    vim.bo[bufnr].filetype = c.filetype or ''
    vim.api.nvim_buf_set_name(bufnr, full_cur)
    return base_dir, ws, bufnr
end

---@param base_dir string
---@param bufnr integer
local function unmount_case(base_dir, bufnr)
    interweave.action.dismiss()
    helpers.delete_buffer(bufnr)
    vim.fn.delete(base_dir, 'rf')
end

---@param c bilayer.NesBenchCase
---@param ws string
---@param bufnr integer
---@return table snapshot, table[] events, table[] evidence
local function build_inputs(c, ws, bufnr)
    local opts = require('bilayer').config.next_edit
    local snap = assert(protocol.snapshot(bufnr, opts))
    if c.diagnostics and #c.diagnostics > 0 then
        snap.diagnostics = c.diagnostics
    end
    local events = {}
    for _, ev in ipairs(c.history or {}) do
        events[#events + 1] = {
            seq = ev.seq or (#events + 1),
            root = ws,
            path = ws .. '/' .. (ev.path or c.path),
            bufnr = bufnr,
            representation = 'full',
            before_line_count = #(ev.before_lines or {}),
            after_line_count = #(ev.after_lines or {}),
            before_lines = ev.before_lines or {},
            after_lines = ev.after_lines or {},
        }
    end
    snap.history_events = events
    local evidence = {}
    for rel, flines in pairs(c.files or {}) do
        evidence[#evidence + 1] = {
            path = ws .. '/' .. rel,
            text = table.concat(flines, '\n'),
            source = 'workspace_companion',
            reason = 'Related workspace file',
        }
    end
    snap.evidence = evidence
    return snap, events, evidence
end

---@param c bilayer.NesBenchCase
---@param events table[]
---@param bufnr integer
---@return boolean should_abstain, string? reason
local function check_trigger_gate(c, events, bufnr)
    if not profile.use_abstain_gates then
        return false, nil
    end
    local held, hold_reason =
        require('bilayer.next_edit.situation').should_hold(bufnr, require('bilayer').config.next_edit)
    if held then
        return true, 'gate_situation_' .. hold_reason
    end
    local has_diags = c.diagnostics and #c.diagnostics > 0
    if c.trigger == 'cursor_hold' then
        if not has_diags and not protocol.has_meaningful_history(events) then
            return true, 'gate_idle_no_signal'
        end
    elseif c.trigger == 'insert_leave' then
        if not has_diags and not protocol.has_meaningful_history(events) then
            return true, 'gate_insert_leave_whitespace'
        end
    elseif c.trigger == 'edit' and not has_diags then
        local row = math.max(1, math.min(c.cursor[1] or 1, #c.current_lines))
        local line = vim.trim(c.current_lines[row] or '')
        if line == '' or line:match '^%-%-' or line:match '^//' then
            return true, 'gate_comment_or_blank'
        end
    end
    return false, nil
end

-- Assemble full case list
local all_cases = {}
for _, c in ipairs(dataset.cases) do
    all_cases[#all_cases + 1] = c
end
if bank_cases_limit > 0 then
    local per_cat = math.max(1, math.ceil(bank_cases_limit / 12))
    local bank = dataset.load_external_bank(root, per_cat)
    for i = 1, math.min(#bank, bank_cases_limit) do
        all_cases[#all_cases + 1] = bank[i]
    end
end

if cat_filter_raw and cat_filter_raw ~= '' then
    local allowed = {}
    for part in cat_filter_raw:gmatch '[^,]+' do
        allowed[vim.trim(part)] = true
    end
    local filtered = {}
    for _, c in ipairs(all_cases) do
        if allowed[c.category] then
            filtered[#filtered + 1] = c
        end
    end
    all_cases = filtered
end

-- =============================================================================
-- Mode A: Offline Deterministic Evaluation (184 cases + Rust Core)
-- =============================================================================
if not is_live then
    local fp_expected_total, fp_exact, fp_false_pos = 0, 0, 0
    local gate_neg_total, gate_blocked = 0, 0
    local sanitize_checks, sanitize_passed = 0, 0
    local bank_parsed_ok = 0

    require('bilayer.next_edit.situation').reset()
    for _, c in ipairs(all_cases) do
        local base_dir, ws, bufnr = mount_case(c)
        local opts = require('bilayer').config.next_edit
        local snap, events = build_inputs(c, ws, bufnr)

        if c.expected.fast_path_expected then
            fp_expected_total = fp_expected_total + 1
            local pred = fast_path.predict(snap, events, opts)
            if pred and vim.deep_equal(pred.lines, c.expected.target_lines) then
                fp_exact = fp_exact + 1
            end
        elseif c.expected.kind == 'abstain' then
            local pred = fast_path.predict(snap, events, opts)
            if pred ~= nil then
                fp_false_pos = fp_false_pos + 1
                print(('FALSE_POS fast_path on %s'):format(c.id))
            end
            gate_neg_total = gate_neg_total + 1
            local gated = check_trigger_gate(c, events, bufnr)
            if gated then
                gate_blocked = gate_blocked + 1
            end
        end

        if c.id:match '^bank:' and c.expected.kind == 'edit' and c.expected.target_lines then
            bank_parsed_ok = bank_parsed_ok + 1
        end
        unmount_case(base_dir, bufnr)
    end

    -- Verify sanitize_prediction & interweave preview invariants
    do
        local base_dir, _, bufnr = mount_case(dataset.cases[1])
        local opts = require('bilayer').config.next_edit
        local snap = assert(protocol.snapshot(bufnr, opts))
        local trivial_cases = {
            {
                op = 'replace',
                old = '    local clean = normalize(user_id)',
                new = '    local clean = normalize(user_id)   ',
            },
            { op = 'insert', anchor = '    return "sess:" .. clean', position = 'after', text = '\n  ' },
        }
        for _, ed in ipairs(trivial_cases) do
            sanitize_checks = sanitize_checks + 1
            local parsed = protocol.build_single_edit(snap.lines, snap.cursor, ed, opts)
            if parsed and protocol.sanitize_prediction(parsed) == nil then
                sanitize_passed = sanitize_passed + 1
            end
        end
        unmount_case(base_dir, bufnr)
    end

    -- Rust Core RPC Benchmark
    local rust_diff_p50, rust_ws_p50 = nil, nil
    local rel_bin = root .. '/core/target/release/bilayer-core'
    if vim.uv.fs_stat(rel_bin) then
        local client = helpers.reload 'bilayer.core_client'
        if client.start { binary_path = rel_bin } then
            local diff_times = {}
            for i = 1, 10 do
                local done = false
                local t0 = vim.uv.hrtime()
                client.inline_diff('local user_id_' .. i .. ' = 1', 'local account_id_' .. i .. ' = 1', function()
                    diff_times[#diff_times + 1] = (vim.uv.hrtime() - t0) / 1e6
                    done = true
                end)
                vim.wait(1000, function()
                    return done
                end, 1)
            end
            table.sort(diff_times)
            rust_diff_p50 = percentile(diff_times, 0.5)

            local done_ws = false
            local t0 = vim.uv.hrtime()
            client.workspace_search(
                { root = root .. '/lua/bilayer', query = 'next_edit fast_path', max_items = 5 },
                function()
                    rust_ws_p50 = (vim.uv.hrtime() - t0) / 1e6
                    done_ws = true
                end
            )
            vim.wait(2000, function()
                return done_ws
            end, 1)
            client.stop()
        end
    end

    print '=== Bilayer NES Offline Suite ==='
    print(
        ('Dataset loaded: %d total (%d curated + %d external bank)'):format(
            #all_cases,
            #dataset.cases,
            #all_cases - #dataset.cases
        )
    )
    print(
        ('Fast-Path Rename Recall: %d/%d exact | False Positives on Abstain/Traps: %d'):format(
            fp_exact,
            fp_expected_total,
            fp_false_pos
        )
    )
    print(
        ('Sanitize Trivial Filter: %d/%d blocked | Trigger Gate Abstain on Negatives: %d/%d'):format(
            sanitize_passed,
            sanitize_checks,
            gate_blocked,
            gate_neg_total
        )
    )
    if rust_diff_p50 then
        print(
            ('Rust Core RPC: diff/inline P50=%.3fms | workspace/search=%.3fms'):format(rust_diff_p50, rust_ws_p50 or 0)
        )
    else
        print 'Rust Core RPC: skipped (binary not found)'
    end
    assert(fp_exact == fp_expected_total, 'fast_path must match all expected rename cases')
    assert(fp_false_pos == 0, 'fast_path must have 0 false positives on negative cases')
    assert(sanitize_passed == sanitize_checks, 'sanitize_prediction must block all trivial cases')
    return
end

-- =============================================================================
-- Mode B: Live LLM A/B Evaluation
-- =============================================================================
local api_key = vim.env.DEEPSEEK_API_KEY
assert(type(api_key) == 'string' and api_key ~= '', 'DEEPSEEK_API_KEY is required for BENCH_LIVE=1')

local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, 'p')
pcall(vim.uv.fs_chmod, tmp_dir, 448)

---@param c bilayer.NesBenchCase
---@param done fun(result: table)
local function eval_case_live(c, done)
    local base_dir, ws, bufnr = mount_case(c)
    local opts = require('bilayer').config.next_edit
    local snap, events, evidence = build_inputs(c, ws, bufnr)
    local started = vim.uv.hrtime()

    local function finish(res)
        res.id = c.id
        res.category = c.category
        res.lang = c.lang
        res.expected_kind = c.expected.kind
        res.latency_ms = res.latency_ms or ((vim.uv.hrtime() - started) / 1e6)
        unmount_case(base_dir, bufnr)
        done(res)
    end

    local gated, gate_reason = check_trigger_gate(c, events, bufnr)
    if gated then
        finish { shown = false, reason = gate_reason, fast_path = false, latency_ms = (vim.uv.hrtime() - started) / 1e6 }
        return
    end

    if profile.use_fast_path then
        local fp_pred = fast_path.predict(snap, events, opts)
        if fp_pred and (not profile.use_revert_guard or not protocol.reverts_recent_history(fp_pred, snap)) then
            if not profile.use_sanitize or protocol.sanitize_prediction(fp_pred) then
                local exact = c.expected.kind == 'edit'
                    and c.expected.target_lines ~= nil
                    and vim.deep_equal(fp_pred.lines, c.expected.target_lines)
                local norm = c.expected.kind == 'edit'
                    and c.expected.target_lines ~= nil
                    and trim_join(fp_pred.lines) == trim_join(c.expected.target_lines)
                local f1 = (c.expected.kind == 'edit' and c.expected.target_lines)
                        and diff_line_f1(c.current_lines, c.expected.target_lines, fp_pred.lines)
                    or 0
                finish {
                    shown = true,
                    fast_path = true,
                    exact = exact,
                    norm = norm,
                    f1 = f1,
                    garbage = is_whitespace_only_diff(c.current_lines, fp_pred.lines),
                    reverted = protocol.reverts_recent_history(fp_pred, snap),
                    reason = 'fast_path',
                }
                return
            end
        end
    end

    local body = request.build(snap, events, evidence, opts)
    local body_path = ('%s/%s.json'):format(tmp_dir, c.id:gsub('[^%w_-]', '_'))
    vim.fn.writefile({ vim.json.encode(body) }, body_path)
    local cfg = table.concat({
        'url = ' .. vim.json.encode(end_point),
        'header = "Content-Type: application/json"',
        'header = ' .. vim.json.encode('Authorization: Bearer ' .. api_key),
        'data = "@' .. body_path .. '"',
        'silent',
        'show-error',
        'max-time = "25"',
    }, '\n')

    vim.system({ 'curl', '--config', '-' }, { stdin = cfg, text = true, timeout = 30000 }, function(out)
        vim.schedule(function()
            pcall(vim.fn.delete, body_path)
            local ms = (vim.uv.hrtime() - started) / 1e6
            if out.code ~= 0 then
                finish { shown = false, error = 'curl_' .. out.code, reason = 'http_error', latency_ms = ms }
                return
            end
            local ok_dec, json = pcall(vim.json.decode, out.stdout or '')
            local text = ok_dec
                and json
                and json.choices
                and json.choices[1]
                and json.choices[1].message
                and json.choices[1].message.content
            if type(text) ~= 'string' then
                finish { shown = false, error = 'bad_response', reason = 'bad_response', latency_ms = ms }
                return
            end
            text = text:gsub('^%s*```[a-zA-Z]*\n', ''):gsub('\n```%s*$', '')
            if vim.env.BENCH_DUMP_RAW and vim.env.BENCH_DUMP_RAW ~= '' then
                vim.fn.mkdir(vim.env.BENCH_DUMP_RAW, 'p')
                vim.fn.writefile(
                    vim.split(text, '\n', { plain = true }),
                    ('%s/%s.txt'):format(vim.env.BENCH_DUMP_RAW, c.id:gsub('[^%w_-]', '_'))
                )
            end
            local pred, perr = protocol.parse(text, snap, opts)
            if not pred then
                finish { shown = false, reason = perr or 'parse_error', latency_ms = ms }
                return
            end
            if pred.none then
                finish { shown = false, reason = 'none', latency_ms = ms }
                return
            end
            if profile.use_revert_guard and protocol.reverts_recent_history(pred, snap) then
                finish { shown = false, reason = 'revert_rejected', latency_ms = ms }
                return
            end
            if profile.use_sanitize then
                local clean, serr = protocol.sanitize_prediction(pred)
                if not clean then
                    finish { shown = false, reason = serr or 'trivial_edit', latency_ms = ms }
                    return
                end
                pred = clean
            end

            local pred_base = c.current_lines
            if pred.cross_file and pred.original_lines then
                pred_base = pred.original_lines
            end
            local is_reverted = protocol.reverts_recent_history(pred, snap)
            local is_garbage = is_whitespace_only_diff(pred_base, pred.lines) or is_reverted

            local exact, norm, f1 = false, false, 0
            if c.expected.kind == 'edit' and c.expected.target_lines then
                local path_ok = (c.expected.target_path == nil and not pred.cross_file)
                    or (c.expected.target_path ~= nil and pred.rel_path == c.expected.target_path)
                if path_ok then
                    exact = vim.deep_equal(pred.lines, c.expected.target_lines)
                    norm = trim_join(pred.lines) == trim_join(c.expected.target_lines)
                    f1 = diff_line_f1(pred_base, c.expected.target_lines, pred.lines)
                end
            end
            finish {
                shown = true,
                fast_path = false,
                exact = exact,
                norm = norm,
                f1 = f1,
                garbage = is_garbage,
                reverted = is_reverted,
                reason = 'preview',
            }
        end)
    end)
end

local results = {}
local next_idx = 1
local in_flight = 0
local finished_count = 0

local function pump()
    while in_flight < concurrency and next_idx <= #all_cases do
        local c = all_cases[next_idx]
        next_idx = next_idx + 1
        in_flight = in_flight + 1
        eval_case_live(c, function(res)
            in_flight = in_flight - 1
            finished_count = finished_count + 1
            results[#results + 1] = res
            pump()
        end)
    end
end

pump()
vim.wait(600000, function()
    return finished_count >= #all_cases
end, 25)
pcall(vim.fn.delete, tmp_dir, 'rf')

-- Aggregate scorecard
local pos_n, pos_shown, pos_exact, pos_norm, pos_f1_sum = 0, 0, 0, 0, 0
local neg_n, neg_abstain, neg_fp, neg_garbage = 0, 0, 0, 0
local total_shown, total_useful_shown, total_garbage_shown, fp_hits = 0, 0, 0, 0
local latencies = {}
local by_cat, by_lang = {}, {}

for _, r in ipairs(results) do
    latencies[#latencies + 1] = r.latency_ms or 0
    if r.fast_path then
        fp_hits = fp_hits + 1
    end
    local cstat = by_cat[r.category] or { n = 0, shown = 0, exact = 0, norm = 0, abstain = 0, garbage = 0, f1_sum = 0 }
    cstat.n = cstat.n + 1
    by_cat[r.category] = cstat

    local lstat = by_lang[r.lang] or { n = 0, pos = 0, neg = 0, exact = 0, norm = 0, abstain = 0, garbage = 0 }
    lstat.n = lstat.n + 1
    by_lang[r.lang] = lstat

    if r.shown then
        total_shown = total_shown + 1
        cstat.shown = cstat.shown + 1
        if r.garbage then
            total_garbage_shown = total_garbage_shown + 1
            cstat.garbage = cstat.garbage + 1
            lstat.garbage = lstat.garbage + 1
        end
    end

    if r.expected_kind == 'edit' then
        pos_n = pos_n + 1
        lstat.pos = lstat.pos + 1
        if r.shown then
            pos_shown = pos_shown + 1
            if r.exact then
                pos_exact = pos_exact + 1
                cstat.exact = cstat.exact + 1
                lstat.exact = lstat.exact + 1
            end
            if r.norm then
                pos_norm = pos_norm + 1
                cstat.norm = cstat.norm + 1
                lstat.norm = lstat.norm + 1
            end
            local f1 = r.f1 or 0
            pos_f1_sum = pos_f1_sum + f1
            cstat.f1_sum = cstat.f1_sum + f1
            if (r.norm or f1 >= 0.5) and not r.garbage then
                total_useful_shown = total_useful_shown + 1
            end
        end
    else
        neg_n = neg_n + 1
        lstat.neg = lstat.neg + 1
        if not r.shown then
            neg_abstain = neg_abstain + 1
            cstat.abstain = cstat.abstain + 1
            lstat.abstain = lstat.abstain + 1
        else
            neg_fp = neg_fp + 1
            if r.garbage then
                neg_garbage = neg_garbage + 1
            end
        end
    end
end
table.sort(latencies)

local function pct(num, den)
    return den > 0 and (num / den * 100) or 0
end

print(('\n=== Bilayer NES Live Scorecard [%s | model=%s | n=%d] ==='):format(arm, model, #results))
print(
    ('Positive Edit Cases (n=%d): Shown=%.1f%% | Exact=%.1f%% (%d/%d) | Semantic/Norm=%.1f%% (%d/%d) | Mean Diff F1=%.3f'):format(
        pos_n,
        pct(pos_shown, pos_n),
        pct(pos_exact, pos_n),
        pos_exact,
        pos_n,
        pct(pos_norm, pos_n),
        pos_norm,
        pos_n,
        pos_n > 0 and (pos_f1_sum / pos_n) or 0
    )
)
print(
    ('Negative Abstain/Traps (n=%d): True Abstain=%.1f%% (%d/%d) | False Positives=%.1f%% (%d/%d) | Garbage/Revert=%d'):format(
        neg_n,
        pct(neg_abstain, neg_n),
        neg_abstain,
        neg_n,
        pct(neg_fp, neg_n),
        neg_fp,
        neg_n,
        neg_garbage
    )
)
print(
    ('Overall Useful-When-Shown Precision=%.1f%% (%d/%d) | Garbage Shown=%d | Fast-Path Hits=%d | Latency P50=%.0fms P95=%.0fms'):format(
        pct(total_useful_shown, total_shown),
        total_useful_shown,
        total_shown,
        total_garbage_shown,
        fp_hits,
        percentile(latencies, 0.5),
        percentile(latencies, 0.95)
    )
)

print '\n--- By Category ---'
local cat_keys = vim.tbl_keys(by_cat)
table.sort(cat_keys)
for _, k in ipairs(cat_keys) do
    local s = by_cat[k]
    print(
        ('  %-25s n=%2d shown=%2d exact=%2d norm=%2d abstain=%2d garbage=%2d mean_f1=%.2f'):format(
            k,
            s.n,
            s.shown,
            s.exact,
            s.norm,
            s.abstain,
            s.garbage,
            s.n > 0 and (s.f1_sum / s.n) or 0
        )
    )
end

print '\n--- By Language ---'
local lang_keys = vim.tbl_keys(by_lang)
table.sort(lang_keys)
for _, k in ipairs(lang_keys) do
    local s = by_lang[k]
    print(
        ('  %-12s n=%2d pos=%2d exact=%2d norm=%2d neg=%2d abstain=%2d garbage=%2d'):format(
            k,
            s.n,
            s.pos,
            s.exact,
            s.norm,
            s.neg,
            s.abstain,
            s.garbage
        )
    )
end

local out_dir = root .. '/bench/results'
vim.fn.mkdir(out_dir, 'p')
local ts = os.date '!%Y%m%dT%H%M%SZ'
local out_path = ('%s/nes_eval_%s_%s.json'):format(out_dir, arm, ts)
vim.fn.writefile({
    vim.json.encode {
        arm = arm,
        model = model,
        total = #results,
        summary = {
            pos_n = pos_n,
            pos_shown = pos_shown,
            pos_exact = pos_exact,
            pos_norm = pos_norm,
            mean_diff_f1 = pos_n > 0 and (pos_f1_sum / pos_n) or 0,
            neg_n = neg_n,
            neg_abstain = neg_abstain,
            neg_fp = neg_fp,
            total_shown = total_shown,
            total_useful_shown = total_useful_shown,
            total_garbage_shown = total_garbage_shown,
            fp_hits = fp_hits,
            latency_p50_ms = percentile(latencies, 0.5),
            latency_p95_ms = percentile(latencies, 0.95),
        },
        by_category = by_cat,
        by_language = by_lang,
        results = results,
    },
}, out_path)
print('\nSaved report: ' .. out_path)
