return {
	{
		"lewis6991/gitsigns.nvim",
		event = { "BufReadPre", "BufNewFile" },
		opts = {
			on_attach = function(buf)
				local gs = require("gitsigns")
				local map = function(lhs, rhs, desc)
					vim.keymap.set("n", lhs, rhs, { buffer = buf, desc = desc })
				end
				map("]h", function() gs.nav_hunk("next") end, "Next hunk")
				map("[h", function() gs.nav_hunk("prev") end, "Previous hunk")
				map("<leader>hp", gs.preview_hunk_inline, "Preview hunk")
				map("<leader>hr", gs.reset_hunk, "Reset hunk")
				map("<leader>hd", gs.diffthis, "Diff file against index")
				map("<leader>hb", function() gs.blame_line({ full = true }) end, "Blame line (full)")
				map("<leader>hB", gs.blame, "Blame file")
				map("<leader>ht", gs.toggle_current_line_blame, "Toggle inline blame")
			end,
		},
	},
	{
		"sindrets/diffview.nvim",
		cmd = { "DiffviewOpen", "DiffviewFileHistory" },
		keys = {
			{ "<leader>gd", "<cmd>DiffviewOpen<cr>", desc = "Diff working tree" },
			{ "<leader>gh", "<cmd>DiffviewFileHistory %<cr>", desc = "File history" },
			{ "<leader>gq", "<cmd>DiffviewClose<cr>", desc = "Close diffview" },
			{
				"<leader>gr",
				function()
					local target = vim.fn.input("Merge into: ", "development")
					if target == "" then
						return
					end
					local base = vim.trim(vim.fn.system("git merge-base origin/" .. target .. " HEAD"))
					if vim.v.shell_error ~= 0 then
						vim.notify("No merge-base with origin/" .. target .. ": " .. base, vim.log.levels.ERROR)
						return
					end
					vim.cmd("DiffviewOpen " .. base)
				end,
				desc = "Review branch against target",
			},
		},
	},
}
