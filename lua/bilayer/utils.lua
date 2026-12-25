local M = {}

function M.replace_string_literal(text, needle, replacement)
    local result = {}
    local start_index = 1

    while true do
        local match_start, match_end = text:find(needle, start_index, true)
        if not match_start then
            table.insert(result, text:sub(start_index))
            break
        end

        table.insert(result, text:sub(start_index, match_start - 1))
        table.insert(result, replacement)
        start_index = match_end + 1
    end

    return table.concat(result)
end

function M.notify(msg, bilayer_level, vim_level, opts)
    local config = require('bilayer').config
    local notify_levels = {
        debug = 0,
        verbose = 1,
        warn = 2,
        error = 3,
    }

    if config.notify and notify_levels[bilayer_level] >= notify_levels[config.notify] then
        vim.notify(msg, vim_level, opts)
    end
end

--- Get API key from environment variable or function.
---@param env_var string|function environment variable name or function returning API key
---@return string? API key or nil if not found or invalid
function M.get_api_key(env_var)
    local api_key
    if type(env_var) == 'function' then
        api_key = env_var()
    elseif type(env_var) == 'string' then
        api_key = vim.env[env_var]
    end

    if type(api_key) ~= 'string' or api_key == '' then
        return nil
    end

    return api_key
end

-- referenced from cmp_ai
---@param content table
---@return string?
function M.make_tmp_file(content)
    local ok, json = pcall(vim.json.encode, content)
    if not ok then
        M.notify('Failed to encode completion request data', 'error', vim.log.levels.ERROR)
        return
    end

    local tmp_file = vim.fn.tempname()
    -- Keep the request body byte-for-byte unchanged and skip fsync for this
    -- short-lived file.
    local write_ok, result = pcall(vim.fn.writefile, { json }, tmp_file, 'bS')
    if not write_ok or result ~= 0 then
        vim.uv.fs_unlink(tmp_file)
        M.notify('Cannot write temporary message file: ' .. tmp_file, 'error', vim.log.levels.ERROR)
        return
    end

    return tmp_file
end

---Expand `{{{key}}}` placeholders in `template_str`. Each key is looked up in
---`values` and the raw value passed to `eval`; a string result is substituted,
---anything else drops the placeholder. Substituted text is inserted literally
---and never rescanned for placeholders.
---@param template_str string
---@param values table<string, any>
---@param eval fun(value: any): any
---@return string
function M.expand_template(template_str, values, eval)
    local parts = {}
    local last_pos = 1

    while true do
        local start_pos, end_pos = template_str:find('{{{.-}}}', last_pos)
        if not start_pos then
            table.insert(parts, template_str:sub(last_pos))
            break
        end

        table.insert(parts, template_str:sub(last_pos, start_pos - 1))

        local value = eval(values[template_str:sub(start_pos + 3, end_pos - 3)])
        if type(value) == 'string' then
            table.insert(parts, value)
        end

        last_pos = end_pos + 1
    end

    return table.concat(parts)
end

---@param template table System prompt spec: `template`, optional `n_completion_template`, plus placeholder values.
---@param n_completion number?
---@return string
function M.make_system_prompt(template, n_completion)
    local system_prompt = M.get_or_eval_value(template.template)
    local n_completion_template = M.get_or_eval_value(template.n_completion_template)
    template.template = nil
    template.n_completion_template = nil

    if type(n_completion_template) == 'string' and type(n_completion) == 'number' then
        template.n_completion_template = string.format(n_completion_template, n_completion)
    end

    return M.expand_template(system_prompt, template, M.get_or_eval_value)
end

--- Return val if val is not a function, else call val and return the value
---
---@generic T
---@param val T|fun(): T
---@return T
function M.get_or_eval_value(val)
    if type(val) ~= 'function' then
        return val
    end
    return val()
end

---@param rel_path string?
---@return string
function M.add_path_comment(rel_path)
    if type(rel_path) ~= 'string' or rel_path == '' then
        return ''
    end
    local path_string = 'Path: ' .. rel_path
    local commentstring = vim.bo.commentstring
    if commentstring == nil or commentstring == '' then
        return '// ' .. path_string
    end
    if commentstring:find '%%s' then
        return (commentstring:gsub('%%s', path_string))
    end
    return commentstring .. ' ' .. path_string
end

---@return string
function M.add_language_comment()
    if vim.bo.ft == nil or vim.bo.ft == '' then
        return ''
    end

    local language_string = 'language: ' .. vim.bo.ft
    local commentstring = vim.bo.commentstring

    if commentstring == nil or commentstring == '' then
        return '# ' .. language_string
    end

    -- Directly replace %s with the comment
    if commentstring:find '%%s' then
        language_string = commentstring:gsub('%%s', language_string)
        return language_string
    end

    -- Fallback to prepending comment if no %s found
    return commentstring .. ' ' .. language_string
