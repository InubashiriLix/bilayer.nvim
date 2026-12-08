-- Checks where each case's dependency token comes from in the text the model
-- sees. The pass is opt-in: it starts one offline rust-analyzer session per
-- project, puts the same cut buffer in front of the production collector, and
-- records whether the token has exactly one source there.
--
-- It runs no cargo command, no model request and no network request.
--
-- BENCH_BANK_CONTEXT_ONLY limits the pass to a comma-separated list of case
-- ids. BENCH_BANK_CONTEXT_DUMP names an existing directory where the text each
-- case shows the model is written, for one case at a time.

local M = {}

--- The text the model sees for one case.
---@class bench.bank.context.Parts
---@field buffer string The buffer with the answer cut out.
---@field context string The editor context the collector gathered.
---@field cut? table How the buffer text was made from the source.
---@field error? string Why the text could not be collected.
---@field truncated? boolean Whether the context window shortened the buffer.

local bank = require 'bank_build'
local bank_c4 = require 'bank_c4'

local canonical = bank.canonical
local read_bytes = bank.read_bytes
local split_lines = bank.split_lines

--- Environment variable that turns the pass on.
M.ENV = 'BENCH_BANK_CONTEXT'

--- Settings the collector and the server run with. They match the benchmark:
--- the project's own rust-analyzer command, the pinned parser, and a server
--- that never runs cargo.
M.SETTINGS = {
    server = {
        cargo = { offline = true, buildScripts = { enable = false } },
        procMacro = { enable = false },
        check = { enable = false },
    },
    context = {
        symbols = false,
        hover = true,
        call_signature = true,
        max_diagnostics = 5,
        -- The production budget. BENCH_BANK_CONTEXT_TIMEOUT raises it to ask
        -- what the collector can inject when the server is not rushed.
        timeout_ms = tonumber(vim.env.BENCH_BANK_CONTEXT_TIMEOUT) or 400,
    },
    settle_ms = 120,
}

local TIMEOUT_MS = 45000
local INIT_TIMEOUT_S = 60
local INDEX_TIMEOUT_S = 300

