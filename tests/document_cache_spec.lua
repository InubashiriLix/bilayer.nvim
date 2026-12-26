local helpers = require 'tests.helpers'

helpers.ensure_runtime()

local cache = require 'bilayer.document_explainer_cache'

local function configure(max_chars, max_entries)
    local bilayer = require 'bilayer'
    bilayer.config = {
        document_explainer = {
            cache_max_chars = max_chars or 100000,
            cache_max_entries = max_entries or 16,
        },
    }
    cache.clear()
end

return {
    {
        name = 'cache keys include explanation inputs but not buffer numbers',
        run = function()
            configure()
            local fields = {
                symbol = 'Thing', original = '**Thing**', filetype = 'lua', language = 'en',
                style_prompt = 'plain', task_prompt = 'explain', provider = 'relay',
                model = 'model-a', effort = 'high', reference = 'local context', diagnostics = 'none',
            }
            local first = cache.key(fields)
            fields.bufnr = 1
            local second = cache.key(fields)
            helpers.expect_equal(first, second)
            fields.original = 'different'
            helpers.expect_truthy(first ~= cache.key(fields))
        end,
    },
    {
        name = 'cache updates recency and evicts the oldest entry',
        run = function()
            configure(100000, 2)
            cache.put('one', 'first')
            cache.put('two', 'second')
            helpers.expect_equal(cache.get('one'), 'first')
            cache.put('three', 'third')
            helpers.expect_falsy(cache.get('two'))
            helpers.expect_equal(cache.get('one'), 'first')
            helpers.expect_equal(cache.get('three'), 'third')
            helpers.expect_equal(cache.stats().entries, 2)
        end,
    },
    {
        name = 'cache enforces the character budget',
        run = function()
            configure(5, 16)
            cache.put('one', '1234')
            cache.put('two', '5678')
            helpers.expect_equal(cache.stats().chars, 4)
            helpers.expect_falsy(cache.get('one'))
            helpers.expect_equal(cache.get('two'), '5678')
        end,
    },
    {
        name = 'follow-up output can be kept separate from base output',
        run = function()
            configure()
            local base = cache.key { symbol = 'x', original = 'o', provider = 'p', model = 'm', effort = 'low' }
            local followup = cache.key { symbol = 'x', original = 'o', provider = 'p', model = 'm', effort = 'low', reference = 'question' }
            cache.put(base, 'base explanation')
            cache.put(followup, 'follow-up explanation')
            helpers.expect_equal(cache.get(base), 'base explanation')
            helpers.expect_equal(cache.get(followup), 'follow-up explanation')
        end,
    },
}
