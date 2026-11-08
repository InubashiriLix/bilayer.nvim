-- The key that repairs the diagnostic on the cursor line.
local helpers = require 'tests.helpers'

local key = '<leader>rr'

local function clear_keymaps()
    for _, mode in ipairs { 'n', 'i' } do
        pcall(vim.keymap.del, mode, key)
    end
end

return {
    {
        name = 'the repair key is bound in normal and insert mode',
        run = function()
            clear_keymaps()
            helpers.setup_root_config {
                duet = {
                    repair = {
                        keymap = key,
                    },
                },
            }

            -- This is the call bilayer.setup() makes.
            local duet = helpers.reload 'bilayer.duet'
            duet.setup()

            local normal = vim.fn.maparg(key, 'n')
            local insert = vim.fn.maparg(key, 'i')

            clear_keymaps()

            helpers.expect_truthy(normal ~= '', 'the repair key should be bound in normal mode')
            helpers.expect_truthy(insert ~= '', 'the repair key should be bound in insert mode')
        end,
    },
    {
        name = 'no repair key is bound when the keymap is off',
        run = function()
            clear_keymaps()
            helpers.setup_root_config {
                duet = {
                    repair = {
                        keymap = false,
                    },
                },
            }

            local duet = helpers.reload 'bilayer.duet'
            duet.setup()

            local normal = vim.fn.maparg(key, 'n')
            local insert = vim.fn.maparg(key, 'i')

            clear_keymaps()

            helpers.expect_equal(normal, '')
            helpers.expect_equal(insert, '')
        end,
    },
}
