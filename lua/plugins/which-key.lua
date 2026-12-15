-- after a short pause on a prefix key (<leader>, g, z, ", ...), a popup lists what can come next, using each
-- mapping's desc. <leader>? lists the current buffer's own mappings
return {
	"folke/which-key.nvim",
	event = "VeryLazy",
	opts = {
		-- names for the <leader> prefixes, shown in place of "+N keymaps"
		spec = {
			{ "<leader>c", group = "Code" },
			{ "<leader>d", group = "Debug" },
			{ "<leader>f", group = "Find" },
			{ "<leader>g", group = "Git (diffview)" },
			{ "<leader>h", group = "Hunk / blame" },
			{ "<leader>i", group = "Insert" },
			{ "<leader>l", group = "LSP / format" },
			{ "<leader>n", group = "Neovim" },
			{ "<leader>q", group = "Quickfix" },
			{ "<leader>r", group = "Rename / session" },
			{ "<leader>w", group = "Window" },
		},
	},
	keys = {
		{
			"<leader>?",
			function()
				require("which-key").show({ global = false })
			end,
			desc = "Buffer keymaps",
		},
	},
}
