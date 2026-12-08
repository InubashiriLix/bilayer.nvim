-- Offline checks for the next-edit situation gate.
--
-- The hard blocks for macro recording, the completion menu and the command-line
-- window need an interactive editor, so they are not exercised here.
local helpers = require 'tests.helpers'
helpers.ensure_runtime()

local cases = {}
local function case(name, run)
    cases[#cases + 1] = { name = 'next-edit situation: ' .. name, run = run }
end

local defaults = {
    enable = true,
    min_idle_ms = 180,
    scroll_settle_ms = 250,
    undo_settle_ms = 300,
    paste_settle_ms = 400,
    max_per_minute = 8,
    backoff = { base_ms = 2000, max_ms = 30000 },
}

---@class SituationTestContext
---@field module table
---@field opts table
---@field advance fun(ms: integer)

---A fresh module with a driven clock and gate config.
---@param overrides? table
---@return SituationTestContext
local function fresh(overrides)
    local module = helpers.reload 'bilayer.next_edit.situation'
    local now = 0
    module._now = function()
        return now
    end
    module.reset()
    return {
        module = module,
        opts = { situation = vim.tbl_deep_extend('force', defaults, overrides or {}) },
        advance = function(ms)
            now = now + ms
        end,
    }
end

---@param lines string[]
---@param cursor integer[]
---@param run fun(bufnr: integer)
local function with_buffer(lines, cursor, run)
    local bufnr = helpers.create_buffer(lines, cursor)
    vim.bo[bufnr].buftype = ''
    local ok, err = xpcall(function()
        run(bufnr)
    end, debug.traceback)
    pcall(vim.cmd, 'normal! \27')
    helpers.delete_buffer(bufnr)
    if not ok then
        error(err)
    end
end

case('disabled gate passes', function()
    local ctx = fresh { enable = false }
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)
        helpers.expect_equal(ctx.module.stats().counts, {})
        helpers.expect_equal(ctx.module.stats().last_reason, nil)
    end)
end)

case('a recent key holds as typing until min_idle_ms has passed', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1', 'local b = 2' }, { 1, 0 }, function(bufnr)
        ctx.module.setup(ctx.opts)
        ctx.module.setup(ctx.opts)
        vim.api.nvim_feedkeys('l', 'x', false)
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'typing')
        local stats = ctx.module.stats()
        helpers.expect_equal(stats.counts.typing, 1)
        helpers.expect_equal(stats.last_reason, 'typing')
        ctx.advance(180)
        hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)
    end)
end)

case('scroll and yank listeners hold until their settle time has passed', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1', 'local b = 2' }, { 1, 0 }, function(bufnr)
        ctx.module.setup(ctx.opts)
        vim.api.nvim_exec_autocmds('CursorMovedI', {})
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'scrolling')
        ctx.advance(250)
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))

        vim.cmd 'normal! yy'
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'typing')
        ctx.advance(180)
        hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'paste')
        ctx.advance(220)
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))
    end)
end)

case('dismiss backoff grows with each ignore and caps at max_ms', function()
    local ctx = fresh { backoff = { base_ms = 2000, max_ms = 3000 } }
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        ctx.module.note_ignored()
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'backoff')
        ctx.advance(2000)
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))

        ctx.module.note_ignored()
        ctx.advance(2999)
        hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'backoff')
        ctx.advance(1)
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))
    end)
end)

case('an accepted prediction clears the dismiss backoff', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        ctx.module.note_ignored()
        helpers.expect_truthy(ctx.module.should_hold(bufnr, ctx.opts))
        ctx.module.note_accepted()
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)
    end)
end)

case('rate limit holds after max_per_minute shows inside a minute', function()
    local ctx = fresh { max_per_minute = 2 }
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        ctx.module.note_shown()
        ctx.module.note_shown()
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))
        ctx.module.note_shown()
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'rate_limit')
        ctx.advance(59999)
        helpers.expect_truthy(ctx.module.should_hold(bufnr, ctx.opts))
        ctx.advance(1)
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))
    end)
end)

case('visual mode holds as mode', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        vim.cmd 'normal! V'
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'mode')
        vim.cmd 'normal! \27'
        hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)
    end)
end)

case('diff mode holds as diff_mode', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        vim.cmd 'diffthis'
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'diff_mode')
        vim.cmd 'diffoff'
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))
    end)
end)

case('readonly buffer holds as not_editable', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        vim.bo[bufnr].readonly = true
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'not_editable')
        vim.bo[bufnr].readonly = false
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))
    end)
end)

case('special buffer holds as special_buffer', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1' }, { 1, 0 }, function(bufnr)
        vim.bo[bufnr].buftype = 'nofile'
        local hold, reason = ctx.module.should_hold(bufnr, ctx.opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'special_buffer')
        vim.bo[bufnr].buftype = ''
        helpers.expect_falsy(ctx.module.should_hold(bufnr, ctx.opts))
    end)
end)

case('blank cursor line without history holds', function()
    local ctx = fresh()
    with_buffer({ 'local a = 1', '   ' }, { 2, 0 }, function(bufnr)
        local opts = {
            situation = ctx.opts.situation,
            cursor = { 2, 0 },
            filetype = 'lua',
            history_events = {},
        }
        local hold, reason = ctx.module.should_hold(bufnr, opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'blank_line')

        opts.history_events = { { seq = 1 } }
        hold, reason = ctx.module.should_hold(bufnr, opts)
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)

        opts.cursor = { 1, 0 }
        opts.history_events = {}
        hold, reason = ctx.module.should_hold(bufnr, opts)
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)

        -- Without history information the position checks are skipped.
        hold, reason = ctx.module.should_hold(bufnr, { situation = ctx.opts.situation, cursor = { 2, 0 } })
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)
    end)
end)

case('comment and string positions hold when a parser is available', function()
    local ctx = fresh()
    with_buffer({ '-- a comment', 'local b = "hello"' }, { 1, 3 }, function(bufnr)
        local ok_parser = pcall(function()
            return vim.treesitter.get_parser(bufnr, vim.treesitter.language.get_lang 'lua' or 'lua')
        end)
        if not ok_parser then
            return
        end
        local opts = {
            situation = ctx.opts.situation,
            cursor = { 1, 3 },
            filetype = 'lua',
            history_events = { { seq = 1 } },
        }
        local hold, reason = ctx.module.should_hold(bufnr, opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'in_comment_or_string')

        opts.cursor = { 2, 12 }
        hold, reason = ctx.module.should_hold(bufnr, opts)
        helpers.expect_truthy(hold)
        helpers.expect_equal(reason, 'in_comment_or_string')

        opts.cursor = { 2, 0 }
        hold, reason = ctx.module.should_hold(bufnr, opts)
        helpers.expect_falsy(hold)
        helpers.expect_equal(reason, nil)
    end)
end)

return cases