end

---@return string
function M.add_tab_comment()
    if vim.bo.ft == nil or vim.bo.ft == '' then
        return ''
    end

    local tab_string
    local tabwidth = vim.bo.softtabstop > 0 and vim.bo.softtabstop or vim.bo.shiftwidth
    local commentstring = vim.bo.commentstring

    if vim.bo.expandtab and tabwidth > 0 then
        tab_string = 'indentation: use ' .. tabwidth .. ' spaces for a tab'
    elseif not vim.bo.expandtab then
        tab_string = 'indentation: use \t for a tab'
    else
        return ''
    end

    if commentstring == nil or commentstring == '' then
        return '# ' .. tab_string
    end

    -- Directly replace %s with the comment
    if commentstring:find '%%s' then
        tab_string = commentstring:gsub('%%s', tab_string)
        return tab_string
    end

    -- Fallback to prepending comment if no %s found
    return commentstring .. ' ' .. tab_string
end

-- Copied from blink.cmp.Context. Because we might use nvim-cmp instead of
-- blink-cmp, so blink might not be installed, so we create another class here
-- and use it instead.

--- @class bilayer.BlinkCmpContext
--- @field line string
--- @field cursor number[]

---@param blink_context bilayer.BlinkCmpContext?
function M.make_cmp_context(blink_context)
    local self = {}
    local cursor
    if blink_context then
        cursor = blink_context.cursor
        self.cursor_line = blink_context.line
    else
        cursor = vim.api.nvim_win_get_cursor(0)
        self.cursor_line = vim.api.nvim_get_current_line()
    end

    self.cursor = {}
    self.cursor.row = cursor[1]
    self.cursor.col = cursor[2] + 1
    self.cursor.line = self.cursor.row - 1
    -- self.cursor.character = require('cmp.utils.misc').to_utfindex(self.cursor_line, self.cursor.col)
    self.cursor_before_line = string.sub(self.cursor_line, 1, self.cursor.col - 1)
    self.cursor_after_line = string.sub(self.cursor_line, self.cursor.col)
    return self
end

---@class bilayer.LSPPositionParams
---@field context {triggerKind: number}
---@field position {character: number, line: number}
---@field textDocument {uri: string}

---@param params bilayer.LSPPositionParams
function M.make_cmp_context_from_lsp_params(params)
    local bufnr
    local self = {}
    if params.textDocument.uri == 'file://' then
        bufnr = 0
    else
        bufnr = vim.uri_to_bufnr(params.textDocument.uri)
    end

    local row = params.position.line
    local col = math.max(params.position.character, 0)
    self.cursor = {
        row = row,
        line = row,
        col = col,
    }

    local current_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
    local cursor_before_line = vim.fn.strcharpart(current_line, 0, col)
    local cursor_after_line = vim.fn.strcharpart(current_line, col)

    self.cursor_before_line = cursor_before_line
    self.cursor_after_line = cursor_after_line
    return self
end