--- 1-based byte positions of every whole-word `token` in `text`.
---@param text string
---@param token string
---@return integer[]
local function word_positions(text, token)
    local out = {}
    local pos = 1
    while true do
        local first, last = text:find(token, pos, true)
        if not first then
            return out
        end
        local before = first > 1 and text:sub(first - 1, first - 1) or ''
        local after = text:sub(last + 1, last + 1)
        if not before:match '[%w_]' and not after:match '[%w_]' then
            out[#out + 1] = first
        end
        pos = last + 1
    end
end

M.word_positions = word_positions

--- 1-based byte positions of every plain occurrence of `needle` in `text`.
---@param text string
---@param needle string
---@return integer[]
local function plain_positions(text, needle)
    local out = {}
    local pos = 1
    while true do
        local first = text:find(needle, pos, true)
        if not first then
            return out
        end
        out[#out + 1] = first
        pos = first + 1
    end
end

M.plain_positions = plain_positions

--- Names and byte ranges of the collector's blocks in a context text.
---@param context string
---@return { name: string, first: integer, last: integer }[]
function M.context_blocks(context)
    local starts = {
        ['enclosing: '] = 'enclosing',
        ['symbols:'] = 'symbols',
        ['hover: '] = 'hover',
        ['call_signature: '] = 'call_signature',
        ['diagnostics:'] = 'diagnostics',
    }
    local lines, offsets, offset = {}, {}, 0
    for line in context:gmatch '[^\n]*' do
        lines[#lines + 1] = line
        offsets[#offsets + 1] = offset
        offset = offset + #line + 1
    end
    local out = {}
    for index, line in ipairs(lines) do
        for prefix, name in pairs(starts) do
            if line:sub(1, #prefix) == prefix then
                if #out > 0 and out[#out].last == nil then
                    out[#out].last = offsets[index] - 1
                end
                out[#out + 1] = { name = name, first = offsets[index] + 1 }
                break
            end
        end
    end
    if #out > 0 then
        out[#out].last = #context
    end
    return out
end

--- The first block of the injected text that carries `needle`.
---@param parts bench.bank.context.Parts
---@param needle string
---@return string?
function M.locate_text(parts, needle)
    if needle == '' then
        return nil
    end
    local context = parts.context or ''
    for _, block in ipairs(M.context_blocks(context)) do
        if plain_positions(context:sub(block.first, block.last), needle)[1] then
            return block.name
        end
    end
    -- A repair prompt carries no prefixed block; its whole collected context is
    -- the production diagnostics text.
    if parts.cut == nil and context ~= '' and plain_positions(context, needle)[1] then
        return 'diagnostics'
    end
    if plain_positions(parts.buffer or '', needle)[1] then
        return 'buffer'
    end
    return nil
end

--- Locate a probe in the injected text: the collected blocks first, then the
--- cut buffer.
---@param parts bench.bank.context.Parts
---@param probe string
---@return string?
function M.locate_probe(parts, probe)
    return M.locate_text(parts, probe)
end

--- @class bench.bank.context.Probe
--- @field text string The recorded text the source criterion looks for.
--- @field block string The collector block the case records.

--- The probe of one dependency case, from its recorded text.
---@param case table
---@return bench.bank.context.Probe? probe
---@return string? note Why no probe could be built.
function M.probe_text(case)
    local probe = case.dependency.probe
    if type(probe) ~= 'string' or probe == '' then
        return nil, 'the case records no probe text'
    end
    return { text = probe, block = case.dependency.block }
end

--- The cut description of a case, for mapping a source row to a buffer row.
---@param case table
---@return table?
function M.cut_of(case)
    if case.experiment == 'line' then
        return { kind = 'line', row = case.row }
    end
    if case.experiment == 'block' then
        return { kind = 'block', row = case.row, nrows = case.nrows }
    end
    if case.experiment == 'args' then
        return { kind = 'args', row = case.row, col = case.col, close_col = case.close_col }
    end
    return nil
end

--- @class bench.bank.context.Decision
--- @field status string 'absent', 'unverified' or 'unchecked'
--- @field reason string? Why the case is not absent.
--- @field token_occurrences integer Whole-word occurrences in the visible text.
--- @field token_outside integer Occurrences beyond the first one.
--- @field probe_occurrences integer Copies of the recorded probe in the visible text.
--- @field probe_outside integer Copies of the recorded probe beyond the first one.
--- @field block string? The block that carries the text, when it was located.

--- Decide the token criterion: whether the token occurs once in the injected
--- text. This is deliberately weak: short identifiers repeat.
---@param case table
---@param parts bench.bank.context.Parts
---@return bench.bank.context.Decision
local function evaluate_token(case, parts)
    local token = case.dependency.token
    if type(token) ~= 'string' or token == '' then
        return {
            status = 'unchecked',
            reason = 'the case records no token',
            token_occurrences = 0,
            token_outside = 0,
            probe_occurrences = 0,
            probe_outside = 0,
        }
    end
    local visible = (parts.buffer or '') .. '\n' .. (parts.context or '')
    local occurrences = #word_positions(visible, token)
    if occurrences == 0 then
        return {
            status = 'unchecked',
            reason = 'the token is not in the visible text',
            token_occurrences = 0,
            token_outside = 0,
            probe_occurrences = 0,
            probe_outside = 0,
        }
    end
    return {
        status = occurrences == 1 and 'absent' or 'unverified',
        reason = occurrences > 1 and ('the token appears %d times in the visible text'):format(occurrences) or nil,
        token_occurrences = occurrences,
        token_outside = occurrences - 1,
        probe_occurrences = 0,
        probe_outside = 0,
        block = M.locate_text(parts, token),
    }
end

--- Decide the source criterion: the recorded probe is located in the injected
--- text and appears only there.
---@param case table
---@param parts bench.bank.context.Parts
---@param probe bench.bank.context.Probe
---@return bench.bank.context.Decision
local function evaluate_source(case, parts, probe)
    local visible = (parts.buffer or '') .. '\n' .. (parts.context or '')
    local block = M.locate_text(parts, probe.text)
    if not block then
        local reason
        if case.dependency.kind == 'diagnostic' then
            reason = case.experiment == 'repair' and 'the diagnostic message is not in the repair prompt'
                or 'the observed diagnostic message is not in the diagnostics block'
        elseif case.dependency.kind == 'doc' then
            reason = 'the doc comment above the callee is not in the call_signature block'
        else
            reason = "the callee's signature is not in the call_signature block"
        end
        return {
            status = 'unchecked',
            reason = reason,
            token_occurrences = 0,
            token_outside = 0,
            probe_occurrences = 0,
            probe_outside = 0,
            block = nil,
        }
    end
    local occurrences = #plain_positions(visible, probe.text)
    return {
        status = occurrences == 1 and 'absent' or 'unverified',
        reason = occurrences > 1 and ('the probe appears %d times in the injected text'):format(occurrences) or nil,
        token_occurrences = 0,
        token_outside = 0,
        probe_occurrences = occurrences,
        probe_outside = occurrences - 1,
        block = block,
    }
end

--- Check one case against one criterion.
---@param case table
---@param parts bench.bank.context.Parts
---@param criterion? string 'token_unique' (the default) or 'source_content_unique'.
---@param probe? bench.bank.context.Probe The recorded text, for the source criterion.
---@return bench.bank.context.Decision
function M.evaluate(case, parts, criterion, probe)
    if criterion == 'source_content_unique' then
        if not probe or probe.text == '' then
            return {
                status = 'unchecked',
                reason = 'the case records no probe text',
                token_occurrences = 0,
                token_outside = 0,
                probe_occurrences = 0,
                probe_outside = 0,
            }
        end
        return evaluate_source(case, parts, probe)
    end
    return evaluate_token(case, parts)
end

--- Collect the statistics of a set of decisions.
--- A record is located when the criterion found its text in the visible text,
--- and unlocated otherwise. `by_block` counts located records by the block
--- that carried the text; a record seen in the cut buffer is filed under
--- `buffer`.
---@param records table[]
---@return table
function M.summarize(records)
    local summary = {
        cases = #records,
        dependency = 0,
        deadline_hits = 0,
        none = 0,
        absent = 0,
        unverified = 0,
        unchecked = 0,
        located = 0,
        unlocated = 0,
        by_kind = {},
        by_block = {},
        unchecked_reasons = {},
    }
    local reasons = {}
    for _, record in ipairs(records) do
        local kind = record.kind
        if kind == 'none' then
            summary.none = summary.none + 1
        else
            summary.dependency = summary.dependency + 1
            if record.timed_out then
                summary.deadline_hits = summary.deadline_hits + 1
            end
            local bucket = summary.by_kind[kind]
            if not bucket then
                bucket = { total = 0, absent = 0, unverified = 0, unchecked = 0 }
                summary.by_kind[kind] = bucket
            end
            bucket.total = bucket.total + 1
            bucket[record.status] = (bucket[record.status] or 0) + 1
            summary[record.status] = summary[record.status] + 1
            if record.block then
                summary.located = summary.located + 1
                local carried = summary.by_block[record.block]
                if not carried then
                    carried = { total = 0, absent = 0, unverified = 0, unchecked = 0 }
                    summary.by_block[record.block] = carried
                end
                carried.total = carried.total + 1
                carried[record.status] = (carried[record.status] or 0) + 1
            else
                summary.unlocated = summary.unlocated + 1
            end
            if record.status == 'unchecked' then
                local key = (record.group or kind) .. ': ' .. (record.reason or 'no reason recorded')
                reasons[key] = reasons[key] or {}
                table.insert(reasons[key], record.id)
            end
        end
    end
    local keys = {}
    for key in pairs(reasons) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
        summary.unchecked_reasons[#summary.unchecked_reasons + 1] = { reason = key, ids = reasons[key] }
    end
    return summary
end

--- Pinned parser and server paths, read from the bank's own C4 record.
---@return table<string, string>
function M.toolchain()
    local paths = bank_c4.server_paths()
    return {
        nvim = table.concat({ vim.version().major, vim.version().minor, vim.version().patch }, '.'),
        rust_analyzer = paths.rust_analyzer,
        parser = paths.parser,
        rustc = paths.rustc,
        cargo = paths.cargo,
    }
end

--- Load the plugin modules the production collector needs.
---@return table
local function load_plugin()
    vim.opt.runtimepath:append(vim.fn.expand '~/.local/share/nvim/site')
    local bench_dir = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2)))
    vim.opt.runtimepath:append(vim.fs.dirname(bench_dir))
    local bilayer = require 'bilayer'
    local config = require 'bilayer.config'
    config.context_providers.lsp.enable = true
    config.context_providers.lsp.symbols = M.SETTINGS.context.symbols
    config.context_providers.lsp.hover = M.SETTINGS.context.hover
    config.context_providers.lsp.call_signature = M.SETTINGS.context.call_signature
    config.context_providers.lsp.max_diagnostics = M.SETTINGS.context.max_diagnostics
    config.context_providers.lsp.timeout_ms = M.SETTINGS.context.timeout_ms
    config.context_providers.lsp.async_workspace = false
    bilayer.config = config
    return require 'bilayer.utils'
end

--- @class bench.bank.context.Session
--- @field root string
--- @field ready boolean
--- @field reason string?

--- Start one offline rust-analyzer session and wait until it answers requests.
---@param root string
---@param paths table<string, string>
---@param state { priming: table, diagnostics: table, expected_client?: integer }
---@return integer? client_id
---@return bench.bank.context.Session
local function start_session(root, paths, state)
    local session = { root = root, ready = false }
    state.priming = { started = false, done = false }
    state.expected_client = nil
    local id = vim.lsp.start {
        name = 'rust_analyzer',
        cmd = { paths.rust_analyzer },
        root_dir = root,
        cmd_env = {
            RUSTC = paths.rustc,
            CARGO = paths.cargo,
            CARGO_NET_OFFLINE = 'true',
            RUSTUP_AUTO_INSTALL = '0',
            RUSTUP_NO_UPDATE_CHECK = '1',
        },
        settings = { ['rust-analyzer'] = M.SETTINGS.server },
        flags = { debounce_text_changes = 0 },
    }
    if not id then
        session.reason = 'the pinned rust-analyzer did not start'
        return nil, session
    end
    state.expected_client = id
    local client = vim.lsp.get_client_by_id(id)
    if not client then
        session.reason = 'the pinned rust-analyzer client is unavailable'
        return nil, session
    end
    local initialized = vim.wait(INIT_TIMEOUT_S * 1000, function()
        return client.initialized == true or client:is_stopped()
    end, 20)
    if not initialized or not client.initialized then
        session.reason = 'the pinned rust-analyzer did not initialize'
        return nil, session
    end
    vim.wait(INDEX_TIMEOUT_S * 1000, function()
        return state.priming.done or client:is_stopped()
    end, 50)
    session.ready = state.priming.done
    if not session.ready then
        session.reason = 'the pinned rust-analyzer did not finish priming its caches'
    end
    return id, session
end

--- Ask the server for a workspace symbol through an attached buffer.
---@param bufnr integer
---@return boolean
local function index_answers(bufnr)
    for attempt = 1, 3 do
        local probe = vim.lsp.buf_request_sync(bufnr, 'workspace/symbol', { query = 'a' }, 5000)
        for _, item in pairs(probe or {}) do
            if type(item.result) == 'table' and #item.result > 0 then
                return true
            end
        end
        if attempt < 3 then
            vim.wait(500)
        end
    end
    return false
end

--- The buffer text with the answer removed, as the benchmark's run builds it.
---@param case table
---@param lines string[]
---@return string[]
function M.cut_lines(case, lines)
    local out = {}
    for index, line in ipairs(lines) do
        local row = index - 1
        if case.experiment == 'line' then
            if row ~= case.row then
                out[#out + 1] = line
            end
        elseif case.experiment == 'block' then
            local last = case.row + (case.nrows or 1) - 1
            if row < case.row or row > last then
                out[#out + 1] = line
            end
        elseif row == case.row then
            out[#out + 1] = line:sub(1, case.col) .. line:sub(case.close_col + 1)
        else
            out[#out + 1] = line
        end
    end
    return out
end

--- Collect the visible text of every case that needs the editor collector.
---@param cases table[]
---@param opts { project_root: string, fixture_root: string, paths: table }
---@return table<string, bench.bank.context.Parts>
---@return table[] sessions
local function collect(cases, opts)
    local utils = load_plugin()
    local state = { priming = { started = false, done = false }, diagnostics = {}, published = {} }

    local base_handler = vim.lsp.handlers['textDocument/publishDiagnostics']
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.handlers['textDocument/publishDiagnostics'] = function(err, result, ctx, conf)
        if type(result) == 'table' and type(result.version) == 'number' then
            -- Server-initiated pushes carry no buffer, only a URI.
            local bufnr = ctx.bufnr
            if not bufnr and type(result.uri) == 'string' then
                bufnr = vim.uri_to_bufnr(result.uri)
            end
            if bufnr then
                state.diagnostics[bufnr] = math.max(state.diagnostics[bufnr] or 0, result.version)
                state.published[bufnr] = vim.uv.now()
            end
        end
        return base_handler(err, result, ctx, conf)
    end
    local base_progress = vim.lsp.handlers['$/progress']
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.lsp.handlers['$/progress'] = function(err, result, ctx, conf)
        local value = result and result.value
        local expected = state.expected_client
        if
            result
            and result.token == 'rustAnalyzer/cachePriming'
            and type(value) == 'table'
            and (not expected or ctx.client_id == nil or ctx.client_id == expected)
        then
            if value.kind == 'begin' then
                state.priming.started = true
            elseif value.kind == 'end' then
                state.priming.done = true
            end
        end
        if base_progress then
            return base_progress(err, result, ctx, conf)
        end
    end

    local groups, order = {}, {}
    for _, case in ipairs(cases) do
        if case.experiment ~= 'repair' then
            local root = case.source_project == 'fixture' and opts.fixture_root or opts.project_root
            if not groups[root] then
                groups[root] = {}
                order[#order + 1] = root
            end
            table.insert(groups[root], case)
        end
    end
    table.sort(order)

    local visible, sessions = {}, {}
    for _, root in ipairs(order) do
        state.diagnostics = {}
        state.published = {}
        local id, session = start_session(root, opts.paths, state)
        sessions[#sessions + 1] = session
        if not id then
            for _, case in ipairs(groups[root]) do
                visible[case.id] = { buffer = '', context = '', error = session.reason }
            end
        else
            ---@cast id integer
            local namespace = vim.lsp.diagnostic.get_namespace(id)
            local buffers = {}
            ---@type table<string, integer>
            local attached = {}
            local function buffer_for(case)
                local bufnr = buffers[case.path]
                if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
                    return bufnr
                end
                bufnr = vim.fn.bufadd(root .. '/' .. case.path)
                vim.fn.bufload(bufnr)
                vim.bo[bufnr].filetype = 'rust'
                buffers[case.path] = bufnr
                vim.lsp.buf_attach_client(bufnr, id)
                attached[case.path] = bufnr
                return bufnr
            end
            local first = groups[root][1]
            if first and session.ready then
                local probe_buf = buffer_for(first)
                vim.api.nvim_set_current_buf(probe_buf)
                session.ready = index_answers(probe_buf)
                if not session.ready then
                    session.reason = 'the pinned rust-analyzer never answered workspace/symbol'
                end
            end
            local win = vim.api.nvim_get_current_win()
            for _, case in ipairs(groups[root]) do
                local bufnr = buffer_for(case)
                vim.api.nvim_set_current_buf(bufnr)
                local lines = split_lines(read_bytes(root .. '/' .. case.path))
                vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, M.cut_lines(case, lines))
                vim.api.nvim_win_set_cursor(win, { case.row + 1, case.col })
                if namespace then
                    vim.diagnostic.reset(namespace, bufnr)
                end
                local tick = vim.api.nvim_buf_get_changedtick(bufnr)
                -- A language server handles the queued change notifications
                -- before it answers a request, so one cheap request makes the
                -- new text the text every later request is answered against.
                -- Without it the collector races the server and returns no
                -- block at all on the first cases after a buffer swap.
                vim.lsp.buf_request_sync(
                    bufnr,
                    'textDocument/documentSymbol',
                    { textDocument = vim.lsp.util.make_text_document_params(bufnr) },
                    TIMEOUT_MS
                )
                -- A diagnostic is the dependency of a C4 case, so give the
                -- server time to publish it instead of reading silence as
                -- "there is nothing to see".
                local settle = case.dependency.kind == 'diagnostic' and TIMEOUT_MS or M.SETTINGS.settle_ms
                if case.dependency.kind == 'diagnostic' then
                    -- Wait until publishes go quiet. Returning at the first
                    -- publish can miss a later, more complete one.
                    local quiet = 400
                    vim.wait(settle, function()
                        local last = state.published[bufnr]
                        return last ~= nil and vim.uv.now() - last >= quiet
                    end, 20)
                else
                    vim.wait(settle)
                end
                local ok, context = pcall(utils.get_context, utils.make_cmp_context())
                if not ok then
                    visible[case.id] = { buffer = '', context = '', error = 'the collector raised an error' }
                else
                    local buffer = (context.lines_before or '') .. (context.lines_after or '')
                    visible[case.id] = {
                        buffer = buffer,
                        context = context.opts.lsp_context or '',
                        truncated = (context.opts.is_incomplete_before or context.opts.is_incomplete_after) == true,
                        timed_out = (context.opts.lsp_stats or {}).timed_out == true,
                        cut = M.cut_of(case),
                    }
                    local dump = vim.env.BENCH_BANK_CONTEXT_DUMP
                    if dump and dump ~= '' then
                        vim.fn.writefile(vim.split(visible[case.id].buffer, '\n'), dump .. '/' .. case.id .. '.buffer')
                        vim.fn.writefile(
                            vim.split(visible[case.id].context, '\n'),
                            dump .. '/' .. case.id .. '.context'
                        )
                        vim.fn.writefile(
                            { vim.json.encode(context.opts.lsp_stats or {}) },
                            dump .. '/' .. case.id .. '.stats'
                        )
                        vim.fn.writefile({
                            ('version=%d tick=%d diagnostics=%d settle=%d kind=%s'):format(
                                state.diagnostics[bufnr] or 0,
                                tick,
                                #vim.diagnostic.get(bufnr),
                                settle,
                                case.dependency.kind
                            ),
                        }, dump .. '/' .. case.id .. '.wait')
                    end
                end
            end
            vim.lsp.get_client_by_id(id):stop(true)
        end
    end
    return visible, sessions
end

--- The lines and text of the broken buffer a repair prompt shows.
---@param case table
---@param root string
---@return string[] lines
---@return string buffer
local function repair_lines(case, root)
    local lines = split_lines(read_bytes(root .. '/' .. case.path))
    lines[case.edit.line] = case.broken
    return lines, table.concat(lines, '\n')
end

--- The production diagnostics text a repair prompt carries. A scratch buffer
--- holds the broken lines, one ERROR sits at the recorded error line with the
--- recorded probe as its message, and the production builder renders it.
---@param case table
---@param lines string[] The broken buffer lines.
---@return string context
---@return string? error
local function repair_context(case, lines)
    load_plugin()
    local bufnr = vim.api.nvim_create_buf(false, true)
    local ok, context = pcall(function()
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
        vim.bo[bufnr].filetype = 'rust'
        local row = case.error.line - 1
        local diagnostic = {
            lnum = row,
            col = 0,
            end_lnum = row,
            end_col = 1,
            severity = vim.diagnostic.severity.ERROR,
            message = case.dependency.probe,
        }
        local namespace = vim.api.nvim_create_namespace 'bilayer_bank_context_repair'
        vim.diagnostic.set(namespace, bufnr, { diagnostic })
        return require('bilayer.interweave.context').build(bufnr, { diagnostic = diagnostic }).diagnostics
    end)
    vim.api.nvim_buf_delete(bufnr, { force = true })
    if not ok then
        return '', 'the production diagnostics text cannot be built'
    end
    return context, nil
end

--- Words of the reference answer the case has to write.
---@param case table
---@return string
local function answer_text(case)
    if case.experiment == 'repair' then
        return case.fix and case.fix.replace or ''
    end
    return case.reference_suffix or ''
end

--- @class bench.bank.context.Record
--- @field id string
--- @field group string
--- @field kind string
--- @field status string
--- @field reason string?
--- @field token string?
--- @field answer boolean Whether the token is in the reference answer.
--- @field truncated boolean
--- @field token_block string? The block that carried the token, under the token criterion.
--- @field source_block string? The block that carried the probe, under the source criterion.

--- Check every case and write the frozen section and the /tmp summary.
---@param out string Bank directory.
---@param project string Project root.
---@param opts? { summary_path?: string, ids?: string }
---@return table
function M.run(out, project, opts)
    opts = opts or {}
    local root = assert(vim.uv.fs_realpath(out), 'bank directory does not exist: ' .. tostring(out))
    local project_root = assert(vim.uv.fs_realpath(project), 'project does not exist: ' .. tostring(project))
    local cases = {}
    for _, name in ipairs { 'manifest.json', 'heldout.manifest.json' } do
        local manifest = vim.json.decode(read_bytes(root .. '/' .. name))
        for _, row in ipairs(manifest.cases) do
            cases[#cases + 1] = vim.json.decode(read_bytes(root .. '/cases/' .. row.id .. '.json'))
        end
    end
    table.sort(cases, function(left, right)
        return left.id < right.id
    end)

    local wanted = opts.ids or vim.env.BENCH_BANK_CONTEXT_ONLY or ''
    local names = {}
    for name in tostring(wanted):gmatch '[^,%s]+' do
        names[name] = true
    end
    if next(names) ~= nil then
        local kept = {}
        for _, case in ipairs(cases) do
            if names[case.id] then
                kept[#kept + 1] = case
            end
        end
        if #kept == 0 then
            error 'BENCH_BANK_CONTEXT_ONLY matched no case'
        end
        cases = kept
    end

    local paths = M.toolchain()
    local visible, sessions = collect(cases, {
        project_root = project_root,
        fixture_root = root .. '/c4_fixture',
        paths = paths,
    })

    local records = {}
    for _, case in ipairs(cases) do
        local record = {
            id = case.id,
            group = case.group,
            kind = case.dependency.kind,
            token = case.dependency.token,
            truncated = false,
            timed_out = false,
        }
        if record.kind == 'none' then
            record.token_status = 'none'
            record.source_status = 'none'
        else
            local probe, probe_note = M.probe_text(case)
            local parts
            if case.experiment == 'repair' then
                local lines, buffer = repair_lines(case, project_root)
                local context, context_error = repair_context(case, lines)
                -- A repair prompt is built directly; no collector deadline applies.
                parts = { buffer = buffer, context = context, cut = nil, error = context_error, timed_out = false }
            else
                parts = visible[case.id] or { buffer = '', context = '', error = 'the collector did not run' }
            end
            record.truncated = parts.truncated == true
            record.timed_out = parts.timed_out == true
            local function fail(reason)
                return {
                    status = 'unchecked',
                    reason = reason,
                    token_occurrences = 0,
                    token_outside = 0,
                    probe_occurrences = 0,
                    probe_outside = 0,
                }
            end
            local token_decision, source_decision
            if parts.error then
                token_decision = fail(parts.error)
                source_decision = fail(parts.error)
            else
                token_decision = M.evaluate(case, parts, 'token_unique')
                if probe_note then
                    source_decision = fail(probe_note)
                else
                    source_decision = M.evaluate(case, parts, 'source_content_unique', probe)
                end
            end
            record.token_status = token_decision.status
            record.token_reason = token_decision.reason
            record.token_occurrences = token_decision.token_occurrences
            record.token_outside = token_decision.token_outside
            record.token_block = token_decision.block
            record.source_status = source_decision.status
            record.source_reason = source_decision.reason
            record.source_block = source_decision.block
            record.probe = probe and probe.text or nil
            record.probe_occurrences = source_decision.probe_occurrences
            record.probe_outside = source_decision.probe_outside
            record.answer = answer_text(case):find(case.dependency.token, 1, true) ~= nil
        end
        records[#records + 1] = record
    end

    ---@param field string 'token' or 'source'
    ---@return table
    local function summarize(field)
        local flat = {}
        for _, record in ipairs(records) do
            flat[#flat + 1] = {
                id = record.id,
                group = record.group,
                kind = record.kind,
                status = record[field .. '_status'],
                reason = record[field .. '_reason'],
                block = record[field .. '_block'],
                timed_out = record.timed_out,
            }
        end
        return M.summarize(flat)
    end
    local token_summary = summarize 'token'
    local source_summary = summarize 'source'

    ---@param summary table
    ---@return table
    local function counts_of(summary)
        return {
            cases = summary.cases,
            dependency = summary.dependency,
            none = summary.none,
            absent = summary.absent,
            unverified = summary.unverified,
            unchecked = summary.unchecked,
            located = summary.located,
            unlocated = summary.unlocated,
        }
    end

    local deadline_hits = token_summary.deadline_hits

    local section = {
        schema = 'bilayer.dependency-context/2',
        deadline_hits = deadline_hits,
        command = table.concat({
            ('BENCH_BANK_PROJECT=%s'):format(project_root),
            ('BENCH_BANK_OUT=%s'):format(root),
            'BENCH_BANK_CONTEXT=1',
            'nvim --headless -u NONE -i NONE -n',
            [["--cmd "lua package.path = vim.fn.getcwd()..'/bench/?.lua;'..package.path""]],
            [[-c "lua require('bank_check').main()" -c "qa!"]],
        }, ' \\\n  '),
        toolchain = {
            nvim = paths.nvim,
            rust_analyzer = paths.rust_analyzer,
            parser = paths.parser,
        },
        server_settings = M.SETTINGS.server,
        context_settings = M.SETTINGS.context,
        sessions = vim.tbl_map(function(session)
            return { root = session.root, ready = session.ready, reason = session.reason }
        end, sessions),
        criterion = 'token_unique',
        note = 'counts whole-word occurrences of the token in the visible text; ordinary identifiers repeat, so these counts are not a conclusion about what a model uses',
        counts = counts_of(token_summary),
        by_kind = token_summary.by_kind,
        by_block = token_summary.by_block,
        unchecked = token_summary.unchecked_reasons,
        source_content_unique = {
            criterion = 'source_content_unique',
            note = 'counts occurrences of the recorded probe outside its visible source; it does not show whether a model uses that content',
            counts = counts_of(source_summary),
            by_kind = source_summary.by_kind,
            by_block = source_summary.by_block,
            unchecked = source_summary.unchecked_reasons,
        },
    }
    local frozen, raw = vim.json.decode(read_bytes(root .. '/FROZEN.json')), read_bytes(root .. '/FROZEN.json')
    assert(raw == canonical(frozen) .. '\n', 'FROZEN.json is not canonical')
    frozen.dependency_context = section
    vim.fn.writefile({ canonical(frozen) }, root .. '/FROZEN.json')

    local summary_path = opts.summary_path or '/tmp/bilayer-stage1-dependency-context.json'
    local rows = {}
    for _, record in ipairs(records) do
        rows[#rows + 1] = {
            id = record.id,
            group = record.group,
            kind = record.kind,
            token = record.token,
            answer = record.answer,
            truncated = record.truncated,
            timed_out = record.timed_out,
            token_status = record.token_status,
            token_reason = record.token_reason,
            token_occurrences = record.token_occurrences,
            token_outside = record.token_outside,
            token_block = record.token_block,
            source_status = record.source_status,
            source_reason = record.source_reason,
            source_block = record.source_block,
            probe = record.probe,
            probe_occurrences = record.probe_occurrences,
            probe_outside = record.probe_outside,
        }
    end
    vim.fn.writefile({
        canonical {
            schema = 'bilayer.dependency-context-summary/3',
            command = section.command,
            toolchain = section.toolchain,
            deadline_hits = section.deadline_hits,
            token_unique = {
                counts = section.counts,
                by_kind = section.by_kind,
                by_block = section.by_block,
                unchecked = section.unchecked,
            },
            source_content_unique = section.source_content_unique,
            cases = rows,
        },
    }, summary_path)

    local summary = token_summary
    summary.frozen_section = section
    summary.summary_path = summary_path
    summary.token_unique = token_summary
    summary.source_content_unique = source_summary
    return summary
end

--- The command this pass documents.
---@return string
function M.command()
    return 'BENCH_BANK_CONTEXT=1 nvim --headless -u NONE -i NONE -n --cmd "lua package.path = vim.fn.getcwd()..\'/bench/?.lua;\'..package.path" -c "lua require(\'bank_check\').main()" -c "qa!"'
end

return M
