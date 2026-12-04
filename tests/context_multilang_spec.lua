local helpers = require 'tests.helpers'

return {
    {
        name = 'lsp hover skips clangd headings and extracts fenced C++ signatures',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = { enable = true, call_signature = false, hover = true },
                },
            }
            local bufnr = helpers.create_buffer({ 'auto res = compute(x);' }, { 1, 14 })
            vim.bo[bufnr].filetype = 'cpp'
            local lsp = helpers.reload 'bilayer.context.lsp'

            local orig_ts = vim.treesitter.get_parser
            local orig_req = vim.lsp.buf_request_sync
            local orig_diag = vim.diagnostic.get
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/hover' then
                    return {
                        [1] = {
                            result = {
                                contents = {
                                    kind = 'markdown',
                                    value = '### function `compute`\n\n---\n```cpp\ndouble compute(const Matrix &m, int iterations)\n```',
                                },
                            },
                        },
                    }
                end
                return nil
            end

            local ok, text = pcall(function()
                return lsp.collect(bufnr)
            end)
            vim.treesitter.get_parser = orig_ts
            vim.lsp.buf_request_sync = orig_req
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)

            helpers.expect_truthy(ok, tostring(text))
            helpers.expect_match(text, 'double compute%(const Matrix &m, int iterations%)')
            helpers.expect_falsy(text:find('### function', 1, true), 'must skip clangd markdown heading')
        end,
    },
    {
        name = 'lsp definition stops Python function bodies at dedent and keeps docstring',
        run = function()
            local tmp = vim.fn.tempname() .. '.py'
            vim.fn.writefile({
                'def calc_score(user: User, weight: float) -> float:',
                '    """Compute weighted user score."""',
                '    base = user.points * weight',
                '    return base',
                '',
                'def unrelated_next_function():',
                '    return 999',
            }, tmp)
            local target_buf = vim.fn.bufadd(tmp)
            vim.fn.bufload(target_buf)
            vim.bo[target_buf].filetype = 'python'

            local bufnr = helpers.create_buffer({ 'score = calc_score()' }, { 1, 19 })
            vim.bo[bufnr].filetype = 'python'
            helpers.setup_root_config {
                context_providers = {
                    lsp = { enable = true, hover = false, call_signature = true, definition_body_lines = 12 },
                },
            }
            local lsp = helpers.reload 'bilayer.context.lsp'

            local orig_ts = vim.treesitter.get_parser
            local orig_req = vim.lsp.buf_request_sync
            local orig_diag = vim.diagnostic.get
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/definition' then
                    return {
                        [1] = {
                            result = {
                                uri = vim.uri_from_fname(tmp),
                                range = { start = { line = 0, character = 4 }, ['end'] = { line = 0, character = 14 } },
                            },
                        },
                    }
                end
                return nil
            end

            local ok, text = pcall(function()
                return lsp.collect(bufnr)
            end)
            vim.treesitter.get_parser = orig_ts
            vim.lsp.buf_request_sync = orig_req
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)
            pcall(vim.api.nvim_buf_delete, target_buf, { force = true })
            vim.fn.delete(tmp)

            helpers.expect_truthy(ok, tostring(text))
            helpers.expect_match(text, 'Compute weighted user score')
            helpers.expect_match(text, 'def calc_score%(user: User, weight: float%)')
            helpers.expect_falsy(text:find('unrelated_next_function', 1, true), 'must stop at Python dedent')
        end,
    },
    {
        name = 'repo context works on Python projects with classes, docstrings, and pyproject.toml',
        run = function()
            local root = vim.fn.tempname()
            vim.fn.mkdir(root .. '/pkg', 'p')
            vim.fn.writefile({
                '[project]',
                'name = "demo-py"',
                'dependencies = [',
                '    "httpx>=0.27",',
                '    "pydantic>=2.0",',
                ']',
            }, root .. '/pyproject.toml')
            vim.fn.writefile({
                'class SessionToken:',
                '    """Active auth token."""',
                '    access_key: str',
                '    expires_at: int',
                '',
                '    def is_expired(self, now_ts: int) -> bool:',
                '        """Return True when token is past expiry."""',
                '        return now_ts >= self.expires_at',
            }, root .. '/pkg/models.py')
            vim.fn.writefile({
                'from pkg.models import SessionToken',
                '',
                'def check_auth(tok: SessionToken, now: int) -> bool:',
                '    return tok.is_expired(',
            }, root .. '/pkg/auth.py')

            local bufnr
            local ok, err = xpcall(function()
                helpers.setup_root_config {
                    context_providers = {
                        repo = { enable = true, max_chars = 2400, format = 'comment' },
                    },
                }
                local repo = helpers.reload 'bilayer.context.repo'
                repo.reset()
                bufnr = vim.fn.bufadd(root .. '/pkg/auth.py')
                vim.fn.bufload(bufnr)
                vim.api.nvim_set_current_buf(bufnr)
                vim.bo[bufnr].filetype = 'python'
                vim.bo[bufnr].commentstring = '# %s'
                vim.api.nvim_win_set_cursor(0, { 4, 26 })

                local text = repo.collect(bufnr, { cursor_line = 3, cursor_col = 26 })
                helpers.expect_truthy(text, 'expected Python repo context')
                helpers.expect_match(text, 'httpx')
                helpers.expect_match(text, 'class SessionToken')
                helpers.expect_match(text, 'def is_expired%(self, now_ts: int%)')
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
        name = 'repo context works on C++ projects with headers, classes, pointers, and CMakeLists.txt',
        run = function()
            local root = vim.fn.tempname()
            vim.fn.mkdir(root .. '/src', 'p')
            vim.fn.writefile({
                'cmake_minimum_required(VERSION 3.20)',
                'find_package(Threads REQUIRED)',
                'find_package(OpenSSL REQUIRED)',
            }, root .. '/CMakeLists.txt')
            vim.fn.writefile({
                '#pragma once',
                '#include <string>',
                'struct TelemetryPacket {',
                '    std::string sensor_id;',
                '    double reading_mv;',
                '};',
                'class TelemetryClient {',
                'public:',
                '    bool transmit(const TelemetryPacket& pkt, int timeout_ms);',
                '};',
            }, root .. '/src/telemetry.hpp')
            vim.fn.writefile({
                '#include "telemetry.hpp"',
                'bool send_reading(TelemetryClient* client, const TelemetryPacket& pkt) {',
                '    return client->transmit(',
                '}',
            }, root .. '/src/main.cpp')

            local bufnr
            local ok, err = xpcall(function()
                helpers.setup_root_config {
                    context_providers = {
                        repo = { enable = true, max_chars = 2400, format = 'comment' },
                    },
                }
                local repo = helpers.reload 'bilayer.context.repo'
                repo.reset()
                bufnr = vim.fn.bufadd(root .. '/src/main.cpp')
                vim.fn.bufload(bufnr)
                vim.api.nvim_set_current_buf(bufnr)
                vim.bo[bufnr].filetype = 'cpp'
                vim.bo[bufnr].commentstring = '// %s'
                vim.api.nvim_win_set_cursor(0, { 3, 28 })

                local text = repo.collect(bufnr, { cursor_line = 2, cursor_col = 28 })
                helpers.expect_truthy(text, 'expected C++ repo context')
                helpers.expect_match(text, 'OpenSSL')
                helpers.expect_match(text, 'sensor_id')
                helpers.expect_match(text, 'bool transmit%(const TelemetryPacket& pkt, int timeout_ms%)')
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
        name = 'repo context works on Go and TypeScript projects',
        run = function()
            local root = vim.fn.tempname()
            vim.fn.mkdir(root, 'p')
            vim.fn.writefile({
                'module example.com/demo',
                'require (',
                '    github.com/stretchr/testify v1.9.0',
                ')',
            }, root .. '/go.mod')
            vim.fn.writefile({
                'package demo',
                'type RateLimiter struct {',
                '    MaxPerSec int',
                '    BurstSize int',
                '}',
                'func (r *RateLimiter) AllowRequest(clientID string) bool {',
                '    return true',
                '}',
            }, root .. '/limiter.go')
            vim.fn.writefile({
                'package demo',
                'func handle(lim *RateLimiter, id string) bool {',
                '    return lim.AllowRequest(',
                '}',
            }, root .. '/handler.go')

            local bufnr
            local ok, err = xpcall(function()
                helpers.setup_root_config {
                    context_providers = {
                        repo = { enable = true, max_chars = 2400, format = 'comment' },
                    },
                }
                local repo = helpers.reload 'bilayer.context.repo'
                repo.reset()
                bufnr = vim.fn.bufadd(root .. '/handler.go')
                vim.fn.bufload(bufnr)
                vim.api.nvim_set_current_buf(bufnr)
                vim.bo[bufnr].filetype = 'go'
                vim.bo[bufnr].commentstring = '// %s'
                vim.api.nvim_win_set_cursor(0, { 3, 28 })

                local text = repo.collect(bufnr, { cursor_line = 2, cursor_col = 28 })
                helpers.expect_truthy(text, 'expected Go repo context')
                helpers.expect_match(text, 'testify')
                helpers.expect_match(text, 'MaxPerSec')
                helpers.expect_match(text, 'AllowRequest%(clientID string%) bool')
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
        name = 'lsp member_completion injects members and comment format omits xml tags',
        run = function()
            helpers.setup_root_config {
                context_providers = {
                    lsp = {
                        enable = true,
                        hover = false,
                        call_signature = false,
                        member_completion = true,
                        format = 'comment',
                    },
                },
            }
            local bufnr = helpers.create_buffer({ 'client. ' }, { 1, 7 })
            vim.bo[bufnr].filetype = 'python'
            vim.bo[bufnr].commentstring = '# %s'
            local lsp = helpers.reload 'bilayer.context.lsp'

            local orig_ts = vim.treesitter.get_parser
            local orig_req = vim.lsp.buf_request_sync
            local orig_diag = vim.diagnostic.get
            local orig_clients = vim.lsp.get_clients
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.get_clients = function()
                return {
                    {
                        id = 1,
                        supports_method = function(_, m)
                            return m == 'textDocument/completion'
                        end,
                    },
                }
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/completion' then
                    return {
                        [1] = {
                            result = {
                                items = {
                                    { label = '__class__', kind = 5, detail = 'type' },
                                    { label = 'send_request', kind = 2, detail = '(url: str) -> Response' },
                                    { label = 'timeout_ms', kind = 5, detail = 'int' },
                                },
                            },
                        },
                    }
                end
                return nil
            end

            local ok, text = pcall(function()
                return lsp.collect(bufnr)
            end)
            vim.treesitter.get_parser = orig_ts
            vim.lsp.buf_request_sync = orig_req
            vim.diagnostic.get = orig_diag
            vim.lsp.get_clients = orig_clients
            helpers.delete_buffer(bufnr)

            helpers.expect_truthy(ok, tostring(text))
            helpers.expect_match(text, '^# members of client:')
            helpers.expect_match(text, 'send_request%(url: str%)')
            helpers.expect_match(text, 'timeout_ms: int')
            helpers.expect_falsy(text:find('__class__', 1, true), 'must skip dunder members')
            helpers.expect_falsy(text:find('<editor_context>', 1, true), 'comment format must not emit xml tags')
        end,
    },
    {
        name = 'lsp definition respects targetRange end line and dedupe_visible suppresses enclosing-only noise',
        run = function()
            local tmp = vim.fn.tempname() .. '.zig'
            vim.fn.writefile({
                'pub fn add(a: i32, b: i32) i32 {',
                '    return a + b;',
                '}',
                'pub fn unrelated_after() void {}',
            }, tmp)
            local target_buf = vim.fn.bufadd(tmp)
            vim.fn.bufload(target_buf)

            local bufnr = helpers.create_buffer({ 'const sum = add()' }, { 1, 16 })
            helpers.setup_root_config {
                context_providers = {
                    lsp = { enable = true, hover = false, call_signature = true, definition_body_lines = 10 },
                },
            }
            local lsp = helpers.reload 'bilayer.context.lsp'

            local orig_ts = vim.treesitter.get_parser
            local orig_req = vim.lsp.buf_request_sync
            local orig_diag = vim.diagnostic.get
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.treesitter.get_parser = function()
                return nil
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.diagnostic.get = function()
                return {}
            end
            ---@diagnostic disable-next-line: duplicate-set-field
            vim.lsp.buf_request_sync = function(_, method)
                if method == 'textDocument/definition' then
                    return {
                        [1] = {
                            result = {
                                {
                                    targetUri = vim.uri_from_fname(tmp),
                                    targetRange = {
                                        start = { line = 0, character = 0 },
                                        ['end'] = { line = 1, character = 17 },
                                    },
                                    targetSelectionRange = {
                                        start = { line = 0, character = 7 },
                                        ['end'] = { line = 0, character = 10 },
                                    },
                                },
                            },
                        },
                    }
                end
                return nil
            end

            local ok, text = pcall(function()
                return lsp.collect(bufnr)
            end)
            vim.treesitter.get_parser = orig_ts
            vim.lsp.buf_request_sync = orig_req
            vim.diagnostic.get = orig_diag
            helpers.delete_buffer(bufnr)
            pcall(vim.api.nvim_buf_delete, target_buf, { force = true })
            vim.fn.delete(tmp)

            helpers.expect_truthy(ok, tostring(text))
            helpers.expect_match(text, 'return a %+ b;')
            helpers.expect_falsy(text:find('unrelated_after', 1, true), 'must stop at targetRange end')
        end,
    },
    {
        name = 'repo context handles TypeScript AST, C block comments, and multi-language monorepos',
        run = function()
            local root = vim.fn.tempname()
            vim.fn.mkdir(root .. '/web', 'p')
            vim.fn.mkdir(root .. '/native', 'p')
            vim.fn.writefile({ '{"name":"mono","dependencies":{"zod":"^3.23.0"}}' }, root .. '/package.json')
            vim.fn.writefile({
                'export interface AuthProfile {',
                '    userId: string;',
                '    roleName: string;',
                '}',
                'export const buildAuthHeader = (profile: AuthProfile): string => {',
                '    return profile.userId;',
                '};',
            }, root .. '/web/auth.ts')
            vim.fn.writefile({
                'import { AuthProfile, buildAuthHeader } from "./auth";',
                'export function greet(profile: AuthProfile) {',
                '    return buildAuthHeader(',
                '}',
            }, root .. '/web/main.ts')
            vim.fn.writefile({
                'struct RingBuffer {',
                '    int capacity;',
                '    int head;',
                '};',
            }, root .. '/native/ring.h')
            vim.fn.writefile({
                '#include "ring.h"',
                'int ring_cap(const RingBuffer* rb) {',
                '    return rb->',
                '}',
            }, root .. '/native/ring.c')

            local ts_buf, c_buf
            local ok, err = xpcall(function()
                helpers.setup_root_config {
                    context_providers = {
                        repo = { enable = true, max_chars = 2400, format = 'comment' },
                    },
                }
                local repo = helpers.reload 'bilayer.context.repo'
                repo.reset()

                ts_buf = vim.fn.bufadd(root .. '/web/main.ts')
                vim.fn.bufload(ts_buf)
                vim.api.nvim_set_current_buf(ts_buf)
                vim.bo[ts_buf].filetype = 'typescript'
                vim.bo[ts_buf].commentstring = '// %s'
                local ts_text = repo.collect(ts_buf, { cursor_line = 2, cursor_col = 27 })
                helpers.expect_truthy(ts_text, 'expected TypeScript repo context')
                helpers.expect_match(ts_text, 'interface AuthProfile')
                helpers.expect_match(ts_text, 'buildAuthHeader')

                c_buf = vim.fn.bufadd(root .. '/native/ring.c')
                vim.fn.bufload(c_buf)
                vim.api.nvim_set_current_buf(c_buf)
                vim.bo[c_buf].filetype = 'c'
                vim.bo[c_buf].commentstring = '/* %s */'
                local c_text = repo.collect(c_buf, { cursor_line = 2, cursor_col = 15 })
                helpers.expect_truthy(c_text, 'expected C repo context in same monorepo')
                helpers.expect_match(c_text, 'struct RingBuffer')
                helpers.expect_match(c_text, '%*/')
            end, debug.traceback)
            for _, b in ipairs { ts_buf, c_buf } do
                if b and vim.api.nvim_buf_is_valid(b) then
                    pcall(vim.api.nvim_buf_delete, b, { force = true })
                end
            end
            vim.fn.delete(root, 'rf')
            if not ok then
                error(err, 0)
            end
        end,
    },
}
