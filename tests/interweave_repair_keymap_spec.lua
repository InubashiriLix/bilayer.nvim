-- The key that repairs the diagnostic on the cursor line.
local helpers = require 'tests.helpers'

local safe_key = '<A-r>'
local leader_key = '<leader>rr'

---@param key string
local function clear_keymaps(key)
    for _, mode in ipairs { 'n', 'i' } do
        pcall(vim.keymap.del, mode, key)
    end
end

---@param key string
---@return string normal
---@return string insert
local function bind(key)
    clear_keymaps(key)
    helpers.setup_root_config {
        interweave = {
            repair = {
                keymap = key,
            },
        },
    }

    -- This is the call bilayer.setup() makes.
    local interweave = helpers.reload 'bilayer.interweave'
    interweave.setup()

    local normal = vim.fn.maparg(key, 'n')
    local insert = vim.fn.maparg(key, 'i')

    clear_keymaps(key)

    return normal, insert
end

return {
    {
        name = 'a key that starts with a control or alt key is bound in normal and insert mode',
        run = function()
            local normal, insert = bind(safe_key)

            helpers.expect_truthy(normal ~= '', 'the repair key should be bound in normal mode')
            helpers.expect_truthy(insert ~= '', 'the repair key should be bound in insert mode')
        end,
    },
    {
        name = 'a key that starts with a typed character stays out of insert mode',
        run = function()
            local normal, insert = bind(leader_key)

            helpers.expect_truthy(normal ~= '', 'the repair key should be bound in normal mode')
            helpers.expect_equal(insert, '', 'typing that character should not wait for the rest of the mapping')
        end,
    },
    {
        name = 'no repair key is bound when the keymap is off',
        run = function()
            clear_keymaps(leader_key)
            helpers.setup_root_config {
                interweave = {
                    repair = {
                        keymap = false,
                    },
                },
            }

            local interweave = helpers.reload 'bilayer.interweave'
            interweave.setup()

            local normal = vim.fn.maparg(leader_key, 'n')
            local insert = vim.fn.maparg(leader_key, 'i')

            clear_keymaps(leader_key)

            helpers.expect_equal(normal, '')
            helpers.expect_equal(insert, '')
        end,
    },
}
