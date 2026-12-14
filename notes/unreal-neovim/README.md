# Unreal → Neovim source code access

Unreal opens source files (Go to Definition on Blueprint nodes, Open Header/Source, compile errors, New C++ Class)
through the accessor picked in **Editor Preferences → Source Code → Source Code Editor**. A custom editor plugin
adds **Neovim** to that list and forwards each request to a running Neovim over a named pipe.

Debugging the editor from Neovim lives in `debugger-dbgeng.md` (and `debugger-lldb.md` for the dropped LLDB route).
Index of all notes: `CLAUDE.md`.

## Pieces

| Piece | Where |
|---|---|
| Plugin source (tracked with nvim config) | `~/AppData/Local/nvim/unreal/NeovimSourceCodeAccess/` |
| Neovim side: pipe server, `UnrealOpen`, focusing, install command | `~/AppData/Local/nvim/lua/config/unreal.lua` |
| Per-project install (untracked) | `<Project>/Plugins/NeovimSourceCodeAccess/` |

Per-project folder layout: real folder, copied `.uplugin`, `Source/` is a **junction** back to the nvim repo.
`Binaries/` and `Intermediate/` stay per project, so projects don't overwrite each other's DLL.
Hidden from the project's git with `/Plugins/NeovimSourceCodeAccess/` in `.git/info/exclude` (local only, never committed).

Install into a project: `:UnrealInstallNvimPlugin [dir]` (current project if no dir), then rebuild the editor target.
Installed so far: MovingCo, SessionSense, SpicyBlueb, VoiceSense, Workshop, DarkSwarm (`C:/Repositories/darkswarm`).

Engine: 5.8 launcher build. Modeled on Epic's `Engine/Plugins/Developer/N10XSourceCodeAccess`.

## Flow

1. Neovim opened inside an Unreal project → `VimEnter` calls `serverstart([[\\.\pipe\nvim-unreal]])`.
2. Unreal calls `OpenFileAtLine` / `OpenSourceFiles` / `OpenSolution` on the accessor.
3. Accessor checks the pipe with `WaitNamedPipeW` (doesn't consume a connection).
4. Pipe exists → runs hidden `nvim --server <pipe> --remote-expr "v:lua.UnrealOpen('<path>', L, C)"`, fire and forget.
5. `UnrealOpen` picks a window (below), sets the cursor (line clamped to buffer length), centers, then raises the terminal.

### Which window `UnrealOpen` uses

Only **file windows** count: not floating (the build menu) and `buftype == ""` (not the build log, terminals, help).

1. A file window already showing the file → switch to it. Checks the current window, then the current tab, then the
   other tabs. Paths compare case-insensitively.
2. Else, the current window is a blank `[No Name]` (fresh Neovim) → edit there, so no empty tab is left behind.
3. Else → `:tabedit` a new tab. Never replaces whatever the cursor happens to be on.

Tested: fresh start, a split already showing the file (jumps to that split), a file not open (new tab), the cursor
in a scratch float (new tab, float untouched), different path casing (reused). Not yet tested against the real `:UnrealMenu`.

## Cases

### Done

- **Neovim open in the project**: file opens at line/column in that Neovim.
- **Neovim not open**: no pipe → accessor launches `wt.exe -d <ProjectDir> nvim "+call cursor(L, C)" <file>`.
  Starting in the project lets `VimEnter` claim the pipe, so later clicks reuse it. Without `wt.exe` on PATH,
  falls back to `nvim.exe` in a new console. A window launched by the foreground editor gets focus on its own.
- **Cursor in a special buffer** (build menu, build log): never opened there; reuses a file window or opens a tab.
- **Splits**: jumps to the split already showing the file instead of replacing the split under the cursor.
- **Focus an already-running Neovim** (Neovim side only, no editor restart needed):
  - `GetConsoleWindow()` returns Windows Terminal's hidden `PseudoConsoleWindow`; its `GW_OWNER` is the real
    terminal window (`CASCADIA_HOSTING_WINDOW_CLASS`). Under the old console host the console window itself is the target.
  - Restores the window if minimized.
  - Windows' foreground lock blocks `SetForegroundWindow` from a background process (tested: returns 0).
    Injecting a zero-distance mouse move with `SendInput` first makes Neovim the last input source, which lifts the
    lock (tested: returns 1, terminal becomes foreground, also from minimized).

### To do

- **Per-project pipes.** One fixed pipe name means a second project's Neovim can't listen, and with two projects
  open the first Neovim gets every editor's requests. Plan: `nvim-unreal-<ProjectName>` on both sides —
  `FApp::GetProjectName()` in the accessor, `.uproject` base name in `unreal.lua`. Needs a plugin rebuild and editor restart.
- **Windows Terminal tabs.** Raising the window shows whichever tab is active. If Neovim sits in a background tab,
  the tab doesn't switch. Possible route: `wt.exe -w <id> focus-tab`, but Neovim has no reliable way to learn its tab index.
- **Two Neovims in one project.** The second one's `serverstart` fails silently (`pcall`); only the first gets requests.
- **New source files.** `AddSourceFiles` does nothing; clangd only learns about files from the New C++ Class wizard
  after `compile_commands.json` is regenerated (`:UnrealRefresh`).
- **`SaveAllOpenDocuments`** is stubbed. Nothing in 5.8 calls it (only the default accessor defines it), so not worth wiring.
- **New projects** need `:UnrealInstallNvimPlugin` once; nothing installs automatically.

## Gotchas found along the way

- On Windows, `nvim --remote-expr` prints its result to the console, not to redirected stdout, so a caller can't
  read the return value through a pipe. To inspect state, have the expression `writefile()` somewhere.
- Include `Windows/WindowsHWrapper.h`, not `<Windows.h>`: raw `Windows.h` defines `GetEnvironmentVariable` as a
  macro and renames `FPlatformMisc::GetEnvironmentVariable` calls. Unreal's wrapper undefines it.
- `FPlatformProcess::CreateProc` doesn't put children in the editor's kill-on-close job (only `ExecProcess` does),
  so a Neovim the editor starts survives closing the editor.
- The Source Code Editor dropdown only lists accessors whose `CanAccessSourceCode()` is true (that's why CLion/10X/VS Code
  can be missing). Ours requires `nvim.exe` on PATH or at `C:/Program Files/Neovim/bin/nvim.exe`.
- `ffi.cdef` throws on a second declaration, so `unreal.lua` wraps it in `pcall` and prefixes its struct names.
