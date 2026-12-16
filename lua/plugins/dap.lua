-- nvim-dap-view's Breakpoints panel draws a breakpoint's condition, hit count or log message with
-- virt_lines_overflow = "wrap", which only Neovim development builds accept (0.12.5 has "trunc" and "scroll").
-- The panel then errors whenever a breakpoint has one. Where this Neovim rejects "wrap", swap in "trunc": long
-- lines get cut off instead of wrapped. Where "wrap" works, nothing is replaced. Runs at startup, before
-- dap-view loads, and dap-view looks the function up on vim.api on every call
do
    local probe = vim.api.nvim_create_buf(false, true)
    local has_wrap = pcall(vim.api.nvim_buf_set_extmark, probe, vim.api.nvim_create_namespace("wrap_probe"), 0, 0,
        { virt_lines = { { { "" } } }, virt_lines_overflow = "wrap" })
    vim.api.nvim_buf_delete(probe, { force = true })
    if not has_wrap then
        local set_extmark = vim.api.nvim_buf_set_extmark
        vim.api.nvim_buf_set_extmark = function(buffer, ns_id, line, col, opts)
            if opts and opts.virt_lines_overflow == "wrap" then
                opts = vim.tbl_extend("force", opts, { virt_lines_overflow = "trunc" })
            end
            return set_extmark(buffer, ns_id, line, col, opts)
        end
    end
end

local python_dir = vim.fn.expand("~/.pyenv/pyenv-win/versions/3.13.13")

-- nvim-dap hands options.env to the process as its whole environment, so start from Neovim's own.
-- Windows names are case-insensitive, and PATH is usually spelled Path
local function lldb_env()
    local env = {}
    for name, value in pairs(vim.fn.environ()) do
        local upper = name:upper()
        if upper == "PATH" then
            value = python_dir .. ";" .. value
        end
        if upper ~= "LLDB_USE_LLDB_SERVER" then
            table.insert(env, name .. "=" .. value)
        end
    end
    table.insert(env, "LLDB_USE_LLDB_SERVER=0")
    return env
end

-- F5 doubles as "start debugging", the way it does in Visual Studio and Rider
local function continue_or_attach()
    if require("dap").session() then
        require("dap").continue()
    else
        vim.cmd("UnrealAttach")
    end
end

-- a prompt in a float under the cursor, instead of vim.fn.input on the command line. There, text past the screen
-- width redrew the whole prompt on a new line at every key, and Esc / Ctrl+C raised "Keyboard interrupt". Here long
-- text wraps and the float grows. <CR> confirms; Esc or Ctrl+C (either mode) or leaving the float cancels.
-- on_confirm gets the text with any pasted line breaks joined by spaces, and isn't called on cancel
local function float_input(title, default, on_confirm)
    local origin = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { default or "" })
    local width = math.max(20, math.min(100, vim.o.columns - 6))
    local win = vim.api.nvim_open_win(buf, true, {
        relative = "cursor",
        row = 1,
        col = 0,
        width = width,
        height = 1,
        -- a title needs a border; leave the style to 'winborder' when it sets one
        border = (vim.o.winborder == "" or vim.o.winborder == "none") and "rounded" or nil,
        title = " " .. title .. " ",
        style = "minimal",
    })
    vim.wo[win].wrap = true

    local done = false
    local function finish(text)
        if done then
            return
        end
        done = true
        vim.cmd("stopinsert")
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
        if vim.api.nvim_win_is_valid(origin) then
            vim.api.nvim_set_current_win(origin)
        end
        if text then
            on_confirm(text)
        end
    end
    local function confirm()
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        finish(vim.trim(table.concat(lines, " ")))
    end
    local function cancel()
        finish(nil)
    end

    local opts = { buffer = buf, nowait = true }
    vim.keymap.set({ "i", "n" }, "<CR>", confirm, opts)
    vim.keymap.set({ "i", "n" }, "<Esc>", cancel, opts)
    vim.keymap.set({ "i", "n" }, "<C-c>", cancel, opts)
    vim.keymap.set("n", "q", cancel, opts)
    -- grow with the wrapped text, up to a third of the screen
    local function fit()
        if vim.api.nvim_win_is_valid(win) then
            local height = vim.api.nvim_win_text_height(win, {}).all
            vim.api.nvim_win_set_height(win, math.max(1, math.min(height, math.floor(vim.o.lines / 3))))
        end
    end
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = buf, callback = fit })
    fit() -- a long condition being edited already needs more than one row
    vim.api.nvim_create_autocmd("WinLeave", {
        buffer = buf,
        once = true,
        callback = function()
            vim.schedule(cancel)
        end,
    })
    vim.cmd("startinsert!")
