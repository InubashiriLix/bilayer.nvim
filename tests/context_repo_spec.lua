local helpers = require 'tests.helpers'

local function make_temp_project()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/src', 'p')
    vim.fn.writefile({
        '[package]',
        'name = "demo"',
        'version = "0.1.0"',
        '',
        '[dependencies]',
        'parking-lot = "0.12"',
        'serde = "1.0"',
    }, root .. '/Cargo.toml')
    vim.fn.writefile({
        '/// Message sent by the server.',
        '#[derive(Debug)]',
        'pub enum ServerMessage {',
        '    Welcome { name: String },',
        '    Heartbeat { seq: u64 },',
        '}',
        '',
        '/// Send a control command to the daemon.',
        'pub fn control_request(paths: &Paths, endpoint: &str) -> Result<String> {',
        '    let _ = (paths, endpoint);',
        '    Ok(String::new())',
        '}',
    }, root .. '/src/protocol.rs')
    vim.fn.writefile({
        'use crate::protocol::{ServerMessage, control_request};',
        '',
        'pub fn handle_metrics(paths: &Paths) -> Result<String> {',
        '    let msg = ServerMessage::Welcome { name: "ok".into() };',
        '    let _ = msg;',
        '    control_request(paths, "/v1/metrics?window=60&bucket=5")',
        '}',
    }, root .. '/src/sibling.rs')
    vim.fn.writefile({
        'use crate::protocol::ServerMessage;',
        '',
        'pub fn handle_events(paths: &Paths) -> Result<String> {',
        '    match recv_message() {',
        '        ServerMessage::',
        '    }',
        '}',
    }, root .. '/src/main.rs')
    return root
end

