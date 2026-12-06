local helpers = require 'tests.helpers'

local function fresh_modules()
    helpers.ensure_runtime()
    helpers.setup_root_config {
        provider = 'openai_fim_compatible',
        provider_options = {
            openai_fim_compatible = {
                name = 'DeepSeek',
                model = 'deepseek-chat',
                api_key = function()
                    return 'test-key'
                end,
                end_point = 'https://api.deepseek.com/beta/completions',
            },
        },
    }
    local stats = helpers.reload 'bilayer.stats'
    stats.reset()
    local lualine_comp = helpers.reload 'bilayer.lualine'
    local utils = require 'bilayer.utils'
    return stats, lualine_comp, utils
end

return {
    {
        name = 'extract_usage reads OpenAI, DeepSeek cache, Claude, and Gemini payloads',
        run = function()
            local stats = fresh_modules()

            local ds = stats.extract_usage {
                usage = {
                    prompt_tokens = 2000,
                    completion_tokens = 50,
                    prompt_cache_hit_tokens = 1600,
                },
            }
            helpers.expect_equal(ds, {
                prompt_tokens = 2000,
                completion_tokens = 50,
                cache_hit_tokens = 1600,
                estimated = false,
            })

            local oai = stats.extract_usage {
                usage = {
                    prompt_tokens = 1000,
                    completion_tokens = 20,
                    prompt_tokens_details = { cached_tokens = 500 },
                },
            }
            helpers.expect_equal(oai.cache_hit_tokens, 500)

            local claude = stats.extract_usage {
                message = {
                    usage = {
                        input_tokens = 800,
                        output_tokens = 30,
                        cache_read_input_tokens = 600,
                    },
                },
            }
            helpers.expect_equal(claude.prompt_tokens, 800)
            helpers.expect_equal(claude.cache_hit_tokens, 600)

            local gemini = stats.extract_usage {
                usageMetadata = {
                    promptTokenCount = 1200,
                    candidatesTokenCount = 45,
                    cachedContentTokenCount = 300,
                },
            }
            helpers.expect_equal(gemini.prompt_tokens, 1200)
            helpers.expect_equal(gemini.completion_tokens, 45)
            helpers.expect_equal(gemini.cache_hit_tokens, 300)
        end,
    },
    {
        name = 'calculate_cost applies cache-hit discounts, local-provider zero cost, and custom overrides',
        run = function()
            local stats = fresh_modules()

            -- DeepSeek: 1000 miss @ $0.28/M + 1000 hit @ $0.028/M + 1000 out @ $0.42/M = $0.000728
            local cost = stats.calculate_cost('deepseek-chat', {
                prompt_tokens = 2000,
                cache_hit_tokens = 1000,
                completion_tokens = 1000,
                estimated = false,
            }, 'DeepSeek')
            helpers.expect_truthy(math.abs(cost - 0.000728) < 1e-9)

            -- Local providers like Ollama cost $0.
            local local_cost = stats.calculate_cost('qwen2.5-coder:7b', {
                prompt_tokens = 5000,
                cache_hit_tokens = 0,
                completion_tokens = 200,
                estimated = true,
            }, 'Ollama')
            helpers.expect_equal(local_cost, 0)

            -- Custom pricing override takes precedence.
            local custom_cost = stats.calculate_cost('deepseek-chat', {
                prompt_tokens = 1000000,
                cache_hit_tokens = 0,
                completion_tokens = 0,
                estimated = false,
            }, 'DeepSeek', { input = 1.5, output = 3.0 })
            helpers.expect_truthy(math.abs(custom_cost - 1.5) < 1e-9)

            -- Regional CNY billing uses DeepSeek's native RMB table (¥2 miss / ¥0.2 hit / ¥3 out per 1M).
            local cny_cost, cny_code = stats.calculate_cost('deepseek-chat', {
                prompt_tokens = 2000,
                cache_hit_tokens = 1000,
                completion_tokens = 1000,
                estimated = false,
            }, 'DeepSeek', nil, 'CNY')
            helpers.expect_equal(cny_code, 'CNY')
            helpers.expect_truthy(math.abs(cny_cost - 0.0052) < 1e-9)

            -- Models without a native regional table convert from USD using the target currency rate.
            local eur_cost, eur_code = stats.calculate_cost('gpt-4o-mini', {
                prompt_tokens = 1000000,
                cache_hit_tokens = 0,
                completion_tokens = 0,
                estimated = false,
            }, 'OpenAI', nil, 'EUR')
            helpers.expect_equal(eur_code, 'EUR')
            helpers.expect_truthy(math.abs(eur_cost - (0.15 * 0.92)) < 1e-9)

            -- Custom pricing specified after set_currency('CNY') is billed directly in CNY without FX conversion.
            stats.set_currency 'CNY'
            stats.set_pricing { input = 4.0, cache_hit = 0.4, output = 8.0 }
            local custom_cny = stats.calculate_cost('my-model', {
                prompt_tokens = 1000000,
                cache_hit_tokens = 0,
                completion_tokens = 0,
                estimated = false,
            }, 'Custom')
            helpers.expect_truthy(math.abs(custom_cny - 4.0) < 1e-9)
            stats.set_pricing(nil)
            stats.set_currency 'USD'
        end,
    },
    {
        name = 'new_sse_reader captures usage from trailing streaming chunks',
        run = function()
            local _, _, utils = fresh_modules()
            local reader = utils.new_sse_reader(function(json)
                return json.choices and json.choices[1] and json.choices[1].text
            end)

            reader.push 'data: {"choices":[{"text":"hello"}]}\n'
            reader.push 'data: {"choices":[{"text":" world"}],"usage":{"prompt_tokens":500,"completion_tokens":12,"prompt_cache_hit_tokens":400}}\n'
            reader.push 'data: [DONE]\n'

            helpers.expect_equal(reader.text(), 'hello world')
            helpers.expect_equal(reader.usage(), {
                prompt_tokens = 500,
                completion_tokens = 12,
                cache_hit_tokens = 400,
                estimated = false,
            })
        end,
    },
    {
        name = 'aborted requests do not increment error counts or trigger error state',
        run = function()
            local stats, _, utils = fresh_modules()

            utils.run_event('BilayerRequestStartedPre', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 10,
            })
            utils.run_event('BilayerRequestStarted', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 10,
            })
            utils.run_event('BilayerRequestFinished', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 10,
                aborted = true,
            })

            helpers.expect_equal(stats.state.errors, 0)
            helpers.expect_equal(stats.state.requests, 0)
            helpers.expect_equal(stats.state.status, 'idle')
        end,
    },
    {
        name = 'lualine component renders configurable segments, animations, and state transitions',
        run = function()
            local stats, LualineComp, utils = fresh_modules()
            local saved_cols = vim.o.columns
            vim.o.columns = 140

            local comp = LualineComp:new {
                show = { 'status', 'name', 'latency', 'tokens', 'cache', 'cost', 'accepts' },
                display_name = 'provider',
                animation = { enable = false, accept_flash_ms = 600, error_flash_ms = 3000 },
                latency = { mode = 'both' },
                cost = { currency = '¥', rate = 7.2, precision = 4 },
            }

            -- Idle before any request uses configured provider name.
            helpers.expect_equal(comp:update_status(), '✦ DeepSeek')

            -- Fetching shows spinner + live elapsed time.
            utils.run_event('BilayerRequestStartedPre', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 100,
            })
            utils.run_event('BilayerRequestStarted', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 100,
            })
            local fetching = comp:update_status()
            helpers.expect_truthy(fetching:find('⠋ DeepSeek', 1, true))

            -- Streaming switches icon to equalizer wave.
            utils.run_event('BilayerRequestFirstToken', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 100,
            })
            local streaming = comp:update_status()
            helpers.expect_truthy(streaming:find('▁ DeepSeek', 1, true))

            -- Finished + preview visible shows ready icon, TTFT/total latency, tokens, cache %, and RMB cost.
            utils.run_event('BilayerRequestFinished', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 100,
                latency_ms = 260,
                ttft_ms = 110,
                usage = {
                    prompt_tokens = 2000,
                    cache_hit_tokens = 1500,
                    completion_tokens = 100,
                    estimated = false,
                },
            })
            stats.on_preview_state(true, true)
            local ready = comp:update_status()
            helpers.expect_truthy(ready:find('◈ DeepSeek', 1, true))
            helpers.expect_truthy(ready:find('110ms/260ms', 1, true))
            helpers.expect_truthy(ready:find('2.1kt', 1, true))
            helpers.expect_truthy(ready:find('⚡ 75%', 1, true))
            helpers.expect_truthy(ready:find('¥', 1, true))

            -- Accepting flashes bold green checkmark and increments accepts count.
            stats.on_accept()
            local accepted = comp:update_status()
            helpers.expect_truthy(accepted:find('✓ DeepSeek', 1, true))
            helpers.expect_truthy(accepted:find('✓1', 1, true))
            helpers.expect_equal(comp:state_color().gui, 'bold')

            -- Compact width hides secondary metrics cleanly.
            vim.o.columns = 80
            local compact = comp:update_status()
            helpers.expect_falsy(compact:find('DeepSeek', 1, true))
            helpers.expect_truthy(compact:find('110ms/260ms', 1, true))

            comp:stop_timer()
            vim.o.columns = saved_cols
        end,
    },
    {
        name = 'lualine display_on_idle=false hides component when idle and stops its timer',
        run = function()
            local _, LualineComp, _ = fresh_modules()
            local comp = LualineComp:new {
                display_on_idle = false,
                animation = { enable = true, interval_ms = 50 },
            }
            helpers.expect_equal(comp:update_status(), nil)
            helpers.expect_equal(comp._timer, nil)
            comp:stop_timer()
        end,
    },
    {
        name = 'lualine colors adapt to active colorscheme highlights and support custom overrides',
        run = function()
            local _, LualineComp, _ = fresh_modules()
            local saved_special = vim.api.nvim_get_hl(0, { name = 'Special', link = false })
            local saved_warn = vim.api.nvim_get_hl(0, { name = 'DiagnosticWarn', link = false })

            vim.api.nvim_set_hl(0, 'Special', { fg = 0x112233 })
            vim.api.nvim_set_hl(0, 'DiagnosticWarn', { fg = 0x445566 })

            local comp = LualineComp:new {
                animation = { enable = false },
                colors = {
                    idle = 'auto',
                    fetching = 'DiagnosticWarn',
                    error = '#ff0055',
                    ready = { fg = '#00cc88', gui = 'italic' },
                },
            }

            helpers.expect_equal(comp:state_color 'idle', { fg = '#112233' })
            helpers.expect_equal(comp:state_color 'fetching', { fg = '#445566' })
            helpers.expect_equal(comp:state_color 'error', { fg = '#ff0055' })
            helpers.expect_equal(comp:state_color 'ready', { fg = '#00cc88', gui = 'italic' })

            -- ColorScheme change refreshes cached theme colors automatically.
            vim.api.nvim_set_hl(0, 'Special', { fg = 0xaabbcc })
            vim.api.nvim_exec_autocmds('ColorScheme', {})
            helpers.expect_equal(comp:state_color 'idle', { fg = '#aabbcc' })

            vim.api.nvim_set_hl(0, 'Special', saved_special)
            vim.api.nvim_set_hl(0, 'DiagnosticWarn', saved_warn)
            comp:stop_timer()
        end,
    },
    {
        name = 'lualine stable_width keeps display width constant across latency ticks and state changes',
        run = function()
            local stats, LualineComp, utils = fresh_modules()
            local saved_cols = vim.o.columns
            vim.o.columns = 140

            local comp = LualineComp:new {
                show = { 'status', 'name', 'latency', 'cache', 'cost' },
                display_name = 'provider',
                stable_width = true,
                animation = { enable = false },
                cost = { currency = 'CNY' },
            }

            -- Complete one request so all segments are active.
            utils.run_event('BilayerRequestFinished', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 1,
                latency_ms = 210,
                usage = { prompt_tokens = 2000, cache_hit_tokens = 1500, completion_tokens = 100, estimated = false },
            })
            local w_idle = vim.fn.strdisplaywidth(comp:update_status())

            -- Start a new request and check elapsed widths at 5ms, 80ms, 240ms, and 1200ms.
            utils.run_event('BilayerRequestStartedPre', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 2,
            })
            utils.run_event('BilayerRequestStarted', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 2,
            })

            local now = vim.uv.now()
            for _, elapsed in ipairs { 5, 80, 240, 1200 } do
                stats.state.started_at_ms = now - elapsed
                helpers.expect_equal(vim.fn.strdisplaywidth(comp:update_status()), w_idle)
            end

            -- Streaming and error states also preserve exact width.
            utils.run_event('BilayerRequestFirstToken', { timestamp = 2 })
            helpers.expect_equal(vim.fn.strdisplaywidth(comp:update_status()), w_idle)

            utils.run_event('BilayerRequestFinished', {
                provider = 'openai_fim_compatible',
                name = 'DeepSeek',
                model = 'deepseek-chat',
                n_requests = 1,
                timestamp = 2,
                error = 'timeout',
            })
            helpers.expect_equal(vim.fn.strdisplaywidth(comp:update_status()), w_idle)

            comp:stop_timer()
            vim.o.columns = saved_cols
        end,
    },
}
