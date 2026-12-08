---0ms local deterministic fast-path for Next Edit Prediction (e.g. consistent identifier rename propagation).
local M = {}

local KEYWORDS = {
    ['and'] = true,
    ['break'] = true,
    ['do'] = true,
    ['else'] = true,
    ['elseif'] = true,
    ['end'] = true,
    ['false'] = true,
    ['for'] = true,
    ['function'] = true,
    ['if'] = true,
    ['in'] = true,
    ['local'] = true,
    ['nil'] = true,
    ['not'] = true,
    ['or'] = true,
    ['repeat'] = true,
    ['return'] = true,
    ['then'] = true,
    ['true'] = true,
    ['until'] = true,
    ['while'] = true,
    ['const'] = true,
    ['let'] = true,
    ['var'] = true,
    ['fn'] = true,
    ['pub'] = true,
    ['struct'] = true,
    ['impl'] = true,
    ['def'] = true,
    ['class'] = true,
    ['import'] = true,
    ['from'] = true,
    ['export'] = true,
    ['async'] = true,
    ['await'] = true,
    ['type'] = true,
    ['self'] = true,
    ['this'] = true,
}

---@param s string
---@return string
local function escape_pattern(s)
    return (s:gsub('[%(%)%.%%%+%-%*%?%[%]%^%$]', '%%%1'))
end

---@param ch string?
---@return boolean
local function is_ident_char(ch)
    return ch ~= nil and ch ~= '' and ch:match '[%w_]' ~= nil
end

