# clangd with Unreal: memory, slowness, shifted colours

Neovim 0.12.5, LLVM clangd 23.1.1, UE 5.8. Measured 2026-12-23 to 2026-12-26 on the home PC.

## Shifted colours, wrong errors, "offset N is invalid for line M" (2026-12-25)

**Cause: a Neovim bug, not clangd.** In `runtime/lua/vim/lsp.lua`, `on_lines` returns true when no client is attached,
which removes the listener. `attached_buffers[bufnr]` stays true, so `buf_attach` never adds it back. An edit made while
clangd restarts therefore cuts that file off: the next clangd gets one fresh copy and then no edits.
Neovim's master branch still had the same code on 2026-12-25.

- Live evidence: `ASS_PlayerCharacter.cpp` had LSP version 55 at changedtick 1507. The other 9 files were current.
  clangd answered in 4 ms, with 301 of 502 tokens misplaced.
- Check: `vim.lsp.util.buf_versions[buf]` far behind `nvim_buf_get_changedtick(buf)`.
- Restarting clangd, `:e` and `:bdelete` + reopen don't repair the file. `:bwipeout` + reopen does.
- Fix, added 2026-12-25: the `keepalive` server in `lua/plugins/nvim-lspconfig.lua`, a small in-process LSP client that
  stays attached to C++ files, so the listener is never removed. Full config + real clangd: 0 misplaced tokens after
  typing during restarts. Fake server: 9 of 9 scenarios in step, against 5 of 9 without it.
- Dead end: external rewrites, CRLF to LF reloads, undo past a reload and `:edit` all stay in step.

## Memory and slow spells

- The generated flags force-include `SharedPCH.UnrealEd...h`. clangd can't share it, so each open file compiles its own.
  Per file: 1.8 GB peak, 31-34 s, about 290 MB on disk. Without it: 0.4-0.8 GB, 8-16 s, 46-122 MB.
  20.7 GB seen with 10 files open.
- Fix, added 2026-12-25: `strip_shared_pch` in `lua/config/unreal.lua` strips the `SharedPCH` `/FI` line from the `.rsp` files in `regenerate_clang_db`, before
  `db_signature`. Files that relied on it then show missing-include errors in clangd (2 of 5 tested).
- `EngineSharedPCH.h` instead is no smaller (288 MB). Lowering `-j` didn't help LLVM's clangd; it does help the build below.
- **LLVM's clangd is the main cause of the huge totals (2026-12-26).** With the shared header stripped and 12 project files
  open, the live process held 16.2 GB (20.6 GB peak) while clangd's own `$/memoryUsage` counted 457 MB. The rest is freed
  memory it doesn't return. Every header rebuild (include edits, saved headers) adds more.
  Same 12 files, then include edits: LLVM 23.1.1 held 4.84 GB after opening and passed a 5 GB cap during the first edit.
  The clangd project's 23.1.0 build held 0.50 GB, 0.53 GB after three rounds of edits, 2.11 GB peak. Opening: 34 s against 28 s.
- **Fix, added 2026-12-26: the clangd project's 23.1.0 build with `-j=3`**, in `lua/plugins/nvim-lspconfig.lua`. It lives in
  `nvim-data/clangd_23.1.0`; a PC without that folder falls back to `clangd` on PATH. Source: github.com/clangd/clangd/releases,
  `clangd-windows-23.1.0.zip`, sha256 `23412a240756a162e7b98a282f36aa2a23a88db5ce16a0cbc4fef7253768c810`.
  The build alone isn't enough: `-j` counts for open files and for the background index separately.
  Full config, copy of scary-shooter, all 21 source files open, 5 GB kill limit:
  - `-j=8`: 4.22 GB while opening, killed at 5 GB when all 11 `.cpp` got an include edit. `-j=4`: 4.57 GB.
  - `-j=3`: 3.54 GB peak for that same edit, 2.96 GB for shared header saves, 0.9-2.7 GB once settled. It drops again after edits.
  - 86 s until all 21 files settled, 24-29 s after a shared header save. 0 misplaced tokens, also after a restart.
  - Not measured: `-j=3` with an empty index (`-j=4` peaked at 2.57 GB there), and a whole working day.
- The 6 errors left in that test are from missing includes that the shared header used to hide, for example
  `ASS_PlayerCharacter.cpp:61` (`USceneComponent`) and `SS_ProjectileSubsystem.cpp:30` (`UWorld`).
- `strip_shared_pch` works in scary-shooter: no `SharedPCH` lines left, most header caches 36-44 MB.
- The bursts of "Request cancelled because the document was modified" in `lsp.log` go back to September; not the cause.
- LLVM's clangd contains rpmalloc and keeps freed memory: 2.0 GB after one file, against 0.35 GB with the clangd
  project's own 23.1.0 build, which is slower (31 s against 22 s).
- Killed clangd processes leave `preamble-*` files in `%TEMP%` (16.9 GB on 2026-12-25).
