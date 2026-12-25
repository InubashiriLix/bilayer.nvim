local helpers = require 'tests.helpers'

local function new_reader()
    helpers.ensure_runtime()
    local utils = require 'bilayer.utils'

    -- The same accessor the FIM backend reads a streaming chunk with.
    return utils.new_sse_reader(function(json)
        return json.choices[1].text
    end)
end

local function sse_line(text)
    return 'data: ' .. vim.json.encode { choices = { { text = text } } } .. '\n'
end

return {
    {
        name = 'text arriving in separate chunks is put back together',
        run = function()
            local reader = new_reader()

            reader.push(sse_line 'let x')
            helpers.expect_equal(reader.text(), 'let x', 'the first chunk is read')

            reader.push(sse_line ' = 1')
            helpers.expect_equal(reader.text(), 'let x = 1', 'the second chunk is appended')
        end,
    },
    {
        name = 'an incomplete line is not read until its rest arrives',
        run = function()
            local reader = new_reader()
            local whole = sse_line 'done'

            reader.push(whole:sub(1, 10))
            helpers.expect_equal(reader.text(), '', 'half a line holds no text yet')

            reader.push(whole:sub(11))
            helpers.expect_equal(reader.text(), 'done', 'the whole line is read at once')
        end,
    },
    {
        name = 'a character split across chunks survives',
        run = function()
            local reader = new_reader()
            local whole = sse_line '中文'
            local start = assert(whole:find('中', 1, true), 'the line holds the character')

            -- Cut inside the bytes of one character.
            reader.push(whole:sub(1, start))
            helpers.expect_equal(reader.text(), '', 'nothing complete yet')

            reader.push(whole:sub(start + 1))
            helpers.expect_equal(reader.text(), '中文', 'the character is intact')
        end,
    },
    {
        name = 'control lines and empty text are skipped',
        run = function()
            local reader = new_reader()

            reader.push 'data: [DONE]\n'
            reader.push '\n'
            reader.push 'not json\n'
            reader.push(sse_line '')
            reader.push(sse_line 'x')

            helpers.expect_equal(reader.text(), 'x', 'only real text counts')
        end,
    },
    {
        name = 'provider error chunks are exposed separately from text',
        run = function()
            local reader = new_reader()
            reader.push('data: ' .. vim.json.encode {
                error = { message = 'rate limited' },
            } .. '\n')
            helpers.expect_equal(reader.text(), '')
            helpers.expect_equal(reader.error(), 'rate limited')
        end,
    },
}
