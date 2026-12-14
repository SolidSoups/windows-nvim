# Debugger: nvim-dap + lldb-dap investigation (2026-12-12)

Outcome: abandoned. LLDB opens every module's PDB on attach (12–27 GB, crashes). Replaced by dap-dbgeng, see `debugger-dbgeng.md`.

Setup: `lua/plugins/dap.lua` (nvim-dap + nvim-dap-view, adapter `C:/Program Files/LLVM/bin/lldb-dap.exe`, LLDB 23.1.1),
attach and detach in `lua/config/unreal.lua` (`attach_to`, `detach_debugger`), formatters in `lldb/unreal_formatters.py`.
Test harness: a Python DAP client that drives lldb-dap like nvim-dap and samples its private memory every 10 s.

## Memory: measured on a DarkSwarm DebugGame editor

| initCommands | Result |
|---|---|
| none (current setup) | 12.3 GB at 140 s, crashed `0xC0000409` (two editors open); alone: 27 GB at 250 s and still climbing, stopped by hand |
| `target.preload-symbols false` | same climb, crashed at 11.3 GB |
| + `symbols.load-on-demand true` | faster climb, crashed at 11.1 GB |
| `plugin.symbol-file.pdb.reader native` | same climb, crashed at 9.3 GB |

| `plugin.symbol-file.pdb.reader dia` (msdia140.dll from VS 18 `DiagnosticsHub/amd64` on PATH) | slower climb (~0.8 GB/10 s vs ~1 GB), 15.4 GB at 170 s, stopped by hand; the DAP `initialized` event arrived right around the cutoff, so attach may finish near 15 GB |

DIA reader, static check on Slate + DarkSwarm DLLs: functions resolve to source lines and file:line breakpoints bind,
but 346 "base class 'AActor' which does not have a complete definition" errors: it can't complete engine classes
from DarkSwarm's PDB, so inherited members would likely show empty.

No LLDB setting skips a module's PDB: `symbols.enable-external-lookup false`, `plugin disable symbol-locator.Default`
and `.symstore` all still load Slate's PDB, because the PDB reader checks the DLL's own folder itself. Engine and
project DLLs can't be told apart by embedded PDB path either: UBT strips the folder, so both store a bare file name.

Why VS / VS Code (`cppvsdbg`) / Rider cope: VS's engine reads PDBs through DIA lazily (opening one is nearly free) and
has per-module symbol load settings; Rider ships its own LLDB fork with JetBrains' own PDB reader, tuned for Unreal.

- The LLDB log shows it creating a module and opening its PDB for every DLL in the editor, whatever the settings:
  691 modules ≈ 15 GB, about 22 MB each. The editor has 1,000+ modules loaded.
- Engine symbols installed: 3,520 PDBs, 54.6 GB. DarkSwarm's own: 27 PDBs, 1.1 GB.
- The crashes were Windows' commit limit (RAM + page file, 40.6 GB here). Whichever process allocates next fails;
  once the editor died first. When lldb-dap dies, Windows kills the editor it's debugging (kill-on-exit).
- None of LLDB's symbol settings avoid opening each PDB. The only lever left on the LLDB side: keep LLDB from
  finding engine PDBs at all, so it opens only the project's.
- Attach never finished, so the detach crash is still untested.

## Detach crash: suspected causes (untested)

1. Breakpoint `int3` bytes left in code, or a thread still stopped on one, when LLDB detaches → unhandled breakpoint exception.
2. nvim-dap ends lldb-dap with `TerminateProcess` right after the disconnect answer; if LLDB's detach hasn't finished,
   Windows' kill-on-exit takes the editor down.
Fix to try: clear all breakpoints, resume, then disconnect. Related LLVM reports: PR #115712, Bug 67825.

## Also

`dap.lua` hard-codes Python at `~/.pyenv/pyenv-win/versions/3.13.13`, missing on the home machine. LLDB crashes at start
without `python3.dll`; Python 3.14 at `~/AppData/Local/Python/pythoncore-3.14-64` works.