end

-- the breakpoint already on the cursor line, if any, so a prompt can start from its text and keep its other parts
local function breakpoint_here()
    local buf = vim.api.nvim_get_current_buf()
    local line = vim.api.nvim_win_get_cursor(0)[1]
    for _, bp in ipairs(require("dap.breakpoints").get(buf)[buf] or {}) do
        if bp.line == line then
            return bp
        end
    end
    return {}
end

-- The adapter puts a logpoint's file and line on its output event, and only on those (2026-12-16). FALLBACK for an
-- adapter that doesn't: every message <leader>dl sets starts with LP_PREFIX, and the Logpoints tab takes the output
-- lines that start with it. <leader>dl can't know which adapter will run, so it always writes the prefix
local LP_PREFIX = "$LP$ "

local function strip_lp_prefix(text)
    if text and vim.startswith(text, LP_PREFIX) then
        return text:sub(#LP_PREFIX + 1)
    end
    return text
end

-- set_breakpoint takes (condition, hit_condition, log_message) and replaces what the line had, so each prompt edits
-- its own part and passes the other two through: a logpoint keeps its condition and hit count. Empty text clears
-- that part only. decode turns the stored text into what the prompt shows; encode turns typed text back
local function edit_breakpoint(title, field, decode, encode)
    local bp = breakpoint_here()
    local shown = decode and decode(bp[field]) or bp[field]
    float_input(title, shown, function(text)
        local parts = { condition = bp.condition, hitCondition = bp.hitCondition, logMessage = bp.logMessage }
        if text == "" then
            parts[field] = nil
        else
            parts[field] = encode and encode(text) or text
        end
        require("dap").set_breakpoint(parts.condition, parts.hitCondition, parts.logMessage)
    end)
end

local function conditional_breakpoint()
    edit_breakpoint("Condition (a comparison, no function calls)", "condition")
end

local function hit_count_breakpoint()
    edit_breakpoint("Hit count: N, >= N, % N", "hitCondition")
end

local function logpoint()
    edit_breakpoint("Log message: {expr} prints a value", "logMessage", strip_lp_prefix, function(text)
        return LP_PREFIX .. strip_lp_prefix(text)
    end)
end

-- the Logpoints tab in dap-view: only the output lines that start with LP_PREFIX, prefix removed, newest last, each
-- with the time it arrived and the logpoint it came from. <CR> jumps to that logpoint. Cleared when a session starts
local logpoints = {
    buf = nil,
    rows = {}, -- { time, file, line, text }
    max_rows = 5000,
    patterns = {}, -- logMessage -> Lua pattern matching its printed text
    files = {}, -- path on an output event -> does the file exist
}

-- a logpoint's message as a pattern for the line it prints: {expr} matches anything, {{ and }} are literal braces
local function logpoint_pattern(message)
    local cached = logpoints.patterns[message]
    if cached then
        return cached
    end
    local parts, i = { "^" }, 1
    while i <= #message do
        local two = message:sub(i, i + 1)
        if two == "{{" or two == "}}" then
            table.insert(parts, "%" .. two:sub(1, 1))
            i = i + 2
        elseif message:sub(i, i) == "{" and message:find("}", i + 1, true) then
            table.insert(parts, ".-")
            i = message:find("}", i + 1, true) + 1
        else
            table.insert(parts, (message:sub(i, i):gsub("%p", "%%%0")))
            i = i + 1
        end
    end
    table.insert(parts, "$")
    local pattern = table.concat(parts)
    logpoints.patterns[message] = pattern
    return pattern
end

-- which logpoint printed text: the first prefixed one whose message matches. Two logpoints whose messages look
-- alike can be confused; a unique first word (DMG, SEND) avoids it
local function find_logpoint(text)
    for buf, bps in pairs(require("dap.breakpoints").get()) do
        for _, bp in ipairs(bps) do
            local message = strip_lp_prefix(bp.logMessage)
            if message ~= bp.logMessage and text:match(logpoint_pattern(message)) then
                return vim.api.nvim_buf_get_name(buf), bp.line
            end
        end
    end
end

-- the same file under different spellings: the adapter's path can differ from the buffer's in case and slashes
local function path_key(path)
    return vim.fs.normalize(path):lower()
end

-- the file and line on an output event, or nil without both or if the file isn't there. They are the ones the logpoint
-- was set with. Text typed above it since then has moved its sign, so the sign's line wins when one sign is left to ask
local function logpoint_position(body)
    local path, line = body.source and body.source.path, body.line
    if type(path) ~= "string" or path == "" or type(line) ~= "number" then
        return nil
    end
    if logpoints.files[path] == nil then
        logpoints.files[path] = vim.uv.fs_stat(path) ~= nil
    end
    if not logpoints.files[path] then
        return nil
    end
    local text = strip_lp_prefix(body.output or ""):gsub("[\r\n]+$", "")
    for buf, bps in pairs(require("dap.breakpoints").get()) do
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and path_key(name) == path_key(path) then
            local matches = {}
            for _, bp in ipairs(bps) do
                if bp.logMessage and text:match(logpoint_pattern(strip_lp_prefix(bp.logMessage))) then
                    if bp.line == line then
                        return name, line
                    end
                    table.insert(matches, bp.line)
                end
            end
            return name, #matches == 1 and matches[1] or line
        end
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and path_key(name) == path_key(path) then
            return name, line
        end
    end
    return path, line
end

local function format_row(row)
    local where = row.file and (vim.fs.basename(row.file) .. ":" .. row.line) or "?"
    return row.time .. "  " .. where .. "  " .. row.text
end

local function redraw_logpoints()
    local buf = logpoints.buf
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then
        return
    end
    local lines = vim.tbl_map(format_row, logpoints.rows)
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, #lines > 0 and lines or { "No logpoint output yet" })
    vim.bo[buf].modifiable = false
end

local function add_logpoint_row(text, file, line)
    local row = { time = os.date("%H:%M:%S"), file = file, line = line, text = text }
    table.insert(logpoints.rows, row)

    local buf = logpoints.buf
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then
        return
    end
    -- windows already showing the last line keep following new rows; one scrolled up stays put
    local following = {}
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        following[win] = vim.api.nvim_win_get_cursor(win)[1] >= vim.api.nvim_buf_line_count(buf)
    end
    if #logpoints.rows > logpoints.max_rows then
        -- drop the oldest fifth in one go, so a busy logpoint doesn't redraw the whole buffer on every line
        logpoints.rows = vim.list_slice(logpoints.rows, math.floor(logpoints.max_rows / 5) + 1)
        redraw_logpoints()
    elseif #logpoints.rows == 1 then
        redraw_logpoints() -- replaces the "No logpoint output yet" line
    else
        vim.bo[buf].modifiable = true
        vim.api.nvim_buf_set_lines(buf, -1, -1, false, { format_row(row) })
        vim.bo[buf].modifiable = false
    end
    for win, follow in pairs(following) do
        if follow and vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
        end
    end
end

-- opens the logpoint under the cursor in a file window, never in dap-view's own window (it has winfixbuf)
local function jump_to_logpoint()
    local row = logpoints.rows[vim.api.nvim_win_get_cursor(0)[1]]
    if not (row and row.file) then
        return
    end
    local target
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.api.nvim_win_get_config(win).relative == "" and vim.bo[buf].buftype == "" and not vim.wo[win].winfixbuf then
            target = win
            break
        end
    end
    if target then
        vim.api.nvim_set_current_win(target)
    else
        vim.cmd("topleft split")
        vim.wo.winfixbuf = false
    end
    vim.cmd.edit(vim.fn.fnameescape(row.file))
    vim.api.nvim_win_set_cursor(0, { math.min(row.line, vim.api.nvim_buf_line_count(0)), 0 })
    vim.cmd("normal! zz")
end

-- dap-view asks for the tab's buffer once and reuses it while it's valid; rows live in logpoints.rows, so a
-- recreated buffer is redrawn from them
local function logpoints_buffer()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].filetype = "dap-logpoints"
    logpoints.buf = buf
    redraw_logpoints()
    local opts = { buffer = buf, nowait = true }
    vim.keymap.set("n", "<CR>", jump_to_logpoint, vim.tbl_extend("force", opts, { desc = "Jump to the logpoint" }))
    -- dap-view's own views get these from dap-view; a custom view has to set them itself
    vim.keymap.set("n", "]v", function()
        require("dap-view").navigate({ count = vim.v.count1, wrap = true })
    end, vim.tbl_extend("force", opts, { desc = "Next view" }))
    vim.keymap.set("n", "[v", function()
        require("dap-view").navigate({ count = -vim.v.count1, wrap = true })
    end, vim.tbl_extend("force", opts, { desc = "Previous view" }))
    return buf
