-- Builds the case list for an experiment from a project.
local M = {}

---@class bench.Case
---@field file string Absolute path of the source file.
---@field row integer Zero-based line of the cut point.
---@field col integer Zero-based byte column of the cut point.
---@field expected string Text the model is expected to produce.
---@field close_col? integer One-based byte index of the matching `)` for argument cases.
---@field nrows? integer Lines the cut point removes, starting at `row`. Defaults to 1.

local KEYWORDS = {
    ['if'] = true,
    ['while'] = true,
    ['for'] = true,
    match = true,
    ['return'] = true,
    fn = true,
    struct = true,
    enum = true,
    trait = true,
    impl = true,
    where = true,
    let = true,
    const = true,
    unsafe = true,
    async = true,
    move = true,
    type = true,
    use = true,
    mod = true,
    pub = true,
}

--- A line whose only content is closing punctuation, such as `}`, `);` or `},`.
---@param text string Trimmed line.
---@return boolean
local function is_pure_closer(text)
    return text:match '^[%]%})]' ~= nil and text:match '^[%]%}),;%s]+$' ~= nil
end

---@param text string Trimmed line.
---@return boolean
local function is_comment(text)
    return text:match '^//' ~= nil or text:match '^/[*]' ~= nil or text:match '^[*]' ~= nil
end

--- Every Rust file in the project, sorted. Only the usual source directories
--- are walked, so a large `target/` is never scanned.
---@param root string
---@return string[]
local function rust_files(root)
    local files = vim.fn.glob(root .. '/{src,tests,benches,examples}/**/*.rs', true, true)
    if #files == 0 then
        files = vim.fn.glob(root .. '/**/*.rs', true, true)
    end
    local out = {}
    for _, path in ipairs(files) do
        if not path:find('/target/', 1, true) then
            out[#out + 1] = path
        end
    end
    table.sort(out)
    return out
end

--- Pick `n` cases evenly across the candidate list. Deterministic, so both
--- context arms and both experiments see the same cases.
---@param cases bench.Case[]
---@param n integer
---@return bench.Case[]
local function sample(cases, n)
    if #cases <= n then
        return cases
    end
    local out = {}
    for i = 1, n do
        local idx = math.floor((i - 1) * (#cases - 1) / (n - 1) + 0.5) + 1
        out[#out + 1] = cases[idx]
    end
    return out
end

--- Lines from `open` onward treated as code: string and char literals are not
--- scanned, so a `)` inside a literal cannot end the argument span.
---@param line string
---@param open integer One-based byte index of `(`.
---@return integer? close One-based byte index of the matching `)`.
local function matching_paren(line, open)
    local depth = 0
    for i = open, #line do
        local ch = line:sub(i, i)
        if ch == '(' then
            depth = depth + 1
        elseif ch == ')' then
            depth = depth - 1
            if depth == 0 then
                return i
            end
        end
    end
end

--- Build the case for the first call on `line`, if any.
---@param path string
---@param line_no integer One-based line number.
---@param line string
---@return bench.Case?
local function call_case(path, line_no, line)
    local text = vim.trim(line)
    if text == '' or is_comment(text) or text:sub(1, 1) == '#' then
        return nil
    end
    -- Parens inside literals would need a real lexer to skip; leave such lines out.
    if line:find('"', 1, true) or line:find("'", 1, true) then
        return nil
    end

    local pos = 1
    while true do
        local open = line:find('(', pos, true)
        if not open then
            return nil
        end
        local j = open - 1
        while j >= 1 and line:sub(j, j):match '%s' do
            j = j - 1
        end
        local k = j
        while k >= 1 and line:sub(k, k):match '[%w_]' do
            k = k - 1
        end
        local name = line:sub(k + 1, j)
        local is_definition = line:sub(1, k):match 'fn%s*$' ~= nil
        if name:match '^[%a_][%w_]*$' and not KEYWORDS[name] and not is_definition then
            local close = matching_paren(line, open)
            if close then
                local expected = line:sub(open + 1, close - 1)
                if vim.trim(expected) ~= '' and #expected <= 120 then
                    return {
                        file = path,
                        row = line_no - 1,
                        col = open,
                        expected = expected,
                        close_col = close,
                    }
                end
            end
            return nil
        end
        pos = open + 1
    end
end

--- Cut points for line completion: a code line at least 20 lines into the file.
---@param root string
---@param n integer
---@return bench.Case[]
function M.line(root, n)
    local cases = {}
    for _, path in ipairs(rust_files(root)) do
        local lines = vim.fn.readfile(path)
        for i, line in ipairs(lines) do
            local text = vim.trim(line)
            if
                i > 20
                and i < #lines
                and text ~= ''
                and not is_comment(text)
                and not is_pure_closer(text)
            then
                cases[#cases + 1] = { file = path, row = i - 1, col = 0, expected = line }
            end
        end
    end
    return sample(cases, n)
end

--- Cut points for call arguments: `name(` with the arguments and the closing
--- `)` on the same line.
---@param root string
---@param n integer
---@return bench.Case[]
function M.args(root, n)
    local cases = {}
    for _, path in ipairs(rust_files(root)) do
        local lines = vim.fn.readfile(path)
        for i, line in ipairs(lines) do
            local case = call_case(path, i, line)
            if case then
                cases[#cases + 1] = case
            end
        end
    end
    return sample(cases, n)
end

--- Characters a line starts with when it continues the expression above it.
local CONTINUATIONS = {
    ['.'] = true,
    [')'] = true,
    [']'] = true,
    ['}'] = true,
    [','] = true,
    ['?'] = true,
}

--- Cut points for block completion: a run of consecutive indented lines that
--- starts a statement and ends on a statement boundary, so the model has to
--- produce several lines at once.
---@param root string
---@param n integer
---@param nrows integer? Lines per block, default 3.
---@return bench.Case[]
function M.block(root, n, nrows)
    local rows = nrows or 3
    local cases = {}
    for _, path in ipairs(rust_files(root)) do
        local lines = vim.fn.readfile(path)
        for i = 21, #lines - rows do
            local previous_last = vim.trim(lines[i - 1]):sub(-1)
            local starts_statement = previous_last == ';' or previous_last == '{' or previous_last == '}'
            local block = {} ---@type string[]
            local ok = starts_statement
            local closers = 0
            for r = 0, rows - 1 do
                if not ok then
                    break
                end
                local line = lines[i + r]
                local text = vim.trim(line)
                local first = line:find '%S' or 0
                if
                    text == ''
                    or is_comment(text)
                    or text:sub(1, 2) == '#['
                    or text:sub(1, 2) == '#!'
                    or first - 1 < 4
                then
                    ok = false
                    break
                end
                if is_pure_closer(text) then
                    closers = closers + 1
                end
                block[#block + 1] = text
            end
            if closers > 1 then
                ok = false
            end
            if ok and not CONTINUATIONS[block[1]:sub(1, 1)] then
                local last_char = block[#block]:sub(-1)
                local expected = table.concat(block, '\n')
                local ends_statement = last_char == ';' or last_char == '{' or last_char == '}'
                if ends_statement and #expected >= 40 and #expected <= 400 then
                    cases[#cases + 1] = {
                        file = path,
                        row = i - 1,
                        col = 0,
                        nrows = rows,
                        expected = expected,
                    }
                end
            end
        end
    end
    return sample(cases, n)
end

return M