return {
    {
        name = 'repo context collects manifest, imported symbol definitions, and similar chunks',
        run = function()
            local root = make_temp_project()
            local bufnr
            local ok, err = xpcall(function()
                helpers.setup_root_config {
                    context_providers = {
                        repo = {
                            enable = true,
                            max_chars = 4000,
                            format = 'comment',
                        },
                    },
                }
                local repo = helpers.reload 'bilayer.context.repo'
                repo.reset()

                bufnr = vim.fn.bufadd(root .. '/src/main.rs')
                vim.fn.bufload(bufnr)
                vim.api.nvim_set_current_buf(bufnr)
                vim.bo[bufnr].filetype = 'rust'
                vim.bo[bufnr].commentstring = '// %s'
                vim.api.nvim_win_set_cursor(0, { 5, 22 })

                local utils = helpers.reload 'bilayer.utils'
                local ctx = utils.get_context(utils.make_cmp_context())

                helpers.expect_truthy(ctx.opts.repo_context, 'expected repo context to be collected')
                helpers.expect_match(ctx.opts.repo_context, 'parking_lot')
                helpers.expect_match(ctx.opts.repo_context, 'Welcome { name: String }')
                helpers.expect_match(ctx.opts.repo_context, 'src/sibling.rs')
                helpers.expect_equal(ctx.opts.relative_path, 'src/main.rs')

                local _, stats2 = repo.collect(bufnr, {
                    lines_before = ctx.lines_before,
                    lines_after = ctx.lines_after,
                    cursor_line = 4,
                    cursor_col = 22,
                })
                helpers.expect_truthy(stats2.cache_hit, 'second collection should hit workspace cache')
                helpers.expect_truthy(stats2.elapsed_ms < 100, 'warm collection must stay fast')
            end, debug.traceback)

            if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
                pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
            end
            vim.fn.delete(root, 'rf')
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'repo context resolves qualified impl Type::new constructor signatures',
        run = function()
            local root = vim.fn.tempname()
            vim.fn.mkdir(root .. '/src', 'p')
            vim.fn.writefile({
                'pub struct HotReloader {}',
                'impl HotReloader {',
                '    pub fn new(paths: &Paths) -> Result<Self> {',
                '        Ok(Self {})',
                '    }',
                '}',
            }, root .. '/src/hot_reload.rs')
            vim.fn.writefile({
                'use crate::hot_reload::HotReloader;',
                'fn start(paths: &Paths) {',
                '    let r = HotReloader::new(',
                '}',
            }, root .. '/src/daemon.rs')

            local bufnr
            local ok, err = xpcall(function()
                helpers.setup_root_config {
                    context_providers = {
                        repo = { enable = true, max_chars = 2400, format = 'comment' },
                    },
                }
                local repo = helpers.reload 'bilayer.context.repo'
                repo.reset()
                bufnr = vim.fn.bufadd(root .. '/src/daemon.rs')
                vim.fn.bufload(bufnr)
                vim.api.nvim_set_current_buf(bufnr)
                vim.bo[bufnr].filetype = 'rust'
                vim.bo[bufnr].commentstring = '// %s'
                vim.api.nvim_win_set_cursor(0, { 3, 28 })

                local text = repo.collect(bufnr, { cursor_line = 2, cursor_col = 28 })
                helpers.expect_truthy(text, 'expected HotReloader::new definition')
                helpers.expect_match(text, 'pub fn new%(paths: &Paths%)')
            end, debug.traceback)
            if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
                pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
            end
            vim.fn.delete(root, 'rf')
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'utils.get_context preserves top-of-file imports when truncating long files',
        run = function()
            helpers.setup_root_config {
                context_window = 300,
                context_ratio = 0.8,
            }
            local utils = helpers.reload 'bilayer.utils'
            local lines = {
                'use crate::important_mod::SpecialType;',
                'use parking_lot::Mutex;',
                '',
            }
            for i = 1, 30 do
                lines[#lines + 1] = ('let filler_var_%d = %d;'):format(i, i)
            end
            lines[#lines + 1] = 'let target = '
            local bufnr = helpers.create_buffer(lines, { #lines, 13 })
            local ctx = utils.get_context(utils.make_cmp_context())
            helpers.delete_buffer(bufnr)

            helpers.expect_truthy(ctx.opts.is_incomplete_before)
            helpers.expect_match(ctx.lines_before, 'use crate::important_mod::SpecialType;')
            helpers.expect_match(ctx.lines_before, 'let target =')
        end,
    },
    {
        name = 'lsp context skips cursor-line diagnostics and redundant enclosing headers when configured',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        hover = false,
                        call_signature = false,
                        skip_cursor_line_diagnostics = true,
                        dedupe_visible = true,
                    },
                },
            }
            local bufnr = helpers.create_buffer({
                'fn demo() {',
                '    let a = 1;',
                '    let b = ',
                '}',
            }, { 3, 12 })
            local lsp = helpers.reload 'bilayer.context.lsp'

            local original_parser = vim.treesitter.get_parser
            local original_diag = vim.diagnostic.get
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {
                    { lnum = 2, severity = vim.diagnostic.severity.ERROR, message = 'cursor syntax error' },
                    { lnum = 1, severity = vim.diagnostic.severity.ERROR, message = 'missing field foo' },
                }
            end

            local ok, text = pcall(function()
                return lsp.collect(
                    bufnr,
                    { lines_before = 'fn demo() {\n    let a = 1;\n    let b = ', lines_after = '\n}' }
                )
            end)

            vim.treesitter.get_parser = original_parser
            vim.diagnostic.get = original_diag
            helpers.delete_buffer(bufnr)

            helpers.expect_truthy(ok, tostring(text))
            helpers.expect_truthy(text)
            helpers.expect_falsy(text:find('cursor syntax error', 1, true), 'cursor-line diagnostic must be skipped')
            helpers.expect_match(text, 'missing field foo')
        end,
    },
    {
        name = 'openai fim puts repo_context before path header when fim_header is path',
        run = function()
            local original_key = vim.env.MINUET_TEST_REPO_KEY
            vim.env.MINUET_TEST_REPO_KEY = 'test-key'
            local bufnr
            local ok, err = xpcall(function()
                helpers.setup_root_config {
                    provider_options = {
                        openai_fim_compatible = {
                            api_key = 'MINUET_TEST_REPO_KEY',
                            end_point = 'https://example.invalid/v1/completions',
                        },
                    },
                }
                bufnr = helpers.create_buffer({ 'fn f() {}' }, { 1, 5 })
                vim.bo[bufnr].filetype = 'rust'
                vim.bo[bufnr].commentstring = '// %s'

                local base = helpers.reload 'bilayer.backends.openai_base'
                local options = vim.deepcopy(require('bilayer').config.provider_options.openai_fim_compatible)
                local req = base.build_fim_request(options, {
                    lines_before = 'fn f(',
                    lines_after = ') {}',
                    opts = {
                        is_incomplete_before = false,
                        is_incomplete_after = false,
                        relative_path = 'src/lib.rs',
                        fim_header = 'path',
                        repo_context = '// Path: src/types.rs\n// pub struct Foo;',
                    },
                })
                helpers.expect_equal(
                    req.body.prompt,
                    '// Path: src/types.rs\n// pub struct Foo;\n\n// Path: src/lib.rs\nfn f('
                )
            end, debug.traceback)
            vim.env.MINUET_TEST_REPO_KEY = original_key
            helpers.delete_buffer(bufnr)
            if not ok then
                error(err, 0)
            end
        end,
    },
}
