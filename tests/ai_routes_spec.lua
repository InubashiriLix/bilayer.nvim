local helpers = require 'tests.helpers'

helpers.ensure_runtime()

local function config()
    return {
        request_timeout = 3,
        ai_routes = {
            profiles = {
                fim = {
                    transport = 'openai_compatible',
                    model = 'fim-model',
                    capabilities = { chat = false, fim = true },
                },
                relay = {
                    transport = 'openai_compatible',
                    model = 'relay-default',
                    timeout_ms = 12000,
                    capabilities = { chat = true, effort = { 'low', 'medium', 'high' } },
                },
                plain = {
                    transport = 'codex_cli',
                    model = 'cli-default',
                    capabilities = { chat = true },
                },
            },
            workloads = {
                completion = { provider = 'fim', model = 'completion-model' },
                document_explainer = { provider = 'relay', model = 'explain-model', effort = 'high' },
            },
        },
    }
end

return {
    {
        name = 'resolves independent workload route',
        run = function()
            local route = require('bilayer.ai_routes').resolve(config(), 'document_explainer')
            helpers.expect_equal(route.provider, 'relay')
            helpers.expect_equal(route.model, 'explain-model')
            helpers.expect_equal(route.effort, 'high')
            helpers.expect_equal(route.timeout, 12000)
        end,
    },
    {
        name = 'keeps completion model independent from explainer model',
        run = function()
            local routes = require 'bilayer.ai_routes'
            local completion = routes.resolve(config(), 'completion')
            local explainer = routes.resolve(config(), 'document_explainer')
            helpers.expect_equal(completion.model, 'completion-model')
            helpers.expect_equal(explainer.model, 'explain-model')
        end,
    },
    {
        name = 'rejects unsupported effort explicitly',
        run = function()
            local root = config()
            root.ai_routes.workloads.document_explainer.effort = 'low'
            root.ai_routes.profiles.relay.capabilities.effort = nil
            local route, err = require('bilayer.ai_routes').resolve(root, 'document_explainer')
            helpers.expect_falsy(route)
            helpers.expect_equal(err, 'unsupported_effort:relay:explain-model')
        end,
    },
    {
        name = 'uses explicit fallback route only when requested route fails',
        run = function()
            local root = config()
            root.ai_routes.workloads.document_explainer.provider = 'missing'
            local route = require('bilayer.ai_routes').resolve_with_fallback(root, 'document_explainer', {
                { provider = 'plain', model = 'fallback-model' },
            })
            helpers.expect_equal(route.provider, 'plain')
            helpers.expect_equal(route.model, 'fallback-model')
        end,
    },
    {
        name = 'keeps every valid fallback candidate in configured order',
        run = function()
            local root = config()
            root.ai_routes.workloads.document_explainer.provider = 'missing'
            local candidates, err = require('bilayer.ai_routes').resolve_candidates(root, 'document_explainer', {
                { provider = 'plain', model = 'first-fallback' },
                { provider = 'relay', model = 'second-fallback', effort = 'medium' },
            })
            helpers.expect_falsy(err)
            helpers.expect_equal(#candidates, 2)
            helpers.expect_equal(candidates[1].model, 'first-fallback')
            helpers.expect_equal(candidates[2].model, 'second-fallback')
        end,
    },
    {
        name = 'keeps the chat capability declaration visible to the caller',
        run = function()
            local root = config()
            root.ai_routes.workloads.document_explainer.provider = 'fim'
            root.ai_routes.workloads.document_explainer.effort = nil
            local route = require('bilayer.ai_routes').resolve(root, 'document_explainer')
            helpers.expect_truthy(route)
            local profile = route.profile
            helpers.expect_equal(profile.capabilities.chat, false)
        end,
    },
    {
        name = 'supports explicit workload inheritance without changing the base route',
        run = function()
            local root = config()
            root.ai_routes.workloads.document_explainer_followup = {
                inherit = 'document_explainer',
                model = 'followup-model',
                effort = 'medium',
            }
            local routes = require 'bilayer.ai_routes'
            local base = routes.resolve(root, 'document_explainer')
            local followup = routes.resolve(root, 'document_explainer_followup')
            helpers.expect_equal(base.model, 'explain-model')
            helpers.expect_equal(followup.model, 'followup-model')
            helpers.expect_equal(followup.inherited_from, 'document_explainer')
            helpers.expect_equal(followup.effort, 'medium')
        end,
    },
    {
        name = 'preflight rejects a chat route for FIM work',
        run = function()
            local root = config()
            local route = require('bilayer.ai_routes').resolve(root, 'document_explainer')
            local ok, err = require('bilayer.ai_routes').preflight(route, { fim = true })
            helpers.expect_falsy(ok)
            helpers.expect_match(err, '^route_does_not_support_fim:')
        end,
    },
}
