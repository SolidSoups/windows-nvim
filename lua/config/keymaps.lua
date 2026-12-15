vim.g.mapleader = " "

vim.keymap.set("n", "-", "<CMD>Oil<CR>", { desc = "Open parent directory" })

-- move lines up and down more easily
vim.keymap.set("v", "J", ":m '>+1<CR>gv=gv", { desc = "Move selected lines down" })
vim.keymap.set("v", "K", ":m '<-2<CR>gv=gv", { desc = "Move selected lines up" })

-- Esc for ctrl+c
vim.keymap.set("i", "<C-c>", "<Esc>")

-- rebind quickfix (to free up q)
vim.keymap.set("n", "<leader>qn", ":cnext<CR>", { silent = true, desc = "Quick fix next item" })
vim.keymap.set("n", "<leader>qp", ":cprevious<CR>", { silent = true, desc = "Quick fix previous item" })
vim.keymap.set("n", "<leader>qd", ":cdo s/", { silent = false, desc = "Quick fix begin replace" })
vim.keymap.set("n", "<leader>qc", ":cclose<CR>", { silent = true, desc = "Quick fix close" })
vim.keymap.set("n", "<leader>qx", ":cdelete<CR>", { silent = true, desc = "Quick fix remove" })
vim.keymap.set("n", "<leader>qa", ":QFAdd<CR>", { silent = true, desc = "Quick fix add" })

-- window management. Under <leader>w, not <leader>s: leap's <leader>s would wait for a second key
vim.keymap.set("n", "<leader>wv", ":vsplit<CR><C-w>l", { silent = true, desc = "Split vertically" })
vim.keymap.set("n", "<leader>wh", ":split<CR><C-w>j", { silent = true, desc = "Split horizontally" })

-- add lsp keymaps on lsp attach
vim.api.nvim_create_autocmd("LspAttach", {
	callback = function(event)
		local function opts(desc)
			return { buffer = event.buf, desc = desc }
		end
		vim.keymap.set("n", "gd", vim.lsp.buf.definition, opts("Go to definition"))
		vim.keymap.set("n", "gr", vim.lsp.buf.references, opts("References"))
		vim.keymap.set("n", "K", vim.lsp.buf.hover, opts("Hover"))
		vim.keymap.set("n", "<leader>ca", vim.lsp.buf.code_action, opts("Code action"))
		vim.keymap.set("n", "<leader>rn", vim.lsp.buf.rename, opts("Rename symbol"))
		vim.keymap.set("n", "<leader>lr", ":LspRestart<CR>", { silent = true, desc = "Restart LSP" })
	end,
})

-- open config
vim.keymap.set("n", "<leader>nc", function()
    vim.cmd.edit(vim.fn.stdpath("config"))
end, { desc = "Open Neovim config directory" })

-- insert Unreal copyright notice at top of file
vim.keymap.set("n", "<leader>ic", function()
	local notice = "// Copyright (c) "
		.. os.date("%Y")
		.. " Bitfire Games. All rights reserved. Unauthorized copying, modification, distribution, or use of this file or any part thereof, without express written permission from Bitfire Games, is strictly prohibited. DarkSwarm is a trademark of Bitfire Games ApS."
	local first = vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] or ""
	if first:match("^// Copyright %(c%) %d+ Bitfire Games") then
		return
	end
	vim.api.nvim_buf_set_lines(0, 0, 0, false, { notice, "" })
end, { desc = "Insert copyright notice" })
