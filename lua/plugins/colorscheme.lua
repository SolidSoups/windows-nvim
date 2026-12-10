return {
	{
		"catppuccin/nvim",
		name = "catppuccin",
		lazy = false,
		priority = 1000,
		opts = {
			transparent_background = true,
		},
	},
	{
		"vague-theme/vague.nvim",
		lazy = false,
		priority = 1000,
	},
	{
		"sainnhe/sonokai",
		priority = 1000,
		init = function()
			vim.g.sonokai_enable_italic = 1
		end,
	},
	{
		"xiantang/darcula-dark.nvim",
		dependencies = { "nvim-treesitter/nvim-treesitter" },
	},
	{
		"EdenEast/nightfox.nvim",
		lazy = false,
		priority = 1000,
	},
	{
		"savq/melange-nvim",
	},
    {
        "tpope/vim-vividchalk"
    }
}
