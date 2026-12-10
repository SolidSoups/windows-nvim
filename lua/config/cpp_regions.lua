



local M = {}

-- #pragma region / endregion are two unrelated lines to Tree-sitter, so they can't fold through a query
-- This expression takes Tree-sitter's level and adds on for every region around the line
local region_start = "^%s*#%s*pragma%s+region"
local region_end = "^%s*#%s*pragma%s+endregion"


-- per buffer: { tick = changedtick, depth = { [lnum] = regions around that line } }
local cache = {}

local function region_depths(buf)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local entry = cache[buf]
    if entry and entry.tick == tick then
        return entry.depth
    end

    local depth, open = {}, 0
    for lnum, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:match(region_start) then
            open = open + 1
            depth[lnum] = open
        elseif line:match(region_end) and open > 0 then
            depth[lnum] = open
            open = open - 1
        else
            depth[lnum] = open
        end
    end
    cache[buf] = { tick = tick, depth = depth }
    return depth
end

function M.foldexpr()
    local lnum = vim.v.lnum
    local buf = vim.api.nvim_get_current_buf()
    local ts = tostring(vim.treesitter.foldexpr(lnum))
    local depth = region_depths(buf)[lnum] or 0
    if depth == 0 then
        return ts
    end

    local marker = ts:match("^[<>]") or ""
    local level = (tonumber(ts:match("%d+")) or 0) + depth
    local line = vim.fn.getline(lnum)
    if line:match(region_start) then
        return ">" .. level
    elseif line:match(region_end) then
        return "<" .. level
    end
    return marker .. level
end

-- clangd reports preprocessor branches that are compiled out (#if DS_DARKOS_ENABLED when it's 0) through
-- its textDocument/inactiveRegions extension. Each report replaces the last, so an empty list clears the dimming
local inactive_ns = vim.api.nvim_create_namespace("clangd_inactive_regions")

function M.on_inactive_regions(_, result)
    local buf = vim.uri_to_bufnr(result.textDocument.uri)
    if not vim.api.nvim_buf_is_loaded(buf) then
        return
    end
    vim.api.nvim_buf_clear_namespace(buf, inactive_ns, 0, -1)
    for _, region in ipairs(result.regions or {}) do
        vim.api.nvim_buf_set_extmark(buf, inactive_ns, region.start.line, 0, {
            end_row = region["end"].line + 1,
            end_col = 0,
            hl_group = "Comment",
            -- above Tree-sitter (100) and clangd's semantic tokens (125), so dead code doesn't keep its colors
            priority = 200,
            strict = false,
        })
    end
end

vim.api.nvim_create_autocmd("BufWipeout", {
    group = vim.api.nvim_create_augroup("cpp_regions", { clear = true }),
    callback = function(args)
        cache[args.buf] = nil
    end
})

return M
