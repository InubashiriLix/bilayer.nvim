local helpers = require 'tests.helpers'
helpers.ensure_runtime()
package.path = vim.fn.getcwd() .. '/bench/?.lua;' .. package.path
local identity = require 'identity'
local report = require 'report'

---@param run fun(root: string)
local function with_tree(run)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. '/src', 'p')
    vim.fn.writefile({ '[package]', 'name = "offline"', 'version = "0.1.0"' }, root .. '/Cargo.toml')
    vim.fn.writefile({ 'fn main() { helper(1); }' }, root .. '/src/main.rs')
    vim.fn.writefile({ 'fn helper(value: i32) {}' }, root .. '/src/helper.rs')
    local ok, err = xpcall(function()
        run(root)
    end, debug.traceback)
    vim.fn.delete(root, 'rf')
    if not ok then
        error(err, 0)
    end
end

---@return table, table, table
local function configuration()
    return {
        provider = 'openai_fim_compatible',
        context_window = 16000,
        context_ratio = 0.75,
        context_providers = { lsp = { enable = false, max_chars = 1200, timeout_ms = 120 } },
        n_completions = 1,
        after_cursor_filter_length = 0,
    }, {
        model = 'offline-model',
        end_point = 'https://offline.invalid',
        api_key = function()
            error 'API-key getter must not run'
        end,
        template = {
            prompt = function(before)
                return before
            end,
        },
        optional = { max_tokens = 40 },
    }, { settle_ms = 120 }
end

return {
    {
        name = 'bench identity changes for surrounding source, cross-file definitions and dirty implementation',
        run = function()
            with_tree(function(root)
                local original = identity.tree_hash(root)
                vim.fn.writefile({ 'fn main() { helper(2); }' }, root .. '/src/main.rs')
                helpers.expect_truthy(original ~= identity.tree_hash(root))
                local surrounding = identity.tree_hash(root)
                vim.fn.writefile({ 'fn helper(value: u32) {}' }, root .. '/src/helper.rs')
                helpers.expect_truthy(surrounding ~= identity.tree_hash(root))
                vim.fn.writefile({ 'return 1' }, root .. '/src/module.lua')
                local code = identity.tree_hash(root, { implementation = true })
                vim.fn.writefile({ 'return 2' }, root .. '/src/module.lua')
                helpers.expect_truthy(code ~= identity.tree_hash(root, { implementation = true }))
            end)
        end,
    },
    {
        name = 'bench identity omits generated output but includes newly added project inputs',
        run = function()
            with_tree(function(root)
                local original = identity.tree_hash(root)
                vim.fn.mkdir(root .. '/target', 'p')
                vim.fn.writefile({ 'compiled output' }, root .. '/target/output')
                helpers.expect_equal(original, identity.tree_hash(root))
                vim.fn.writefile({ 'extra fixture' }, root .. '/fixture.txt')
                helpers.expect_truthy(original ~= identity.tree_hash(root))
                vim.fn.mkdir(root .. '/results', 'p')
                local options = { exclude = { [root .. '/results'] = true } }
                local before = identity.tree_hash(root, options)
                vim.fn.writefile({ '{}' }, root .. '/results/run.json')
                helpers.expect_equal(before, identity.tree_hash(root, options))
            end)
        end,
    },
    {
        name = 'bench identity fails closed for symlinks, sensitive files and exceeded budgets',
        run = function()
            with_tree(function(root)
                helpers.expect_equal(pcall(identity.tree_hash, root, { max_files = 1 }), false)
                helpers.expect_equal(pcall(identity.tree_hash, root, { max_bytes = 1 }), false)
                vim.fn.writefile({ 'not a real secret' }, root .. '/.env')
                helpers.expect_equal(pcall(identity.tree_hash, root), false)
                vim.fn.delete(root .. '/.env')
                assert(vim.uv.fs_symlink(root .. '/src/main.rs', root .. '/linked.rs'))
                helpers.expect_equal(pcall(identity.tree_hash, root), false)
            end)
        end,
    },
    {
        name = 'bench identity covers external Cargo package content with offline locked resolution',
        run = function()
            with_tree(function(root)
                with_tree(function(dependency)
                    local system = vim.system
                    local exit_code = 0
                    rawset(vim, 'system', function(cmd, opts)
                        helpers.expect_equal(
                            cmd,
                            { 'cargo', 'metadata', '--offline', '--locked', '--format-version', '1' }
                        )
                        helpers.expect_equal(opts.cwd, root)
                        return {
                            wait = function()
                                return {
                                    code = exit_code,
                                    stdout = vim.json.encode {
                                        workspace_root = root,
                                        metadata = vim.empty_dict(),
                                        resolve = { root = vim.NIL },
                                        packages = {
                                            { manifest_path = root .. '/Cargo.toml' },
                                            { manifest_path = dependency .. '/Cargo.toml' },
                                        },
                                    },
                                }
                            end,
                        }
                    end)
                    local ok, err = xpcall(function()
                        local original = identity.input_hash(root)
                        vim.fn.writefile({ 'fn helper(value: u64) {}' }, dependency .. '/src/helper.rs')
                        helpers.expect_truthy(original ~= identity.input_hash(root))
                        exit_code = 1
                        helpers.expect_equal(pcall(identity.input_hash, root), false)
                    end, debug.traceback)
                    rawset(vim, 'system', system)
                    if not ok then
                        error(err, 0)
                    end
                end)
            end)
        end,
    },
    {
        name = 'bench identity normalizes only the context arm and covers effective collector and request settings',
        run = function()
            local config, options, settings = configuration()
            local original = identity.config_hash(config, options, settings)
            config.context_providers.lsp.enable = true
            helpers.expect_equal(original, identity.config_hash(config, options, settings))
            for _, key in ipairs { 'max_chars', 'timeout_ms' } do
                local changed = vim.deepcopy(config)
                changed.context_providers.lsp[key] = 42
                helpers.expect_truthy(original ~= identity.config_hash(changed, options, settings))
            end
            helpers.expect_truthy(original ~= identity.config_hash(config, options, { settle_ms = 300 }))
            options.optional.max_tokens = 41
            helpers.expect_truthy(original ~= identity.config_hash(config, options, settings))
            local tokens = identity.config_hash(config, options, settings)
            options.template.prompt = function(before)
                return 'prefix:' .. before
            end
            helpers.expect_truthy(tokens ~= identity.config_hash(config, options, settings))
        end,
    },
    {
        name = 'bench identity includes callback captures and does not evaluate API-key getters',
        run = function()
            local config, options, settings = configuration()
            local function template(prefix)
                return function(before)
                    return prefix .. before
                end
            end
            options.template.prompt = template 'one'
            local original = identity.config_hash(config, options, settings)
            options.template.prompt = template 'two'
            helpers.expect_truthy(original ~= identity.config_hash(config, options, settings))
            helpers.expect_equal(identity.value_hash { a = 1, b = 2 }, identity.value_hash { b = 2, a = 1 })
            local cyclic = {}
            cyclic.self = cyclic
            helpers.expect_equal(pcall(identity.value_hash, cyclic), false)
            helpers.expect_equal(pcall(identity.value_hash, print), false)
        end,
    },
    {
        name = 'bench reports refuse incomplete or changed identity evidence even when hashes exist',
        run = function()
            local peer, message =
                report.find_peer({ identity_errors = { 'input_manifest_hash: changed during the run' } }, true)
            helpers.expect_equal(peer, nil)
            helpers.expect_truthy(message:find('changed during the run', 1, true))
        end,
    },
}
