local root = vim.fn.getcwd()
package.path = root .. '/bench/?.lua;' .. package.path

local bank_context = require 'bank_context'

---@param dependency table
---@return table
local function case_of(dependency)
    return {
        id = 'C5-001',
        group = 'C5',
        path = 'src/config.rs',
        experiment = 'args',
        row = 10,
        col = 8,
        close_col = 20,
        dependency = dependency,
    }
end

---@param text string Text to find.
---@param block string Block the case records.
---@return table
local function probe_of(text, block)
    return { text = text, block = block }
end

return {
    {
        name = 'dependency context calls a unique token absent',
        run = function()
            local case = case_of { kind = 'none', token = 'codex_home' }
            local buffer = 'fn one() {}\n    pub codex_home: PathBuf,'
            local decision = bank_context.evaluate(case, { buffer = buffer, context = '', cut = nil })
            assert(decision.status == 'absent', decision.status .. ': ' .. tostring(decision.reason))
            assert(decision.token_occurrences == 1)
            assert(decision.token_outside == 0)
            assert(decision.block == 'buffer')
        end,
    },
    {
        name = 'dependency context calls a token used twice unverified',
        run = function()
            local case = case_of { kind = 'none', token = 'codex_home' }
            local buffer = table.concat({
                'fn one() {}',
                'fn two() {}',
                '    pub codex_home: PathBuf,',
                '    let home = config.codex_home;',
            }, '\n')
            local decision = bank_context.evaluate(case, { buffer = buffer, context = '', cut = nil })
            assert(decision.status == 'unverified')
            assert(decision.token_occurrences == 2)
            assert(decision.token_outside == 1)
        end,
    },
    {
        name = 'dependency context leaves a token outside the visible text unchecked',
        run = function()
            local case =
                case_of { kind = 'definition', block = 'call_signature', token = 'fit', probe = 'fn fit(a: u8)' }
            local decision = bank_context.evaluate(case, { buffer = 'fn call() {}', context = '', cut = nil })
            assert(decision.status == 'unchecked')
            assert(decision.reason:find('not in the visible text', 1, true))
            assert(decision.block == nil)
        end,
    },
    {
        name = 'dependency context records the block that carries the probe',
        run = function()
            local case = case_of { kind = 'definition', block = 'call_signature', probe = 'fn fit(width: u8)' }
            local parts = {
                buffer = 'fn call() {}',
                context = 'call_signature: fn fit(width: u8)',
                cut = { kind = 'args', row = 2, col = 8, close_col = 12 },
            }
            local decision = bank_context.evaluate(
                case,
                parts,
                'source_content_unique',
                probe_of('fn fit(width: u8)', 'call_signature')
            )
            assert(decision.status == 'absent', decision.status .. ': ' .. tostring(decision.reason))
            assert(decision.block == 'call_signature')
            assert(decision.probe_occurrences == 1)
            assert(decision.probe_outside == 0)
        end,
    },
    {
        name = 'dependency context calls a probe that appears twice unverified',
        run = function()
            local case = case_of { kind = 'doc', block = 'call_signature', probe = 'fn fit(width: u8)' }
            local parts = {
                buffer = 'fn call() {}',
                context = 'call_signature: fn fit(width: u8)\nhover: fn fit(width: u8)',
                cut = { kind = 'args', row = 2, col = 8, close_col = 12 },
            }
            local decision = bank_context.evaluate(
                case,
                parts,
                'source_content_unique',
                probe_of('fn fit(width: u8)', 'call_signature')
            )
            assert(decision.status == 'unverified')
            assert(decision.probe_occurrences == 2)
            assert(decision.probe_outside == 1)
            assert(decision.block == 'call_signature')
        end,
    },
    {
        name = 'dependency context leaves a missing probe unchecked with a block reason',
        run = function()
            local case = case_of { kind = 'doc', block = 'call_signature', probe = 'Replace the credentials.' }
            local decision = bank_context.evaluate(
                case,
                { buffer = 'fn call() {}', context = 'hover: something else', cut = nil },
                'source_content_unique',
                probe_of('Replace the credentials.', 'call_signature')
            )
            assert(decision.status == 'unchecked')
            assert(decision.reason == 'the doc comment above the callee is not in the call_signature block')
            assert(decision.block == nil)
        end,
    },
    {
        name = 'dependency context searches a truncated buffer by its actual text',
        run = function()
            local case = case_of { kind = 'none', token = 'codex_home' }
            local parts = { buffer = '    pub codex_home: PathBuf,', context = '', cut = nil, truncated = true }
            local decision = bank_context.evaluate(case, parts)
            assert(decision.status == 'absent', decision.status .. ': ' .. tostring(decision.reason))
        end,
    },
    {
        name = 'dependency context finds a repair diagnostic in the production diagnostics text',
        run = function()
            local case = {
                id = 'R1-001',
                group = 'R1',
                experiment = 'repair',
                dependency = {
                    kind = 'diagnostic',
                    block = 'diagnostics',
                    code = 'E0308',
                    probe = 'mismatched types',
                    token = 'mismatched types',
                },
            }
            local context = table.concat({
                'The language server reports these problems in the code below:',
                '- line 5: mismatched types',
                'Fix them. Keep everything else unchanged.',
            }, '\n')
            local parts = { buffer = 'let value = 1;', context = context, cut = nil }
            local source =
                bank_context.evaluate(case, parts, 'source_content_unique', probe_of('mismatched types', 'diagnostics'))
            assert(source.status == 'absent', source.status .. ': ' .. tostring(source.reason))
            assert(source.block == 'diagnostics')
            local token = bank_context.evaluate(case, parts)
            assert(token.status == 'absent', token.status .. ': ' .. tostring(token.reason))
        end,
    },
    {
        name = 'dependency context summary counts located cases by block and group reasons',
        run = function()
            local records = {
                { id = 'C1-001', group = 'C1', kind = 'none', status = 'none' },
                { id = 'C5-001', group = 'C5', kind = 'definition', status = 'absent', block = 'buffer' },
                { id = 'C5-002', group = 'C5', kind = 'definition', status = 'unverified', block = 'buffer' },
                { id = 'C2-001', group = 'C2', kind = 'definition', status = 'unchecked', reason = 'no signature' },
                { id = 'R1-001', group = 'R1', kind = 'diagnostic', status = 'absent', block = 'diagnostics' },
                {
                    id = 'C2-002',
                    group = 'C2',
                    kind = 'definition',
                    status = 'unverified',
                    block = 'buffer',
                    timed_out = true,
                },
            }
            local summary = bank_context.summarize(records)
            assert(summary.cases == 6 and summary.dependency == 5 and summary.none == 1)
            assert(summary.deadline_hits == 1, 'the summary did not count the collector deadline hit')
            assert(summary.absent == 2 and summary.unverified == 2 and summary.unchecked == 1)
            assert(summary.located == 4 and summary.unlocated == 1)
            assert(summary.by_kind.definition.total == 4)
            assert(summary.by_block.buffer.total == 3)
            assert(summary.by_block.diagnostics.total == 1)
            assert(#summary.unchecked_reasons == 1)
            assert(summary.unchecked_reasons[1].reason == 'C2: no signature')
            assert(summary.unchecked_reasons[1].ids[1] == 'C2-001')
        end,
    },
    {
        name = 'dependency probe uses the recorded text and block',
        run = function()
            local case = {
                dependency = {
                    kind = 'definition',
                    block = 'call_signature',
                    token = 'config',
                    probe = 'fn snapshot_path(config,id)',
                },
            }
            local probe = assert(bank_context.probe_text(case))
            assert(probe.text == 'fn snapshot_path(config,id)')
            assert(probe.block == 'call_signature')
        end,
    },
    {
        name = 'dependency probe refuses a case with no recorded text',
        run = function()
            local probe, note = bank_context.probe_text { dependency = { kind = 'doc', block = 'call_signature' } }
            assert(probe == nil)
            assert(note:find('no probe', 1, true))
        end,
    },
    {
        name = 'context blocks name the five injected blocks',
        run = function()
            local context = table.concat({
                'enclosing: fn f()',
                'symbols:',
                'hover: x',
                'call_signature: fn g()',
                'diagnostics:',
                '- line 1: boom',
            }, '\n')
            local blocks = bank_context.context_blocks(context)
            local names = {}
            for _, block in ipairs(blocks) do
                names[#names + 1] = block.name
            end
            assert(table.concat(names, ',') == 'enclosing,symbols,hover,call_signature,diagnostics')
            assert(context:sub(blocks[5].first, blocks[5].last):find('boom', 1, true))
        end,
    },
}
