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

local function conditional_breakpoint()
    require("dap").set_breakpoint(vim.fn.input("Condition: "))
end

-- set_breakpoint takes (condition, hit_condition, log_message); nil skips a slot
local function hit_count_breakpoint()
    require("dap").set_breakpoint(nil, vim.fn.input("Hit count (N, >= N, % N): "))
end

local function logpoint()
    require("dap").set_breakpoint(nil, nil, vim.fn.input("Log message ({expr} prints a value): "))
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
                sections = { "scopes", "watches", "threads", "breakpoints", "repl" },
                default_section = "scopes",
            },
            windows = { size = 0.3, position = "below" },
            -- open when a session starts, close when it ends
            auto_toggle = true,
        },
    },
}
