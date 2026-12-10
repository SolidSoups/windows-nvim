-- lists whose wrapped lines are aligned, not indented
local continuation_lists = {
	parameter_list = true,
	argument_list = true,
	template_parameter_list = true,
	template_argument_list = true,
	initializer_list = true,
}

-- stop looking at a block, so lambda bodies inside an argument list keep their guides
local blocks = {
	compound_statement = true,
	field_declaration_list = true,
}

-- indent of the line a wrapped list started on, or nil if this line isn't inside one
local function continuation_indent(bufnr, row)
	local line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
	local col = line and line:find("%S")
	if not col then
		return nil
	end
	local ok, node = pcall(vim.treesitter.get_node, { bufnr = bufnr, pos = { row, col - 1 } })
	if not ok then
		return nil
	end
	while node do
		local kind = node:type()
		if blocks[kind] then
			return nil
		end
		if continuation_lists[kind] then
			local start_row = node:start()
			if start_row < row then
				return vim.api.nvim_buf_call(bufnr, function()
					return vim.fn.indent(start_row + 1)
				end)
			end
		end
		node = node:parent()
	end
end

return {
	"lukas-reineke/indent-blankline.nvim",
	main = "ibl",
	event = "BufReadPost",
	opts = {
		indent = { char = "▏" },
		scope = { enabled = false },
	},
	config = function(_, opts)
		local hooks = require("ibl.hooks")
		local whitespace = require("ibl.indent").whitespace

		-- hide guides on aligned continuation lines, like wrapped function parameters
		hooks.register(hooks.type.WHITESPACE, function(_, bufnr, row, tbl)
			local indent = continuation_indent(bufnr, row)
			if indent then
				for i = indent + 1, #tbl do
					tbl[i] = whitespace.SPACE
				end
			end
			return tbl
		end)

		require("ibl").setup(opts)
	end,
}
