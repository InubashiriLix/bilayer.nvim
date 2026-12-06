---Language-neutral candidate site selection for the current file.
---
---This module reads the user's actual prior edits and finds places in the
---current snapshot that still show the pattern those edits changed. It returns
---bounded, versioned evidence for the model to reason over; it never edits the
---buffer and never sends a request.
---
---The result is always a small number of candidate sites in the *current* file
---only. Cross-file signals require a current, policy-allowed index entry.
local M = {}
local uv = vim.uv or vim.loop
local policy = require 'bilayer.next_edit.policy'

---@class bilayer.next_edit.Site
---@field start_row integer Zero-based, inclusive.
---@field end_row integer Zero-based, exclusive.
---@field text string Exact substring of the snapshot.
---@field reason string
---@field source string
---@field length integer

local keywords = {}
for word in
    (
        'and or not if else elseif then end local function return true false nil null const let var function class '
        .. 'public private protected static async await import from export def self this new for while do in of '
        .. 'break continue match case switch try catch throw throws type interface extends implements void string number boolean'
    ):gmatch '%w+'
do
    keywords[word] = true
end

---@param value any
---@param default integer
---@param maximum integer
---@return integer
local function bounded(value, default, maximum)
    local number = tonumber(value)
    if not number or number ~= number then
        return default
    end
    return math.max(0, math.min(maximum, math.floor(number)))
end

---@param path any
---@return boolean
local function valid_path(path)
    return type(path) == 'string'
        and path:sub(1, 1) == '/'
        and #path <= 4096
        and not path:find '[%z\r\n]'
        and not path:find('://', 1, true)
end

---@param path string
---@return string?
local function canonical(path)
    if not valid_path(path) then
        return nil
    end
    local real = uv.fs_realpath(path)
    if real then
        return vim.fs.normalize(real)
    end
    local parent = uv.fs_realpath(vim.fs.dirname(path))
    return parent and vim.fs.normalize(parent .. '/' .. vim.fs.basename(path))
end

---Trim leading and trailing unchanged lines from two line lists, returning the
---minimal differing region. All lines equal yields nil.
---@param before string[]
---@param after string[]
---@return integer?, integer?, integer?, integer? first_before, last_before, first_after, last_after
local function trim_region(before, after)
    local first = 1
    local before_last, after_last = #before, #after
    while first <= before_last and first <= after_last and before[first] == after[first] do
        first = first + 1
    end
    while before_last >= first and after_last >= first and before[before_last] == after[after_last] do
        before_last = before_last - 1
        after_last = after_last - 1
    end
    if first > before_last and first > after_last then
        return nil
    end
    return first, before_last, first, after_last
end

