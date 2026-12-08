local helpers = require 'tests.helpers'

-- The auto trigger only fires in normal file buffers; helpers.create_buffer
-- makes scratch buffers, so clear the buftype.
local function create_normal_buffer(lines, cursor)
    local bufnr = helpers.create_buffer(lines, cursor)
    vim.bo[bufnr].buftype = ''
    return bufnr
end

return {
    {
        name = 'interweave auto trigger fires a single prediction after the debounce gap',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    provider = 'test',
                    auto_trigger = {
                        debounce = 20,
                    },
                    editable_region = {
                        lines_before = 0,
                        lines_after = 0,
                    },
                },
            }

            local complete_count = 0

            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function()
                    complete_count = complete_count + 1
                end,
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = create_normal_buffer({ 'return 1' }, { 1, 8 })
            interweave.action.enable_auto_trigger()

            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr, modeline = false })
            vim.wait(5, function()
                return false
            end, 5)
            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr, modeline = false })

            helpers.wait_until(function()
                return complete_count > 0
            end, 1000, 'auto trigger did not fire a prediction')

            -- The two text changes are within one debounce gap, so they must
            -- collapse into a single request.
            vim.wait(60, function()
                return false
            end, 10)
            helpers.expect_equal(complete_count, 1, 'debounced text changes should produce one request')

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'interweave auto trigger ignores a cancelled callback that was already queued',
        run = function()
            helpers.setup_root_config { interweave = { provider = 'test', auto_trigger = { debounce = 20 } } }
            local calls = 0
            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function()
                    calls = calls + 1
                end,
            }
            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()
            local bufnr = create_normal_buffer({ 'return 1' }, { 1, 8 })
            interweave.action.enable_auto_trigger()
            local original = vim.defer_fn
            local deferred = {}
            vim.defer_fn = function(callback, timeout)
                if timeout ~= 20 then
                    return original(callback, timeout)
                end
                local fake = { callback = callback, stopped = false, closed = false }
                function fake:stop()
                    self.stopped = true
                end
                function fake:close()
                    self.closed = true
                end
                function fake:is_closing()
                    return self.closed
                end
                deferred[#deferred + 1] = fake
                return fake
            end
            local ok, err = xpcall(function()
                vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr })
                vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr })
                helpers.expect_equal(#deferred, 2)
                helpers.expect_truthy(deferred[1].stopped)
                deferred[1].callback()
                helpers.expect_equal(calls, 0, 'a cancelled callback must not request a prediction')
                deferred[2].callback()
                helpers.expect_equal(calls, 1)
            end, debug.traceback)
            vim.defer_fn = original
            interweave.action.dismiss()
            helpers.delete_buffer(bufnr)
            if not ok then
                error(err)
            end
        end,
    },
    {
        name = 'interweave auto trigger stays quiet when disabled or gated by its own enable_predicates',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    provider = 'test',
                    auto_trigger = {
                        debounce = 20,
                    },
                },
            }

            local complete_count = 0

            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function()
                    complete_count = complete_count + 1
                end,
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = create_normal_buffer({ 'return 1' }, { 1, 8 })

            -- The buffer variable was never enabled, so nothing may fire.
            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr, modeline = false })
            vim.wait(100, function()
                return false
            end, 10)
            helpers.expect_equal(complete_count, 0, 'auto trigger fired in a buffer where it is disabled')

            -- With the buffer enabled but a failing interweave predicate, it must
            -- stay quiet as well.
            require('bilayer').config.interweave.auto_trigger.enable_predicates = {
                function()
                    return false
                end,
            }
            interweave.action.enable_auto_trigger()

            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr, modeline = false })
            vim.wait(100, function()
                return false
            end, 10)
            helpers.expect_equal(complete_count, 0, 'auto trigger fired despite a failing enable predicate')

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'interweave auto trigger ignores the global enable_predicates',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    provider = 'test',
                    auto_trigger = {
                        debounce = 20,
                    },
                },
            }

            -- The global predicate list gates inline completion only; interweave
            -- has its own list, so a failing global predicate must not stop
            -- an automatic prediction.
            require('bilayer').config.enable_predicates = {
                function()
                    return false
                end,
            }

            local complete_count = 0

            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function()
                    complete_count = complete_count + 1
                end,
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = create_normal_buffer({ 'return 1' }, { 1, 8 })
            interweave.action.enable_auto_trigger()

            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr, modeline = false })

            helpers.wait_until(function()
                return complete_count > 0
            end, 1000, 'auto trigger did not fire despite the global predicate list being irrelevant')

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'interweave auto trigger flushes recent edits with its shorter timeout while manual predict keeps the default',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    provider = 'test',
                    auto_trigger = {
                        debounce = 20,
                        flush_timeout = 50,
                    },
                },
            }

            local captured_flush_opts

            -- Stub the edits module before bilayer.interweave is (re)loaded: it is
            -- required at module top level, and context.build calls
            -- edits.render() while building the prompt.
            package.loaded['bilayer.interweave.edits'] = {
                setup = function() end,
                ensure_setup = function() end,
                render = function()
                    return ''
                end,
                flush = function(_, opts)
                    captured_flush_opts = opts
                end,
            }

            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function() end,
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local bufnr = create_normal_buffer({ 'return 1' }, { 1, 8 })
            interweave.action.enable_auto_trigger()

            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr, modeline = false })

            helpers.wait_until(function()
                return captured_flush_opts ~= nil
            end, 1000, 'auto trigger did not flush recent edits')

            helpers.expect_equal(captured_flush_opts, { wait = true, timeout = 50 })

            captured_flush_opts = nil
            interweave.action.predict()

            helpers.expect_equal(
                captured_flush_opts,
                { wait = true },
                'manual predict should keep the default flush timeout'
            )

            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'disabling Interweave auto trigger cancels pending predictions',
        run = function()
            helpers.setup_root_config { interweave = { provider = 'test', auto_trigger = { debounce = 20 } } }
            local calls = 0
            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function()
                    calls = calls + 1
                end,
            }
            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()
            local bufnr = create_normal_buffer({ 'return 1' }, { 1, 8 })
            interweave.action.enable_auto_trigger()
            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr })
            interweave.action.disable_auto_trigger()
            vim.wait(70, function()
                return false
            end, 5)
            helpers.expect_equal(calls, 0, 'disabled auto trigger must not finish its pending prediction')
            interweave.action.enable_auto_trigger()
            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr })
            interweave.action.toggle_auto_trigger()
            vim.wait(70, function()
                return false
            end, 5)
            helpers.expect_equal(calls, 0, 'toggled-off auto trigger must not finish its pending prediction')
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'reconfiguring Interweave cancels an earlier auto-trigger timer',
        run = function()
            helpers.setup_root_config { interweave = { provider = 'test', auto_trigger = { debounce = 20 } } }
            local calls = 0
            package.loaded['bilayer.interweave.backends.test'] = {
                complete = function()
                    calls = calls + 1
                end,
            }
            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()
            local bufnr = create_normal_buffer({ 'return 1' }, { 1, 8 })
            interweave.action.enable_auto_trigger()
            vim.api.nvim_exec_autocmds('TextChangedI', { buffer = bufnr })
            interweave.setup()
            vim.wait(70, function()
                return false
            end, 5)
            helpers.expect_equal(calls, 0, 'an old setup must not request after reconfiguration')
            helpers.delete_buffer(bufnr)
        end,
    },
    {
        name = 'interweave auto_trigger_ft enables the buffer variable per filetype and honors the ignore list',
        run = function()
            helpers.setup_root_config {
                interweave = {
                    auto_trigger = {
                        auto_trigger_ft = { 'lua' },
                    },
                },
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local lua_bufnr = create_normal_buffer { 'return 1' }
            vim.bo[lua_bufnr].filetype = 'lua'
            helpers.expect_truthy(
                vim.b[lua_bufnr].bilayer_interweave_auto_trigger,
                'lua buffer should have auto trigger enabled'
            )

            local text_bufnr = create_normal_buffer { 'hello' }
            vim.bo[text_bufnr].filetype = 'text'
            helpers.expect_falsy(
                vim.b[text_bufnr].bilayer_interweave_auto_trigger,
                'text buffer should not have auto trigger enabled'
            )

            helpers.delete_buffer(lua_bufnr)
            helpers.delete_buffer(text_bufnr)

            helpers.setup_root_config {
                interweave = {
                    auto_trigger = {
                        auto_trigger_ft = { '*' },
                        auto_trigger_ignore_ft = { 'text' },
                    },
                },
            }

            interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local ignored_bufnr = create_normal_buffer { 'hello' }
            vim.bo[ignored_bufnr].filetype = 'text'
            helpers.expect_falsy(
                vim.b[ignored_bufnr].bilayer_interweave_auto_trigger,
                'ignored filetype should not have auto trigger enabled'
            )

            local enabled_bufnr = create_normal_buffer { 'return 1' }
            vim.bo[enabled_bufnr].filetype = 'lua'
            helpers.expect_truthy(
                vim.b[enabled_bufnr].bilayer_interweave_auto_trigger,
                'wildcard filetype should enable auto trigger'
            )

            helpers.delete_buffer(ignored_bufnr)
            helpers.delete_buffer(enabled_bufnr)
        end,
    },
}
