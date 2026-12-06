local root = vim.fn.getcwd()
package.path = root .. '/bench/?.lua;' .. package.path

local bank_c4 = require 'bank_c4'
local bank_build = require 'bank_build'
local bank_check = require 'bank_check'

local function with_fixture(fn)
    local root = vim.fn.tempname() .. '/c4_fixture'
    local manifest = bank_c4.materialize(root)
    local ok, err = xpcall(fn, debug.traceback, root, manifest)
    vim.fn.delete(vim.fs.dirname(root), 'rf')
    if not ok then
        error(err, 0)
    end
end

return {
    {
        name = 'c4 candidates name a missing-field diagnostic without inventing one',
        run = function()
            with_fixture(function(root)
                local candidates = bank_c4.candidates()
                assert(#candidates == 12, 'expected twelve c4 candidates')
                for _, candidate in ipairs(candidates) do
                    local lines = bank_c4.split_lines(bank_c4.read_bytes(root .. '/' .. candidate.path))
                    local cut = vim.deepcopy(lines)
                    table.remove(cut, candidate.row + 1)
                    assert(
                        bank_build.word_count(table.concat(cut, '\n'), candidate.token) == 0,
                        'token already in the cut buffer: ' .. candidate.path
                    )
                    assert(candidate.expected:find(candidate.token, 1, true), 'expected line has no token')
                    assert(candidate.reference_suffix == candidate.expected .. '\n')
                    assert(candidate.dependency.kind == 'diagnostic')
                    assert(candidate.dependency.span == nil, 'candidate carries an unobserved span')
                    assert(candidate.diagnostic == nil, 'candidate carries an unobserved diagnostic')
                    assert(candidate.error_line < candidate.row, 'the error is not on an earlier line')
                    local error_line = lines[candidate.error_line + 1]
                    assert(not error_line:find(candidate.token, 1, true), 'the error line already carries the token')
                end
            end)
        end,
    },
    {
        name = 'c4 probe is the first line the collector shows',
        run = function()
            local long = 'missing field `title` in initializer of `TitleCard`'
            assert(bank_c4.probe_line { message = long .. '\nmissing `title`' } == long)
            assert(bank_c4.probe_line { message = '  ' .. long .. '  ' } == long)
            assert(#bank_c4.probe_line { message = ('x'):rep(200) } == 160)
            assert(bank_c4.probe_line { message = '' } == '')
        end,
    },
    {
        name = 'c4 offline check rejects a probe taken from the collapsed diagnostic',
        run = function()
            with_fixture(function(root, manifest)
                local candidate = bank_c4.candidates()[1]
                local probe = 'missing structure fields:'
                local case = {
                    schema = 'bilayer.case/2',
                    id = 'C4-001',
                    group = 'C4',
                    split = 'dev',
                    experiment = 'line',
                    project = 'c4_fixture',
                    source_project = 'fixture',
                    path = candidate.path,
                    row = candidate.row,
                    col = 0,
                    nrows = 1,
                    pristine_sha256 = manifest[candidate.path],
                    expected = candidate.expected,
                    reference_suffix = candidate.reference_suffix,
                    dependency = vim.deepcopy(candidate.dependency),
                    ablation = vim.deepcopy(candidate.ablation),
                    diagnostic = {
                        code = 'E0063',
                        message = 'missing structure fields:\n- ' .. candidate.token .. '\n',
                        severity = 1,
                        source = 'rust-analyzer',
                        method = 'textDocument/publishDiagnostics',
                        kind = 'publishDiagnostics',
                        range = {
                            start = { line = candidate.error_line, character = 4 },
                            ['end'] = { line = candidate.error_line, character = 13 },
                        },
                        character_encoding = 'utf-16',
                    },
                }
                case.dependency.code = 'E0063'
                case.dependency.probe = probe
                case.case_hash = vim.fn.sha256(bank_build.canonical(case))
                local ok, err = pcall(bank_check.check_case, root, case, { fixture_root = root })
                assert(not ok, 'a c4 case built from the collapsed diagnostic passed the check')
                assert(tostring(err):find('missing field name', 1, true), tostring(err))
            end)
        end,
    },
    {
        name = 'c4 offline check refuses a case without observed diagnostic evidence',
        run = function()
            with_fixture(function(root, manifest)
                local candidate = bank_c4.candidates()[1]
                local case = {
                    schema = 'bilayer.case/2',
                    id = 'C4-001',
                    group = 'C4',
                    split = 'dev',
                    experiment = 'line',
                    project = 'c4_fixture',
                    source_project = 'fixture',
                    path = candidate.path,
                    row = candidate.row,
                    col = 0,
                    nrows = 1,
                    pristine_sha256 = manifest[candidate.path],
                    expected = candidate.expected,
                    reference_suffix = candidate.reference_suffix,
                    dependency = candidate.dependency,
                    ablation = candidate.ablation,
                }
                case.case_hash = vim.fn.sha256(bank_build.canonical(case))
                local ok = pcall(bank_check.check_case, root, case, { fixture_root = root })
                assert(not ok, 'a c4 case without observed evidence passed the check')
            end)
        end,
    },
}
