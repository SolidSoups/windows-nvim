return {
	"folke/persistence.nvim",
	event = "BufReadPre",
	opts = {},
	-- restore this folder's session when Neovim starts with no file arguments
	init = function()
		vim.api.nvim_create_autocmd("VimEnter", {
			nested = true,
			callback = function()
				if vim.fn.argc() == 0 then
					require("persistence").load()
				end
			end,
		})
	end,
	keys = {
		{ "<leader>rs", function() require("persistence").load() end, desc = "Restore session for this folder" },
		{ "<leader>rl", function() require("persistence").load({ last = true }) end, desc = "Restore last session" },
		{ "<leader>rx", function() require("persistence").stop() end, desc = "Don't save this session" },
	},
}
