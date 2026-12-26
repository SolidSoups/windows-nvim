-- width of each side, as a share of the whole window
local SIDE = 0.2

local function is_side(win)
    return vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "no-neck-pain"
end

-- moves windows as if the sides weren't there, or they get moved along with the files
local function move_window(key)
    local state = require("no-neck-pain.state")
    local ignored = vim.o.eventignore
    vim.o.eventignore = "all"
    local had_sides = false
    for _, side in ipairs({ "left", "right" }) do
        if state.enabled and state:is_side_valid(side) then
            had_sides = true
            vim.api.nvim_win_close(state:get_side_id(side), true)
            state:set_side_id(nil, side)
        end
    end
    pcall(vim.cmd, (vim.v.count > 0 and vim.v.count or "") .. "wincmd " .. key)
    if had_sides then
        require("no-neck-pain.ui").create_side_buffers()
        vim.cmd("horizontal wincmd =")
    end
    vim.o.eventignore = ignored
end

return {
    "shortcuts/no-neck-pain.nvim",
    version = "*",
    lazy = false,
    keys = {
        { "<leader>z", "<cmd>NoNeckPain<cr>", desc = "Center buffer" },
        -- the built-in one closes the sides too, which turns centering off
        {
            "<C-w>o",
            function()
                local current = vim.api.nvim_get_current_win()
                for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
                    local is_float = vim.api.nvim_win_get_config(win).relative ~= ""
                    if win ~= current and not is_float and not is_side(win) then
                        pcall(vim.api.nvim_win_close, win, false)
                    end
                end
            end,
            desc = "Close other windows, keep the sides",
        },
    },
    opts = {
        buffers = {
            wo = {
                -- keeps splits and <C-w>= from resizing the sides
                winfixwidth = true,
                -- no ~ on the empty lines
                fillchars = "eob: ",
            },
        },
    },
    config = function(_, opts)
        -- the plugin gives the sides what's left after a fixed width per file, so they vanish with splits or when
        -- zoomed in. A share of the window stays the same with both
        require("no-neck-pain.ui").get_side_width = function()
            return math.floor(vim.o.columns * SIDE)
        end
        -- it counts Oil as a side panel, not a file, and turns off when only panels are left. Closing a split so that
        -- just Oil remained did that
        local helpers = require("no-neck-pain.util.helpers")
        local match_integration = helpers.match_integration
        helpers.match_integration = function(filetype)
            if filetype ~= "oil" then
                return match_integration(filetype)
            end
        end
        require("no-neck-pain").setup(opts)

        for _, key in ipairs({ "H", "J", "K", "L", "r", "R", "x" }) do
            vim.keymap.set("n", "<C-w>" .. key, function() move_window(key) end, { desc = "Move window" })
        end

        -- scheduled, so persistence.nvim has restored the session first. The plugin's own enableOnVimEnter adds the
        -- sides halfway through the restore, which mixes up the split sizes
        vim.api.nvim_create_autocmd("VimEnter", {
            callback = function()
                vim.schedule(function() require("no-neck-pain").enable("startup") end)
            end,
        })

        -- zooming squeezes some splits more than others. Even them out once the plugin has resized the sides
        vim.api.nvim_create_autocmd("VimResized", {
            callback = function()
                vim.defer_fn(function() vim.cmd("horizontal wincmd =") end, 50)
            end,
        })

        -- without this, a session saved with splits open restores the sides as empty windows
        vim.api.nvim_create_autocmd("User", {
            pattern = "PersistenceSavePre",
            callback = function()
                for _, win in ipairs(vim.api.nvim_list_wins()) do
                    if vim.api.nvim_win_is_valid(win) and is_side(win) then
                        pcall(vim.api.nvim_win_close, win, true)
                    end
                end
            end,
        })
    end,
}