---Extract the changed "before" and "after" line groups from one history event.
---
---For full events, return changed lines or one trimmed region. For range
---events, return the recorded hunks.
---
---@param event table
---@return table[] list of {before: string[], after: string[]}
local function changed_groups(event)
    local groups = {}
    if event.representation == 'ranges' and type(event.ranges) == 'table' then
        for _, range in ipairs(event.ranges) do
            if
                type(range) == 'table'
                and type(range.before_lines) == 'table'
                and type(range.after_lines) == 'table'
            then
                groups[#groups + 1] = { before = range.before_lines, after = range.after_lines }
            end
        end
        return groups
    end
    if type(event.before_lines) == 'table' and type(event.after_lines) == 'table' then
        local first, before_last, first_after, after_last = trim_region(event.before_lines, event.after_lines)
        if first then
            if #event.before_lines == #event.after_lines then
                for row = first, before_last do
                    if event.before_lines[row] ~= event.after_lines[row] then
                        groups[#groups + 1] = {
                            before = { event.before_lines[row] },
                            after = { event.after_lines[row] },
                        }
                    end
                    if #groups >= 8 then
                        break
                    end
                end
            else
                groups[#groups + 1] = {
                    before = vim.list_slice(event.before_lines, first, before_last),
                    after = vim.list_slice(event.after_lines, first_after, after_last),
                }
            end
        end
    end
    return groups
end

---True when the group holds a real, usable before/after change.
---@param group table
---@return boolean
local function usable(group)
    local before = group.before
    local after = group.after
    if type(before) ~= 'table' or type(after) ~= 'table' or #before == 0 or #after == 0 then
        return false
    end
    if #before == #after then
        local same = true
        for index = 1, #before do
            if before[index] ~= after[index] then
                same = false
                break
            end
        end
        if same then
            return false
        end
    end
    for _, line in ipairs(before) do
        if type(line) ~= 'string' or line:find '%z' then
            return false
        end
    end
    return true
end

---Yield identifier-like tokens outside quoted text and comments.
---@param line string
---@param filetype? string
---@return fun(): string? iterator
local function tokens(line, filetype)
    local index = 1
    return function()
        while index <= #line do
            local char = line:sub(index, index)
            local following = line:sub(index + 1, index + 1)
            if
                (char == '/' and following == '/')
                or (char == '-' and following == '-')
                or (char == '#' and (filetype == 'python' or filetype == 'sh' or filetype == 'bash'))
            then
                index = #line + 1
                return nil
            end
            if char == '/' and following == '*' then
                local close = line:find('*/', index + 2, true)
                if not close then
                    index = #line + 1
                    return nil
                end
                index = close + 2
            elseif char == '"' or char == '`' or (char == "'" and line:find("'", index + 1, true)) then
                local quote = char
                index = index + 1
                while index <= #line do
                    local current = line:sub(index, index)
                    if current == '\\' then
                        index = index + 2
                    elseif current == quote then
                        index = index + 1
                        break
                    else
                        index = index + 1
                    end
                end
            else
                local byte = line:byte(index)
                if
                    byte >= 128
                    or byte == 95
                    or (byte >= 48 and byte <= 57)
                    or (byte >= 65 and byte <= 90)
                    or (byte >= 97 and byte <= 122)
                then
                    local start = index
                    repeat
                        index = index + 1
                        byte = index <= #line and line:byte(index) or nil
                    until not byte
                        or not (
                            byte >= 128
                            or byte == 95
                            or (byte >= 48 and byte <= 57)
                            or (byte >= 65 and byte <= 90)
                            or (byte >= 97 and byte <= 122)
                        )
                    return line:sub(start, index - 1)
                end
                index = index + 1
            end
        end
        return nil
    end
end

---The identifier tokens of a line group, for matching a rename across files.
---Tokens are runs of ASCII word characters plus any non-ASCII bytes, so
---Unicode identifiers (for example CJK) are matched the same way as ASCII ones.
---@param lines string[]
---@param filetype? string
---@return table<string, boolean>
local function identifiers(lines, filetype)
    local seen = {}
    for _, line in ipairs(lines) do
        for token in tokens(line, filetype) do
            if #token > 1 and not keywords[token] then
                seen[token] = true
            end
        end
    end
    return seen
end

---Extend a matched line group by one unchanged line above and below when those
---lines make the site unambiguous and stay within the budget.
---@param lines string[]
---@param start integer
---@param count integer
---@param max_lines integer
---@return integer, integer
local function extend_context(lines, start, count, max_lines)
    local first, last = start, start + count
    if first > 0 and last - first < max_lines and lines[first] ~= '' then
        first = first - 1
    end
    if last < #lines and last - first < max_lines and lines[last + 1] ~= '' then
        last = last + 1
    end
    return first, last
end

---@param snapshot bilayer.NextEditSnapshot
---@param opts table?
---@return string?, string?
local function snapshot_identity(snapshot, opts)
    local path = canonical(snapshot.path)
    local root = canonical(snapshot.root)
    if not path or not root then
        return nil, nil
    end
    local prefix = root == '/' and '/' or root .. '/'
    if path == root or path:sub(1, #prefix) ~= prefix then
        return nil, nil
    end
    local allowed_ok, allowed = pcall(policy.allowed, path, root, opts)
    if not allowed_ok or not allowed then
        return nil, nil
    end
    return path, root
end

---Build the version object the current snapshot's candidate sites carry.
---@param snapshot bilayer.NextEditSnapshot
---@param root string
---@return table
local function snapshot_version(snapshot, root)
    if snapshot.replay == true then
        return { kind = 'overlay', root = root, revision = snapshot.changedtick }
    end
    return {
        kind = 'buffer',
        root = root,
        bufnr = snapshot.bufnr,
        changedtick = snapshot.changedtick,
        exists = uv.fs_stat(snapshot.path) ~= nil,
    }
end

---Language-neutral, history-guided candidate site selection.
---
---Derives bounded before/after changes from actual history and finds still
---unmodified occurrences in the current snapshot. Returns at most
---`working_set.max_candidates` (default 3) evidence items, each describing a
---place in the current file where a pattern the user changed elsewhere still
---appears unchanged.
---
---@param snapshot bilayer.NextEditSnapshot
---@param events bilayer.HistoryEvent[] Newest-first actual events.
---@param index_view table? The workspace_index module, or nil.
---@param opts table? Whole next-edit configuration.
---@return bilayer.next_edit.Evidence[]
function M.select(snapshot, events, index_view, opts)
    if type(snapshot) ~= 'table' or type(snapshot.lines) ~= 'table' or not vim.islist(snapshot.lines) then
        return {}
    end
    if #snapshot.lines == 0 then
        return {}
    end
    local path, root = snapshot_identity(snapshot, opts)
    if not path then
        return {}
    end

    local working = type(opts) == 'table' and type(opts.working_set) == 'table' and opts.working_set or {}
    local max_candidates = bounded(working.max_candidates, 3, 8)
    local max_chars = bounded(working.max_chars, 3000, 60000)
    local max_sites = math.max(1, bounded(working.max_files, 6, 24))

    local lines = snapshot.lines
    local cursor_row = (type(snapshot.cursor) == 'table' and snapshot.cursor[1] or 1) - 1
    local scan_size = math.min(#lines, 4000)
    local scan_first = math.max(1, math.min(#lines - scan_size + 1, cursor_row + 1 - math.floor(scan_size / 2)))
    local scan_last = scan_first + scan_size - 1
    local version = snapshot_version(snapshot, root)
    local signal_distance = {}
    for row = scan_first, scan_last do
        for word in tokens(lines[row], snapshot.filetype) do
            local distance = math.abs(row - 1 - cursor_row)
            if not signal_distance[word] or distance < signal_distance[word] then
                signal_distance[word] = distance
            end
        end
    end

    -- Two signals drive selection, both derived from actual before/after edits.
    -- Removed identifiers flag a rename or signature change that was applied in
    -- some places; remaining uses of the old identifier still need it. Repeated
    -- old lines flag a rule or value change whose other copies are untouched.
    local removed_identifiers = {}
    local repeated_lines = {}
    local seen_identifier = {}
    local seen_line = {}
    local signal_limit = 12
    local event_limit = math.min(type(events) == 'table' and #events or 0, 16)
    for rank = 1, event_limit do
        local event = events[rank]
        if #removed_identifiers >= signal_limit and #repeated_lines >= signal_limit then
            break
        end
        if
            type(event) == 'table'
            and type(event.path) == 'string'
            and type(event.root) == 'string'
            and (event.root == root or canonical(event.root) == root)
            and (not snapshot.history_seq or (type(event.seq) == 'number' and event.seq <= snapshot.history_seq))
        then
            local same_file = canonical(event.path) == path
            local source_ready = false
            local source_text
            if not same_file and type(index_view) == 'table' and type(index_view.lookup) == 'function' then
                local allowed_ok, allowed = pcall(policy.allowed, event.path, root, opts)
                if allowed_ok and allowed then
                    local indexed, source = pcall(index_view.lookup, root, event.path, opts)
                    source_ready = indexed and type(source) == 'table' and type(source.lines) == 'table'
                    if source_ready then
                        source_ready, source_text = pcall(table.concat, source.lines, '\n')
                    end
                end
            end
            if
                (same_file and (not event.changedtick_after or event.changedtick_after <= snapshot.changedtick))
                or source_ready
            then
                local groups = changed_groups(event)
                for position = 1, math.min(8, #groups) do
                    local group = groups[position]
                    if usable(group) and (same_file or source_text:find(table.concat(group.after, '\n'), 1, true)) then
                        local before_ids = identifiers(group.before, snapshot.filetype)
                        local after_ids = identifiers(group.after, snapshot.filetype)
                        local before_words = vim.tbl_keys(before_ids)
                        table.sort(before_words, function(a, b)
                            local da, db = signal_distance[a] or math.huge, signal_distance[b] or math.huge
                            return da == db and a < b or da < db
                        end)
                        for _, word in ipairs(before_words) do
                            if
                                #removed_identifiers < signal_limit
                                and signal_distance[word]
                                and not after_ids[word]
                                and not seen_identifier[word]
                            then
                                seen_identifier[word] = true
                                removed_identifiers[#removed_identifiers + 1] = {
                                    word = word,
                                    cross_file = not same_file,
                                }
                            end
                        end
                        -- Only trust old occurrences unmatched by the group's after lines
                        -- when matching repeated lines in the current file.
                        if same_file then
                            ---@type table<string, integer>
                            local after_counts = {}
                            for _, line in ipairs(group.after) do
                                after_counts[line] = (after_counts[line] or 0) + 1
                            end
                            for _, line in ipairs(group.before) do
                                local remaining = after_counts[line] or 0
                                if remaining > 0 then
                                    after_counts[line] = remaining - 1
                                else
                                    local trimmed = line:gsub('^%s+', ''):gsub('%s+$', '')
                                    if trimmed ~= '' and not seen_line[line] and #repeated_lines < signal_limit then
                                        seen_line[line] = true
                                        repeated_lines[#repeated_lines + 1] = line
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    local sites = {}
    local seen_site = {}
    local function add_site(start_row, end_row, text, reason)
        if seen_site[start_row] or type(text) ~= 'string' or text == '' or text:find '%z' or #text > 1600 then
            return
        end
        local slot = #sites + 1
        if #sites >= max_sites then
            local worst = 1
            for position = 2, #sites do
                local candidate = sites[position]
                local current = sites[worst]
                local distance = math.abs(candidate.start_row - cursor_row)
                local worst_distance = math.abs(current.start_row - cursor_row)
                if
                    distance > worst_distance
                    or (distance == worst_distance and candidate.start_row > current.start_row)
                then
                    worst = position
                end
            end
            local distance = math.abs(start_row - cursor_row)
            local worst_distance = math.abs(sites[worst].start_row - cursor_row)
            if distance > worst_distance or (distance == worst_distance and start_row >= sites[worst].start_row) then
                return
            end
            seen_site[sites[worst].start_row] = nil
            slot = worst
        end
        sites[slot] = {
            start_row = start_row,
            end_row = end_row,
            text = text,
            reason = reason,
            source = 'candidate_site',
            length = #text,
        }
        seen_site[start_row] = true
    end

    -- Identifiers removed by a rename elsewhere: flag their remaining uses.
    for _, entry in ipairs(removed_identifiers) do
        local word = entry.word
        for row = scan_first, scan_last do
            local line = lines[row]
            local has = false
            for token in tokens(line, snapshot.filetype) do
                if token == word then
                    has = true
                    break
                end
            end
            if has then
                local first, last = extend_context(lines, row - 1, 1, 12)
                local reason = entry.cross_file and 'A related identifier changed in another file'
                    or 'This identifier changed elsewhere'
                add_site(first, last, table.concat(lines, '\n', first + 1, last), reason)
            end
        end
    end

    -- Repeated old lines in the current file: their untouched copies remain.
    for _, needle in ipairs(repeated_lines) do
        for row = scan_first, scan_last do
            if lines[row] == needle then
                local first, last = extend_context(lines, row - 1, 1, 12)
                add_site(
                    first,
                    last,
                    table.concat(lines, '\n', first + 1, last),
                    'This line changed elsewhere and still matches here'
                )
            end
        end
    end

    -- Order nearest the cursor first, then by position, then by reason.
    table.sort(sites, function(a, b)
        local da = math.abs(a.start_row - cursor_row)
        local db = math.abs(b.start_row - cursor_row)
        if da ~= db then
            return da < db
        end
        if a.start_row ~= b.start_row then
            return a.start_row < b.start_row
        end
        return a.reason < b.reason
    end)

    local result = {}
    local total = 0
    for _, site in ipairs(sites) do
        if #result >= max_candidates then
            break
        end
        if site.length <= max_chars and (total + site.length <= max_chars or total == 0) then
            total = total + site.length
            result[#result + 1] = {
                path = path,
                range = { start_row = site.start_row, end_row = site.end_row },
                version = version,
                reason = site.reason,
                source = site.source,
                text = site.text,
                length = site.length,
            }
        end
    end
    return result
end

return M
