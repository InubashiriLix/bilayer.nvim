local helpers = require 'tests.helpers'

local api_key_env = 'MINUET_TEST_FIM_API_KEY'
local prefix = 'local x = 1\n'
local lsp_context = '<editor_context>\nsymbols:\nfunction fake_symbol()\n</editor_context>'

--- Send one fim request through the mock transport and return the request body.
---@param text string? Editor context attached to the request.
---@return table body
---@return table options
---@return table context
local function request_body(text)
    helpers.setup_root_config {
        curl_cmd = vim.fn.getcwd() .. '/tests/scripts/mock_openai_stream.sh',
        n_completions = 1,
        request_timeout = 2,
        provider_options = {
            openai_fim_compatible = {
                api_key = api_key_env,
                end_point = 'return 42',
            },
        },
    }

    local utils = helpers.reload 'bilayer.utils'
    local make_tmp_file = utils.make_tmp_file
    local captured
    utils.make_tmp_file = function(content)
        captured = content
        return make_tmp_file(content)
    end

    local base = helpers.reload 'bilayer.backends.openai_base'
    local config = require('bilayer').config
    local options = vim.deepcopy(config.provider_options.openai_fim_compatible)
    local context = {
        lines_before = prefix,
        lines_after = 'return x',
        opts = {
            is_incomplete_before = false,
            is_incomplete_after = false,
            lsp_context = text,
        },
    }

    local finished = false
    base.complete_openai_fim_base(
        options,
        function(json)
            return json.choices[1].delta.content
        end,
        context,
        function()
            finished = true
        end
    )

    helpers.wait_until(function()
        return finished
    end, 3000, 'fim request did not finish')

    utils.make_tmp_file = make_tmp_file
    helpers.expect_truthy(captured, 'the request body was not captured')

    return captured, options, context
end

return {
    {
        name = 'openai fim leaves the prompt unchanged when no editor context is collected',
        run = function()
            local original_api_key = vim.env[api_key_env]
            local bufnr
            local ok, err = xpcall(function()
                vim.env[api_key_env] = 'test-key'
                bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 9 })
                vim.bo[bufnr].filetype = 'lua'

                local body, options, context = request_body(nil)
                local expected = options.template.prompt(context.lines_before, context.lines_after, context.opts)

                helpers.expect_equal(body.prompt, expected, 'prompt without editor context must not change')
                helpers.expect_falsy(body.prompt:find('<editor_context>', 1, true))
                helpers.expect_equal(body.suffix, context.lines_after)
            end, debug.traceback)

            vim.env[api_key_env] = original_api_key
            helpers.delete_buffer(bufnr)
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'openai fim puts the collected editor context after the code prefix',
        run = function()
            local original_api_key = vim.env[api_key_env]
            local bufnr
            local ok, err = xpcall(function()
                vim.env[api_key_env] = 'test-key'
                bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 9 })
                vim.bo[bufnr].filetype = 'lua'

                local body, options, context = request_body(lsp_context)
                local expected_prompt = options.template.prompt(context.lines_before, context.lines_after, context.opts)

                helpers.expect_equal(body.prompt, expected_prompt .. '\n\n' .. lsp_context)
                helpers.expect_match(body.prompt, '</editor_context>$')
                helpers.expect_truthy(body.prompt:find(prefix, 1, true), 'original prefix must stay in the prompt')
                helpers.expect_truthy(
                    body.prompt:find(prefix, 1, true) < body.prompt:find(lsp_context, 1, true),
                    'the code prefix must stay before the context'
                )
            end, debug.traceback)

            vim.env[api_key_env] = original_api_key
            helpers.delete_buffer(bufnr)
            if not ok then
                error(err, 0)
            end
        end,
    },
    {
        name = 'openai fim leaves the prompt unchanged when the collected editor context is empty',
        run = function()
            local original_api_key = vim.env[api_key_env]
            local bufnr
            local ok, err = xpcall(function()
                vim.env[api_key_env] = 'test-key'
                bufnr = helpers.create_buffer({ 'local x = 1' }, { 1, 9 })
                vim.bo[bufnr].filetype = 'lua'

                local body, options, context = request_body ''
                local expected = options.template.prompt(context.lines_before, context.lines_after, context.opts)

                helpers.expect_equal(body.prompt, expected, 'an empty context must not change the prompt')
                helpers.expect_falsy(body.prompt:find('<editor_context>', 1, true))
                helpers.expect_truthy(body.prompt:sub(-2) ~= '\n\n', 'the prompt must not gain a trailing separator')
            end, debug.traceback)

            vim.env[api_key_env] = original_api_key
            helpers.delete_buffer(bufnr)
            if not ok then
                error(err, 0)
            end
        end,
    },
}
