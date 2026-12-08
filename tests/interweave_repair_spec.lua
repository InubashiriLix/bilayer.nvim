local helpers = require 'tests.helpers'

-- The prompt a normal prediction produced before the diagnostics placeholder
-- existed, pinned byte for byte.
local normal_prediction_prompt = 'zero\n<editable_region>\none\ntw<cursor_position/>o\nthree\n</editable_region>\n'

local diagnostic_namespace = vim.api.nvim_create_namespace 'bilayer_interweave_repair_spec'

---@param lnum integer zero-based line of the diagnostic
---@param message string
---@param severity? integer
---@return vim.Diagnostic
local function make_diagnostic(lnum, message, severity)
    return {
        lnum = lnum,
        col = 0,
        end_lnum = lnum,
        end_col = 1,
        severity = severity or vim.diagnostic.severity.ERROR,
        message = message,
    }
end

---@param line_count integer
---@return string[]
local function make_lines(line_count)
    local lines = {}
    for index = 0, line_count - 1 do
        lines[index + 1] = 'line' .. index
    end
    return lines
end

return {
    {
        name = 'interweave.context.build keeps a normal prediction prompt byte-identical without diagnostics',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    editable_region = {
                        lines_before = 1,
                        lines_after = 1,
                    },
                },
            }

            local context = helpers.reload 'bilayer.interweave.context'
            local bufnr = helpers.create_buffer({ 'zero', 'one', 'two', 'three' }, { 3, 2 })

            local built = context.build(bufnr)
            local prompt = require('bilayer.interweave.utils').make_interweave_llm_shot(
                built,
                require('bilayer').config.interweave.provider_options.gemini.chat_input
            )

            helpers.delete_buffer(bufnr)

            helpers.expect_equal(built.diagnostics, '')
            helpers.expect_equal(prompt, normal_prediction_prompt)
        end,
    },
    {
        name = 'interweave.context.build anchors the editable region on the diagnostic and clamps it to the buffer',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    editable_region = {
                        lines_before = 0,
                        lines_after = 0,
                    },
                },
            }

            local context = helpers.reload 'bilayer.interweave.context'
            local bufnr = helpers.create_buffer(make_lines(10), { 1, 0 })

            local built = context.build(bufnr, {
                context_lines = 2,
                diagnostic = make_diagnostic(4, 'boom'),
            })

            helpers.expect_equal(built.range, { start_row = 2, end_row = 7 })
            helpers.expect_equal(built.original_lines, { 'line2', 'line3', 'line4', 'line5', 'line6' })
            helpers.expect_equal(built.editable_region_before_cursor, 'line2\nline3\n')
            helpers.expect_equal(built.editable_region_after_cursor, 'line4\nline5\nline6')

            local at_start = context.build(bufnr, {
                context_lines = 3,
                diagnostic = make_diagnostic(1, 'boom'),
            })
            helpers.expect_equal(at_start.range, { start_row = 0, end_row = 5 })

            local at_end = context.build(bufnr, {
                context_lines = 3,
                diagnostic = make_diagnostic(8, 'boom'),
            })
            helpers.expect_equal(at_end.range, { start_row = 5, end_row = 10 })

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'interweave.context.build lists and truncates the diagnostics block',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    repair = {
                        context_lines = 2,
                    },
                },
            }

            local context = helpers.reload 'bilayer.interweave.context'
            local bufnr = helpers.create_buffer(make_lines(20), { 1, 0 })

            vim.diagnostic.set(diagnostic_namespace, bufnr, {
                make_diagnostic(11, 'cannot find value `x` in this scope'),
                make_diagnostic(13, 'expected `;`, found `}`', vim.diagnostic.severity.WARN),
            })

            local built = context.build(bufnr, {
                diagnostic = make_diagnostic(11, 'cannot find value `x` in this scope'),
            })

            local expected = table.concat({
                'The language server reports these problems in the code below:',
                '- line 12: cannot find value `x` in this scope',
                '- line 14: expected `;`, found `}`',
                'Fix them. Keep everything else unchanged.',
            }, '\n')
            helpers.expect_equal(built.diagnostics, expected)

            helpers.delete_buffer(bufnr)

            local long_bufnr = helpers.create_buffer(make_lines(5), { 1, 0 })
            local truncated = context.build(long_bufnr, {
                diagnostic = make_diagnostic(2, string.rep('x', 200)),
            })

            local expected_truncated = table.concat({
                'The language server reports these problems in the code below:',
                '- line 3: ' .. string.rep('x', 160),
                'Fix them. Keep everything else unchanged.',
            }, '\n')
            helpers.expect_equal(truncated.diagnostics, expected_truncated)

            helpers.delete_buffer(long_bufnr)
        end,
    },
    {
        name = 'interweave.context.build caps the diagnostics block at repair.max_diagnostics',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    repair = {
                        max_diagnostics = 2,
                    },
                },
            }

            local context = helpers.reload 'bilayer.interweave.context'
            local bufnr = helpers.create_buffer(make_lines(10), { 1, 0 })

            vim.diagnostic.set(diagnostic_namespace, bufnr, {
                make_diagnostic(0, 'm0'),
                make_diagnostic(1, 'm1'),
                make_diagnostic(2, 'm2'),
                make_diagnostic(3, 'm3'),
            })

            local built = context.build(bufnr, { diagnostic = make_diagnostic(0, 'm0') })

            local expected = table.concat({
                'The language server reports these problems in the code below:',
                '- line 1: m0',
                '- line 2: m1',
                'Fix them. Keep everything else unchanged.',
            }, '\n')
            helpers.expect_equal(built.diagnostics, expected)

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'interweave.action.repair notifies when there is no diagnostic and does not call the backend',
        run = function()
            helpers.setup_root_config {
                notify = 'verbose',
                interweave = {
                    provider = 'test',
                },
            }

            local backend_calls = 0
            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function()
                    backend_calls = backend_calls + 1
                end,
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = helpers.create_buffer({ 'return 1' }, { 1, 0 })
            local notifications, restore_notifications = helpers.capture_notifications()

            interweave.action.repair()

            restore_notifications()
            helpers.delete_buffer(bufnr)

            helpers.expect_equal(backend_calls, 0)

            local notified = false
            for _, notification in ipairs(notifications) do
                if notification.msg:find('no diagnostic to repair', 1, true) then
                    notified = true
                    break
                end
            end
            helpers.expect_truthy(notified, 'expected a notification that there is no diagnostic to repair')
        end,
    },
    {
        name = 'interweave.action.repair repairs the diagnostic covering the cursor line',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    provider = 'test',
                    repair = {
                        context_lines = 1,
                    },
                },
            }

            local seen_context
            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function(context)
                    seen_context = context
                end,
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = helpers.create_buffer(make_lines(12), { 4, 0 })
            vim.diagnostic.set(diagnostic_namespace, bufnr, {
                {
                    lnum = 2,
                    col = 0,
                    end_lnum = 4,
                    end_col = 1,
                    severity = vim.diagnostic.severity.ERROR,
                    message = 'covering',
                },
                make_diagnostic(8, 'other'),
            })

            interweave.action.repair()

            helpers.delete_buffer(bufnr)

            helpers.expect_truthy(seen_context, 'the backend was not called')
            helpers.expect_equal(seen_context.range, { start_row = 1, end_row = 6 })
            helpers.expect_equal(seen_context.original_lines, { 'line1', 'line2', 'line3', 'line4', 'line5' })
            helpers.expect_match(seen_context.diagnostics, 'line 3: covering')
        end,
    },
    {
        name = 'interweave.action.repair falls back to the nearest diagnostic below the cursor',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    provider = 'test',
                    repair = {
                        context_lines = 1,
                    },
                },
            }

            local seen_context
            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function(context)
                    seen_context = context
                end,
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = helpers.create_buffer(make_lines(12), { 6, 0 })
            vim.diagnostic.set(diagnostic_namespace, bufnr, {
                make_diagnostic(2, 'above'),
                make_diagnostic(8, 'below'),
            })

            interweave.action.repair()

            helpers.delete_buffer(bufnr)

            helpers.expect_truthy(seen_context, 'the backend was not called')
            helpers.expect_equal(seen_context.range, { start_row = 7, end_row = 10 })
            helpers.expect_equal(seen_context.original_lines, { 'line7', 'line8', 'line9' })
            helpers.expect_match(seen_context.diagnostics, 'line 9: below')
        end,
    },
    {
        name = 'interweave.hint reports the number of error and warning diagnostics',
        run = function()
            helpers.setup_root_config {}

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = helpers.create_buffer({ 'a', 'b', 'c' }, { 1, 0 })
            helpers.expect_equal(interweave.hint(), '')

            vim.diagnostic.set(diagnostic_namespace, bufnr, {
                make_diagnostic(0, 'first'),
                make_diagnostic(1, 'second', vim.diagnostic.severity.WARN),
                make_diagnostic(2, 'info', vim.diagnostic.severity.INFO),
            })
            helpers.expect_equal(interweave.hint(), '2 errors')

            package.loaded['bilayer'].config.interweave.repair.hint = false
            helpers.expect_equal(interweave.hint(), '')

            helpers.delete_buffer(bufnr)
        end,
    },
}