end

-- every kind at once: plain, conditional, hit-count and logpoints, in every buffer. During a session nvim-dap also
-- sends the empty lists to the adapter, so the editor drops them too
local function clear_breakpoints()
    local count = 0
    for _, bps in pairs(require("dap.breakpoints").get()) do
        count = count + #bps
    end
    require("dap").clear_breakpoints()
    vim.notify(count == 1 and "Cleared 1 breakpoint" or ("Cleared " .. count .. " breakpoints"))
end

-- dap.pause() with no thread opens a picker of every editor thread (~90). The adapter breaks in all threads
-- whichever id it gets, so pass any known one
local function pause()
    local session = require("dap").session()
    if session then
        require("dap").pause(next(session.threads))
    end
end

-- nvim-dap's hover float has no border (it follows 'winborder'), a see-through background, and no q
local function hover()
    -- the float takes focus, so a second <leader>dh lands inside it: close it instead
    if vim.bo.filetype == "dap-float" then
        vim.cmd.close()
        return
    end
    -- winopts are window options applied after opening; Pmenu keeps a solid background in most themes
    local view = require("dap.ui.widgets").hover(nil, { winhighlight = "Normal:Pmenu,FloatBorder:Pmenu" })
    -- border is window config, not a window option, so set it on the open window
    vim.api.nvim_win_set_config(view.win, { border = "rounded" })
