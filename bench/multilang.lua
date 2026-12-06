-- Multi-language completion benchmark comparing OFF, Copilot Promptlib, real LSP,
-- local Repo, and Bilayer (Repo+LSP) across Python, C/C++, TypeScript, Lua, Go, Java,
-- Kotlin, Bash, and Rust projects.
--
-- Environment variables:
--   BENCH_LANG         python | cpp | c | typescript | lua | rust | go | java | kotlin | bash (required)
--   BENCH_PROJECT      project directory (required)
--   BENCH_SUBDIR       optional subdirectory inside BENCH_PROJECT to cut cases from
--   BENCH_EXPERIMENT   line | args | member (default: line)
--   BENCH_ARM          off | copilot | lsp | repo | both (default: off)
--   BENCH_CASES        number of cases (default: 30)
--   BENCH_MODEL        FIM model (default: deepseek-ai/DeepSeek-V3)
--   BENCH_CONCURRENCY  parallel requests (default: 4)
--   BENCH_RESULTS      output directory (default: bench/results/multilang)

local script_path = debug.getinfo(1, 'S').source:sub(2)
local bench_dir = vim.fs.dirname(script_path)
local repo_dir = vim.fs.dirname(bench_dir)
package.path = bench_dir .. '/?.lua;' .. package.path

vim.opt.runtimepath:append(vim.fn.expand '~/.local/share/nvim/site')
vim.opt.runtimepath:prepend(repo_dir)
vim.opt.swapfile = false
vim.opt.virtualedit = 'onemore'

local lang = vim.env.BENCH_LANG or ''
local project = vim.fs.normalize(vim.fn.fnamemodify(vim.env.BENCH_PROJECT or '', ':p'))
local subdir = vim.env.BENCH_SUBDIR or ''
local experiment = vim.env.BENCH_EXPERIMENT or 'line'
local arm = vim.env.BENCH_ARM or 'off'
local n_cases = tonumber(vim.env.BENCH_CASES or '') or 30
local model = (vim.env.BENCH_MODEL and vim.env.BENCH_MODEL ~= '') and vim.env.BENCH_MODEL or 'deepseek-ai/DeepSeek-V3'
local concurrency = math.max(tonumber(vim.env.BENCH_CONCURRENCY or '') or 4, 1)
local results_dir = vim.env.BENCH_RESULTS or (bench_dir .. '/results/multilang')
local max_tokens = experiment == 'member' and 24 or (experiment == 'args' and 48 or 96)
local tpm_limit = tonumber(vim.env.BENCH_TPM or '') or 200000
local mason = vim.fn.expand '~/.local/share/nvim/mason/bin/'

local LANG_SPECS = {
    python = {
        ft = 'python',
        comment = '# %s',
        exts = { py = true },
        lsp_name = 'pyright',
        lsp_cmd = { mason .. 'pyright-langserver', '--stdio' },
        skip_pat = '^%s*#',
    },
    cpp = {
        ft = 'cpp',
        comment = '// %s',
        exts = { cpp = true, cc = true, hpp = true, h = true },
        lsp_name = 'clangd',
        lsp_cmd = { mason .. 'clangd', '--background-index=false' },
        skip_pat = '^%s*//',
    },
    c = {
        ft = 'c',
        comment = '// %s',
        exts = { c = true, h = true },
        lsp_name = 'clangd',
        lsp_cmd = { mason .. 'clangd', '--background-index=false' },
        skip_pat = '^%s*//',
    },
    typescript = {
        ft = 'typescript',
        comment = '// %s',
        exts = { ts = true, tsx = true },
        lsp_name = 'vtsls',
        lsp_cmd = { mason .. 'vtsls', '--stdio' },
        skip_pat = '^%s*//',
    },
    lua = {
        ft = 'lua',
        comment = '-- %s',
        exts = { lua = true },
        lsp_name = 'lua_ls',
        lsp_cmd = { mason .. 'lua-language-server' },
        skip_pat = '^%s*%-%-',
    },
    rust = {
        ft = 'rust',
        comment = '// %s',
        exts = { rs = true },
        lsp_name = 'rust_analyzer',
        lsp_cmd = { 'rust-analyzer' },
        skip_pat = '^%s*//',
    },
    go = {
        ft = 'go',
        comment = '// %s',
        exts = { go = true },
        lsp_name = 'gopls',
        lsp_cmd = { 'gopls' },
        skip_pat = '^%s*//',
    },
    java = {
        ft = 'java',
        comment = '// %s',
        exts = { java = true },
        lsp_name = 'jdtls',
        lsp_cmd = { mason .. 'jdtls' },
        skip_pat = '^%s*//',
    },
    kotlin = {
        ft = 'kotlin',
        comment = '// %s',
        exts = { kt = true, kts = true },
        lsp_name = 'kotlin_ls',
        lsp_cmd = { mason .. 'kotlin-language-server' },
        skip_pat = '^%s*//',
    },
    bash = {
        ft = 'bash',
        comment = '# %s',
        exts = { sh = true, bash = true },
        lsp_name = 'bashls',
        lsp_cmd = { mason .. 'bash-language-server', 'start' },
        skip_pat = '^%s*#',
    },
}

