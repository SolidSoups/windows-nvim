# Unreal + Neovim notes: index

Knowledge base for the Unreal ↔ Neovim setup: opening code from Unreal in Neovim, and debugging the Unreal editor
from nvim-dap. Read the file that matches the task before working on it; it holds measurements, root causes and
dead ends that aren't in any code or git history.

These notes live in the Neovim config repo (`notes/unreal-neovim/` in `github.com/SolidSoups/windows-nvim`, so they
travel with the config to every machine; until 2026-12-13 they were in `~/notes/unreal-neovim`). Commit note
changes with the config.

| File | Read when |
|---|---|
| `README.md` | Source code access: the `NeovimSourceCodeAccess` Unreal plugin, the `\\.\pipe\nvim-unreal` pipe, `UnrealOpen`, window focusing, per-project install |
| `debugger-dbgeng.md` | Anything about debugging Unreal from Neovim: the patched dap-dbgeng adapter in `~/src/dap-dbgeng`, its patches, measurements, open issues, rescue steps, how to test |
| `debugging-guide.md` | User-facing guide: debug keys, panels, how to use breakpoints/hit counts/logpoints, workflow habits. Update it when keys or behavior change |
| `clangd.md` | clangd using too much memory, being slow, or showing shifted colours and wrong errors |
| `debugger-lldb.md` | Why lldb-dap was dropped (12–27 GB on attach). Only needed if someone suggests LLDB again |
| `~/src/dap-dbgeng/docs/unreal/` | Portable docs in the fork (`github.com/SolidSoups/dap-dbgeng`, branch `unreal-fixes`; local remote `mine`, `origin` is upstream svnscha): setup on a new machine, usage, troubleshooting, changes, development. Keep them in step with these notes when behavior changes. A fresh clone + `build.cmd` was verified 2026-12-13 (66 s with a warm vcpkg cache) |
| `~/src/dap-dbgeng/tools/unreal/` | Test scripts that drive the adapter like nvim-dap against a live editor, plus rescue and minidump scripts. Usage in the fork's `docs/unreal/development.md` |
| `tools/dap_probe.py` | The old lldb-dap harness (see `debugger-lldb.md`) |

Related code:

- `~/AppData/Local/nvim/lua/config/unreal.lua`: pipe server, `UnrealOpen`, attach/detach commands.
- `~/AppData/Local/nvim/lua/plugins/dap.lua`: nvim-dap setup, the `dbgeng` adapter, keys, panels.
- `~/AppData/Local/nvim/unreal/NeovimSourceCodeAccess/`: the Unreal plugin source.
- `~/src/dap-dbgeng`: the adapter fork, branch `unreal-fixes`.

## Keeping these notes current

The user should never have to ask for documentation. While working on anything above:

- **After each experiment or measurement**, add the result (numbers, what it rules in or out) to the matching file.
- **After a root cause is found**, record it with the evidence, even if the fix comes later.
- **After a fix lands**, record what changed, in which file and function, and why. Commit fork changes with a message
  that says why.
- **Dead ends count**: record what was tried and why it failed, so nobody tries it again.
- **New topic** → new file, plus a row in the table above.
- Write dates as absolute dates. Keep entries short; tables for measurements.
- Never record passwords, tokens or keys.
