-- dark box behind notifications, keeping the dim Comment text fidget uses by default.
-- #222327 is sonokai's darkest background; set again on every colorscheme change, which clears highlights
local function set_background()
    local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
    vim.api.nvim_set_hl(0, "FidgetNormal", { fg = comment.fg, bg = "#222327" })
end

-- notifications and progress spinners in the bottom-right corner, for vim.notify, LSP and the debugger
return {
    "j-hui/fidget.nvim",
    version = "1.*",
    -- at startup, so vim.notify is fidget's before anything wraps it (dap.lua's filter does)
    lazy = false,
    init = function()
        set_background()
        vim.api.nvim_create_autocmd("ColorScheme", { callback = set_background })
    end,
    opts = {
        notification = {
            override_vim_notify = true,
            window = {
                normal_hl = "FidgetNormal",
                winblend = 0,
            },
        },
    },
}