local spec = LANG_SPECS[lang]
assert(spec, 'unsupported BENCH_LANG: ' .. lang)
assert(vim.fn.isdirectory(project) == 1, 'BENCH_PROJECT does not exist: ' .. project)
assert(
    experiment == 'line' or experiment == 'args' or experiment == 'member',
    'BENCH_EXPERIMENT must be line|args|member'
)
assert(
    arm == 'off' or arm == 'copilot' or arm == 'lsp' or arm == 'repo' or arm == 'both',
    'BENCH_ARM must be off|copilot|lsp|repo|both'
)

local use_copilot = arm == 'copilot'
local use_lsp = arm == 'lsp' or arm == 'both'
local use_repo = arm == 'repo' or arm == 'both'

local bilayer = require 'bilayer'
local config = require 'bilayer.config'
config.n_completions = 1
config.provider = 'openai_fim_compatible'
config.after_cursor_filter_length = 0
config.context_providers.lsp.enable = use_lsp
config.context_providers.lsp.skip_cursor_line_diagnostics = true
config.context_providers.lsp.dedupe_visible = true
config.context_providers.lsp.member_completion = true
config.context_providers.lsp.recent_edits = false
config.context_providers.lsp.format = 'comment'
config.context_providers.lsp.max_chars = use_repo and 360 or 1000
config.context_providers.lsp.definition_body_lines = use_repo and 4 or 10
config.context_providers.lsp.max_diagnostics = 0
config.context_providers.lsp.timeout_ms = 400
config.context_providers.repo.enable = use_repo
config.context_providers.repo.max_chars = 2200
config.context_providers.repo.max_files = 800
config.context_providers.repo.max_chunks = 4
config.context_providers.repo.chunk_lines = 48
config.context_providers.repo.chunk_stride = 24
config.context_providers.repo.max_definitions = 3
config.context_providers.repo.min_score = 0.06
config.context_providers.repo.format = 'comment'
bilayer.config = config

local provider = require 'provider'
local scoring = require 'scoring'
local utils = require 'bilayer.utils'
local openai_base = require 'bilayer.backends.openai_base'

local options = config.provider_options.openai_fim_compatible
options.model = model
options.name = (vim.env.BENCH_PROVIDER_NAME and vim.env.BENCH_PROVIDER_NAME ~= '') and vim.env.BENCH_PROVIDER_NAME
    or 'SiliconFlow'
options.end_point = (vim.env.BENCH_END_POINT and vim.env.BENCH_END_POINT ~= '') and vim.env.BENCH_END_POINT
    or 'https://api.siliconflow.cn/v1/completions'
options.api_key = (vim.env.BENCH_API_KEY_ENV and vim.env.BENCH_API_KEY_ENV ~= '') and vim.env.BENCH_API_KEY_ENV
    or provider.get_api_key
options.stream = false

local SKIP_DIRS = {
    ['.git'] = true,
    ['node_modules'] = true,
    ['dist'] = true,
    ['build'] = true,
    ['target'] = true,
    ['.venv'] = true,
    ['venv'] = true,
    ['__pycache__'] = true,
    ['.pio'] = true,
}