---@param line string
---@param byte_pos integer 1-based byte index
---@return boolean
local function in_string_or_comment(line, byte_pos)
    local quote = nil
    local i = 1
    local limit = math.min(byte_pos - 1, #line)
    while i <= limit do
        local ch = line:sub(i, i)
        if quote then
            if ch == '\\' then
                i = i + 2
            elseif ch == quote then
                quote = nil
                i = i + 1
            else
                i = i + 1
            end
        else
            if ch == "'" or ch == '"' or ch == '`' then
                quote = ch
                i = i + 1
            elseif line:sub(i, i + 1) == '--' or line:sub(i, i + 1) == '//' or line:sub(i, i + 1) == '/*' then
                return true
            elseif ch == '#' and line:match '^%s*#' then
                return false
            else
                i = i + 1
            end
        end
    end
    if quote == '`' and line:sub(1, byte_pos):match '%${[^}]*$' then
        return false
    end
    return quote ~= nil
end

---A word that starts a statement rather than a declaration, so the text before
---the renamed word is not a declaration prefix.
local STATEMENT_KEYWORDS = {
    ['break'] = true,
    ['case'] = true,
    ['catch'] = true,
    ['continue'] = true,
    ['default'] = true,
    ['delete'] = true,
    ['do'] = true,
    ['else'] = true,
    ['goto'] = true,
    ['if'] = true,
    ['new'] = true,
    ['return'] = true,
    ['sizeof'] = true,
    ['static_cast'] = true,
    ['switch'] = true,
    ['throw'] = true,
    ['try'] = true,
    ['while'] = true,
    ['yield'] = true,
}

---Whether the text before a word on its line is the modifier and type part of a
---C, C++, or Kotlin declaration, such as `static int ` or `private val `.
---@param prefix string
---@return boolean
local function looks_like_declaration_prefix(prefix)
    if prefix:match '^%s*$' or not prefix:find '[%a_]' then
        return false
    end
    if prefix:find '[=%(%){};]' then
        return false
    end
    local type_token = prefix:match '([%w_:<>]+)%s*[%*&]*%s*$'
    if not type_token or STATEMENT_KEYWORDS[type_token] then
        return false
    end
    return true
end

---@param before_line string
---@param b_start integer
---@param b_end integer
---@return boolean is_decl
---@return boolean is_top_level_symbol
local function classify_declaration_site(before_line, b_start, b_end)
    local trimmed = before_line:gsub('^%s*', '')
    local after_modifiers = trimmed:gsub('^pub%s+', ''):gsub('^export%s+', ''):gsub('^async%s+', '')
    -- Kotlin and C/C++ name the visibility or storage modifier before the declarator.
    local decl = after_modifiers
    while true do
        local stripped = decl:gsub(
            '^%s*(public|private|protected|internal|suspend|override|open|abstract|final|inline|data|sealed|companion|static|extern|virtual|constexpr|mutable|operator|lateinit)%s+',
            '',
            1
        )
        if stripped == decl then
            break
        end
        decl = stripped
    end
    local prefix_before_ident = before_line:sub(1, b_start - 1)
    local is_decl = decl:match '^local%s' ~= nil
        or decl:match '^function[%s(]' ~= nil
        or decl:match '^fn%s' ~= nil
        or decl:match '^fun[%s<]' ~= nil
        or decl:match '^let%s' ~= nil
        or decl:match '^const%s' ~= nil
        or decl:match '^var%s' ~= nil
        or decl:match '^val%s' ~= nil
        or decl:match '^def%s' ~= nil
        or decl:match '^func%s' ~= nil
        or decl:match '^class%s' ~= nil
        or decl:match '^struct%s' ~= nil
        or decl:match '^type%s' ~= nil
        or decl:match '^#let%s' ~= nil
        or decl:match '^for%s' ~= nil
        or before_line:sub(b_end + 1):match '^%s*:=' ~= nil
        or before_line:match '^%s*[%w_]+%s*:%s*[%w_&<>%[%]*]+%s*[,)]?%s*$' ~= nil
        or looks_like_declaration_prefix(prefix_before_ident)
    if not is_decl then
        return false, false
    end

    local is_col0 = before_line:match '^%s' == nil
    local in_parens = prefix_before_ident:find('(', 1, true) ~= nil
    local is_top_level_symbol = is_col0
        and not in_parens
        and (
            decl:match '^local%s+function%s' ~= nil
            or decl:match '^local%s+[%a_]' ~= nil
            or decl:match '^function%s' ~= nil
            or decl:match '^fn%s' ~= nil
            or decl:match '^fun[%s<]' ~= nil
            or decl:match '^def%s' ~= nil
            or decl:match '^func%s' ~= nil
            or decl:match '^const%s' ~= nil
            or decl:match '^class%s' ~= nil
            or decl:match '^struct%s' ~= nil
            or decl:match '^type%s' ~= nil
            or decl:match '^val%s' ~= nil
            or decl:match '^var%s' ~= nil
            or decl:match '^#let%s' ~= nil
            or looks_like_declaration_prefix(prefix_before_ident)
        )
    return true, is_top_level_symbol
end

---@param before_line string
---@param after_line string
---@param min_len integer
---@return string? old_ident
---@return string? new_ident
---@return boolean? is_top_level_symbol
---@return string? after_line_out
local function detect_rename(before_line, after_line, min_len)
    if before_line == after_line or before_line == '' or after_line == '' then
        return nil, nil
    end
    local min_bytes = math.min(#before_line, #after_line)
    local prefix = 0
    while prefix < min_bytes and before_line:byte(prefix + 1) == after_line:byte(prefix + 1) do
        prefix = prefix + 1
    end
    local suffix = 0
    local max_suffix = min_bytes - prefix
    while suffix < max_suffix and before_line:byte(#before_line - suffix) == after_line:byte(#after_line - suffix) do
        suffix = suffix + 1
    end

    -- Expand outward to identifier boundaries.
    local b_start = prefix + 1
    while b_start > 1 and is_ident_char(before_line:sub(b_start - 1, b_start - 1)) do
        b_start = b_start - 1
    end
    local b_end = #before_line - suffix
    while b_end < #before_line and is_ident_char(before_line:sub(b_end + 1, b_end + 1)) do
        b_end = b_end + 1
    end

    local a_start = b_start
    local a_end = #after_line - (#before_line - b_end)
    if a_end < a_start or b_end < b_start then
        return nil, nil
    end

    if in_string_or_comment(before_line, b_start) or in_string_or_comment(after_line, a_start) then
        return nil, nil
    end

    local old_ident = before_line:sub(b_start, b_end)
    local new_ident = after_line:sub(a_start, a_end)
    if
        #old_ident < min_len
        or #new_ident < min_len
        or old_ident == new_ident
        or not old_ident:match '^[%a_][%w_]*$'
        or not new_ident:match '^[%a_][%w_]*$'
        or KEYWORDS[old_ident]
        or KEYWORDS[new_ident]
    then
        return nil, nil
    end

    -- Confirm the line change is purely explained by renaming old_ident -> new_ident.
    local rebuilt = before_line:sub(1, b_start - 1) .. new_ident .. before_line:sub(b_end + 1)
    if rebuilt ~= after_line then
        return nil, nil
    end

    local is_decl, is_top_level = classify_declaration_site(before_line, b_start, b_end)
    if not is_decl then
        return nil, nil
    end
    return old_ident, new_ident, is_top_level, after_line
end

---@param event table
---@return string[] before_list, string[] after_list
local function extract_line_pairs(event)
    local before_list, after_list = {}, {}
    if event.representation == 'ranges' and type(event.ranges) == 'table' then
        for _, r in ipairs(event.ranges) do
            if
                type(r.before_lines) == 'table'
                and type(r.after_lines) == 'table'
                and #r.before_lines == #r.after_lines
            then
                for i = 1, #r.before_lines do
                    before_list[#before_list + 1] = r.before_lines[i]
                    after_list[#after_list + 1] = r.after_lines[i]
                end
            end
        end
    elseif
        event.representation == 'full'
        and type(event.before_lines) == 'table'
        and type(event.after_lines) == 'table'
    then
        local min_n = math.min(#event.before_lines, #event.after_lines)
        for i = 1, min_n do
            if event.before_lines[i] ~= event.after_lines[i] then
                before_list[#before_list + 1] = event.before_lines[i]
                after_list[#after_list + 1] = event.after_lines[i]
            end
        end
    end
    return before_list, after_list
end

---@param line string
---@param pat string
---@return integer
local function count_code_matches(line, pat)
    local count = 0
    local idx = 1
    while true do
        local s, e = line:find(pat, idx)
        if not s then
            break
        end
        if not in_string_or_comment(line, s) then
            count = count + 1
        end
        idx = e + 1
    end
    return count
end

---@param line string
---@param pat string
---@param new_ident string
---@return string
local function replace_code_matches(line, pat, new_ident)
    local out = {}
    local idx = 1
    while true do
        local s, e = line:find(pat, idx)
        if not s then
            out[#out + 1] = line:sub(idx)
            break
        end
        out[#out + 1] = line:sub(idx, s - 1)
        if in_string_or_comment(line, s) then
            out[#out + 1] = line:sub(s, e)
        else
            out[#out + 1] = new_ident
        end
        idx = e + 1
    end
    return table.concat(out)
end

---@param lines string[]
---@param edited_row integer?
---@param is_top_level boolean
---@return integer scope_start
---@return integer scope_end
local function enclosing_scope(lines, edited_row, is_top_level)
    if is_top_level or not edited_row then
        return 1, #lines
    end
    local scope_start = 1
    for r = edited_row, 1, -1 do
        local l = lines[r]
        if
            l:match '^[^%s]'
            and not l:match '^%-%-'
            and not l:match '^//'
            and not l:match '^end%f[^%w_]'
            and not l:match '^}'
        then
            scope_start = r
            break
        end
    end
    local scope_end = math.min(#lines, edited_row + 60)
    for r = edited_row + 1, #lines do
        local l = lines[r]
        if l:match '^end%f[^%w_]' or l:match '^}' then
            scope_end = r
            break
        elseif l:match '^[%a_#]' then
            scope_end = r - 1
            break
        end
    end
    return scope_start, math.max(scope_start, scope_end)
end

---@param snapshot bilayer.NextEditSnapshot
---@param history_events table[]
---@param opts? table
---@return table? prediction
function M.predict(snapshot, history_events, opts)
    opts = opts or {}
    local fp = opts.fast_path
    if not fp or not fp.enable or fp.rename_propagation == false then
        return nil
    end
    if type(history_events) ~= 'table' or #history_events == 0 then
        return nil
    end

    local latest
    for i = #history_events, 1, -1 do
        local ev = history_events[i]
        if type(ev) == 'table' and ev.path == snapshot.path then
            latest = ev
            break
        end
    end
    if not latest then
        return nil
    end

    local min_len = fp.min_ident_len or 3
    local before_list, after_list = extract_line_pairs(latest)
    if #before_list > 3 then
        return nil
    end
    local old_ident, new_ident, is_top_level, edited_after_line
    for i = #before_list, 1, -1 do
        old_ident, new_ident, is_top_level, edited_after_line = detect_rename(before_list[i], after_list[i], min_len)
        if old_ident and new_ident then
            break
        end
    end
    if not old_ident or not new_ident then
        return nil
    end

    local new_pat = '%f[%w_]' .. escape_pattern(new_ident) .. '%f[^%w_]'
    local after_new_count = 0
    for _, line in ipairs(after_list) do
        after_new_count = after_new_count + count_code_matches(line, new_pat)
    end
    local total_new_count = 0
    for _, line in ipairs(snapshot.lines) do
        total_new_count = total_new_count + count_code_matches(line, new_pat)
    end
    if total_new_count > after_new_count then
        return nil
    end

    local edited_row = nil
    for row, line in ipairs(snapshot.lines) do
        if line == edited_after_line then
            edited_row = row
            break
        end
    end
    local scope_start, scope_end = enclosing_scope(snapshot.lines, edited_row, is_top_level == true)

    local pat = '%f[%w_]' .. escape_pattern(old_ident) .. '%f[^%w_]'
    local max_edits = opts.max_edits or 6
    local source_text = table.concat(snapshot.lines, '\n')

    local raw_edits = {}
    for row = scope_start, scope_end do
        local line = snapshot.lines[row]
        if line and line:find(pat) then
            local replaced = replace_code_matches(line, pat, new_ident)
            if replaced ~= line then
                local old_anchor = line
                local new_text = replaced
                local first_pos = source_text:find(old_anchor, 1, true)
                if first_pos and source_text:find(old_anchor, first_pos + 1, true) then
                    if row > 1 then
                        old_anchor = snapshot.lines[row - 1] .. '\n' .. old_anchor
                        new_text = snapshot.lines[row - 1] .. '\n' .. new_text
                    end
                    first_pos = source_text:find(old_anchor, 1, true)
                    if first_pos and source_text:find(old_anchor, first_pos + 1, true) and row < #snapshot.lines then
                        old_anchor = old_anchor .. '\n' .. snapshot.lines[row + 1]
                        new_text = new_text .. '\n' .. snapshot.lines[row + 1]
                    end
                    first_pos = source_text:find(old_anchor, 1, true)
                end
                if first_pos and not source_text:find(old_anchor, first_pos + 1, true) then
                    raw_edits[#raw_edits + 1] = {
                        op = 'replace',
                        old = old_anchor,
                        new = new_text,
                    }
                    if #raw_edits >= max_edits then
                        break
                    end
                end
            end
        end
    end

    if #raw_edits == 0 then
        return nil
    end

    local protocol = require 'bilayer.next_edit.protocol'
    local pred = protocol.build_edits(snapshot.lines, snapshot.cursor, raw_edits, opts)
    if not pred then
        return nil
    end
    pred.fast_path = true
    return pred
end

return M