end

return {
    {
        "mfussenegger/nvim-dap",
        -- loads on the first require("dap"), from the Unreal commands or a debug key
        lazy = true,
        keys = {
            { "<F5>", continue_or_attach, desc = "Debug: continue, or attach to the Unreal editor" },
            { "<S-F5>", "<Cmd>UnrealDetach<CR>", desc = "Debug: detach, leaving the editor running" },
            { "<F9>", function() require("dap").toggle_breakpoint() end, desc = "Debug: toggle breakpoint" },
            { "<S-F9>", conditional_breakpoint, desc = "Debug: conditional breakpoint" },
            { "<F10>", function() require("dap").step_over() end, desc = "Debug: step over" },
            { "<F11>", function() require("dap").step_into() end, desc = "Debug: step into" },
            { "<S-F11>", function() require("dap").step_out() end, desc = "Debug: step out" },
            -- the same under <leader>d, for when the terminal swallows a function key
            { "<leader>dc", continue_or_attach, desc = "Debug: continue, or attach to the Unreal editor" },
            { "<leader>dd", "<Cmd>UnrealDetach<CR>", desc = "Debug: detach, leaving the editor running" },
            { "<leader>db", function() require("dap").toggle_breakpoint() end, desc = "Debug: toggle breakpoint" },
            { "<leader>dB", conditional_breakpoint, desc = "Debug: conditional breakpoint" },
            { "<leader>dn", function() require("dap").step_over() end, desc = "Debug: step over" },
            { "<leader>di", function() require("dap").step_into() end, desc = "Debug: step into" },
            { "<leader>do", function() require("dap").step_out() end, desc = "Debug: step out" },
            { "<leader>dH", hit_count_breakpoint, desc = "Debug: hit-count breakpoint" },
            { "<leader>dl", logpoint, desc = "Debug: logpoint" },
            { "<leader>dx", clear_breakpoints, desc = "Debug: clear all breakpoints and logpoints" },
            { "<F6>", pause, desc = "Debug: pause" },
            { "<leader>dp", pause, desc = "Debug: pause" },
            { "<leader>dh", hover, desc = "Debug: value under cursor" },
            { "<leader>dw", "<Cmd>DapViewWatch<CR>", desc = "Debug: watch expression under cursor" },
            { "<leader>dv", "<Cmd>DapViewToggle<CR>", desc = "Debug: toggle panels" },
        },
        config = function()
            local dap = require("dap")
            vim.api.nvim_create_autocmd("FileType", {
                pattern = "dap-float",
                callback = function(args)
                    -- nowait: don't pause for longer mappings that start with q
                    vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = args.buf, nowait = true })
                    vim.keymap.set("n", "<Esc>", "<Cmd>close<CR>", { buffer = args.buf, nowait = true })
                end,
            })
            -- bring the terminal Neovim runs in to the front on every stop (breakpoint, step, pause), since the
            -- editor usually has focus when a breakpoint hits. Logpoints and failed conditions never stop, so
            -- they don't steal focus. pcall: raising is a convenience, never worth an error mid-stop
            dap.listeners.after.event_stopped["unreal_focus"] = function()
                pcall(require("config.unreal").raise_terminal)
            end
            -- the patched fork in ~/src/dap-dbgeng; notes/unreal-neovim/debugger-dbgeng.md in this config says why.
            -- Rebuilding it fails to link while a session is open
            dap.adapters.dbgeng = {
                type = "executable",
                -- ~ so the same config works under any Windows user name (setup: dap-dbgeng's docs/unreal/setup.md)
                command = vim.fn.expand("~/src/dap-dbgeng/build/windows-x64-release/src/dap-dbgeng.exe"),
                name = "dbgeng",
                options = {
                    initialize_timeout_sec = 15,
                    -- nvim-dap kills the adapter when disconnect isn't answered in time (default 3 s). Detaching
                    -- from a running editor breaks in first and can take longer; killed in between, the adapter
                    -- leaves every editor thread suspended and the editor frozen
                    disconnect_timeout_sec = 15,
                },
            }
            dap.adapters.lldb = {
                type = "executable",
                command = "C:/Program Files/LLVM/bin/lldb-dap.exe",
                name = "lldb",
                options = {
                    env = lldb_env(),
                    -- nvim-dap's timer runs until the attach answers, and LLDB reads every editor DLL's
                    -- symbol table first. A DebugGame editor takes minutes, so a short timeout warns
                    -- "didn't respond" while the attach is still working. The progress spinner shows it instead
                    initialize_timeout_sec = 600,
                },
            }

            -- nvim-dap stops the adapter after every session, and on Windows libuv does that with TerminateProcess
            -- and exit code 1, so each clean end warns "exited with 1". Hide that one warning, but only after a
            -- session ended normally, so a crash still shows
            local exit_expected = false
            dap.listeners.after.disconnect["unreal_quiet_exit"] = function()
                exit_expected = true
            end
            dap.listeners.before.event_terminated["unreal_quiet_exit"] = function()
                exit_expected = true
            end
            local notify = vim.notify
            vim.notify = function(msg, level, opts)
                if exit_expected and type(msg) == "string"
                    and (msg:find("lldb-dap.exe` of adapter `lldb` exited with 1", 1, true)
                        or msg:find("of adapter `dbgeng` exited with 1", 1, true)) then
                    exit_expected = false
                    return
                end
                return notify(msg, level, opts)
            end

            -- an adapter can report long work as progress events (lldb-dap: "Waiting to attach to process", symbol
            -- loading). Show each as a fidget spinner, so a long attach doesn't look like nothing is happening
            local progress = require("fidget.progress")
            local handles = {}
            dap.listeners.after.event_progressStart["unreal_progress"] = function(session, body)
                handles[body.progressId] = progress.handle.create({
                    title = body.title,
                    message = body.message,
                    percentage = body.percentage,
                    lsp_client = { name = session.config.type },
                })
            end
            dap.listeners.after.event_progressUpdate["unreal_progress"] = function(_, body)
                local handle = handles[body.progressId]
                if handle then
                    handle:report({ message = body.message, percentage = body.percentage })
                end
            end
            dap.listeners.after.event_progressEnd["unreal_progress"] = function(_, body)
                local handle = handles[body.progressId]
                if handle then
                    handle:finish()
                    handles[body.progressId] = nil
                end
            end
            -- a session that ends mid-attach sends no progressEnd, so close what is left
            local function finish_all()
                for id, handle in pairs(handles) do
                    handle:cancel()
                    handles[id] = nil
                end
            end
            dap.listeners.after.event_terminated["unreal_progress"] = finish_all
            dap.listeners.after.disconnect["unreal_progress"] = finish_all
            dap.listeners.after.attach["unreal_progress"] = function(_, err)
                if not err then
                    vim.notify("Debugger attached")
                end
            end

            -- dap-dbgeng answers context "hover" safely (data model only, never a debugger command) but still
            -- reports supportsEvaluateForHovers = false. nvim-dap's hover widget and dap-view's hover then fall
            -- back to context "repl", which runs the word under the cursor as a debugger command: hovering
            -- "bc" would clear every breakpoint. Correct the flag as soon as the session knows its capabilities
            dap.listeners.after.initialize["unreal_hover"] = function(session)
                if session.config.type == "dbgeng" then
                    session.capabilities.supportsEvaluateForHovers = true
                end
            end

            -- the attach itself breaks the editor in once (int3 in ntdll!DbgBreakPoint). Continue past it, once per
            -- session. A crash has another code, and a source breakpoint has reason "breakpoint", so both still stop.
            -- The request goes to the session directly: nvim-dap handles a stop asynchronously, so at this point it
            -- doesn't consider the session stopped yet and dap.continue() would open its "not stopped" menu. nvim-dap
            -- drops its own stop handling when the continued event arrives first
            dap.listeners.after.event_stopped["unreal_attach_break"] = function(session, body)
                if session.config.type == "dbgeng" and not session.unreal_attach_seen then
                    session.unreal_attach_seen = true
                    if body.reason == "exception" and body.description == "Paused on exception 0x80000003." then
                        session:request("continue", { threadId = body.threadId }, function() end)
                    end
                end
            end

            -- feed the Logpoints tab. A listener runs next to nvim-dap's own output handling, so the REPL still gets
            -- every line. The adapter sends each logpoint line as one event ending in a newline
            dap.listeners.after.event_output["logpoints_tab"] = function(_, body)
                local output = body.output or ""
                local text = strip_lp_prefix(output):gsub("[\r\n]+$", "")
                local file, line = logpoint_position(body)
                if file then
                    add_logpoint_row(text, file, line)
                elseif vim.startswith(output, LP_PREFIX) then
                    add_logpoint_row(text, find_logpoint(text))
                end
            end
            -- a new session starts with an empty tab, so an old run's lines don't mix in
            dap.listeners.after.event_initialized["logpoints_tab"] = function()
                logpoints.rows = {}
                redraw_logpoints()
            end

            -- linked to diagnostic groups, so they follow the colorscheme
            vim.fn.sign_define("DapBreakpoint", { text = "●", texthl = "DiagnosticError" })
            vim.fn.sign_define("DapBreakpointCondition", { text = "◆", texthl = "DiagnosticError" })
            vim.fn.sign_define("DapLogPoint", { text = "◆", texthl = "DiagnosticInfo" })
            vim.fn.sign_define("DapBreakpointRejected", { text = "○", texthl = "DiagnosticWarn" })
            vim.fn.sign_define("DapStopped", { text = "→", texthl = "DiagnosticWarn", linehl = "Visual" })

            -- loads the panels now, so they can open with the first session
            require("dap-view")
        end,
    },
    {
        "igorlfs/nvim-dap-view",
        version = "1.*",
        lazy = true,
        opts = {
            winbar = {
                -- no console or exceptions: an attached editor has no terminal, and Unreal doesn't use C++ exceptions
                sections = { "scopes", "watches", "threads", "breakpoints", "repl", "logpoints" },
                default_section = "scopes",
                custom_sections = {
                    logpoints = {
                        label = "Logpoints",
                        keymap = "L",
                        buffer = logpoints_buffer,
                        -- the buffer is kept current as lines arrive, so switching to the tab has nothing to do
                        action = function() end,
                    },
                },
            },
            windows = { size = 0.3, position = "below" },
            -- open when a session starts, close when it ends
            auto_toggle = true,
        },
    },
}
