return {
    "neovim/nvim-lspconfig",
    config = function()
        vim.lsp.enable({
            "clangd",
            "lua_ls",
            "tailwindcss",
            "cssls",
            "svelte",
            "ts_ls",
            "gdscript",
            "rust_analyzer",
            "wgsl_analyzer",
        })

        -- GDScript config (requires the Godot editor running with LSP enabled on this port)
        vim.lsp.config("gdscript", {
            cmd = vim.lsp.rpc.connect("127.0.0.1", 6005),
            filetypes = { "gd", "gdscript", "gdscript3" },
            root_markers = { "project.godot", ".git" },
        })

        -- Lua LS config
        vim.lsp.config("lua_ls", {
            settings = {
                Lua = {
                    diagnostics = {
                        globals = { "vim" },
                    },
                    workspace = {
                        library = {
                            [vim.env.VIMRUNTIME] = true,
                        },
                    },
                },
            },
        })

        -- Rust config
        vim.lsp.config("rust_analyzer", {
            settings = {
                ["rust-analyzer"] = {
                    diagnostics = {
                        disabled = { "inactive-code", "unlinked-file" },
                    },
                },
            },
        })

        -- Neovim stops reporting a file's edits for good if you type while no server is attached (clangd restarting).
        -- This does nothing except stay attached
        vim.lsp.config("keepalive", {
            filetypes = { "c", "cpp" },
            cmd = function(dispatchers)
                local closed = false
                return {
                    request = function(method, _, callback)
                        vim.schedule(function()
                            callback(nil, method == "initialize" and { capabilities = {} } or vim.NIL)
                        end)
                        return true, 1
                    end,
                    notify = function(method)
                        if method == "exit" then
                            closed = true
                            dispatchers.on_exit(0, 0)
                        end
                        return true
                    end,
                    is_closing = function() return closed end,
                    terminate = function() closed = true end,
                }
            end,
        })
        vim.lsp.enable("keepalive")

        -- Clangd config
        -- LLVM's Windows clangd keeps freed memory (16 GB seen). The clangd project's own build gives it back:
        -- https://github.com/clangd/clangd/releases, unpacked into nvim-data. Without it, the one on PATH is used
        local clangd = vim.fn.stdpath("data") .. "/clangd_23.1.0/bin/clangd.exe"
        if vim.fn.executable(clangd) == 0 then
            clangd = "clangd"
        end
        vim.lsp.config("clangd", {
            cmd = { 
                clangd,
                "--log=error",
                "--completion-style=bundled",
                "--limit-results=30",
                "--offset-encoding=utf-16" ,
                "--background-index",
                "--header-insertion=iwyu",
                "--header-insertion-decorators",
                -- each job can take over 0.5 GB on Unreal headers. 8 passed 5 GB, 3 peaked at 3.5 GB
                "-j=3"
            },
            root_markers = { "compile_commands.json", ".clangd", ".git" },
            capabilities = {
                textDocument = { inactiveRegionsCapabilities = { inactiveRegions = true } },
            },
            handles = {
                ["textDocument/inactiveRegions"] = function(...)
                    require("config.cpp_regions").on_inactive_regions(...)
                end
            }
        })

        -- CSS config (Tailwind at-rules like @theme and @apply aren't standard CSS)
        vim.lsp.config("cssls", {
            settings = {
                css = {
                    lint = {
                        unknownAtRules = "ignore",
                    },
                },
            },
        })

        vim.api.nvim_create_user_command("LspRestart", function()
            vim.lsp.stop_client(vim.lsp.get_clients({ bufnr = 0 }))
            vim.cmd.edit()
        end, {})

        vim.api.nvim_create_user_command("LspInfo", function()
            vim.cmd("checkhealth vim.lsp")
        end, {})
    end,
}