--- Get the context around the cursor position for code completion
---@param cmp_context table The completion context object containing cursor position and line info
---@return table Context information with the following fields:
---   - lines_before: string - Text content before cursor, truncated based on context window size
---   - lines_after: string - Text content after cursor, truncated based on context window size
---   - opts: table - Options indicating if context was truncated:
---     - is_incomplete_before: boolean - True if content before cursor was truncated
---     - is_incomplete_after: boolean - True if content after cursor was truncated
---     - lsp_context: string? - Editor context collected from language servers when enabled
function M.get_context(cmp_context)
    local config = require('bilayer').config

    local cursor = cmp_context.cursor
    local lines_before_list = vim.api.nvim_buf_get_lines(0, 0, cursor.line, false)
    local lines_after_list = vim.api.nvim_buf_get_lines(0, cursor.line + 1, -1, false)

    local lines_before = table.concat(lines_before_list, '\n')
    local lines_after = table.concat(lines_after_list, '\n')

    lines_before = lines_before .. '\n' .. cmp_context.cursor_before_line
    lines_after = cmp_context.cursor_after_line .. '\n' .. lines_after

    local n_chars_before = vim.fn.strchars(lines_before)
    local n_chars_after = vim.fn.strchars(lines_after)

    ---@type bilayer.ChatInputExtraInfo
    local opts = {
        is_incomplete_before = false,
        is_incomplete_after = false,
    }

    if n_chars_before + n_chars_after > config.context_window then
        local target_before = n_chars_before
        -- use some heuristic to decide the context length of before cursor and after cursor
        if n_chars_before < config.context_window * config.context_ratio then
            -- If the context length before cursor does not exceed the maximum
            -- size, we include the full content before the cursor.
            lines_after = vim.fn.strcharpart(lines_after, 0, config.context_window - n_chars_before)
            opts.is_incomplete_after = true
        elseif n_chars_after < config.context_window * (1 - config.context_ratio) then
            -- if the context length after cursor does not exceed the maximum
            -- size, we include the full content after the cursor.
            target_before = config.context_window - n_chars_after
            lines_before = vim.fn.strcharpart(lines_before, n_chars_before - target_before)
            opts.is_incomplete_before = true
        else
            -- at the middle of the file, use the context_ratio to determine the allocation
            lines_after =
                vim.fn.strcharpart(lines_after, 0, math.floor(config.context_window * (1 - config.context_ratio)))
            target_before = math.floor(config.context_window * config.context_ratio)
            lines_before = vim.fn.strcharpart(lines_before, n_chars_before - target_before)

            opts.is_incomplete_before = true
            opts.is_incomplete_after = true
        end

        -- When the top of the file was cut off, keep the file's leading imports
        -- block so types and modules remain visible to the model.
        if opts.is_incomplete_before and #lines_before_list > 0 then
            local header_budget = math.min(math.floor(target_before * 0.35), 1600)
            local header_lines = {}
            local header_chars = 0
            local in_multiline_import = false
            local scan_end = math.min(#lines_before_list, 80)
            for i = 1, scan_end do
                local line = lines_before_list[i]
                local trimmed = vim.trim(line)
                local is_import = in_multiline_import
                    or trimmed:match '^use%s+' ~= nil
                    or trimmed:match '^pub%s+use%s+' ~= nil
                    or trimmed:match '^mod%s+' ~= nil
                    or trimmed:match '^pub%s+mod%s+' ~= nil
                    or trimmed:match '^import%s+' ~= nil
                    or trimmed:match '^from%s+[%w_%.]+%s+import%s+' ~= nil
                    or trimmed:match '^#include%s+' ~= nil
                    or trimmed:match '^package%s+' ~= nil
                    or trimmed:match '^local%s+[%w_]+%s*=%s*require' ~= nil
                if is_import then
                    if trimmed:find('{', 1, true) and not trimmed:find('}', 1, true) then
                        in_multiline_import = true
                    elseif in_multiline_import and trimmed:find('}', 1, true) then
                        in_multiline_import = false
                    end
                    local cost = vim.fn.strchars(line) + 1
                    if header_chars + cost > header_budget then
                        break
                    end
                    header_lines[#header_lines + 1] = line
                    header_chars = header_chars + cost
                elseif
                    trimmed ~= ''
                    and trimmed:sub(1, 2) ~= '//'
                    and trimmed:sub(1, 1) ~= '#'
                    and trimmed:sub(1, 2) ~= '--'
                then
                    if #header_lines > 0 then
                        break
                    end
                end
            end
            if #header_lines > 0 then
                local header = table.concat(header_lines, '\n')
                -- Drop a partial leading line from the truncated tail and leave room for the header.
                local tail = lines_before:match '^[^\n]*\n(.*)$' or lines_before
                local tail_budget = math.max(0, target_before - header_chars - 6)
                local tail_chars = vim.fn.strchars(tail)
                if tail_chars > tail_budget then
                    tail = vim.fn.strcharpart(tail, tail_chars - tail_budget)
                    tail = tail:match '^[^\n]*\n(.*)$' or tail
                end
                if not tail:find(header_lines[1], 1, true) then
                    lines_before = header .. '\n\n' .. tail
                end
            end
        end
    end

    local buf_name = vim.api.nvim_buf_get_name(0)
    if buf_name ~= '' then
        local full = vim.fs.normalize(vim.fn.fnamemodify(buf_name, ':p'))
        local root = vim.fs.root(full, {
            '.git',
            'Cargo.toml',
            'pyproject.toml',
            'setup.py',
            'requirements.txt',
            'package.json',
            'tsconfig.json',
            'CMakeLists.txt',
            'compile_commands.json',
            'go.mod',
            'pom.xml',
            'build.gradle',
        })
        if root and root ~= '' then
            local prefix = vim.fs.normalize(root)
            prefix = prefix == '/' and '/' or (prefix .. '/')
            if full:sub(1, #prefix) == prefix then
                opts.relative_path = full:sub(#prefix + 1)
            end
        end
        opts.relative_path = opts.relative_path or vim.fs.basename(full)
    end

    local lsp_provider = config.context_providers and config.context_providers.lsp
    if lsp_provider and lsp_provider.enable then
        local ok, lsp_context, lsp_stats = pcall(function()
            return require('bilayer.context.lsp').collect(0, {
                lines_before = lines_before,
                lines_after = lines_after,
            })
        end)
        if ok then
            opts.lsp_context = lsp_context
            opts.lsp_stats = lsp_stats
        end
    end

    local repo_provider = config.context_providers and config.context_providers.repo
    if repo_provider and repo_provider.enable then
        local ok, repo_context, repo_stats = pcall(function()
            return require('bilayer.context.repo').collect(0, {
                lines_before = lines_before,
                lines_after = lines_after,
                cursor_line = cursor.line,
                cursor_col = math.max((cursor.col or 1) - 1, 0),
            })
        end)
        if ok then
            opts.repo_context = repo_context
            opts.repo_stats = repo_stats
        end
    end

    return {
        lines_before = lines_before,
        lines_after = lines_after,
        opts = opts,
    }
end

---remove the sequence and the rest part from text.
---@param text string?
---@param context { lines_before: string?, lines_after: string? }
---@return string?
function M.filter_text(text, context)
    local config = require('bilayer').config
    local before_cursor_filter_length = M.get_or_eval_value(config.before_cursor_filter_length)
    local after_cursor_filter_length = M.get_or_eval_value(config.after_cursor_filter_length)

    -- Handle nil values
    if not text or not context then
        return text
    end

    local lines_before = context.lines_before
    local lines_after = context.lines_after

    -- Handle nil context values
    if not lines_before and not lines_after then
        return text
    end

    if before_cursor_filter_length <= 0 and after_cursor_filter_length <= 0 then
        return text
    end

    -- Whitespace at the end is never part of an answer.
    text = (text or ''):gsub('%s+$', '')

    if not text:find '%S' then
        return
    end

    -- Leading whitespace can be the indentation of a line that is still empty,
    -- so only the part the text before the cursor already ends with is dropped.
    if lines_before then
        local leading = text:match '^[ \t]+'
        if leading then
            text = text:sub(#M.find_longest_match(leading, lines_before) + 1)
        end
    end

    -- The match against the text before the cursor reads its end and the match
    -- against the text after it reads its start, so each keeps the whitespace
    -- on the side it is matched from.
    lines_before = lines_before and lines_before:gsub('^%s+', '') or nil
    lines_after = lines_after and lines_after:gsub('%s+$', '') or nil

    local filtered_text = text

    -- Filter based on context before cursor (trim from the beginning of completion)
    if lines_before and before_cursor_filter_length > 0 then
        local match_before = M.find_longest_match(filtered_text, lines_before)
        local match_len = vim.fn.strchars(match_before)
        if match_before and match_len >= before_cursor_filter_length then
            -- Remove the matching part from the beginning of the completion
            filtered_text = vim.fn.strcharpart(filtered_text, match_len)
        end
    end

    -- Filter based on context after cursor (trim from the end of completion)
    if lines_after and after_cursor_filter_length > 0 then
        local match_after = M.find_longest_match(lines_after, filtered_text)
        local match_len = vim.fn.strchars(match_after)
        if match_after and match_len >= after_cursor_filter_length then
            -- Remove the matching part from the end of the completion
            local text_len = vim.fn.strchars(filtered_text)
            filtered_text = vim.fn.strcharpart(filtered_text, 0, text_len - match_len)
        end
    end

    return filtered_text
end

---@class bilayer.TrimCompletionItemOpts
---@field keep_leading_newline? boolean

--- Remove the trailing and leading whitespace for a single completion item
---@param item string
---@param opts? bilayer.TrimCompletionItemOpts
---@return string?
function M.trim_completion_item(item, opts)
    if not item:find '%S' then -- skip entries that contain only whitespace
        return nil
    end

    local start_pattern = opts and opts.keep_leading_newline and '^[ \t]+' or '^%s+'

    -- replace the trailing spaces
    item = item:gsub('%s+$', '')
    -- replace the leading spaces
    item = item:gsub(start_pattern, '')

    return item
end

--- Remove the trailing and leading whitespace for each completion item
---@param items string[]
---@param opts? bilayer.TrimCompletionItemOpts
---@return string[]
function M.trim_completion_items(items, opts)
    local new = {}

    for _, item in ipairs(items) do
        local item_processed = M.trim_completion_item(item, opts)
        if item_processed then
            table.insert(new, item_processed)
        end
    end

    return new
end

-- Find the longest string that is a prefix of A and a suffix of B. The
-- function iterates from the longest possible match length downwards for
-- efficiency.  If A or B are not strings, it returns an empty string.
---@param a string?
---@param b string?
function M.find_longest_match(a, b)
    -- Ensure both inputs are strings to avoid errors.
    if type(a) ~= 'string' or type(b) ~= 'string' then
        return ''
    end

    -- The longest possible match is limited by the shorter of the two strings.
    local max_len = math.min(#a, #b)

    -- Iterate downwards from the maximum possible length to 1.
    -- This is more efficient because the first match we find will be the longest one.
    for len = max_len, 1, -1 do
        -- Extract the prefix from string 'a'.
        local prefix_a = string.sub(a, 1, len)

        -- Extract the suffix from string 'b'.
        -- Negative indices in string.sub count from the end of the string.
        local suffix_b = string.sub(b, -len)

        -- If the prefix of 'a' matches the suffix of 'b', we've found our longest match.
        if prefix_a == suffix_b then
            return prefix_a
        end
    end

    -- If the loop completes without finding any match, return an empty string.
    return ''
end

--- If the last word of b is not a substring of the first word of a,
--- And it there are no trailing spaces for b and no leading spaces for a,
--- prepend the last word of b to a.
---@param a string?
---@param b string?
---@return string?
function M.prepend_to_complete_word(a, b)
    if not a or not b then
        return a
    end

    local last_word_b = b:match '[%w_-]+$'
    local first_word_a = a:match '^[%w_-]+'

    if last_word_b and first_word_a and not first_word_a:find(last_word_b, 1, true) then
        a = last_word_b .. a
    end

    return a
end

---Adjust indentation of lines based on direction
---@param lines string The string containing the lines to adjust
---@param ref_line string The reference line used to adjust identation
---@param direction "+" | "-" "+" for adding, "-" for removing
---@return string Lines Adjusted lines
function M.adjust_indentation(lines, ref_line, direction)
    local indentation = string.match(ref_line or '', '^%s*') or ''

    ---@diagnostic disable-next-line:cast-local-type
    lines = vim.split(lines, '\n')
    local new_lines = {}

    for _, line in ipairs(lines) do
        if direction == '+' then
            table.insert(new_lines, indentation .. line)
        elseif direction == '-' then
            -- Remove indentation if it exists at the start of the line
            if line:sub(1, #ref_line) == indentation then
                line = line:sub(#ref_line + 1)
            end
            table.insert(new_lines, line)
        end
    end

    return table.concat(new_lines, '\n')
end

---@param context table
---@param template table Chat input spec: `template` (string or string[]) plus placeholder values.
---@return string[]
function M.make_chat_llm_shot(context, template)
    local inputs = template.template
    if type(inputs) == 'string' then
        inputs = { inputs }
    end
    template.template = nil

    local function eval(value)
        if type(value) == 'function' then
            return value(context.lines_before, context.lines_after, context.opts)
        end
        return value
    end

    local results = {}
    for _, input in ipairs(inputs) do
        table.insert(results, M.expand_template(input, template, eval))
    end

    return results
end

---@param response vim.SystemCompleted
function M.no_stream_decode(response, data_file, provider, get_text_fn)
    vim.uv.fs_unlink(data_file)

    if response.code ~= 0 then
        if response.code == 28 then
            M.notify('Request timed out.', 'warn', vim.log.levels.WARN)
        else
            M.notify(string.format('Request failed with exit code %d', response.code), 'error', vim.log.levels.ERROR)
        end
        return
    end

    local result = response.stdout or ''
    local success, json = pcall(vim.json.decode, result)
    if not success then
        if result ~= '' then
            M.notify(
                'Failed to parse ' .. provider .. ' API response as json: ' .. vim.inspect(result),
                'error',
                vim.log.levels.INFO
            )
        end
        return
    end

    local usage = require('bilayer.stats').extract_usage(json)
    local result_str

    success, result_str = pcall(get_text_fn, json)

    if not success or type(result_str) ~= 'string' or result_str == '' then
        if result:find 'error' then
            M.notify(provider .. ' returns error: ' .. vim.inspect(result), 'error', vim.log.levels.INFO)
        else
            M.notify(provider .. ' returns no text: ' .. vim.inspect(json), 'verbose', vim.log.levels.INFO)
        end
        return nil, usage
    end

    return result_str, usage
end

---Read every candidate from a reply that holds more than one.
---
---`get_text_fn` is called once per choice, each time with a reply that holds
---only that choice, so a provider that reads its own reply shape keeps working.
---@param response vim.SystemCompleted
---@param data_file string
---@param provider string
---@param get_text_fn fun(json: table): string?
---@return string[]?
function M.decode_all_choices(response, data_file, provider, get_text_fn)
    vim.uv.fs_unlink(data_file)

    if response.code ~= 0 then
        if response.code == 28 then
            M.notify('Request timed out.', 'warn', vim.log.levels.WARN)
        else
            M.notify(string.format('Request failed with exit code %d', response.code), 'error', vim.log.levels.ERROR)
        end
        return
    end

    local result = response.stdout or ''
    local success, json = pcall(vim.json.decode, result)
    if not success then
        if result ~= '' then
            M.notify(
                'Failed to parse ' .. provider .. ' API response as json: ' .. vim.inspect(result),
                'error',
                vim.log.levels.INFO
            )
        end
        return
    end

    local choices = type(json) == 'table' and json.choices or {}
    if type(choices) ~= 'table' or #choices == 0 then
        M.notify(provider .. ' returns no candidates: ' .. vim.inspect(json), 'verbose', vim.log.levels.INFO)
        return
    end

    local usage = require('bilayer.stats').extract_usage(json)
    local texts = {}

    for _, choice in ipairs(choices) do
        local ok, text = pcall(get_text_fn, { choices = { choice } })
        if ok and type(text) == 'string' and text ~= '' then
            table.insert(texts, text)
        end
    end

    return texts, usage
end

---@param response vim.SystemCompleted
function M.stream_decode(response, data_file, provider, get_text_fn)
    vim.uv.fs_unlink(data_file)

    if not (response.code == 28 or response.code == 0) then
        M.notify(string.format('Request failed with exit code %d', response.code), 'error', vim.log.levels.ERROR)
        return
    end

    local result = {}
    local responses = vim.split(response.stdout or '', '\n', { plain = true, trimempty = false })
    local stats = require 'bilayer.stats'
    ---@type bilayer.TokenUsage?
    local usage = nil

    for _, line in ipairs(responses) do
        local success, json, text

        line = line:gsub('^data:', '')
        success, json = pcall(vim.json.decode, line)
        if not success then
            goto continue
        end

        local chunk_usage = stats.extract_usage(json)
        if chunk_usage then
            if usage then
                usage.prompt_tokens = math.max(usage.prompt_tokens, chunk_usage.prompt_tokens)
                usage.completion_tokens = math.max(usage.completion_tokens, chunk_usage.completion_tokens)
                usage.cache_hit_tokens = math.max(usage.cache_hit_tokens, chunk_usage.cache_hit_tokens)
            else
                usage = chunk_usage
            end
        end

        success, text = pcall(get_text_fn, json)
        if not success then
            goto continue
        end

        if type(text) == 'string' and text ~= '' then
            table.insert(result, text)
        end
        ::continue::
    end

    local result_str = #result > 0 and table.concat(result) or nil

    if not result_str then
        local notified_on_error = false
        for _, line in ipairs(responses) do
            if line:find 'error' then
                M.notify(
                    provider .. ' returns error on streaming: ' .. vim.inspect(responses),
                    'error',
                    vim.log.levels.INFO
                )

                notified_on_error = true

                break
            end
        end

        if not notified_on_error then
            M.notify(
                provider .. ' returns no text on streaming: ' .. vim.inspect(responses),
                'verbose',
                vim.log.levels.INFO
            )
        end
        return nil, usage
    end

    return result_str, usage
end

---@class bilayer.SseReader
---@field push fun(chunk: string)
---@field text fun(): string
---@field usage fun(): bilayer.TokenUsage?

---Read the text out of a response that arrives in pieces.
---
---A chunk can end anywhere, including in the middle of a line, so an
---incomplete line is held back until its rest arrives.
---@param get_text_fn fun(json: table): string?
---@return bilayer.SseReader
function M.new_sse_reader(get_text_fn)
    local parts = {}
    local pending = ''
    local error_message = nil
    local stats = require 'bilayer.stats'
    ---@type bilayer.TokenUsage?
    local usage = nil

    local function push(chunk)
        pending = pending .. chunk

        while true do
            local newline = string.find(pending, '\n', 1, true)
            if not newline then
                return
            end

            local line = string.sub(pending, 1, newline - 1)
            pending = string.sub(pending, newline + 1)

            line = line:gsub('^data:%s*', '')
            if line == '' or line == '[DONE]' then
                goto continue
            end

            local ok, json = pcall(vim.json.decode, line)
            if not ok then
                goto continue
            end

            if type(json.error) == 'table' then
                error_message = vim.trim(tostring(json.error.message or json.error.code or 'provider_error'))
                goto continue
            end

            local chunk_usage = stats.extract_usage(json)
            if chunk_usage then
                if usage then
                    usage.prompt_tokens = math.max(usage.prompt_tokens, chunk_usage.prompt_tokens)
                    usage.completion_tokens = math.max(usage.completion_tokens, chunk_usage.completion_tokens)
                    usage.cache_hit_tokens = math.max(usage.cache_hit_tokens, chunk_usage.cache_hit_tokens)
                else
                    usage = chunk_usage
                end
            end

            local text_ok, text = pcall(get_text_fn, json)
            if not text_ok or type(text) ~= 'string' or text == '' then
                goto continue
            end

            table.insert(parts, text)
            ::continue::
        end
    end

    return {
        push = push,
        text = function()
            return table.concat(parts)
        end,
        usage = function()
            return usage
        end,
        error = function()
            return error_message
        end,
    }
end

M.add_single_line_entry = function(list)
    local newlist = {}

    for _, item in ipairs(list) do
        if type(item) == 'string' then
            -- single line completion item should be preferred.
            table.insert(newlist, item)
            table.insert(newlist, 1, vim.split(item, '\n')[1])
        end
    end

    return newlist
end

--- dedup the items in a list
M.list_dedup = function(list)
    local hash = {}
    local items_cleaned = {}
    for _, item in ipairs(list) do
        if type(item) == 'string' and not hash[item] then
            hash[item] = true
            table.insert(items_cleaned, item)
        end
    end
    return items_cleaned
end

---@class bilayer.EventData
---@field provider? string the name of the provider
---@field name? string the name of the subprovider for openai-compatible and openai-fim-compatible
---@field model? string the model name used during this event
---@field n_requests? number the number of requests launched during this event
---@field request_idx? number the index of the current request
---@field timestamp? number the timestamp of the event at BilayerRequestStartedPre
---@field latency_ms? integer request duration in milliseconds
---@field ttft_ms? integer time to first streamed token in milliseconds
---@field usage? bilayer.TokenUsage token usage reported by the provider
---@field prompt_chars? integer prompt character count used for fallback token estimation
---@field output_chars? integer output character count used for fallback token estimation
---@field aborted? boolean true when the request was cancelled by newer user input
---@field error? string error kind when the request failed (`timeout`, `http`, `spawn`)

---@param event string The bilayer event to run
---@param opts? bilayer.EventData The bilayer data event
function M.run_event(event, opts)
    opts = opts or {}
    local stats = require 'bilayer.stats'
    if event == 'BilayerRequestStartedPre' then
        stats.on_request_start_pre(opts)
    elseif event == 'BilayerRequestStarted' then
        stats.on_request_start(opts)
    elseif event == 'BilayerRequestFirstToken' then
        stats.on_first_token()
    elseif event == 'BilayerRequestFinished' then
        stats.on_request_finish(opts)
    end
    vim.api.nvim_exec_autocmds('User', { pattern = event, data = opts })
end

---@param end_point string
---@param headers table<string, string>
---@param data_file string
---@param timeout_seconds integer?
---@return string[]
function M.make_curl_args(end_point, headers, data_file, timeout_seconds)
    local config = require('bilayer').config
    local curl_extra_args = M.get_or_eval_value(config.curl_extra_args)
    ---@cast curl_extra_args string[]
    local args = {}

    for _, arg in ipairs(curl_extra_args or {}) do
        table.insert(args, arg)
    end

    table.insert(args, '-L')
    -- Treat HTTP 4xx/5xx responses as process failures so callers can apply
    -- their configured fallback policy instead of displaying an error body.
    table.insert(args, '--fail-with-body')

    for k, v in pairs(headers) do
        table.insert(args, '-H')
        table.insert(args, k .. ': ' .. v)
    end

    timeout_seconds = timeout_seconds or config.request_timeout
    if timeout_seconds and timeout_seconds > 0 then
        table.insert(args, '--max-time')
        table.insert(args, tostring(timeout_seconds))
    end

    table.insert(args, '-d')
    table.insert(args, '@' .. data_file)

    if config.proxy then
        table.insert(args, '--proxy')
        table.insert(args, config.proxy)
    end

    table.insert(args, end_point)

    return args
end

--- Runs a list of functions one by one.
--- Stops and returns false immediately if a function returns false.
--- @param hooks function[] A list of functions to run.
--- @param ... any Arguments to pass to each function.
--- @return boolean Returns false if any hook fails, true otherwise.
function M.run_hooks_until_failure(hooks, ...)
    if #hooks == 0 then
        return true
    end
    for _, func in ipairs(hooks) do
        local result = func(...)

        if not result then
            return false
        end
    end

    return true
end

---Whether a key starts with a character people type, which makes it unsafe to
---bind in insert mode: the editor would hold that character back until it knows
---whether the rest of the mapping follows.
---@param key string
---@return boolean
function M.starts_with_typed_char(key)
    local expanded = key:gsub('<[Ll]eader>', function()
        return vim.g.mapleader or '\\'
    end)
    expanded = expanded:gsub('<[Ll]ocal[Ll]eader>', function()
        return vim.g.maplocalleader or '\\'
    end)

    return expanded:sub(1, 1) ~= '<'
end

---Return the loaded `blink.cmp` module when available, without forcing a load
---unless it is already on `package.loaded` or installed.
---@return table?
local function get_blink()
    local loaded = package.loaded['blink.cmp'] or package.loaded['blink-cmp']
    if type(loaded) == 'table' then
        return loaded
    end
    local ok, blink = pcall(require, 'blink.cmp')
    if ok and type(blink) == 'table' then
        return blink
    end
    return nil
end

---Whether `blink.cmp` is currently showing its own inline ghost text.
---@return boolean
function M.blink_ghost_text_visible()
    local blink = get_blink()
    if blink and type(blink.is_ghost_text_visible) == 'function' then
        local ok, visible = pcall(blink.is_ghost_text_visible)
        return ok and visible == true
    end
    return false
end

---Read `blink.cmp`'s active inline ghost text extmark for `bufnr`.
---Returns `{ text = string, row = integer, col = integer }` when visible, or `nil`.
---@param bufnr integer?
---@return { text: string, row: integer, col: integer }?
function M.blink_ghost_text_info(bufnr)
    if not M.blink_ghost_text_visible() then
        return nil
    end
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local ok_gt, ghost_text = pcall(require, 'blink.cmp.completion.windows.ghost_text')
    if not ok_gt or type(ghost_text) ~= 'table' then
        return nil
    end
    local extmark_id = ghost_text.extmark_id
    if not extmark_id or (ghost_text.extmark_buf and ghost_text.extmark_buf ~= bufnr) then
        return nil
    end
    local ns = ghost_text.ns
    if not ns then
        local ok_cfg, cfg = pcall(require, 'blink.cmp.config')
        ns = ok_cfg and cfg and cfg.appearance and cfg.appearance.highlight_ns or nil
    end
    if not ns then
        return nil
    end
    local ok_mark, mark = pcall(vim.api.nvim_buf_get_extmark_by_id, bufnr, ns, extmark_id, { details = true })
    if not ok_mark or type(mark) ~= 'table' or mark[1] == nil or mark[2] == nil then
        return nil
    end
    local details = mark[3]
    local virt_text = type(details) == 'table' and details.virt_text or nil
    if type(virt_text) ~= 'table' then
        return nil
    end
    local parts = {}
    for _, chunk in ipairs(virt_text) do
        if type(chunk) == 'table' and type(chunk[1]) == 'string' then
            table.insert(parts, chunk[1])
        end
    end
    return {
        text = table.concat(parts),
        row = mark[1],
        col = mark[2],
    }
end

---Clear `blink.cmp`'s inline ghost text without closing its completion menu.
---@return boolean
function M.clear_blink_ghost_text()
    local ok_gt, ghost_text = pcall(require, 'blink.cmp.completion.windows.ghost_text')
    if ok_gt and type(ghost_text) == 'table' and type(ghost_text.clear_preview) == 'function' then
        local ok = pcall(ghost_text.clear_preview)
        return ok
    end
    return false
end

---Whether a completion menu (nvim-cmp, blink.cmp, or the builtin popup menu)
---is currently visible.
---@return boolean
function M.completion_menu_visible()
    if vim.fn.pumvisible() == 1 then
        return true
    end

    local cmp = package.loaded.cmp
    if cmp == nil then
        local ok, mod = pcall(require, 'cmp')
        if ok then
            cmp = mod
        end
    end
    if type(cmp) == 'table' then
        local ok, visible = pcall(function()
            return cmp.core.view:visible()
        end)
        if ok and visible then
            return true
        end
    end

    local blink = get_blink()
    if blink then
        local ok, visible = pcall(function()
            if type(blink.is_visible) == 'function' then
                return blink.is_visible()
            end
            if type(blink.is_menu_visible) == 'function' then
                return blink.is_menu_visible()
            end
            return false
        end)
        if ok and visible then
            return true
        end
    end

    return false
end

---Close any visible completion popup menu (builtin pum, blink.cmp, or nvim-cmp).
function M.close_completion_menu()
    if vim.fn.pumvisible() == 1 then
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-e>', true, true, true), 'n', true)
    end

    local blink = get_blink()
    if blink and type(blink.hide) == 'function' then
        local ok_vis, vis = pcall(function()
            return (type(blink.is_visible) == 'function' and blink.is_visible())
                or (type(blink.is_menu_visible) == 'function' and blink.is_menu_visible())
        end)
        if ok_vis and vis then
            pcall(blink.hide)
        end
    end

    local cmp = package.loaded.cmp
    if type(cmp) == 'table' and type(cmp.abort) == 'function' then
        local ok_vis, vis = pcall(function()
            return cmp.core.view:visible()
        end)
        if ok_vis and vis then
            pcall(cmp.abort)
        end
    end
end

return M