local function list_source_files(root)
    local out = {}
    local function walk(dir)
        local h = vim.uv.fs_scandir(dir)
        if not h then
            return
        end
        local subs = {}
        while true do
            local name, kind = vim.uv.fs_scandir_next(h)
            if not name then
                break
            end
            local full = dir .. '/' .. name
            if kind == 'directory' and not SKIP_DIRS[name] then
                subs[#subs + 1] = full
            elseif kind == 'file' then
                local ext = (name:match '%.([^%.]+)$' or ''):lower()
                if spec.exts[ext] and not name:match '%.d%.ts$' then
                    out[#out + 1] = full
                end
            end
        end
        table.sort(subs)
        for _, s in ipairs(subs) do
            walk(s)
        end
    end
    walk(root)
    table.sort(out)
    return out
end

local NOT_CALLS = {
    ['if'] = true,
    ['elif'] = true,
    ['for'] = true,
    ['while'] = true,
    ['switch'] = true,
    ['catch'] = true,
    ['return'] = true,
    ['function'] = true,
    ['def'] = true,
    ['class'] = true,
    ['sizeof'] = true,
    ['typeof'] = true,
    ['match'] = true,
}

--- Build deterministic real cases from source files.
local function build_cases(files)
    local candidates = {}
    for _, file in ipairs(files) do
        local ok, lines = pcall(vim.fn.readfile, file)
        if ok and type(lines) == 'table' and #lines >= 15 and #lines <= 900 then
            local line_counts = {}
            for _, l in ipairs(lines) do
                local t = vim.trim(l)
                line_counts[t] = (line_counts[t] or 0) + 1
            end
            for idx = 6, #lines - 3 do
                local line = lines[idx]
                local trimmed = vim.trim(line)
                if
                    #trimmed >= 16
                    and #trimmed <= 110
                    and not trimmed:match(spec.skip_pat)
                    and not trimmed:match '^[{}%)%]%;,]+$'
                    and not trimmed:match '^end$'
                    and line_counts[trimmed] == 1
                then
                    if experiment == 'line' then
                        if trimmed:find '[%a_][%w_][%w_]+' then
                            local key = vim.fn.sha256(file .. ':' .. idx .. ':' .. trimmed)
                            candidates[#candidates + 1] = {
                                key = key,
                                case_id = ('%s-line-%03d'):format(lang, #candidates + 1),
                                file = file,
                                row = idx - 1,
                                col = 0,
                                expected = line,
                            }
                        end
                    elseif experiment == 'member' then
                        -- Extract a real member/field/method access after `.`, `->`, `::`, or `:`.
                        -- Skip imports, module declarations, and function headers.
                        if
                            not trimmed:match '^import%s+'
                            and not trimmed:match '^from%s+'
                            and not trimmed:match '^use%s+'
                            and not trimmed:match '^pub%s+use%s+'
                            and not trimmed:match '^#%s*include'
                            and not trimmed:match '^package%s+'
                            and not trimmed:match '^function%s+'
                            and not trimmed:match '^local%s+function%s+'
                            and not trimmed:match '^def%s+'
                        then
                            local best_col, best_end, best_mem
                            for _, pat in ipairs {
                                '([%a_][%w_]*)%->()([%a_][%w_]*)()',
                                '([%a_][%w_]*)::()([%a_][%w_]*)()',
                                '([%a_][%w_]*)%.()([%a_][%w_]*)()',
                                '([%a_][%w_]*):()([%a_][%w_]*)()',
                            } do
                                local init = 1
                                while true do
                                    local _, _, recv, mstart, mem, mend = line:find(pat, init)
                                    if not recv then
                                        break
                                    end
                                    init = mend
                                    -- Skip strings/URLs and trivial short names.
                                    local before_op = line:sub(1, mstart - 1)
                                    local _, quotes = before_op:gsub('["\']', '')
                                    if
                                        quotes % 2 == 0
                                        and #mem >= 4
                                        and not NOT_CALLS[mem]
                                        and not NOT_CALLS[recv]
                                        and mem:sub(1, 2) ~= '__'
                                    then
                                        best_col = mstart - 1
                                        best_end = mend - 1
                                        best_mem = mem
                                        break
                                    end
                                end
                                if best_mem then
                                    break
                                end
                            end
                            if best_mem then
                                local key = vim.fn.sha256(file .. ':' .. idx .. ':' .. best_col .. ':' .. best_mem)
                                candidates[#candidates + 1] = {
                                    key = key,
                                    case_id = ('%s-member-%03d'):format(lang, #candidates + 1),
                                    file = file,
                                    row = idx - 1,
                                    col = best_col,
                                    end_col = best_end,
                                    expected = best_mem,
                                }
                            end
                        end
                    else
                        -- Extract a real non-trivial function call argument list.
                        local init = 1
                        while true do
                            local _, _, name, open_col = line:find('([%a_][%w_]*)%s*()%(', init)
                            if not name then
                                break
                            end
                            init = open_col + 1
                            if not NOT_CALLS[name] and #name >= 3 then
                                -- Find matching closing paren on same line.
                                local depth, close_col = 0, nil
                                for c = open_col, #line do
                                    local ch = line:sub(c, c)
                                    if ch == '(' then
                                        depth = depth + 1
                                    elseif ch == ')' then
                                        depth = depth - 1
                                        if depth == 0 then
                                            close_col = c
                                            break
                                        end
                                    end
                                end
                                if close_col and close_col - open_col >= 5 and close_col - open_col <= 65 then
                                    local inner = line:sub(open_col + 1, close_col - 1)
                                    -- Skip definition headers (`def foo(...)`, `function foo(...)`, `fn foo(...)`).
                                    local before = line:sub(1, open_col - 1)
                                    if
                                        inner:find '[%a_][%w_]+'
                                        and not before:match '^%s*def%s+'
                                        and not before:match '^%s*async%s+def%s+'
                                        and not before:match '^%s*local%s+function%s+'
                                        and not before:match '^%s*function%s+'
                                        and not before:match '^%s*export%s+function%s+'
                                        and not before:match '^%s*pub%s+fn%s+'
                                        and not before:match '^%s*fn%s+'
                                        and not inner:find(':', 1, true)
                                    then
                                        local key = vim.fn.sha256(file .. ':' .. idx .. ':' .. open_col .. ':' .. inner)
                                        candidates[#candidates + 1] = {
                                            key = key,
                                            case_id = ('%s-args-%03d'):format(lang, #candidates + 1),
                                            file = file,
                                            row = idx - 1,
                                            col = open_col,
                                            close_col = close_col,
                                            expected = inner,
                                        }
                                        break
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    table.sort(candidates, function(a, b)
        return a.key < b.key
    end)

    -- Spread cases evenly across files so one large file does not dominate.
    local selected = {}
    local per_file = {}
    local max_per_file = math.max(3, math.ceil(n_cases / math.max(#files, 1)) + 1)
    for _, c in ipairs(candidates) do
        if #selected >= n_cases then
            break
        end
        local cnt = per_file[c.file] or 0
        if cnt < max_per_file then
            per_file[c.file] = cnt + 1
            c.case_id = ('%s-%s-%03d'):format(lang, experiment, #selected + 1)
            selected[#selected + 1] = c
        end
    end
    return selected
end

local scan_root = subdir ~= '' and (project .. '/' .. subdir) or project
local files = list_source_files(scan_root)
local cases = build_cases(files)
assert(#cases > 0, 'no cases extracted for ' .. lang .. ' in ' .. scan_root)

local client_id
if use_lsp then
    local start_opts = {
        name = spec.lsp_name,
        cmd = spec.lsp_cmd,
        root_dir = project,
    }
    -- For C++ projects without compile_commands.json, add discovered include dirs via fallback flags.
    if lang == 'cpp' and not vim.uv.fs_stat(project .. '/compile_commands.json') then
        local inc_flags = { '-std=c++17', '-I' .. project }
        local seen_inc = {}
        for _, f in ipairs(list_source_files(project)) do
            if f:match '%.h$' or f:match '%.hpp$' then
                local d = vim.fs.dirname(f)
                if not seen_inc[d] then
                    seen_inc[d] = true
                    inc_flags[#inc_flags + 1] = '-I' .. d
                end
            end
        end
        start_opts.init_options = { fallbackFlags = inc_flags }
    end
    client_id = vim.lsp.start(start_opts)
    assert(client_id, 'failed to start LSP ' .. spec.lsp_name)
    local client = vim.lsp.get_client_by_id(client_id)
    assert(
        vim.wait(20000, function()
            return client ~= nil and client.initialized == true
        end, 50),
        spec.lsp_name .. ' did not initialize'
    )
end

local buffers = {}
local file_lines = {}
local function get_lines(path)
    if not file_lines[path] then
        file_lines[path] = vim.fn.readfile(path)
    end
    return file_lines[path]
end

local function buffer_for(file)
    local b = buffers[file]
    if b and vim.api.nvim_buf_is_valid(b) then
        return b
    end
    b = vim.fn.bufadd(file)
    vim.fn.bufload(b)
    vim.bo[b].filetype = spec.ft
    vim.bo[b].commentstring = spec.comment
    buffers[file] = b
    if client_id then
        vim.lsp.buf_attach_client(b, client_id)
    end
    return b
end

if use_lsp then
    -- Warm up the language server on the first buffer.
    local first_buf = buffer_for(cases[1].file)
    vim.api.nvim_set_current_buf(first_buf)
    vim.wait(lang == 'lua' and 3000 or 1500)
end

local function cut_lines(case)
    local lines = get_lines(case.file)
    local out = {}
    if experiment == 'line' then
        for i, l in ipairs(lines) do
            if i ~= case.row + 1 then
                out[#out + 1] = l
            end
        end
    elseif experiment == 'member' then
        for i, l in ipairs(lines) do
            if i == case.row + 1 then
                out[#out + 1] = l:sub(1, case.col) .. l:sub(case.end_col + 1)
            else
                out[#out + 1] = l
            end
        end
    else
        for i, l in ipairs(lines) do
            if i == case.row + 1 then
                out[#out + 1] = l:sub(1, case.col) .. l:sub(case.close_col + 1)
            else
                out[#out + 1] = l
            end
        end
    end
    return out
end

-- Faithful GitHub Copilot Promptlib baseline:
-- 60-line sliding windows (stride 20) over sibling workspace files, plain unweighted
-- Jaccard similarity against the 60 lines before the cursor, formatted as commented
-- `Compare this snippet from <rel_path>:` within the same 2200-char context budget.
local copilot_windows
local function copilot_tokens(text)
    local set = {}
    local n = 0
    for tok in text:gmatch '[%a_][%w_]*' do
        if not set[tok] then
            set[tok] = true
            n = n + 1
        end
    end
    return set, n
end

local function build_copilot_index()
    if copilot_windows then
        return copilot_windows
    end
    copilot_windows = {}
    local prefix = project == '/' and '/' or (project .. '/')
    local all_files = list_source_files(project)
    local max_files = math.min(#all_files, 800)
    for fi = 1, max_files do
        local f = all_files[fi]
        local ok, flines = pcall(vim.fn.readfile, f)
        if ok and type(flines) == 'table' and #flines > 0 and #flines <= 2000 then
            local rel = f:sub(1, #prefix) == prefix and f:sub(#prefix + 1) or vim.fs.basename(f)
            local s = 1
            while s <= #flines do
                local e = math.min(#flines, s + 59)
                local slice = {}
                for r = s, e do
                    slice[#slice + 1] = flines[r]
                end
                local text = table.concat(slice, '\n')
                local toks, cnt = copilot_tokens(text)
                if cnt > 0 then
                    copilot_windows[#copilot_windows + 1] = {
                        file = f,
                        rel_path = rel,
                        start_row = s,
                        end_row = e,
                        text = text,
                        tokens = toks,
                        count = cnt,
                    }
                end
                if e >= #flines then
                    break
                end
                s = s + 20
            end
        end
    end
    return copilot_windows
end

local function collect_copilot_context(bufnr, file, row)
    local windows = build_copilot_index()
    local lines = vim.api.nvim_buf_get_lines(bufnr, math.max(0, row - 60), row + 1, false)
    local q_toks, q_cnt = copilot_tokens(table.concat(lines, '\n'))
    if q_cnt == 0 then
        return nil
    end

    local scored = {}
    for _, w in ipairs(windows) do
        if w.file ~= file then
            local inter = 0
            for tok in pairs(q_toks) do
                if w.tokens[tok] then
                    inter = inter + 1
                end
            end
            if inter > 0 then
                local score = inter / (q_cnt + w.count - inter)
                if score >= 0.05 then
                    scored[#scored + 1] = { score = score, win = w }
                end
            end
        end
    end
    table.sort(scored, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        return a.win.rel_path < b.win.rel_path
    end)

    local leader = (spec.comment:match '^(.-)%%s' or '// '):gsub('%s+$', '')
    local remaining = 2200
    local picked = {}
    local seen_files = {}
    for _, item in ipairs(scored) do
        local w = item.win
        if not seen_files[w.rel_path] then
            local body_lines = { leader .. ' Compare this snippet from ' .. w.rel_path .. ':' }
            for l in (w.text .. '\n'):gmatch '([^\n]*)\n' do
                body_lines[#body_lines + 1] = l == '' and leader or (leader .. ' ' .. l)
            end
            local snippet = table.concat(body_lines, '\n')
            if #snippet > remaining and remaining > 300 then
                snippet = snippet:sub(1, remaining)
                local last_nl = snippet:match '.*()\n'
                if last_nl then
                    snippet = snippet:sub(1, last_nl - 1)
                end
            end
            if #snippet <= remaining and #snippet > 40 then
                seen_files[w.rel_path] = true
                picked[#picked + 1] = { score = item.score, text = snippet }
                remaining = remaining - #snippet - 2
                if #picked >= 4 or remaining < 200 then
                    break
                end
            end
        end
    end
    if #picked == 0 then
        return nil
    end
    table.sort(picked, function(a, b)
        return a.score < b.score
    end)
    local out = {}
    for _, p in ipairs(picked) do
        out[#out + 1] = p.text
    end
    return table.concat(out, '\n\n')
end

if use_copilot then
    build_copilot_index()
end
if use_repo then
    local first_buf = buffer_for(cases[1].file)
    require('bilayer.context.repo').warm(first_buf)
end

local results = {}
local pending = 0
local window_start = vim.uv.hrtime()
local window_tokens = 0
local RETRY_DELAYS = { 2000, 10000, 20000 }

local function reserve_tokens(tokens)
    local now = vim.uv.hrtime()
    if now - window_start >= 60e9 then
        window_start = now
        window_tokens = 0
    end
    while window_tokens + tokens > tpm_limit do
        local wait_ms = (window_start + 60e9 - vim.uv.hrtime()) / 1e6
        vim.wait(math.max(math.min(wait_ms, 1000), 50))
        now = vim.uv.hrtime()
        if now - window_start >= 60e9 then
            window_start = now
            window_tokens = 0
        end
    end
    window_tokens = window_tokens + tokens
end

local run_started = vim.uv.hrtime()
io.stderr:write(
    ('[multilang] lang=%s exp=%s arm=%s cases=%d model=%s project=%s\n'):format(
        lang,
        experiment,
        arm,
        #cases,
        model,
        project
    )
)
io.stderr:flush()

for index, case in ipairs(cases) do
    local bufnr = buffer_for(case.file)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, cut_lines(case))
    vim.api.nvim_win_set_cursor(0, { case.row + 1, case.col })
    if use_lsp then
        vim.wait(40)
    end

    local col_t0 = vim.uv.hrtime()
    local ctx = utils.get_context(utils.make_cmp_context())
    if use_copilot then
        ctx.opts.repo_context = collect_copilot_context(bufnr, case.file, case.row)
    end
    local col_ms = (vim.uv.hrtime() - col_t0) / 1e6
    ctx.opts.fim_header = arm ~= 'off' and 'path' or 'default'
    ctx.request = {
        stream = false,
        body = { model = model, max_tokens = max_tokens, temperature = 0, stream = false },
    }
    local assembled = openai_base.build_fim_request(vim.deepcopy(options), ctx)
    local lsp_chars = ctx.opts.lsp_context and #ctx.opts.lsp_context or 0
    local repo_chars = ctx.opts.repo_context and #ctx.opts.repo_context or 0
    local ctx_chars = lsp_chars + repo_chars
    local est_tokens = math.ceil((#(assembled.body.prompt or '') + #(assembled.body.suffix or '')) / 3.5) + max_tokens

    pending = pending + 1
    local attempts = 0
    local total_ms = 0
    local function send()
        attempts = attempts + 1
        provider.complete_request(assembled, 90, 'text', function(text, err, ms)
            total_ms = total_ms + ms
            if err and attempts <= #RETRY_DELAYS then
                local delay = err:match '^http 429' and math.max(RETRY_DELAYS[attempts], attempts * 15000)
                    or RETRY_DELAYS[attempts]
                vim.defer_fn(send, delay)
                return
            end
            local match, got = false, nil
            if text then
                local cleaned = text:gsub('\r', '')
                if experiment == 'line' then
                    got = vim.trim(scoring.first_line(cleaned) or '')
                    match = got == vim.trim(case.expected)
                elseif experiment == 'member' then
                    got = cleaned:match '^%s*([%a_][%w_]*)' or ''
                    match = got == case.expected
                else
                    local out = scoring.args(cleaned, case.expected)
                    match, got = out.match, out.got
                end
            end
            results[index] = {
                case_id = case.case_id,
                file = case.file,
                row = case.row,
                expected = case.expected,
                got = got,
                match = match,
                error = err,
                ms = total_ms,
                col_ms = col_ms,
                lsp_chars = lsp_chars,
                repo_chars = repo_chars,
                context_chars = ctx_chars,
            }
            pending = pending - 1
        end)
    end
    reserve_tokens(est_tokens)
    send()

    while pending >= concurrency do
        vim.wait(50, function()
            return pending < concurrency
        end, 10)
    end
end

while pending > 0 do
    vim.wait(50, function()
        return pending == 0
    end, 10)
end

if client_id then
    local client = vim.lsp.get_client_by_id(client_id)
    if client then
        pcall(client.stop, client, true)
    end
end

local matched, errs = 0, 0
local ms_list, col_list, ctx_sum, lsp_sum, repo_sum = {}, {}, 0, 0, 0
for _, r in ipairs(results) do
    if r.match then
        matched = matched + 1
    end
    if r.error then
        errs = errs + 1
    end
    ms_list[#ms_list + 1] = r.ms
    col_list[#col_list + 1] = r.col_ms
    ctx_sum = ctx_sum + r.context_chars
    lsp_sum = lsp_sum + r.lsp_chars
    repo_sum = repo_sum + r.repo_chars
end
table.sort(ms_list)
table.sort(col_list)
local p50 = ms_list[math.ceil(#ms_list * 0.5)] or 0
local p90 = ms_list[math.ceil(#ms_list * 0.9)] or 0
local col_p50 = col_list[math.ceil(#col_list * 0.5)] or 0
local wall_s = (vim.uv.hrtime() - run_started) / 1e9

vim.fn.mkdir(results_dir, 'p')
local out_path = ('%s/%s_%s_%s_n%d.json'):format(results_dir, lang, experiment, arm, #results)
vim.fn.writefile({
    vim.json.encode {
        lang = lang,
        experiment = experiment,
        arm = arm,
        model = model,
        project = project,
        n_cases = #results,
        matched = matched,
        rate = matched / math.max(#results, 1),
        p50_ms = p50,
        p90_ms = p90,
        col_p50_ms = col_p50,
        mean_ctx_chars = ctx_sum / math.max(#results, 1),
        mean_lsp_chars = lsp_sum / math.max(#results, 1),
        mean_repo_chars = repo_sum / math.max(#results, 1),
        errors = errs,
        wall_s = wall_s,
        cases = results,
    },
}, out_path)

print(
    ('%-10s %-6s %-7s | %3d/%-3d (%5.1f%%) | p50=%4.0fms p90=%4.0fms | col_p50=%5.1fms | lsp=%4.0fch repo=%4.0fch | err=%d'):format(
        lang,
        experiment,
        arm,
        matched,
        #results,
        matched / math.max(#results, 1) * 100,
        p50,
        p90,
        col_p50,
        lsp_sum / math.max(#results, 1),
        repo_sum / math.max(#results, 1),
        errs
    )
)
os.exit(errs > 0 and 1 or 0)
