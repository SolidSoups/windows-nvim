return {
    "shortcuts/no-neck-pain.nvim",
    version = "*",
    lazy = false,
    keys = {
        { "<leader>z", "<cmd>NoNeckPain<cr>", desc = "Center buffer" },
    },
    opts = {
        width = 130,
        autocmds = { enableOnVimEnter = true },
    },
}
