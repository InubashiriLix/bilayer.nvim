-- Text comparison used by the completion benchmark.
local M = {}

--- First non-empty line of the generated text.
---@param text string
---@return string?
function M.first_line(text)
    for line in text:gmatch '[^\n]*' do
        if line:find '%S' then
            return line
        end
    end
end

--- Lines of a block with the indentation and the blank edges removed, so a
--- completion that re-indents the code still matches.
---@param text string
---@return string[]
function M.block_lines(text)
    local out = {}
    for line in (text .. '\n'):gmatch '([^\n]*)\n' do
        out[#out + 1] = vim.trim(line)
    end
    while out[1] == '' do
        table.remove(out, 1)
    end
    while #out > 0 and out[#out] == '' do
        out[#out] = nil
    end
    return out
end

---@class bench.ArgsOutcome
---@field match boolean The text through the closing `)` equals the expected call text.
---@field arguments_match boolean The arguments match, whether or not the output closes the call.
---@field got string The output text up to the `)` that closes the call.
---@field closed boolean The output contains the `)` that closes the call.

--- Score the arguments of a call. The expected text is the argument text
--- between the parens, and the model output starts where that text starts.
--- The call is closed when the output reaches a `)` outside every nested pair;
--- that `)` is the end of the comparison window, so text after it is ignored.
---@param output string
---@param expected string Argument text between the parens.
---@return bench.ArgsOutcome
function M.args(output, expected)
    local depth = 0
    local close_at
    local i = 1
    while i <= #output do
        local ch = output:sub(i, i)
        if ch == '"' or ch == "'" or ch == '`' then
            i = i + 1
            local escaped = false
            while i <= #output do
                local inner = output:sub(i, i)
                if escaped then
                    escaped = false
                elseif inner == '\\' then
                    escaped = true
                elseif inner == ch then
                    break
                end
                i = i + 1
            end
        elseif ch == '(' then
            depth = depth + 1
        elseif ch == ')' then
            if depth == 0 then
                close_at = i
                break
            end
            depth = depth - 1
        end
        i = i + 1
    end

    local got = vim.trim(close_at and output:sub(1, close_at) or output)
    local match = close_at ~= nil and got == vim.trim(expected .. ')')
    local arguments_match = match or got == vim.trim(expected)
    return {
        match = match,
        arguments_match = arguments_match,
        got = got,
        closed = close_at ~= nil,
    }
end

return M
