# Debugger: dap-dbgeng (patched fork)

Goal: attach nvim-dap to a running Unreal editor with breakpoints, conditions, logpoints, hit counts, hover and
readable Unreal types, without LLDB's memory blowup (see `debugger-lldb.md`). Hard memory cap: 5 GB.

## Pieces

| Piece | Where |
|---|---|
| Adapter fork (C++, CMake + vcpkg) | `~/src/dap-dbgeng`, branch `unreal-fixes`, upstream `github.com/svnscha/dap-dbgeng` v0.3.0 (MIT) |
| Build | `~/src/dap-dbgeng/build.cmd`: finds Visual Studio through `vswhere`, uses its vcpkg, CMake and Ninja, release preset |
| Adapter exe | `~/src/dap-dbgeng/build/windows-x64-release/src/dap-dbgeng.exe` |
| Engine | Windows' own `C:/Windows/System32/dbgeng.dll` (pass `dbgengPath`; the adapter can't find it on its own) |
| Test scripts | `~/src/dap-dbgeng/tools/unreal/` (see "Testing") |
| Neovim side | wired 2026-12-13: `dap.adapters.dbgeng` in `lua/plugins/dap.lua`, `attach_to` in `lua/config/unreal.lua` (see "Neovim integration") |

The adapter runs with no arguments and speaks DAP over stdio. Attach arguments: `processId`, `stopAtEntry`,
`dbgengPath`, `symbolPath`, `sources`, `trace`.

## Why dbgeng

dbgeng (the WinDbg engine) loads a module's PDB only when something needs that module: a stack frame in it, a
breakpoint in it, or a name looked up in it. LLDB opened all 1,000+ PDBs on attach.

## Measurements (DarkSwarm DebugGame editor, adapter private memory)

| Situation | Unpatched v0.3.0 | Patched |
|---|---|---|
| Attach | 0.3 s, 0.03 GB | same |
| First stop at a breakpoint, stack shown | 0.69 GB | 0.13–0.69 GB (depends on modules in the stack) |
| Breakpoint set after attach | hang, 9.7 GB after 9 min, never answered | 0.0–0.1 s |
| Condition false / true | never answered (same hang) | no stop in 6 s / stop in 0.2 s |
| Logpoint `LP TickType={TickType}` | rejected | 31 lines in 5 s, no stops, 0.15 GB |
| Watch on a local (`TickType`) | instant, `PlatformAndInput (0n2)` | same |
| Watch on an unprefixed global (`GEngineIni`) | 25 s, +0.1 GB, all-module search | fails fast unless its module is loaded; `UnrealEditor_Core!GEngineIni` → `"Engine"` in 0.5 s |
| Hover | always empty | `TickType` → `PlatformAndInput (0x2)` in 0.0 s |
| Locals (scopes) | eager tree, `class FString` | 0.1 s, natvis, lazy children, 0.15 GB |
| `ld *` (every module's symbols) | 9.7 GB | aborted at the soft limit (0.71 GB with a 700 MB test limit) |
| Client gone without `disconnect` | editor killed | editor detached and keeps running |
| Clean detach while stopped with breakpoints | 0.3–0.7 s, editor keeps running | same |
| Adapter killed while attached | editor dies | editor survives but frozen (see "Rescue") |

## Root causes found

1. **Bare-path breakpoints search every module.** The adapter set every source breakpoint as `` bu `C:\full\path.cpp:line` ``.
   Once the engine is attached (knows all modules), that makes it load every module's line table to find the file:
   minutes and gigabytes. It only looked fast when set before the attach finished. This was the "conditional
   breakpoint hang"; conditions had nothing to do with it.
2. **`/w "cond"` was redundant.** The adapter already evaluates DAP conditions itself on each hit (`dx (cond)` in the
   hit frame, auto-continue if false), so passing `/w` to the engine only added a second parse.
3. **The `Breakpoint` event callback always returns `DEBUG_STATUS_BREAK`** (`debugger_session.cpp`), overriding the
   engine's own decision. Engine-side `bp ... "gc"` typed in the debug console always stops. DAP breakpoints don't
   need it changed. Not fixed.
4. **Hover is empty on purpose.** `dap_server_evaluate.cpp` answers every `context: "hover"` with `""`.
5. **Variables, watch and hover ignore natvis.** They read values through `IDebugSymbolGroup2`, which shows
   `class FString`. `dx` (the data model) does apply natvis: after `.nvload Unreal.natvis`, `dx GEngineIni` shows
   `"Engine"` and `dx this->SlateWindows` shows `Num=1, Max=4` with expandable elements.
6. **The first "stopped" event is early.** It arrives before the engine has really attached (frame is a bare
   address, module list empty, engine commands fail). The real attach stop in `ntdll!DbgBreakPoint` comes after one
   `continue`. It also stops there with `stopAtEntry: false`.
7. **Kill-on-exit.** A debugger process dying kills its debuggee. `DebugSetProcessKillOnExit(FALSE)` does nothing
   here (it covers kernel32's debug object, dbgeng owns its own). `AddProcessOptions(DEBUG_PROCESS_DETACH_ON_EXIT)` works.
8. **Column breakpoints are impossible.** `llvm-pdbutil dump -l` on DarkSwarm's PDB shows line → address only; MSVC
   writes no column data. Alternatives: function breakpoint on the lambda, step in, instruction breakpoint.
9. **Headers span modules.** Engine headers (`ArrayView.h`, `StringBuilder.h`) have line entries inside DarkSwarm's own
   module, so a breakpoint in a header belongs to several modules. The module guess (patch 1) picks only one.
10. **Clean adapter exit killed attached targets (2026-12-12, lost editor pid 9116).** `terminate_debuggee_on_dispose_`
    defaults to `true` and only kernel attach cleared it. When the client goes away without a `disconnect` request
    (test script crash, Neovim closed), the adapter reads end-of-input, runs its destructor and calls
    `EndSession(DEBUG_END_ACTIVE_TERMINATE)`. Patch 4 (detach on exit) only covers the adapter being killed.
    Fixed by patch 6.
11. **The data model evaluator is plain C++, not `dx`.** `EvaluateExpression` rejects `@$curframe` ("Expected
    expression"), `Debugger.Sessions` ("Unable to bind name", even with the root namespace as binding object) and
    `Module!symbol` ("Unexpected token at '!GEngineIni'"). `dx` rewrites those itself.
12. **Evaluating a name the frame can't bind searches all symbols.** Evaluating each local by name made one `scopes`
    request run 4 CPU-minutes in `dbghelp!SymEnumSymbolsExW` + name undecoration (memory flat at 0.6 GB). Some local
    (compiler-made names like `__CsvProfilerStat1626` are suspects) missed the frame lookup and fell back to a global
    search. Locals must come from `Debugger.State.DebuggerVariables.curframe.LocalVariables` walked by key, never by
    name. Hover of an unknown word (`g`) costs ~1.5 s for the same reason.
13. **Unloading symbols on a live Unreal target cannot be undone (2026-12-12).** `.reload /u` drops the modules;
    `.reload` does not bring them back, `.reload /s` does but with export symbols only ("Unable to verify timestamp"),
    and so does `.reload name=base,size,ts`, `ld`, `.reload /f`, with or without `SYMOPT_LOAD_ANYTHING`. Unreal
    zeroes PE timestamps (`Timestamp: unavailable (00000000)`); at attach the PDB matched through the load event's
    file handle, which a reload doesn't have. So the memory guard aborts work instead of unloading.
14. **A breakpoint in a file no loaded module owns still takes the bare-path search (2026-12-13, stress test).**
    `guess_owning_module` finds nothing for `C:\nope\missing.cpp`, so `set_source_breakpoints`
    (`debugger_session_breakpoints.cpp:159`) sends a bare `` bu `path:line` ``. The engine reads every module's line
    tables: 1.0 → 3.65 GB over ~4 min, CPU pegged, every later request queued behind it (disconnect included).
    `SYMOPT_NO_UNQUALIFIED_LOADS` does not cover line lookups. The 4 GB watchdog never fired before the adapter was
    killed. Real-world triggers: a breakpoint in a plugin whose module isn't loaded yet, or in a file outside the
    engine and project.
15. **A watch falls back to running the text as an engine command (2026-12-13).** `dap_server_evaluate.cpp:178-181`:
    when the data model and the symbol group both fail, a watch runs `.frame N;<text>`. A watch of `bc *` cleared
    every breakpoint. `g`/`p`/`t` are blocked by `is_execution_control_command`; nothing else is.
16. **An adapter killed while the editor is stopped at a breakpoint crashes the editor later (2026-12-13, lost test
    editor pid 14820).** The stopped thread is inside a breakpoint exception the kernel is waiting for the debugger to
    answer. When the debugger dies the answer never comes; after the threads are resumed (rescue, below) the exception
    is unhandled: crash `0x80000003` at `FSlateApplication::Tick+0x104` (the test line), read from the editor's
    minidump with the adapter's `dumpFile` attach. The rescue only works for a pause stop. Cause this time: Claude
    Code's `TaskStop` on the test script kills its process tree, adapter included.
17. **Client gone while the editor runs → adapter stays attached (upstream bug, 2026-12-13).** `~dap_server` calls
    `dispose_debugger_session()`, which queues teardown on the engine thread (`dispatcher_.invoke`). That thread is
    inside `WaitForDebugEvent` while the target runs, so teardown waits for the editor's next debug event. The
    adapter logs "dap-dbgeng exiting" and then sits there still attached (stacks: thread 1 in
    `ntdll!ZwWaitForDebugEvent`, main thread on a condition variable). The `disconnect` handler avoids this by calling
    `session.interrupt()` first (`dap_server.cpp:344-356`); the destructor path doesn't. A breakpoint hit in that
    window freezes the editor with nobody to resume it. Proof: `DebugBreakProcess(editor)` made the stuck adapter
    exit at once, editor kept running.
18. **`continue`/`pause` reject a thread id that has exited.** `dap_server_continue.cpp:33` calls
    `set_current_thread(thread_id)` before `continue_()`; a dead id fails with "Could not resolve engine thread id"
    even though the response says `allThreadsContinued`. A pause stop names the injected break-in thread (alive
    during the stop, gone after), so a client that reuses an old id gets stuck. nvim-dap uses the latest stop's id,
    so it's low risk there.

## Fork patches (`~/src/dap-dbgeng`, branch `unreal-fixes`)

1. **Module-qualified breakpoints**: `debugger_session_breakpoints.cpp`, `guess_owning_module`. Walks the file's
   folders from the deepest up; the first loaded module named `<folder>` or `*_<folder>` wins
   (`Runtime/Slate/...` → `UnrealEditor_Slate`, `Source/DarkSwarm/...` → `UnrealEditor_DarkSwarm`). Runs `ld <module>`
   then `` bu `module!path:line` ``. No match or no modules yet → old bare-path behavior.
2. **No `/w`**: same file; conditions are only evaluated by the adapter on hit.
3. **Logpoints**: `dap_server_set_breakpoints.cpp` accepts `logMessage`; `dap_server.cpp`
   `try_auto_continue_conditional_breakpoint_hit` checks the condition, then formats `{expr}` (watch formatting via
   `get_local_value`, `{{`/`}}` literal), sends an output event and auto-continues. `supportsLogPoints = true`.
4. **Detach on exit**: `debugger_session_execution.cpp` `wait_for_event` calls
   `client_->AddProcessOptions(DEBUG_PROCESS_DETACH_ON_EXIT)` after each `WaitForEvent`.

5. **Data model values** (`debugger_session_model.cpp`, commit `9628a1a`): locals, watch, hover, logpoint `{expr}`
   and variable expansion read through `IDataModelManager` / `IDebugHostEvaluator2`, so natvis applies.
   - Locals: `Debugger.State.DebuggerVariables.curframe` walked by `GetKeyValue`, then its `Parameters` and
     `LocalVariables` keys (parameters first). Never evaluated by name (root cause 12).
   - `Unreal.natvis` is `.nvload`ed from `<engine>/Engine/Extras/VisualStudioDebugging/` (found from any module under
     `\Engine\Binaries\`) on first use; more files via `DAPDBGENG_NATVIS` (`;`-separated).
   - Children are read on expand (`variable_container_kind::model`, one handle per value, dropped on resume).
     Pointers expand to their target. Visualized objects get a `[Raw View]` child. Capped at 1000 children.
   - `Module!sym` → `ld Module`, prefix dropped (root cause 11).
   - Hover evaluates expressions only, never engine commands. Watch falls back to the old symbol-group path.
   - Verified on editor 3736: scopes 0.1 s, 12 locals with `TickType = PlatformAndInput (0x2)` first, types unescaped
     (`TGuardValue<bool,bool>`); watch `UnrealEditor_Core!GEngineIni` → `"Engine"` (FString), `this->SlateWindows` →
     `Num=1, Max=4` expanding to `[0]` + `[Raw View]`; adapter 0.15–0.31 GB.
6. **Detach on dispose** (commit `9628a1a`): `attach_process_native` sets `terminate_debuggee_on_dispose_ = false` and
   `detach_debuggee_on_dispose_ = true`; the destructor calls `EndSession(DEBUG_END_ACTIVE_DETACH)`.
7. **Hit counts** (`util/hit_condition.h`, commit `9628a1a`): Visual Studio rules. `N` / `== N` stop on the Nth hit
   only; `>= N`, `> N`, `< N`, `<= N`; `% N` every Nth. Counted after the condition passes; counts restart when the
   file's breakpoints are sent again. Invalid text → unverified with a message. Verified: `30` stopped on the 30th
   hit (4.6 s) and not again; `% 10` logpoint printed 3 lines vs 30 for a plain one.
8. **Memory cap** (`debugger_session_memory_guard.cpp`, `main.cpp`, commit `5d9e423`):
   - `SYMOPT_NO_UNQUALIFIED_LOADS`: unbindable names search loaded modules only. Memory flat for `GWorld` with
     Engine's symbols not loaded.
   - Watchdog, soft limit 4096 MB (`DAPDBGENG_MEMORY_SOFT_MB`): above it, `SetInterrupt(DEBUG_INTERRUPT_EXIT)` aborts
     the engine operation in progress (not while waiting for the target); fires again only after 256 MB more growth.
     Test with 700 MB: `ld *` aborted at 0.71 GB after 12.7 s, then hover worked. Before: 9.7 GB.
   - Job object hard cap 5120 MB (`DAPDBGENG_MEMORY_CAP_MB`). Confirmed applied ("Memory cap 3000 MB" in the log);
     never driven into on purpose. Hitting it fails allocations inside the engine, likely crashing the adapter.
9. **Stress-test fixes** (2026-12-13, commit `7a39902`, see root causes 14–18):
   - Unknown-file breakpoints: `set_source_breakpoints` skips the bare `bu` when no module is guessed and more than
     64 modules are loaded (`kMaxModulesForBareSourceSearch`); the breakpoint comes back unverified with "No loaded
     module matches this file's folders…". 0.0 s instead of 4+ min and 3.6 GB. Trade-off: a breakpoint set before
     its plugin module loads stays unverified until set again.
   - Shutdown while running: `~dap_server` calls `interrupt()` before `dispose_debugger_session()` when the target
     runs (user-mode only), like `disconnect` does. Adapter now exits with code 0 and the editor keeps running.
   - Watch / clipboard never run their text as an engine command; the error is the data model's message. A watch
     with no frameId is an error. Engine commands go in the Debug Console (repl).
   - `continue` ignores a thread id it can't select (it resumes all threads anyway). Pause/continue 20/20.
10. **UTF-8 output** (2026-12-14, root cause 27; written on the work machine, not yet built or tested there):
   - `debugger_session.cpp` `ansi_to_utf8`: engine output goes from the ANSI code page to UTF-8 before it becomes an
     output event (pure-ASCII text passes through untouched).
   - `dap_server.cpp` `frame_message` and `dap_trace_recorder.cpp`: `dump` with `error_handler_t::replace`, so any
     other engine string that isn't UTF-8 (symbol names, command output) becomes U+FFFD instead of ending the adapter.
   - Test `FrameMessage.ReplacesInvalidUtf8InsteadOfThrowing` in `tests/dap/dap_server_tests.cpp`.
11. **Logpoints out of the Breakpoint callback** (2026-12-14, step 1 of the function-call design below):
   - `try_auto_continue_conditional_breakpoint_hit` no longer formats the message or sends `g` for a logpoint: it
     stores `pending_logpoint_id_`, sets `skip_next_break_hit_event_`, and the callback returns BREAK as usual.
   - `wait_for_session_event_loop` (`dap_server_session_events.cpp`) calls `try_log_pending_logpoint_and_resume` after
     each `WaitForEvent`: it clears the skip flag, formats and sends the line, `reset_suspended_state`, `continue_`.
   - It **always** resumes, even when a pause or a breakpoint update arrived during the hit. A first version took the
     logpoint's break as theirs; their interrupt's own break-in thread then raised `0x80000003` later, as a stray
     "Paused on exception 0x80000003" or after detach (killing the target). Measured, then removed.
   - The stop-reporting body of `on_break_hit` moved into `report_break_stop()` (no behavior change).
   - Conditions and hit counts still evaluate in the callback (root cause 26 work).
   - Same day, `8a213cf`: `request_interrupt()` lets a pause/update claim a silent stop (see the editor test below).
12. **Conditions and hit counts out of the callback too; `??` fallback** (2026-12-15, root cause 26 work):
   - The Breakpoint callback (`try_auto_continue_conditional_breakpoint_hit`) only records any hit with a condition, hit
     condition or log message (`pending_hit_id_`, silent-stop window) and lets the engine break. No evaluation and no
     `g` inside the callback any more.
   - `try_handle_pending_hit_and_resume` (wait loop): condition → hit count (counts only passed hits) → log or stop
     (Visual Studio's order). A stop becomes an ordinary "Paused on breakpoint N." (`set_pending_stopped_event` +
     `report_break_stop`); a skip resumes with `continue_()` unless a pause/update claimed the stop.
   - `try_evaluate_conditional_breakpoint`: `dx (cond)` first; if no true/false, `?? (cond)` (C++ evaluator), which
     compares an enum with a number where `dx` doesn't (`TickType == 99` broke every hit, editor run 2).
   - `auto_continue_after_hit` removed (no callers).

14. **Silent freeze after a swallowed int3, and lost interrupts** (2026-12-15, fixes patch 13):
   - Cause: answering `GO_HANDLED` in the Exception callback doesn't overrule dbgeng's own filter for `0x80000003`
     (`bpe`). The engine broke, `on_break_hit` had no reason to report, so the server marked the target stopped and
     sent nothing. Applied to late hits and to engine break-ins we swallow.
   - `leave_int3_to_the_callback()` runs `sxd bpe` after attach and launch, so only the callback decides. Probe: 0 stops
     in 60 late hits, 19 of 25 without it. Real `__debugbreak` still stops (the callback answers BREAK).
   - Even so, dbgeng can stop on a swallowed **break-in** while several interrupts are outstanding. `wait_for_event`
     sees that (`stopped_on_swallowed_int3_`) and resumes with `GO_HANDLED`. During a step it's shown as a stop
     instead, because resuming would lose the step (not seen in a test).
   - **Lost interrupts**: now and then a `SetInterrupt` never becomes a break-in, and a breakpoint edit waited
     forever. Cause unknown: not the start of `WaitForEvent` (probe, 180 of 180 arrived). `resend_lost_interrupt`
     (watchdog thread) sends another after 500 ms; 2 of 2 lost ones recovered. Likely also the "~43 s rounds" of
     `d1check.py`: two 20 s request timeouts plus the normal 3-4 s.
   - After a `WaitForEvent` timeout (attach's 30 s wait, the detach drain) the status is set back to GO.
   - Callers checked: main wait loop, attach, launch, dump, kernel (untouched, no swallowing there), detach drain.
   - Tests: `tools/unreal/stray-int3/latehit.py` (still running, pause works, new breakpoint hits after every round),
     final build: 179 rounds, 298 late hits, 51 extra break-ins continued, 35 real `__debugbreak`, all pass; unit
     tests 119/119 (16 skipped); `i3test.py` 4 scenarios alive after detach. Editor (frames must advance, read from
     `GFrameCounter`): `mt_condition` 3/3 valid runs (a 4th ran while the editor was still loading, not counted),
     `log_then_break`, `pause_while_logging`, `detach_while_logging`, `multithread_log` pass. **No late hit happened in the editor.**
   - Seen once in about 70 `__debugbreak`s across the runs: the same one reported twice, 2 ms apart. A second continue clears it.
15. (2026-12-15, fork `238cee1`) **Call engine** (step 2 of function calls). `debugger_session::call_function` runs a function on the thread
   stopped at a breakpoint and puts the thread back. **No user syntax yet**: only a test hook, off unless the adapter is
   started with `DAPDBGENG_TEST_CALLS` set (`{$call module!function returns i:1 d:2.5 f:0.25 p:module!variable}`).
   - Code: `util/call_stub.h` (machine code), `debugger_session_calls.cpp` (engine), `dap_server_calls.cpp` (what a
     logpoint prints). Design as in "Call engine research and probe". Calls in one message run after its other expressions.
   - Limits are constants in `debugger_session_calls.cpp`: `kCallFreezeMs` 100 (other threads frozen), `kCallLimitMs` 5000
     (total, freeze included), `kCallSliceMs` 50, `kMaxCallSlots` 8 calls out at once.
   - Prints `<call failed: access violation>` (or `C++ exception`, `fast fail`, `__debugbreak, ensure or check`, `still running`,
     `interrupted`), `<call disabled: crashed earlier>` until the breakpoint is edited or a new session starts,
     `<call skipped: earlier call still running>`.
   - A pause, breakpoint edit or disconnect ends the wait at once (`interrupted`); the call itself runs on and its thread is
     restored in the Exception callback, without a stop. Same when another thread hits a **plain** breakpoint, a real
     `__debugbreak` or a crash during a call: that stop is shown. Logpoints and conditions hit during a call are
     **skipped**, counted in the adapter log only (`breakpoint hits skipped N`). So is any breakpoint inside the called function.
   - The stack shows `[function call made by the debugger]` between the called function and the user's code.
   - Refused, with a reason: dumps, remote and 32-bit targets, shadow stacks, no `NtCreateThreadStateChange` (before
     Windows 11), more than 4 arguments, a thread not stopped at one of our breakpoints.
   - Bugs found by the tests: dbgeng's `GetThreadContext` clears the floating-point flag in `ContextFlags` (float arguments
     were lost); an interrupt sent while the engine's status is BREAK is lost (now sent after the resume); an engine interface
     released after `dbgeng.dll` was unloaded (disconnect never answered); a pause during the one-time stub
     registration turned calls off for the session; a Toolhelp thread snapshot took 35 ms per call (it walks every process; now
     the engine's own list).
   - Tests (`tools/unreal/call-engine-probe/calltest.py`, registers checked after every hit): values, crashes, 5 s limit, never
     returning, pause, edit, detach, plain breakpoint and `__debugbreak` on another thread, speed. Stress, seeds 2 and 3 on the
     final code: 334 pauses = 334 stops, 489 of 489 left-running calls restored, no corrupt register. 441 calls in 4 s.
     Editor: `FMemory::Malloc` every frame (444 calls) and from many threads (1580 calls in 8 s), a `UE_LOG` call (48
     logpoint lines = 48 lines in the editor's log), pause and detach in the middle of a 2 s game thread call;
     `log_then_break`, `mt_condition`, `pause_while_logging` still pass. `latehit.py` passes (27 late hits).
   - A left-running call's time stretches when other hits stop the target a lot (7 s sleep: back after 9.2 s).
   - A thread restored by a left-running call stands on the breakpoint again, so its hit can be logged a second time.
   - Not tested with the adapter: killing it during a call (the probe lost 2 of 8 targets, and 4 of 4 with the breakpoint
     still armed); more than 8 calls out.
   - Unit tests: 125 pass, 16 skipped. The 16 (`DebuggerSessionIntegration.*`, one `DapServerLive`) want the Windows SDK
     debuggers' `dbgeng.dll`, not installed here, and the programs in `test-targets/`, which the `dap-dbgeng-tests` build target leaves out.
     They pass (141 of 141) after a full build with `DAP_DBGENG_WINDBG_PATH=C:\Windows\System32\dbgeng.dll`. Run them that way from now on.
16. (2026-12-16, fork `1d5198f`, `d100ff5`) **Function calls by name in logpoints** and a **crash log** for the adapter itself. See "v1: calls by name
    in logpoints" and "The adapter crash under fast breakpoint edits" below. New file the adapter needs: `msdia140.dll` next to the exe.
17. **Steps survive hits that don't stop** (2026-12-16): `debugger_session_step.cpp`, `util/step_plan.h`. See "Steps lost to silent hits".
18. **Detach ends within about 2 s** (2026-12-16): `drain_late_hits_before_detach` counts only int3s and stops, and a timer ends the wait.
19. **Most repeated hits are dropped** (2026-12-16): `debugger_session_repeats.cpp`. 16,000 lines in three minutes (free running, stepping, pausing),
    2,700 repeats dropped, **0 real hits lost**; editor session 204 of 204 steps right, 514 dropped. The rest: open issues.
20. **Struct fields can be set and locals have an address again** (2026-12-16, fork `c3928ce`). Both were broken by patch 5's move to the data model
    (`9628a1a`, 2026-12-12) and nobody noticed for four days, because the replay tests skipped themselves: their sample programs weren't where the recordings look.
    `setVariable` on a field ran the register command, `r id=43`; a field named like a register would have overwritten the register. The test build now puts the
    programs in place. **Lesson: a skipped test is not a passed one; read why it skips.**
21. **Rules for inlined helpers** (2026-12-16): `inlined_rules.cpp`. See "Rules for inlined helpers".
22. **No target left frozen after a pause** (2026-12-16, fork `7c20849`, `fa0e2eb`): no `SetInterrupt` race any more. See "Editor frozen after a pause and continue".
23. **A hit doesn't repeat during a break-in** (2026-12-16, fork `178f87c`, `14dff39`): `util/break_in_repeats.h`. See "A hit repeats while a break-in is outstanding".

### Root cause 26 work (2026-12-14/15): a skipped hit drops a step in progress

**Found, deterministic.** `fn.exe` (scratchpad `fn/stepcond.py`): stop on `Work(t);` (line 32), step over it, with a
breakpoint inside `Work` (line 21) that the adapter skips. Expected "Step completed" at 33.

| Inner breakpoint | Old adapter (`g` in the callback) | Note |
|---|---|---|
| none | Step completed @33 | correct |
| condition false / logpoint / hit count not reached | **Paused on breakpoint @32 (next loop)**, 6/6 | the step is dropped, the program runs freely |
| condition true | Paused on breakpoint @21 | correct |

Microsoft's `gc` docs: `g` always resumes freely, even when stepping; `gc` resumes "in the same fashion" the
breakpoint was reached. Matches the user's crash pattern (conditional breakpoint stop, then Step Out).

**WinDbg's own `cdb` (WinDbg 1.2612, launched and attached):** breakpoint command `gc` → step ends at 33 (correct);
`bp /w "cond"` → 33 (correct); command `g` → 32 (dropped); plain → 21 (stops).

**Tried inside the adapter, none fixed it:**

| Resume method for a skipped hit | Step over result |
|---|---|
| `g` from the wait loop (after a full break) | dropped (@32) |
| `gc` from the wait loop | continues but ends **inside the callee** (@22): `gc` repeats a line step from where the hit was |
| callback returns `DEBUG_STATUS_GO`, no command | dropped (@32); also all 3 logpoint edits on `target_mt` timed out (20 s), against 0.01 s with the wait-loop design. Rejected |
| `gc` executed inside the callback, return `NO_CHANGE` | inconsistent: dropped, or ended at @21 |
| engine breakpoint command `gc` (`bu loc "gc"`), callback returns `NO_CHANGE` to skip / `BREAK` to stop | stops at @21 reported as "Step completed" (`.lastevent`: "Hit breakpoint 1"). The command runs (`.echo` in it printed) but the engine still broke. Rejected: it makes a false condition *stop* during a step |

Same results on the System32 engine and WinDbg 1.2612's engine through the adapter, so the difference from `cdb` is
in the adapter, not the engine version. Not yet explained: why the breakpoint's own `gc` command keeps the step under
`cdb` but not under the adapter (candidates: our event callbacks' return values or `ChangeEngineState`
handling interfering with the engine's step state). Next idea, untested: track the user's step in the adapter and,
on a skipped hit inside a deeper frame, finish it ourselves (run to the step frame's return address, then re-issue
the original step), or use `bp /w` for pure conditions.

Kept for now (patch 12): everything decided in the wait loop and resumed with `g`, so the step gap is unchanged from
before, but there's no command inside the callback and edits/pauses stay robust.

`target_mt` with patch 12: conditions 6 runs, logpoints 4 runs: no `CORRUPT` (no thread resumed one byte past a
breakpoint); logpoint edits 0.01 s; dead after detach in 5 of 10 (the multi-thread late-hit family, also seen in
every earlier version: 3/12 old, 2/8 patch 11).

**Disconnect hang (found 2026-12-15, fixed same build):** disconnect, and the adapter's destructor, still called
`session.interrupt()` directly. A disconnect during a slow hit decision (a logpoint whose `{expr}` fails takes ~4 s
per hit) was lost; the adapter sat at 0 % CPU with no reply. Both now call `request_interrupt()` (claims the stop).
The wait loop also holds `silent_stop_gate_` through `continue_()`, so an interrupt that misses the claim lands on a
target already set to run. After the fix the same disconnect answered in 4.3 s.

**Editor test, patch 12 (2026-12-15, editor pid 2052, `edtest.py`, ~20 min, 3 runs):**

| Scenario | Result |
|---|---|
| cond_true_rip: true condition, 10 stops, rip at breakpoint, Step Out every 3rd | PASS |
| cond_false_run: `TickType == 99` for 15 s, then made true while running | PASS: no stops, then stopped at once (fallback works) |
| hit_count: 25, then `% 10` × 6 | PASS |
| step_over_skipped: step over `TickTime()` with a false condition inside | known gap seen: ended "breakpoint" at 1655 (next frame), not step at 1658 |
| condition_and_log: false condition at 1631 + logpoint at 1648 | stops correct; logpoint `{TickType}` fails at 1648 (optimized out) so 2 lines/10 s; disconnect hang above, fixed |
| log_then_break, step_out_near_log, edit_while_running, slow_eval_edits, pause_while_logging, multithread_log, detach_while_logging, log_hot | PASS (all twice or more) |
| mt_condition: false condition on SleepNoStats (many threads), pause ×2, clear while running | **FAIL 3/3**: stray "Paused on exception 0x80000003" after clearing (two `Break instruction exception` events from engine break-in threads right after the update's `setBreakpoints`). Third run: **editor died after detach** (exit 0x3, no crash in its log). multithread_log (same line, logpoint) passed 3/3 |

Lessons from the run:
- First run used conditions at 1640: that stop is inside inlined `GetDeltaTime`, where `TickType` is optimized out
  ("Unable to read memory at <Unavailable>"). A condition that can't be evaluated stops by design, so 1640 made a
  "true condition" pass by accident. Conditions moved to 1631.
- In this engine build, `TickType` reads at 1631 but not at 1648.

**Why the editor died (crash report `Saved/Crashes/UECC-Windows-AFB845F1…_0000`, read 2026-12-15):** unhandled
`0x80000003` on thread "FAsyncWriter_DarkSwarm" at `UnrealEditor_Core!FWindowsPlatformProcess::SleepNoStats+0`, the
mt_condition breakpoint's address. The dump shows the original byte (`0f`) there, so the thread hit our `int3`, the
event was still queued when the adapter removed the breakpoint and detached, and it was delivered with no debugger.
Unreal's crash handler then exited with code 3. This is the late-hit family, not an engine break-in thread. Stray stops
in the scenario logs come from many threads, the GameThread (`1634`) included, so most are late hits too (the logs
have no addresses to split them).

**Stray int3 classification, step 1 (2026-12-15, logging only, `target_i3.exe` = target_mt plus a worker that runs
`__debugbreak()` when `debugbreak.flag` appears; scratchpad `i3/i3test.py`).** The adapter logs one line per
first-chance `0x80000003` that dbgeng sends to the Exception callback (live breakpoints come as Breakpoint events):
`int3 <kind> tid at rip± byte live adapter_bp ret stop_wanted interrupts_sent -> stop|continue`.

| Kind (`util/stray_break.h`) | Seen in 6 runs | RIP vs address | How it's recognized |
|---|---|---|---|
| late-hit | 7 (only in runs that cleared a logpoint while 4 threads hit it) | +0 | address in the adapter's set of breakpoint addresses, not live, byte is the original (`0x48`) |
| engine-break-in | 1 per attach (`interrupts_sent=0`), 1 per pause/update (`stop_wanted=true`) | +0 | at `ntdll!DbgBreakPoint`, return address `ntdll!DbgUiRemoteBreakin` |
| user-int3 | 1 per `__debugbreak` | +0 | anything else; stopped at `BreakWorker` line 55, Continue printed `AFTER_DEBUGBREAK` |

- RIP equals the int3 address for all three, so continuing a late hit as handled reruns the original instruction. No
  RIP rewind needed.
- No *extra* engine break-ins showed up on target_i3: every one had a pause/update waiting, except the attach's own.
  The attach break-in arrives before anything is "waiting", so `stop_wanted_` must start true and clear on the
  first reported stop, or the swallow rule eats "Paused after attach".
- Break-in rule chosen: the planner's simple rule (swallow a `DbgUiRemoteBreakin` break-in only while no stop is
  wanted), not interrupt counting. Counting isn't needed: no extras were seen, and the simple rule has no state
  to drift.

13. **Stray int3 handling and detach drain** (2026-12-15, D1, patch 13):
   - `util/stray_break.h`: pure `classify_int3` / `should_swallow_int3` (8 unit tests). Late hit → continue handled.
     Engine break-in → continue only when no stop is wanted. User int3 and live breakpoints → stop.
   - `debugger_session::handle_stray_int3` (Exception callback, user mode, first-chance `0x80000003`) gathers the
     facts and logs the `int3 …` line, always at info level. The set of breakpoint addresses fills from
     `get_breakpoint_states`, the Breakpoint callback, and before every `bc`.
   - `stop_wanted_` (dap_server): set when `request_interrupt` really sends `SetInterrupt`, cleared on any reported
     stop. The first engine break-in of a session (the attach's) always stops. Setting `stop_wanted_` at wiring
     time was tried first: something reported a stop before the attach break-in, cleared it, and the attach never
     stopped (adapter hung, harness timed out).
   - `drain_late_hits_before_detach` (`debugger_session_command.cpp`), after `bc *`: `g` +
     `WaitForEvent(200 ms)` until a quiet 200 ms (2 s cap). Every stop during the drain is logged and continued.
     Then `DetachProcesses` on the running target. Versions tried on target_i3:

     | Drain version | target_i3 alive after detach |
     |---|---|
     | `g` 200 ms, then a second `SetInterrupt` to detach stopped | 7/7, but the break-in never arrived ("gave up after 2 s", +2 s per detach) |
     | `g` 200 ms, detach at any stop | **3/6 dead `0x80000003`**: a real `__debugbreak` firing at detach, or the disconnect's own break-in, stopped the drain and was left pending |
     | `g` 200 ms, continue every stop until quiet (kept) | **9/9 alive**, incl. 3 with a `__debugbreak` firing during detach (`AFTER_DEBUGBREAK` printed) |

   - Decision (planner left it to me): a real user int3 during the drain is continued, not detached at, because
     detaching at it killed the target. The `detach drain:` log line records it.

**D1 tests (2026-12-15):**
- Unit tests 119/119.
- target_i3, 9 runs of the kept build: late hits continued 9×, user `__debugbreak` stopped every time (`BreakWorker`
  line 55) and Continue worked, pause overlapping the int3 → the int3 stop (once the pause request itself failed,
  as the target was already stopped), no CORRUPT, alive 10 s after every detach.
- Editor (pid 8644, DebugGame), 10 s check after each detach: mt_condition 3/3 PASS (last with a 15 s check), no
  stray stops (was 3/3 FAIL + an editor death). cond_true_rip, cond_false_run, hit_count, log_then_break,
  detach_while_logging, multithread_log, pause_while_logging all PASS, editor responding after every detach.
- The editor runs logged no late hits (only wanted engine break-ins, 1 per attach/pause/update). So the editor proves
  survival and no regression; the late-hit path itself is proven on target_i3.
- Cost: each detach that had breakpoints takes ≥ 200 ms more.

**Open, for the planner:** stray engine break-ins after a breakpoint update with many threads hitting a conditional
breakpoint, which can kill the editor after detach. Candidate fix: count interrupts the adapter sent; an
`0x80000003` in `ntdll!DbgBreakPoint` on a break-in thread with no interrupt outstanding is continued silently
(`gh`), and detach waits until outstanding break-ins have drained.

## Neovim integration (2026-12-13)

User guide: `debugging-guide.md`. What the config does and why, each verified from a headless Neovim
(`nvim --headless -c "luafile …"` in the DarkSwarm folder) against a live editor:

| Piece | Where | Why |
|---|---|---|
| `dap.adapters.dbgeng`, `disconnect_timeout_sec = 15` | `dap.lua` `config` | adapter exe; nvim-dap kills the adapter when disconnect isn't answered in time |
| Attach `type = "dbgeng"`, `processId`, `stopAtEntry = false`, `dbgengPath` | `unreal.lua` `attach_to` | no `initCommands`: the adapter loads `Unreal.natvis` itself |
| `listeners.after.initialize["unreal_hover"]` sets `supportsEvaluateForHovers = true` | `dap.lua` | see root cause 19 |
| `listeners.after.event_stopped["unreal_attach_break"]` continues the first stop if it's `0x80000003` | `dap.lua` | the attach break; uses `session:request("continue")`, see root cause 20 |
| Exit hook on `ExitPre` (was `VimLeavePre`), waits 20 s | `unreal.lua` | see root cause 21 |
| `<leader>dH` hit count, `<leader>dl` logpoint, `<F6>`/`<leader>dp` pause with a thread id | `dap.lua` keys | pause without an id opens a picker of ~90 threads |
| F11 unbound in Windows Terminal (`"id": null, "keys": "f11"`) | WT `settings.json` | WT used F11 for fullscreen |

Verified: attach 9 s (`:UnrealAttach` → running, attach break auto-continued); `<leader>dH` 20 → stop after 3.1 s;
hover widget `TickType` → `PlatformAndInput (0x2)`, `bc` refused, breakpoint kept; `<F6>` → pause stop, no
picker; `:UnrealDetach` → editor running; quitting Neovim while running or stopped at a breakpoint → detached in
0.7 / 1.5 s, editor running, no extra suspend count.

19. **The adapter reports `supportsEvaluateForHovers = false`** (upstream default, never changed). nvim-dap's hover
    widget (`widgets.lua:406`) and dap-view's hover (`hover/eval.lua:17`) then use context `repl`, which runs the
    word under the cursor as a debugger command. Fixed on the Neovim side; the clean fix is setting
    `supports_evaluate_for_hovers = true` in `dap_server_initialize.cpp`.
20. **nvim-dap handles a stop asynchronously.** In `listeners.after.event_stopped`, `stopped_thread_id` isn't set
    yet, so `dap.continue()` opens its "Session active, but not stopped" menu (`dap.lua:1162`). In a headless test
    that menu blocked Neovim for 4 minutes with the editor stopped. `session:request("continue")` is safe: nvim-dap
    drops its own stop handling when the thread resumes (`session.lua:778`).
21. **nvim-dap's `ExitPre` hook kills attached adapters after 0.1 s** (`dap.lua:1377`: it overrides
    `disconnect_timeout_sec = 0.1`). Detaching from a running editor takes ~0.7 s, so the kill lands between the
    break-in and the detach and leaves every editor thread one suspend count deeper: frozen editor after every
    Neovim exit while attached. Reproduced 85 threads at `Suspend: 2`; with the hook on `ExitPre`
    (created before nvim-dap loads, so it runs first): `Suspend: 1`, editor running. Lost (frozen) test editor
    pid 3736 this way, six runs deep, game thread at the breakpoint.

22. **Game-module breakpoints rejected in DebugGame (2026-12-13, found by the user, caused by patch 9).** A DebugGame
    editor loads the game module as `UnrealEditor-DarkSwarm-Win64-DebugGame.dll`, which dbgeng names
    `UnrealEditor_DarkSwarm_Win64_DebugGame`. `guess_owning_module` matches a folder (`DARKSWARM`) only as the whole
    name or a `_DARKSWARM` suffix, so `Source/DarkSwarm/Subsystems/DS_BlueprintGameplaySubsystem.cpp` finds no
    module. Before patch 9 that fell back to the slow bare search (which worked, slowly); since patch 9 it's
    rejected with "No loaded module matches…". The stress test only used an engine file (engine modules have no
    config suffix in a DebugGame editor), so it missed this. **Fixed in `9059cf1`**: `_Win64_<Config>` is stripped
    before matching. Verified: `DS_BlueprintGameplaySubsystem.cpp:91` verified in 1.2 s.

23. **The adapter stops on every first-chance exception except C++ EH (2026-12-13, user's first real session).**
    `debugger_session.cpp:88` `Exception` returns `DEBUG_STATUS_BREAK` for anything but `0xE06D7363`. Unreal names
    threads with `RaiseException(0x406D1388)` (the MSVC thread-naming exception) when a debugger is present, and
    catches it itself, so starting PIE stops in `KERNELBASE!RaiseException+0x8A`. Seen in the headless tests too
    (`<F6>` once reported "Paused on exception 0x406D1388"). Visual Studio reads the name and passes it on. **Fixed in `9059cf1`**:
    a first-chance `0x406D1388` returns `DEBUG_STATUS_GO_NOT_HANDLED`. Verified with a small program that raises
    and catches it every 200 ms (scratchpad `tn/threadname.cpp`): 30 raised in 6 s, no stops. Not yet seen in PIE.
24. **Locals in a frame without symbols shows "The variables request requires a positive variablesReference."**
    `scopes` returns a Locals scope with `variablesReference = 0` for frames like `KERNELBASE!RaiseException`;
    dap-view requests it anyway and shows the error. **Fixed in `9059cf1`**: a scope with nothing to read is left
    out. Verified: a pause stop at `ntdll!DbgBreakPoint` lists only Registers.

25. **Breakpoints that exist before attaching blow up the adapter (2026-12-13, user's editor 392).** nvim-dap sends
    every saved breakpoint between `attach` and `configurationDone`, while dbgeng is still at "wait with pending
    attach" and no module is loaded. `guess_owning_module` finds nothing, and `get_modules().size()` is 0, under the
    64-module limit from patch 9, so the breakpoint goes out as an unqualified `bp` and comes back verified. dbgeng
    then tries it against each of the ~850 modules as they load: the adapter's dispatcher was busy for 100 s (a
    second `setExceptionBreakpoints` went unanswered), memory rose to 5.1 GB, and the adapter died with a stack
    overflow (`0xC00000FD`), leaving 87 editor threads at `Suspend: 2`. `rescue.py 392` brought the editor back.
    My tests all set breakpoints after attaching, so none caught it. The real cause: `attach()` returned after the
    first `WaitForEvent`, which ends at the attach's process event with 1 module known (checked on a test program:
    1 module after `attach`, all at the break-in). **Fixed in `7934333`** ("Finish the attach at the
    break-in"): `attach()` keeps waiting to the break-in exception (30 s limit, then interrupt). Verified on a test
    editor with 3 breakpoints saved before `F5` (2 game, 1 engine): all verified, first stop (the engine one) 4 s
    after `F5`, adapter peak 251 MB (was 5.1 GB). Bare attach 2.4 s, 1148 modules, no stray stop. The first attach
    to a freshly started editor took 17 s (symbol cache warm-up). Side effect: the attach break no longer shows up
    as a later "Paused on exception 0x80000003" stop, so `unreal_attach_break` in `dap.lua` now never fires; it's
    harmless and can go.
26. **Editor crashed during Step Out from `FDS_DamageShape::Single` (2026-12-13, user's session; cause not yet
    pinned).** The user set the condition `Request.Target.Actor.DebugPtr != 0` on the comment line above
    `FDS_DamageShape::Single(...)` in `UDS_BlueprintGameplaySubsystem::RequestDamageEvent`, stopped, went into
    `Single`, pressed Step Out: `EXCEPTION_ACCESS_VIOLATION reading 0x6997bef8` at `DS_DamageTypes.h:45`
    (`Shape.HitDirection = InHitDirection`). Crash folder `Saved/Crashes/UECC-Windows-11389792…`, read with the
    adapter's `dumpFile` attach (scratchpad `dump2.py`). Evidence:
    - `Single`'s 4th by-reference argument (stack slot `[rsp+0B0h]`) held `00000000'6997bef8`; the real address is
      `000001e3'6997bef8` (that memory holds a unit vector, and the other three arguments are `000001e3'…`).
    - The caller's line 91 starts at `RequestDamageEvent+0x13`, `48 8b 84 24 68 03 00 00` = `mov rax,[rsp+368h]`
      (load `&Request`), then `add rax,30h` and `mov [rsp+20h],rax` (the stack argument). Only that argument comes
      from `rax`. Run from one byte later, the bytes decode as `mov eax,[rsp+368h]`: upper half zeroed. That is the
      exact damage. So the thread resumed from the breakpoint address **+1** after the original byte was back: a
      breakpoint trap handled as a hard-coded `int 3` (skip one byte). Step Out only ran far enough to use the
      pointer. The PDB line table (`llvm-pdbutil dump -l -modi=24`) puts the breakpoint on line 91 at section offset
      `01384F93`.
    - Not reproduced on a test program (scratchpad `skip/target.cpp`, the same call shape, data above 4 GB,
      `/Od /Zi`). Single thread: plain, condition true, condition false, step in, step out, continue,
      setBreakpoints churn while running: all clean, the instruction pointer equals the breakpoint address at every
      stop and moves +8 after one instruction step.
    - Four threads on one breakpoint (`target_mt.cpp`): a step gets cut short by another thread's breakpoint hit
      (the stop reports the other thread). The cut-short thread keeps a stale trap. It later shows up as
      "Paused on exception 0x80000004." (single step), and **the target dies with `0x80000003`/`0x80000004` right
      after detach** in 4 of 5 scenarios (plain breakpoint + continue ×5 included). Same family as root cause 16. No
      byte skip seen there either.
    - Test editor 18268, `SlateApplication.cpp:1631` (`Tick+0x104`, game thread, engine code), DAP condition
      `(int)TickType >= 0` (scratchpad `skip/editor_rip.py`): 15 rounds of stop → one instruction step → continue,
      then 15 rounds of your flow (stop → step in → step out → continue), then 10 s of hits with a false condition,
      5 s free, detach. **All clean**: `rip` equals the breakpoint address at all 30 stops, one instruction step
      moves +7 (the instruction's length), step out lands back in `Tick`, the editor responds after detach. So the
      skip is not in the plain condition/step/step-out path. Still untried: a condition on the game module
      (DebugGame, unoptimized) through natvis (`TObjectPtr`'s `DebugPtr`), PIE running, and nvim-dap's requests
      during the stop (dap-view's scopes, hover, watches).
    - **Lead (later 2026-12-13):** `target.exe`, attached and stopped before setting the breakpoint (the fixed
      `start()` in the fork's `tools/unreal`): Step In from a **conditional** breakpoint came back as "Paused on
      breakpoint 0." at the same address in 2 of 4 runs instead of entering `Single`; plain breakpoints 0 of 7.
      The step off a conditional breakpoint gets swallowed into a fresh hit, with the condition checked again inside
      the Breakpoint callback mid step-off. Repro: `skiptest.py cond_true_step` several times.
    - Suspects for the skip, untested: a stale breakpoint trap from the same family, and the condition being run
      (`dx`) and `g` issued **inside dbgeng's Breakpoint callback** (`try_auto_continue_conditional_breakpoint_hit`,
      `dap_server.cpp:481` → `auto_continue_after_hit`), before dbgeng has finished handling the hit.
27. **A non-ASCII log line ended the adapter, and the editor crashed at the next breakpoint hit (2026-12-14, work
    machine).** Breakpoint on the first line of `UDS_DamageWorldSubsystem::RequestDamage`, attach, PIE. The adapter
    exited with `0xC0000409` (fail-fast) 33 s after starting, nothing in its stderr log. 20 s later the shot reached
    the line: `Unhandled Exception: 0x80000003` there, and Neovim never got a stop (so no raise either). Timeline:
    `nvim-data/dap.log` "Process exit … 3221226505" at 10:47:19.82; the editor logged
    `Using Audio Hardware Device Højttalere (Realtek(R) Audio)` at 09:47:19.820 UTC, its first non-ASCII line since
    the attach. Cause: Unreal sends every log line to an attached debugger; the adapter took engine output through
    the narrow `IDebugOutputCallbacks::Output`, which gives ANSI-code-page text (`ø` = the lone byte `0xF8`), put it
    in an output event, and `frame_message`'s `json::dump()` threw on the invalid UTF-8. That runs on
    `io_stream_server::writer_loop`'s thread with no handler, so `std::terminate`. A dead adapter leaves its breakpoint
    bytes in the editor (detach-on-exit keeps the editor alive but can't restore them), so any breakpoint hit after
    that crashes it. Fixed in the fork (patch 10).

Testing gotchas from this round:

- The editor process is `UnrealEditor-Win64-DebugGame`, not `UnrealEditor`: `Get-Process UnrealEditor` finds
  nothing. List with `Get-Process | ? ProcessName -like 'UnrealEditor*'`.
- `:UnrealAttach` attaches to the first editor found. With two editors open, it may not be the one you think.
- CPU-time deltas don't tell a stopped editor from a running one (a stopped editor showed 0.6 s / 3 s).
  `(Get-Process -Id N).Responding` does: a stopped or frozen editor's window stops answering.
- Suspend counts: attach, `~`, detach (scratchpad `stacks.py` logic). All threads at 1 = only the inspecting
  session; 2+ = leaked counts.
- A headless Neovim's server pipe is `\\.\pipe\nvim.<pid>.0`: `nvim --server … --remote-expr` and
  `--remote-send '<Esc>'` inspect or unstick it without killing it (and its adapter).
- The old `dbgeng_short.py` `start()` predated `7934333`: it continues past an "early" stop and waits 15 s for a
  second one that no longer comes. So it returns after ~17 s with the **editor running**, and the next `continue`
  fails with "The debuggee is already running." Scripts built on it must wait for the first stop instead of
  sending `continue` (cost me two false "no stop" runs on 2026-12-13). Fixed in the fork's copy.
- In bash, start headless Neovim directly; `Start-Process -ArgumentList` splits `luafile <path>` into two args.

## Function calls in conditions, logpoints and watches (2026-12-14; logpoints work since patch 16)

User request: conditions and logpoints that call functions (`IsValid()`, `GetName()`). Probed with a small program
(scratchpad `fn/fn.cpp`: free function `Twice(int)`, members `IsAlive()`, `Scaled(int)`, virtual `GetName()`;
`probe.py` / `call.py`), System32 `dbgeng.dll` 10.0.26100.1 (dated 2024-04-01), adapter after patch 10:

| Try | Result |
|---|---|
| watch / logpoint path (data model evaluator) `t.IsAlive()`, `t.Scaled(2)`, `t.GetName()` | error |
| same path `Twice(4)` | **"succeeds" with the function's address**: the call is silently dropped. A condition `Twice(4) == 8` would compare an address. Should be an error |
| `dx t.IsAlive()`, `dx t.Scaled(3)` | "Unspecified error (0x80004005)" |
| `dx Twice(4)`, `dx t.GetName()` | "Object on left side of a call operation is not callable" |
| `.call fn!Twice(4)` | "Thread is set up for call, 'g' will execute". The adapter's `continue` then reported no stop; `rax` afterwards `0x4c`, not 8: the return break isn't handled |
| `.call fn!Thing::IsAlive(&t)` | rejected |
| data-model methods: `Count()`, `Where(m => …)`, `@$curthread.ToDisplayString()` | work |
| `dx t.Health.ToDisplayString() == "75"` | `true` (works on ints) |
| `ToDisplayString()` on a struct / `wchar_t*` | "Unable to bind name" / "Unspecified error". Untested on natvis'd Unreal types (`FString`, `FName`) |

Conclusions: this engine's data model does not run target code. Real calls need func-eval in the adapter (set up
the call frame, run only the stopped thread to a return breakpoint with a timeout, read `rax`/`xmm0`, restore the
context), the way Visual Studio does it. Limits even then: Unreal's `FORCEINLINE` helpers (`IsValid`, `GetFName`,
`GetName`) have no out-of-line copy to call in optimized engine modules, and a call that takes a lock another
(frozen) thread holds deadlocks. No newer dbgeng (WinDbg app or Windows SDK debuggers) is installed here to check
whether newer data-model builds call functions.

**Newer engine checked, same answer (2026-12-14).** Installed WinDbg 1.2612.1001.0 (`winget install
Microsoft.WinDbg`, 1.23 GB; engine at `C:/Program Files/WindowsApps/Microsoft.WinDbg_1.2612.1001.0_x64__8wekyb3d8bbwe/amd64/dbgeng.dll`,
10.0.29708.1000). Through the adapter (`dbgengPath` → that dll, scratchpad `fn/engine_probe.py`) every row above is
identical, including `Twice(4)` returning the address. WinDbg's own `cdb.exe` from the same package, run straight on
`fn.exe` with no adapter: `dx t.IsAlive()` / `dx t.Scaled(3)` "Unspecified error", `dx Twice(4)` / `dx t.GetName()`
"not callable", `?? t.IsAlive()` "Type is not struct/class/union for operator". Microsoft's `dx` and data-model docs
never mention calling target code. So no dbgeng build calls functions; only func-eval written in the adapter will.
The adapter attaches and evaluates fine on the new engine, so it's a drop-in if we ever want it.

### How Visual Studio and LLDB call functions (research, 2026-12-14)

Visual Studio's native call setup is closed source; its docs cover behavior only. LLDB's is open source.

| Topic | Visual Studio (docs) | LLDB (source) |
|---|---|---|
| Timeout | Watch window: aborts after 10 s, program then "in an unknown state" (C++ blog, VS2015). Immediate window: none | not in `ThreadPlanCallFunction.cpp` (expression layer) |
| Threads | only the evaluating thread runs. VS2015+: Wait Chain Traversal spots a call blocked on another thread, then lets all threads run ("thread slipping") until it returns; breakpoints/exceptions on slipping threads are ignored | `stop_other_threads` option |
| Breakpoints/exceptions inside the call | doesn't break while evaluating a condition or a watch (VS2008 page) | `ignore_breakpoints`; exception → plan fails, registers restored (`unwind_on_error`) |
| Return address | not documented | the target's **entry point** (`GetEntryPointAddress`), run-to-address there |
| Stack (`ABIWindows_x86_64::PrepareTrivialCall`) | not documented | `rsp &= ~0xF`, push return address, args in rcx/rdx/r8/r9 (integers only, ≤4). **No 32-byte home space reserved**: the callee may write its home space over the stopped frame. Red zone 0 |
| Result | — | rax (ints, pointers, small aggregates), xmm0 (float/double), rax = address for big structs |
| Registers | — | `CheckpointThreadState` before, `RestoreRegisterStateFromCheckpoint` after (success or failure) |
| Never called | constructors, destructors, `new`/`delete`, conversion operators to class types, inlined functions with no out-of-line copy | — |
| Safe built-ins (no target code) | `strlen`, `wcslen`, `strcmp`, `wcscmp`, `_stricmp`, `strstr`, `wcsstr`, `memchr`, `GetLastError`, `TlsGetValue`, … ("debugger intrinsic functions"; also work on dumps) | — |

Sources: devblogs.microsoft.com/cppblog/c-debugging-improvements-in-visual-studio-14, learn.microsoft.com
visualstudio/debugger/expressions-in-the-debugger, the VS2008 page ms171381 "Breaking During Function Evaluation",
llvm-project `lldb/source/Plugins/ABI/X86/ABIWindows_x86_64.cpp` and `lldb/source/Target/ThreadPlanCallFunction.cpp`.

### Design for function calls in logpoints (proposed 2026-12-14, not built)

User decision: logpoints first; conditions wait until root cause 26 is fixed.

**Catch found while reading the code:** logpoints are evaluated in the same place as conditions:
`try_auto_continue_conditional_breakpoint_hit` (`dap_server.cpp:988`) formats the message and calls
`auto_continue_after_hit` (`session.continue_()`) from inside dbgeng's Breakpoint callback. A call has to run the
target, which can't happen inside that callback. So logpoints with calls need the change root cause 26 needs anyway:
the callback returns "break", the wait loop gets a silent stop, the adapter evaluates (and calls), then resumes, and
the client never sees the stop.

1. **Move logpoint evaluation out of the callback** (all logpoints, not just ones with calls; conditions stay where
   they are). Measure on `fn.exe`, `target_mt.exe` and the test editor: the rip after resume, the stale-trap check
   from `skiptest_mt.py`, and logpoint throughput (now 31 lines in 5 s).
2. **Call engine** on the hit thread, after the Windows x64 calling convention:
   - save the full context (`IDebugAdvanced::GetThreadContext`);
   - `rsp = (rsp - 256) & ~0xF`, reserve 32 bytes of home space (LLDB doesn't, see above), push the return address so
     rsp is 8 mod 16 at entry; `this` and args in rcx, rdx, r8, r9; rip = the function;
   - return address = the main module's entry point (as LLDB does), with a thread-specific one-shot breakpoint there;
   - freeze every other thread, go, wait for that breakpoint;
   - read rax (bool, ints, pointers) or xmm0 (float, double); restore the context, thaw, remove the breakpoint.
   - Exception or breakpoint inside the call: abort, restore, print `<call failed: …>` in the line (VS doesn't break
     in conditions/watches either).
   - Timeout 500 ms (logpoints fire often; VS uses 10 s for watches). On timeout, ask Wait Chain Traversal
     (`GetThreadWaitChain`) whether it's blocked on a frozen thread's lock; if so, thaw all threads (VS's slipping) up to
     10 s total; otherwise abort and say so. An aborted call can leave a lock taken.
3. **Parse and resolve** `{obj.Method(args)}`, `{ptr->Method(args)}`, `{Func(args)}`, `{Class::Static(args)}`. Args:
   literals or expressions the evaluator already handles. Find the out-of-line copy by symbol
   (`module!Class::Method`), using the object's runtime type from the data model so virtual calls dispatch like C++.
   No symbol → "`Num` is inlined here, not callable". Overloads: pick by argument count, else error.
4. **Results v1:** scalars only (bool, ints, enums, pointers, float, double). Class returned by value (`FString
   GetName()`) waits: it needs hidden-pointer return space, and its destructor would never run, so every hit leaks.
5. **Later, separate:** an Unreal rewrite table for inlined helpers that reads fields instead of calling (`Num()` →
   `ArrayNum`, `IsZero()` → X/Y/Z == 0, `IsValid(p)` → null + flags check).

**Step 1 built and measured (2026-12-14, patch 11).** Unit/integration tests: 111 pass. Harness: scratchpad
`lp/logtest.py` on `target_mt.exe` (four threads through one line every ~1 ms; it exits with `CORRUPT` if a thread
resumes one byte past the breakpoint). Logpoint `LP amount={r.Amount} dirx={r.Dir.x}` on the `Single(...)` line.
Scenarios: `log` (5 s), `log_pause` (pause, continue), `log_update` (replace the logpoint three times while it
fires), `log_and_bp` (a plain breakpoint on another line, stop, remove it, continue); each ends by clearing all
breakpoints while running and detaching. Old = `b164669` built in a scratch worktree.

| | Old adapter (12 runs) | New, final version (8 runs) |
|---|---|---|
| Lines per 5 s | 1003–1098 | 949–1083 |
| `CORRUPT` (skipped byte) | 0 | 0 |
| Pause, continue, updates | pause reported as "Paused on exception 0x80000003"; one update **hung 20 s and failed** | pause reported as "Execution paused."; updates 0.01–0.02 s |
| Stray stops | 0 | 1 (`log_and_bp`: "Paused on exception 0x80000003" right after removing the plain breakpoint and continuing) |
| Target dead after detach | 3 (`0x80000003` ×1, `0x80000004` ×2) | 2 (`0x80000003`) |

Reading: no regression; both versions show the known multi-thread family (a thread that executed a breakpoint's int3
before the breakpoint was removed gets its event delivered afterwards, as an unknown `0x80000003`; after detach it
kills the target). Logpoints make it likelier only because they hit often. Fix candidate for the root-cause-26 work:
remember the addresses of breakpoints removed in the last moments, and treat a first-chance `0x80000003` at one of
them as a late hit: continue it handled (the original byte is back, the thread re-runs it). The first version of
step 1 (stop on pause/update instead of resuming) was clearly worse: stray stops in 3 of 4 scenarios, dead after
detach in 4 of 4.

**Editor test, run 1 (2026-12-14 23:20, test editor pid 6888, harness scratchpad `edlp/edtest.py`, logs in
`edlp/logs/<run>/`: `summary.log`, one `<scenario>.dap.jsonl` with every DAP message, adapter stderr).**
`log_hot` (104 lines/15 s), `log_then_break` (bp added while logging, rip = bp address at both stops, step over ×3,
in, out, continue, remove, logging resumes) and `step_out_near_log` (bp in `TickTime`, Step Out ×2) passed.
**`edit_while_running` hung the adapter and froze the editor.** Trigger: a second logpoint `LP2 v1 {DeltaTime}` on
`SlateApplication.cpp:1648`; `DeltaTime` doesn't resolve there (optimized engine module), each failed lookup takes
~0.7 s and prints dbgeng's "unqualified symbol" banner as output (455 banners), so the editor sat in silent stops
most of the time (1 frame / ~4 s). The next `setBreakpoints` while running called `SetInterrupt` during a silent
stop: nothing was running to interrupt, the request was lost, the wait loop resumed, and
`apply_breakpoint_update_while_running` waited in `join_wait_loop` forever (adapter spinning at 100 % of a core, no
answer to setBreakpoints or disconnect). Fix (same day): `request_interrupt()` — during a silent stop (set in the
Breakpoint callback, cleared by the wait loop under `silent_stop_gate_`) a pause or update claims the stop instead of
calling `SetInterrupt`, and the wait loop hands it over (`report_break_stop`) instead of resuming. Harness lesson:
"alive" isn't health; the first run kept testing the frozen editor (5 scenarios failed at attach because the stuck
adapter still held it). The harness now stops when the window doesn't respond or CPU is flat, or an adapter won't
exit after disconnect. Rescue wasn't attempted (logpoints armed on every-frame lines → root cause 16); test editor
and stuck adapter ended, a new editor started (pid 10784).

**Run 2 (23:34, fixed adapter, editor 10784): 8/9 pass, no hang, editor healthy after every scenario.**

| Scenario | Result |
|---|---|
| `slow_eval_edits` (the hang's trigger: slow failing logpoint, 6 edits, 3 pauses, clear) | pass; pauses "Execution paused." at line 1648 (claimed silent stops); edits 3–4 s each |
| `edit_while_running` (8 edits, add/remove a 2nd logpoint, logpoint → breakpoint → logpoint) | pass; latest message logged (`v8`); converted bp stopped at 1631; edits ~4 s while the bad `{DeltaTime}` logpoint existed |
| `pause_while_logging` (5 × pause/continue) | pass; 10 lines/1.5 s after each continue |
| `condition_and_log` (logpoint + `TickType == 99` on 1640) | **fail, not from this change**: stopped on the first hit = the condition errored (VS rule: error breaks). Likely `dx` comparing the enum with a number. Old in-callback path, untested further |
| `multithread_log` (`SleepNoStats`, many threads, pause ×2, remove while running) | pass; only 4 lines/8 s because the failing `{$TID}` takes ~2 s per hit (corrected 2026-12-15); `{$TID}` isn't supported (`<error: $TID>`) |
| `detach_while_logging`, `log_hot` (92 lines/15 s), `log_then_break`, `step_out_near_log` | pass; rip = breakpoint address at every breakpoint stop |

The ~4 s edits: each update waits behind the failing logpoint's 0.7 s evaluations; with only good logpoints edits
take 0.01–0.03 s (run 1 edit 1, `target_mt` runs). Not covered: a game-module line in PIE (needs someone playing),
data breakpoints, natvis-heavy logpoint values.

Separate finding: a logpoint expression that fails costs ~0.7 s per hit and floods the console with the banner. Worth
fixing (cache the failure per logpoint, or suppress engine output during logpoint evaluation).

User's calls to support: `IsValid()`, `Num()`, `IsZero()`, `GetNumCrawlers()`. Only the last is likely callable
(game module, DebugGame unoptimized); the other three are `FORCEINLINE` and need step 5.

### Call engine research and probe (step 2, 2026-12-15, built in patch 15)

Throwaway debugger on raw dbgeng (System32) plus a target that checks every register after the breakpoint:
fork `tools/unreal/call-engine-probe/` (`build.cmd`, then `bash run.sh <mode>`).

**D1 (patch 13) has a bug, found here: a late hit leaves the target silently stopped.** The Exception callback returns
`GO_HANDLED`, but dbgeng's own exception filter for `0x80000003` still breaks, `WaitForEvent` returns `S_OK`, nobody
reports a stop and the wait loop just waits again. Shipped adapter `d934fc4`, `d1check.py`: frozen after 5 of 5 late
hits, never without one. Pause is refused; **disconnect (Shift+F5) recovers it**. The D1 tests missed it because they
checked "alive after detach", not "still running after the late hit"; the editor runs had no late hits. The drain's
"stopped by a break" rounds were the same thing. Probe: returning `GO_HANDLED` alone = stopped 20 of 26 late hits;
also calling `SetExecutionStatus(GO_HANDLED)` after `WaitForEvent` and waiting again = 0 of 32. **Fixed in the adapter by patch 14.**

**`WaitForEvent` timeouts kill interrupts.** After one `S_FALSE`, dbgeng's status is BREAK although the target runs,
and `SetInterrupt` never arrives again (8/8, retried 5 times each). `SetExecutionStatus(GO)` after every timeout cures
it (12/12). Explains the detach drain's "second break-in never arrived". The timeout also restarts with every
event the callbacks continue: a 500 ms cap ran 2182 ms, one call 97 s. The deadline must be checked in callbacks too.

| Question | Measured |
|---|---|
| All registers restored (15 integer, flags, 16 full `ymm`) and no second run of the breakpoint's instruction | 405 calls, 0 corrupt. Skipping the upper `ymm` halves: corrupt on the 3rd call |
| Args int/double/pointer/float; results `rax`, `xmm0` | 40/40 |
| Cost of a call | 0.7-0.8 ms |
| C++ exception caught inside / uncaught | 40/40 result / 40/40 "threw", destructor ran, lock released |
| Access violation, `__debugbreak` inside | 40/40 aborted and restored. Destructors do **not** run: a lock held there stays held (later call on another thread blocked 3 s) |
| Breakpoint inside the callee | 40/40, skipped |
| Lock held by a frozen thread (critical section, SRW lock) | 40/40 each after thawing at 100 ms (~half the calls needed it), avg 60-75 ms |
| Call still running at the cap | left running, returned 1.7 s later, thread restored, other threads' hits normal meanwhile |
| Detach with a call in flight | 6/6 rerun on the final probe: target alive, no corrupt registers, the thread restored itself with no debugger (an earlier "4/4" here wrongly included a run whose call had already ended) |
| Pause during a call | break-in after 2 ms; call finished later and was restored |
| Rewinding a thread blocked in the kernel | **doesn't work**: 0 hits on it afterwards, it never came back |
| Debugger killed mid-call, others frozen, our breakpoint already cleared | final probe: 6/8 targets alive and running, 2/8 died with exit code low byte 3 (`0x80000003`). Cause not proven; queued late hits of the cleared breakpoint are the suspect. Earlier runs not counted (some calls had returned early). With the breakpoint still armed: died 4/4; armed with no call made: survived the one run tried |

How it works (replaces "return breakpoint at the entry point" in the design above):

- **Trampoline**: a page allocated in the target. The thread's rip goes to it; it `call`s the function itself, stores
  `rax`/`xmm0`, then `if (PEB.BeingDebugged) int3`, then `NtContinue(saved context)`. The adapter catches the int3 and
  restores; with no debugger the thread restores itself. No breakpoint at the entry point, no return address pushed by us.
- Its unwind info is a `__try/__except(1)` (`__C_specific_handler`), registered by calling `RtlAddFunctionTable` through
  the engine once. Nothing unwinds past it into the stopped frames.
- **Freezing**: `NtCreateThreadStateChange` + `NtChangeThreadState(suspend)`: the suspend is undone when the handle
  closes, also when the process holding it dies. Windows 11 only, undocumented. Suspend counts can't leak.
- **Context**: dbgeng caches a stopped thread's registers; Windows' `GetThreadContext` is stale after a dbgeng write.
  Integer part through `IDebugAdvanced`, `ymm` upper halves through Windows (`CONTEXT_XSTATE`). The copy in the target must keep
  64-byte alignment or `NtContinue` fails with `0x80000002`.
- First-chance exceptions on the calling thread: returning `GO_NOT_HANDLED` isn't enough for access violations and int3
  (same filter problem as the late hit); pass them on with `SetExecutionStatus(GO_NOT_HANDLED)` after the wait.

Shadow stacks: `UnrealEditor.exe`, `UnrealEditor-Win64-DebugGame.exe`, Core and Slate DLLs have no CETCOMPAT and no CFG
(read from the PE headers), so they're off. The trampoline's own `call` is valid either way; the jump into it isn't.

Wait Chain Traversal dropped: it lists ALPC, COM, critical sections, mutexes, SendMessage, process/thread waits. UE 5.8's
`FCriticalSection` is a critical section, but its events use `WaitOnAddress`, which isn't listed. Thawing at 100 ms covers all.

Also seen: with 3 threads on one line, dbgeng misses some hits with no calls at all (504 hits for 663 runs).

Not explained: in one `d1check.py` run, rounds took ~43 s instead of 4 while the target ran; not seen again in 4 runs.

Sources: learn.microsoft.com "Wait Chain Traversal", "GetThreadWaitChain", "Working with XState Context",
"~f (Freeze Thread)", "~n (Suspend Thread)", "IDebugAdvanced::GetThreadContext"; ntdoc.m417z.com
"NtCreateThreadStateChange"; windows-internals.com "Thread and Process State Change"; UE 5.8 source
`WindowsPlatformMutex.h`, `MicrosoftPlatformManualResetEvent.cpp`, `WindowsPlatformCrashContext.cpp`.

### Finding and typing the function (steps 3 and 4: research 2026-12-15, plan approved)

Probes, fork `tools/unreal/symbol-probe/`: `sym.cpp` (functions by name), `mem.cpp` (class members, vtable slots, folded
functions), `imp.cpp` (search across modules), `stepprobe.py` (calls and evaluator times in an editor).

**The user's four calls** (DebugGame PDB of 2026-12-13, engine Development PDBs):

| Call | Copy in the game module | Copy elsewhere | Call works |
|---|---|---|---|
| `ADS_CrawlerGroup::GetNumCrawlersAlive()` (the "GetNumCrawlers" the user meant; `uint8`) | yes, 8 bytes | - | yes, 122 of 122 returned 0. Called without an object: the function returns a constant and never reads `this` |
| `IsZero()` on `FVector`, `FVector2D`, `FRotator` | no | yes, `UnrealEditor-Core.dll` | yes, `FVector`: zero vector true, one vector false, 122 of 122 each |
| `Num()` on `TArray` | none for any element type | one, `TArray<FString>` in Core (4 modules searched) | no, needs step 5 |
| `IsValid(UObject*)` | no | none in Core, CoreUObject, Engine or the 34 Unreal modules the game imports | no, needs step 5 |

`TWeakObjectPtr<AActor>::IsValid` has no copy either, but its base's `FWeakObjectPtr::IsValid` does (CoreUObject). Game code being
unoptimized doesn't help: `FORCEINLINE` is `__forceinline`, and `UE_FORCEINLINE_HINT` (used by `IsValid`, `IsZero`) and
`UE_REWRITE` (`Num`) expand to it by default.

**Symbols: DIA (`msdia140.dll`), not `dbghelp`.** DIA gives return and parameter types, `this` type with const, virtual or not, the
vtable slot (on the class that first declares the function), base class offsets, and a class's declared members **even when they
only exist inlined** (address 0). So "declared but inlined" and "no such function" can be told apart. `dbghelp` has no virtual
flag or slot, and a name search took 150-3000 ms. DIA: opening a module 10-65 ms, exact name 0-60 ms the first time, about 0.1 ms after.

- Other modules: the game DLL imports 34 Unreal modules. Opening all of them took 270-470 ms.
- Multiple inheritance: `ACharacter` → `INavAgentInterface` at +1128, `GetNavAgentLocation` slot 24.
- Folded functions: 0 of 67559 in the game module; 20 of 92936 in Core share an address (the largest group is two names for one function).
- Overloads: `UObjectBaseUtility::GetName` has two, one returning `FString` by value.
- A `bool` only sets the low byte of `rax` (the probe read `0x2B01` and `0x2B00`), so results must be cut to the type's size.

**Evaluator cost at line 1631 in the editor** (watch path): a local 1-2 ms; a global with module name 25 ms; a templated global
1.3 s; `$TID` 5.8 s; an unknown name **23 s**. Line 1640 (optimized, `this` gone): 7-15 s for each failed lookup. The earlier
"2 s per failing hit" was for the logpoint path and one expression.

**Live Coding** (UE 5.8 source, `LC_FunctionPatcher.cpp`; not tried live): it writes a jump to the new code at the start of the old
function and/or in its link thunk, so a call to the old address reaches the newest version. Exception: functions too short to patch, for
which Live Coding itself warns that changes won't be seen. A changed signature is a new function, and the old one stays as dead code.

`msdia140.dll` comes with Visual Studio. Microsoft's 2015 and 2017 redistribution lists include it; the current license wasn't checked.

Probe mistake worth remembering: `stepprobe.py` was killed by its time limit while the editor was stopped, which froze that editor (my own, ended by process id).
Give scripts their own deadline that is shorter than the outer one.

Sources: UE 5.8 `Platform.h`, `WindowsPlatform.h`, `Array.h`, `Object.h`, `Vector.h`, `LC_FunctionPatcher.cpp`; learn.microsoft.com "Debug
Interface Access SDK", "Visual Studio 2015 Redistribution", "2017 redistribution vs".

**The user's own `IsValid()` calls have no copy to call.** `FDS_DamageTarget::IsValid` and `FDS_CrawlerHandle::IsValid` are in the
PDB with address 0. `FDS_DamageTarget::GetKind` has a copy (416 bytes, returns the enum `EDS_DamageTargetKind`, 1 byte). Cause: Unreal
compiles DebugGame with `/Od` but also `/Ob2`, so inline functions are still inlined, plain functions in a class body included.
On a small file: `/Ob2` left no copies; `/Ob0` left one of every function that is used, `__forceinline` ones too;
`#pragma inline_depth(0)` left copies of ordinary inline functions, not of `__forceinline` ones. `bUseInlining` in Unreal's build tool
is an `XmlConfigFile` setting that also has `RequiresUniqueBuildEnvironment`, and turns into `/Ob0`; whether an installed engine accepts
it was never tried. The user decided that inlining stays on.

### v1: calls by name in logpoints (steps 3 and 4, 2026-12-15/16, patch 16)

**Where.** Fork branch `unreal-fixes`, patch 16. `msdia140.dll` must lie next to the exe; the build copies it there. **The old branch
`wip/logpoint-calls` is OBSOLETE** (kept, not deleted): this replaces it, and it still holds the dropped interrupt delay. Don't build from it.

**What it does.** `{Request.Target.GetKind()}`, `{ptr->Method(1)}`, `{Func(x)}`, `{Class::Static(x)}`, chains, a leading `!`, and one
comparison with a plain value, `Enum::Value` included. Logpoints only. Enums print as plain ones do: `Crawler (0x2)`. Floats don't: a
call prints `5`, a plain field `5.000000`. Pointers print with their type.

**How it's built** (all under `src/`):

- `util/call_expression`: the parser. It only checks the shape. Text without `name(` takes the old path.
- `debugger/pdb_symbols`: DIA. `msdia140.dll` is loaded from the adapter's own folder by full path; CMake copies it there. A PDB is
  used only if its GUID and age match the module in the target's memory. Names come from the function at the breakpoint: locals that
  have a location at that address, members, the module, then the modules it imports. Results are kept until a module loads or unloads.
- `debugger/debugger_session_call_expression.cpp`: the interpreter. It picks the overload, converts the arguments, checks the object
  (readable, and a class with virtual functions has a real virtual table), reads virtual slots at run time, calls the engine of patch
  15, and formats the result. Whatever isn't certain is refused with `<error: reason>`.
- `service/dap_server_calls.cpp`: a failed expression is remembered per breakpoint until an edit, a new session or a module load, plain
  ones with an unknown name too. Console lines: "looking for X in every module" before a slow search, and "N breakpoint hits passed
  while a function call ran", at most one a second. One 5 s limit for all calls of a line.

**Found while building it.**

- **A bare member name is slow in the evaluator:** 50 ms on the test program, about 1 s in the editor (`{CursorRadius}`: 1 line a
  second; `{this->CursorRadius}`: 7, which is the background editor's own pace). v1 writes `this->` itself inside call expressions. Plain
  logpoints still have the cost, so write `{this->Health}`. Doing it for plain ones too is a cheap follow-up, not planned yet.
- The evaluator gives an address for structs but not for a number or pointer; `&(name)` gives it.
- In optimized code a plain logpoint prints nothing at all for a variable that is gone (old behavior). Calls say "isn't available here".
- `D::W()` hides `Base::W(int)`, as in C++, so `Obj->W(5)` is refused.
- A matching function in an imported module that isn't exported is called too. That is safe: it's the same address.

**Results on the test program** (`tools/unreal/call-engine-probe/names.py`, built with `/Ob0`):

- 103 of 103 values, 34 of 34 refusals, names in a namespace, a constructor (pure virtual refused) and `/O2` code, one crash then
  disabled, the 5 s limit per line, a mismatched PDB, a function patched the way Live Coding does it: all pass.
- 74 expressions without a call print the same text with the old and the new adapter, in the same process.
- `calltest.py`: values, nine (the ninth outstanding call is refused), notice, crash, limit, pause, plain, other_break, edit, detach,
  never, and stress seed 2 (163 pauses) pass. Unit tests with System32's dbgeng: 148 of 148.
- All of it ran again on the released build, and so did the 148 unit tests.
- Pace test (`human.py edits`) with a call in every logpoint: pass.

**Editor, one run on a Slate line** (`edtest.py names`, PASS): `GetCursorRadius()`, `GetDragTriggerDistance()` and `IsTicking()` equal the
fields they read; `GetUserIndexForController(3)` is 3; first result after 0.15-0.3 s; unknown names in a call are refused at once; an
unknown plain name costs 12 s once, announced, then nothing. The editor was healthy after the detach and closed normally.

**Your game code** (`tools/unreal/gamecode.py`, 2026-12-16, PASS). It starts an editor with `-waitforattach`, sets the logpoints once the game module is
loaded, and lets two of the project's automation tests hit them:

- `GetKind()` on two `FDS_DamageTarget`s: `None (0x0)` and `Crawler (0x2)`; `!= EDS_DamageTargetKind::None`: false and true. The script made the
  two objects itself, because nothing in the tests has one. `Actor` was not seen.
- `IsValid()` and `GetNumAlive()`: `<error: IsValid is inlined here, no copy to call>`.
- `Context.Storage.CountOccupied()` equals the field `AliveCount`: 8, then 7.
- `IsZero()` on `FVector` and `FVector2D` agrees with the fields, zero and not zero.

**Older editor scenarios** on this build: `log_then_break`, `mt_condition`, `pause_while_logging`, `calls`, `calls_threads`: pass.

**Cost per hit in the editor** (100 expressions in one line): a hit 2-3 ms; a field 0.3 ms; a call 2.1-2.4 ms; `{CursorRadius}` without `this->` 1 s.

**Not tested.**

- A `DamageRequest.Target` from real play. Line: `DS_DamageWorldSubsystem.cpp:157`, `switch (DamageRequest.Target.GetKind())`.
- Live Coding for real (a patched function on the test program works), and a second PC building with the DIA copy step.

### The adapter crash under fast breakpoint edits (2026-12-15, open, beyond normal use)

**Seen.** The adapter exits with `0xC0000005` under breakpoint edits a few ms apart, and the target dies with it. First seen after 1000 or more edits; `names.py values` (206 edits, 30-45 per second) hit it too, 1 in 61 and 1 in 39 runs. **Not caused by
v1:** the released code crashed in 3 of 8 runs of 1500 edits, the v1 build in 3 of 8, then 1 of 6 and 2 of 14. Never seen in normal use.

**Where.** A null read in `dbgeng.dll+0x6f37e`, inside `WaitForEvent`, called from the normal wait loop. The two stacks that were captured are
the same. The last log line is always `interrupt N sent`, about 1 ms after the target was resumed.

**Likely cause.** `SetInterrupt` from the request thread arrives while `WaitForEvent` is still starting. Not proven: dbgeng wasn't disassembled.

**Tried and dropped: waiting 5 ms before `SetInterrupt`.** No crash in 28,500 edits, but it makes something worse. In 2 of about 38,000 interrupts
the target froze: every thread kept one suspend count too many, the adapter noticed nothing, and the target stayed frozen after the detach. One
of the two came at a person's pace (the 30th time 20 files were set). The released code: 0 in about 37,000 interrupts of the same test. The
difference isn't proof (about 2 expected), but the user's rule was "ship it if it passes", and it didn't. The retry after a refused
`SetInterrupt` (`0x8000FFFF`, seen once) was dropped too: it never ran.

**At a person's pace nothing is wrong with the released code.** `tools/unreal/human/human.py`: single edits 0.3-2 s apart with pause, step and
stops for 5 minutes, and the clear-all burst. `<leader>dx` is nvim-dap's `clear_breakpoints()`, which sends one `setBreakpoints` per buffer without
waiting for answers. 10 and 20 files, set and cleared 30 times each: every logpoint printed within 0.3 s, the target always ran on. At 10 times
that pace, 17,000 and 16,000 interrupts: no crash, no freeze.

**When it does crash.** Only single edits sent one after the other as fast as the adapter answers, on a line that is hit all the time.
`names.py refused` does that too and crashed once in 12 runs. After such a burst a
new logpoint sometimes stayed silent (4 runs, all on v1 builds, one of them without the delay); never at a person's pace.

**What stays.** The crash log: `[crash]` lines on stderr and `%TEMP%\dap-dbgeng-<pid>.dmp`. `crash_names.py` adds function names from the map file of the
same build, `dump_where.py` reads the address from a dump.

**Ruled out.** The call code (the released build does it, and the stack has none), a refused interrupt, memory.

**Reproduce.** `tools/unreal/call-engine-probe/`: `build.cmd`, then `python -I -X utf8 edits.py x 14` (`DAPDBGENG` picks another adapter).

**A step that never finishes** showed up in the same test on both builds. How often:
2 of about 190 steps on the released code without calls, 7 of 43 with a call in every logpoint. That looked as if calls made it worse; they don't (see "Steps lost to silent hits"). It is the known gap (a logpoint hit on another
thread swallows the step, D2), it only happened with a logpoint set, and a pause gets the target back.

### Steps lost to silent hits (D2, 2026-12-16, fixed, patch 17)

Scripts: fork `tools/unreal/steps/`. A "silent hit" is a breakpoint hit that doesn't stop: a logpoint, a false condition, an unmet hit count.

**Measured through the adapter** (`steps.py`, 100 steps per case, 0.1-0.4 s between steps). The stepped call takes 10 ms, one other thread hits its
line every 16 ms. Steps lost:

| On the line that is hit | Step over, other thread | Step over, inside the call | Step out, other thread | Step out, inside | Step in, other thread |
|---|---|---|---|---|---|
| nothing | 0 | - | 0 | - | 0 |
| logpoint | 87 | **100** | 76 | **100** | 26 |
| logpoint with a call | 80 | **100** | 80 | **100** | 19 |
| false condition | 89 | **100** | 79 | **100** | 14 |

- Other thread only every 200 ms: 17 (logpoint), 13 (call). Stepping over a call that takes no time: 32, 33. Step in with 4 threads every 2 ms: 67, 64, 69.
- **Calls don't make it worse.** Each silent hit during a step loses it, whatever is on the line; what counts is whether a hit falls into the step.
  The 7 of 43 in `human.py` came from its mix of actions and from counting differently than the run it was compared with.
- Step over right after a pause (on the thread Windows injects): 0 lost at frame rate, 3 of 100 with 4 hot threads, with and without a call.

**Why.** The engine forgets its step whenever it breaks, and a silent hit is a real break. The adapter then resumes with `g`. Two side effects:

- The engine's own hidden breakpoint for the step can be hit after it was removed. It arrives as a stray int3 ("Break instruction exception", the
  step "completes" in the middle of the line; 8 of about 700).
- If another thread's event comes first, the engine may report the breakpoint the step started from a second time, before the thread has moved.

**What works: finish the step ourselves** (`stepprobe.cpp`, straight on dbgeng). The engine's own step is used as today. Only when a silent hit breaks in:

1. Remember at the start of the step: thread, kind, line, and which frame. A frame is identified by the stack pointer its caller has after the return,
   which is the same for the whole life of the frame and different for every level of a recursion.
2. At the silent hit, walk the stepping thread's stack and find that frame. Put a one-shot breakpoint, for that thread only, where the step can be
   picked up: at the return address into that frame if the thread is deeper, else at the thread's current instruction. Then `g` as today.
3. When it hits with a stack pointer at or above the frame's: if the line is done, report the step. Otherwise issue the same step command again.
   A lower stack pointer is an inner level of a recursion: go on. Step out ends at its return address. Step in ends if it was caught at a function's start.

Further silent hits in between need nothing, the breakpoint stays where it is.

| 100-150 steps per case | Today (`g`) | Switch back and step again | Finish it ourselves |
|---|---|---|---|
| over, other thread | 70 lost | 8 lost, **40 in the wrong place** | 0 lost |
| over / out, inside the call | 100 / 100 lost | - | 0 / 0 |
| out, other thread | 56 lost | - | 0 |
| in, other thread | 21 lost | - | 0 |
| over a recursive call, skipped hits on the inner levels | 100 lost | - | 0; 320 hits of inner levels passed correctly |
| the same with 4 threads every 2 ms | - | - | 0 of 900 |

All 1950 steps of the last version ended at the right line, thread and frame, with no corrupt register. Slowest step 70 ms (the call itself: 10-25 ms).

**Trap: a queued int3.** When one thread's hit stops the target, another thread may already have run into an int3 whose event is still waiting. Its
instruction pointer then reads **one past** the int3, in the middle of an instruction. A breakpoint placed there corrupts the thread: the first versions of
the probe ended the target with CORRUPT in most runs. Check that the address starts an instruction (disassemble from the function's start); if not, use the
one before. Ruled out as the cause of root cause 26: stepping a thread with a queued int3, as from the Threads panel, 58 times, no corruption.

**Logpoint lines printed twice.** While another thread is stopped or stepped, the engine sometimes reports a thread's hit again before it has moved: 19 of 189
lines in the adapter, 13 % of hits in the probe, with any step method. All 163 repeats seen with one thread had exactly the registers of the hit before;
none of about 1800 other hits did. Processor time doesn't tell them apart.

**Not chosen:**

- Run the stepping thread alone: hits inside the stepped call still lose the step (100 of 100), and a call that waits for another thread would hang.
- Hold back other threads' logpoints: same gap, and a true condition on another thread would be missed.

**In the adapter (patch 17).** How it works: fork `docs/unreal/development.md`, "How a step is picked up". Results with the final build:

| Test | Result |
|---|---|
| `steps.py`, 32 cells × 100 (over/in/out, no breakpoint/logpoint/call/condition, other thread/inside, 1 thread at 16 ms and 4 at 2 ms, after a pause) | **0 lost, 0 misplaced** of 3200 |
| `rules.py`, 100 each: recursion over/out, real breakpoint, `__debugbreak`, crash, pause, edit, step in at entry/first line, same address, 150 ms call, void call, four steps in a row, landing on a logpoint | all right |
| Other threads naming themselves, throwing, starting threads, writing debug output, without any logpoint | before: **33 of 200 lost**; now 0 of 900 |
| Editor: 13 scenarios | 12 pass; `slow_eval_edits` fails on the old build too (one evaluation of its slow expression holds the editor) |
| Editor: 5 min session (`edtest.py session`) | 421 of 421 steps right, 43 pauses, 71 edits during a step, 16,000 log lines |

What only the editor showed: a call that returns nothing returns to the *next* line already (the step went one statement too far); the engine
reports the start breakpoint up to nine times in a row; after a step that ended at our breakpoint it ends the next one in the middle of the line (79
in the session).

**Detach (patch 18).** The drain waited for 200 ms without any debug event and never ended when the target sent one every 16 ms. Now only int3s and
stops count, and a timer ends the wait after 2 s. 20 of 20 detaches under events every 16 ms, slowest 0.6 s, target alive 10 s later.

**Known limits of the chosen way:** an exception that unwinds past the frame, or a thread that ends, leaves the step unfinished: the target runs on, as today.

### Where it stands, and the next action (2026-12-16, 13:15)

| What | Where | State |
|---|---|---|
| Installed exe, home PC | `build/windows-x64-release/src/dap-dbgeng.exe`, fork `14dff39`, SHA1 `3e30165f` | **installed 13:11**: the filter for repeated hits on top of `e0f9ca0` |
| Rollback | `build/kept/e0f9ca0.exe`, SHA1 `5cfe2e9b` | keep; copy it over the installed one |
| Fork | `unreal-fixes` = `14dff39` plus a line in the guide | pushed; the planner clears it for the work PC |
| Attach from any file (`lua/config/unreal.lua`) | nvim config, main, `3cdde0b` | live |
| Logs and test scripts | `~/src/dap-dbgeng/local-logs/2026-12-16-freeze` and `-repeats` (only on this PC, ignored by git) | keep |

**Smoke test of the install**, 13:11, installed path, real config, loaded test editor, `:UnrealAttach` with `SlateApplication.cpp` from the engine open: pass. 33 rows in the tab;
10 pauses, 10 stops; step 1640 -> 1648; a 30th hit with a pause on the way stopped after 30 passes; detach 1.4 s; 0 of 75 threads suspended afterwards.

The smoke test of `e0f9ca0` at 11:55 failed through its script: it had an engine file open, which `:UnrealAttach` refused then. `c3928ce` went back, the script was corrected,
and the 12:00 and 12:01 runs passed.

**Next action:** none open here; see "Resume here" in the process log.

### A hit repeats while a break-in is outstanding (2026-12-16, filter installed as patch 23)

**What happens:** the adapter breaks in (pause, clear, any breakpoint edit, also of another line). Windows makes a thread in the target for it. Until that thread has
run to its int3, every `g` puts a thread that stands on a logpoint back on the same int3: same thread, address, registers and counter, about 1.2 ms apart. It ends
when the break-in thread gets to run. Why the engine doesn't get the thread past its breakpoint then isn't known.

Evidence (`tools/unreal/clearhit`, test program, event trace of a test build; runs in the fork's `local-logs/2026-12-16-repeats`):
- Mode `core` (program on one core, logging thread first) starves the break-in thread: 72 of 80 actions had repeats, up to 2,115 in one, on clear, edit, far edit and pause alike.
  `c3928ce` the same, so `SetInterrupt` or `DebugBreakProcess` makes no difference.
- 2,426 repeats traced in one run (552 in the longest row): all with a break-in outstanding, all with the same registers.
- In the ordinary mode a break-in takes 6 to 10 ms and only single repeats turn up (the older open issue). In the editor's three cases it took 25 to 50 ms.
- **Hit counts count the repeats:** a breakpoint for the 60th hit stopped after 0 to 10 passes in mode `core`, 10 of 10 on both builds. Ordinary mode: 0 to 2 early.
  Conditions weren't tried; they are decided on the same hits.

**What a filter would do** (same thread, address and registers as the hit before, break-in outstanding), computed from traces, before it was built:

| Trace | Drop every one | Let one through, then drop |
|---|---|---|
| One logpoint in a tight in-memory loop, 413 break-ins (worst case: real hits look like repeats) | 2 repeats dropped, **114 real lines lost** (0.28 per break-in) | 2 dropped, 0 lost |
| Two logpoints in that loop, 453 break-ins | 5 dropped, 0 lost | 1 dropped, 0 lost |
| Two logpoints, mode `core` | 16,705 dropped, 0 lost | 16,675 dropped, 0 lost |
| One logpoint in a tight loop, mode `core` (run cut off by its deadline) | 11,217 dropped, 15 lost | 11,217 dropped, 0 lost |

Staying silent only for the logpoints a clear removes loses nothing either, but leaves pause, edit and hit counts as they are.

**Dead ends:** the guess that the new thread is slow because it runs every DLL's thread start: break-in threads skip that (0 of them ran the test's). First runs showed
no repeats because hardly any hit fell into the break-in. A first "0 real lines lost" was worthless: the counter went through a register, so no two passes looked alike.

**The filter (patch 23):** "let one through, then drop", per thread and breakpoint, before conditions, hit counts and calls. Ends when the break-in arrives or fails, or
1 s after it was sent (5 s in the first build). The user's continue and steps start over and set the count of break-ins on their way to 0.

**First build (`178f87c`, 5 s), against `e0f9ca0`:**

| Check | Filter | `e0f9ca0` |
|---|---|---|
| Mode `core`: most repeats in one action | 2 | 2,115 |
| Mode `core`, stop at the 60th hit, 3 pauses on the way | 39 of 40 within 1 (one 2 early) | 0 of 10 (50 to 60 early) |
| The same with a condition as well; a condition alone | 10 of 10; 10 of 10 | not run |
| Ordinary, 60th hit, 3 pauses: more than 1 early | 2 of 40, and 3 of 15 in an earlier run (at most 3) | 4 of 40 |
| Ordinary, no pauses | 0 of 40 | 0 of 40 |
| Ordinary, 600 actions: passes never printed | 0 | 0 |
| Editor, `names_cost` | 3 of 3; dropped runs of 1 to 31 repeats | failed 1 of 2 |

**Installed build (`14dff39`, 1 s).** Wrong = late, or early by more than one per pause (the planner's bar):

| Check | Result |
|---|---|
| Mode `core`, 80 actions: most repeats in one | 2 |
| 60th hit, 3 pauses, mode `core`: count; with a condition; condition alone | 0 wrong of 20 each; exact 19, 20, 20 |
| The same, ordinary mode | 0 wrong of 40 each; exact 18, 17, 40; **at most 3 early** |
| No pauses: ordinary; `core` | 40 of 40 and 20 of 20 exact |
| Ordinary, 600 actions: passes never printed | 0 |
| Break-in 1.5 s late (`late`) or lost (`never`) | dropping ended 988 to 997 ms after sending |
| Break-in that fails (`failed_break_in.py`, adapter patched by `addfail.py`) | 29 pauses answered an error, 0 passes missing afterwards, the next pause works |

Unit 143 pass. `names`, `changes`, step rules, the pause loop and `names_cost` ran on the first build only, not again on this one.

- **A count can still be early by about one per pause:** most likely the hit let through. Pauses cause it: without them every count was right. Accepted by the planner: dropping the first one too loses real lines.
- **Real lines lost when the break-in is late for another reason:** target mode `late` makes the break-in thread sleep 1.5 s while a tight loop with equal registers runs on. The
  filter then dropped 8,000 to 10,000 real hits per action in the first build, about 1,500 to 1,950 with 1 s; after that lines came again. Artificial, but nothing tells the two apart.
- Mode `never` (the break-in thread ends without its int3): given up in the log; an edit made then is never answered, as before. Repeats in a starved
  break-in that takes longer than 1 s can print again after it.
- First build: unit 143 pass, changes, names 2 of 2, step rules pass, except `walk` (known) and `landing`: logged twice 3 in 450, `e0f9ca0` 6 in 450, the filter not involved. 180 pauses, no freeze.

**Also seen:** in mode `core` with a loop that never sleeps, the test hit its deadline on both tries: hits can hold a pause off for a long time.

### Windows Defender blocks the installed adapter (2026-12-16, settled by the user)

**09:29: the user went through the planner's steps (exclude `~/src/dap-dbgeng/build` in Windows Security, restore the file).** The exe is back, SHA1 `00597CFD…`. Build adapters only inside `build/`; one built elsewhere isn't covered. The second PC may need the same. Below is what happened.

Defender reports the c3928ce build as `Behavior:Win32/DefenseEvasion.A!ml`. 04:02: it removed `build/c3928ce-src/.../dap-dbgeng.exe` and
`build/kept/c3928ce.exe`. 04:09: it blocked `build/windows-x64-release/src/dap-dbgeng.exe`, the one Neovim starts. **Debugging from Neovim doesn't work until this is settled.**
Threat id 2147738096, severity 5. No hash: the detection record doesn't give one, and the file can't be read.
The exe is our own build of our own source. The name ends in `!ml`, a guess by a model; the adapter does suspend threads and run code in another
process, which may be what it reacts to (not proven). The user decides whether to allow it, in Windows Security > Protection history. No exclusion was
added and nothing was rebuilt or swapped in to get around it.

### Editor frozen after a pause and continue (2026-12-16, fixed, patch 22)

**Cause: a data race inside dbgeng, set off by how we pause.** dbgeng keeps "every thread is suspended" as bit 2 (value 0x2) of its global `g_EngStatus`.
Its own thread changes that variable in 64 places, none locked. `SetInterrupt(DEBUG_INTERRUPT_ACTIVE)`, the call documented as safe from any thread, ends
with an unlocked `bts [g_EngStatus], 7` and takes no lock. When a logpoint is hit between its read and its write, the write puts the old value back and the
"suspended" bit is lost. `ResumeExecution` returns at once when the bit is clear, so nobody is ever resumed. The pause itself still stops normally (its
break-in is a new thread): counts go 1 -> 2, continue takes them back to 1, and the detach leaves them there. A single step in progress stays pending too.
So any build that pauses with `SetInterrupt` has it: `c3928ce` and everything up to the fix. Function calls aren't needed. More hits per second
means more chances.

Evidence (System32 dbgeng 10.0.26200, matching pdb already in `C:\ProgramData\Dbg\sym`; `dumpbin /disasm` with the pdb next to a copy gives names):
- `tools/unreal/freeze/clear_bit.py` clears only that bit in our own adapter at a stop, then continues: no lines, all threads at 1, a pause still stops,
  continue freezes again, still 1 after the detach. 2 of 2, and normal without it. Same picture as the sample freeze and the editor.
- Natural freezes with the engine's state read live (`engine_state.py`): `EngStatus=0x5` (running, bit 2 clear), the engine's own count and the real one
  both 1. 3 of 3 natural ones with a captured state.
- `hammer.py` (test-only variant of the adapter, `addhammer.py` patches it in) breaks in every 5 ms. Through `SetInterrupt`, ~38,600 break-ins: 3 such
  freezes and 1 adapter crash. Through Windows' `DebugBreakProcess`, which never touches the variable, ~63,000: none of either.
- At a tester's pace: 1 freeze in ~4,400 pauses on c3928ce, then none in ~40,000 on both builds. Rare, but the editor had it on the first evening.

**Probably the same race, not proven:** `WaitForEvent` failing with `0x8000ffff` right after an interrupt (4 times; the adapter's wait loop then ends and tells
nobody), and the crashes at `dbgeng+0x6f37e` (`PrepareForExecution`) and `+0x1ec8df` (`MachineInfo::CheckGetPC`).

**Not explained:** with `DebugBreakProcess`, 3 of 70 runs were silent from their first second, the hammer hitting during the attach. The state read in one:
`0x2023`, bit 2 set, so not this fault; the detach freed it. The other two weren't read. On the fix, through the pause path (nothing can break in during the attach): 0 silent in 376 runs, 368 of them short.

**Dead ends:** 8 runs with a "hammer" that wasn't in the exe (the build had timed out) and 7 "silent" runs that were ordinary stops during startup: void.
A suspend count in the dump of the adapter isn't possible with the small dump type; read the engine live instead.

**The fix (patch 22, `debugger_session_break_in.cpp`; why and how to reproduce: the fork's `docs/unreal/development.md`, "No engine calls from another thread"):**
1. Pause, breakpoint edits, the 500 ms resend and the end of the detach drain call `DebugBreakProcess` on a handle held since the attach. It counts as one
   outstanding break-in, goes through the same check as before, and the drain waits for it. If it fails, the pause answers with an error.
2. `SetInterrupt` from another thread is left in two places: the memory guard, only while stopped and under a lock that keeps the engine from starting to
   wait, and once after 3 s without a break-in and 1 s without any event (a target stuck in the loader). Kernel and remote targets still use it.
   `throw_if_disposed` logs an error when an engine call comes from a wrong thread: 0 in all runs below.
3. A failed `WaitForEvent` is told in the console and the target let go, through Windows when the engine has no target any more (its own detach crashed there).
4. Safety net after the detach, once, on the handle from the attach, only with no debugger present: if every first thread stays suspended for 200 ms, clear its
   pending step and resume it once. Logged as a warning.
- A pause or edit during the attach can't reach the engine: requests are handled one by one, and the attach returns only after the first stop.

**Results on the fix:**

| Check | Result |
|---|---|
| Break-ins every 5 ms through the adapter's own pause path, 8 x 280 s | 66,438, 0 freezes, 0 crashes |
| The same, 368 short runs of 9 s (attach, hammer, detach) | ~148,000, 0 freezes, 0 silent. 10 of the first 208 logged a failed wait at the detach (harmless, the wait began on a detached session); fixed, then 0 of 160 |
| The same through `SetInterrupt`, 8 x 150 s, same conditions | 33,400: 1 freeze, 1 adapter crash, 1 failed wait |
| Pauses at a person's pace, test program, 6 set-ups | 660, 0 freezes |
| Bit cleared by hand; with a step pending; wait made to fail | the target runs on after the detach each time, no `0x80000004` |
| Editor, two 5 min sessions | 136 pauses, 130 edits during steps, every step right |
| Editor, the two checks that failed at night (`engine.py`, `names`) | pass: that editor was still starting |
| Editor, 20 other scenarios | 18 pass; `slow_eval_edits` fails on `c3928ce` too; `names_cost`, see the next point |
| Unit 153 of 153 (with the live ones), replay: the 6 known failures, names 3 of 3, changes, fields, inlined, step rules, tab | pass, except `walk` |

- `names_cost` failed once on the fix and once on the build without it, passed on `c3928ce`. Its script measures the wrong lines when **a hit repeats
  during a clear**, see Open issues.
- `walk` (other threads run the stepped code) has wrong stops on `c3928ce` just as often: 6 of 71 on the fix, 7 of 70 there. It fits the open issue about hits missed on
  shared lines, not traced.

**How it was first seen:**


**Seen once**, in a 2 min editor session on the build with the race fix and the marking (`build/kept/final.exe`), at a person's pace: pause, set a
breakpoint, continue. The adapter answered "continued", then nothing came for 30 s. After the detach the editor was frozen.

**Measured on the frozen editor:** all 83 threads had suspend count 1. One `ResumeThread` each and it ran again (547 ms of CPU in 2 s). So the
extra suspend count is the freeze. Evidence: `local-logs/2026-12-16-freeze` in the fork. The adapter's log shows nothing unusual: the last interrupt gave its break-in as always.

**The editor then crashed, 04:08:17-04:08:21,** right after that test's `ResumeThread` calls (no debugger attached any more): unhandled exception `0x80000004`, a
single step, on the game thread at `SleepNoStats` `0x7ffbf297ea13`. The logpoint whose hits fill the adapter's log until 0.2 s before the last pause is at
`0x7ffbf297ea10`, 3 bytes earlier. So a thread was left with the single step that takes it past a logpoint's instruction still pending. **Best lead:** the freeze
happens when a pause meets that step. Not proven. Crash folder, editor log: in `local-logs`. The report was not sent.

**Not new:** the same state as in "Tried and dropped: waiting 5 ms before `SetInterrupt`" below, but here without that delay. So that delay may not be what caused it there.
Not known then: the cause, and whether c3928ce does it too (both answered above). It had a logpoint with a call set (`{IsTicking()}`).

**It may be the unexplained `names.py` failure** (24 silent logpoints, no stop): a frozen target looks like that. Not proven, that log is gone.

`tools/unreal/silence.py` prints the suspend counts; `names.py` calls it when a logpoint is silent.

### A hit right after a breakpoint edit stopped the target (2026-12-16, fixed)

After an edit the adapter resumed the target first and recorded the new message or condition after, from another thread. A hit in between counted as a
plain breakpoint and stopped; every later logpoint was then silent. Old bug, c3928ce has it. Now recorded before the resume; if setting fails, the file's
breakpoints are cleared and the target runs on. `changes.py`: with the gap widened to 40 ms, 10 of 11 kinds of change fail on the old order, all pass on the new one.

### Rules for inlined helpers (step 5, 2026-12-16, patch 21)

UE 5.8 source and the DarkSwarm editor's PDBs, read in a live editor:

| Helper | What the engine does | Fields in the PDB |
|---|---|---|
| `TArray::Num`, `IsEmpty`, `IsValidIndex(i)` | `ArrayNum`, `== 0`, `0 <= i < ArrayNum` | `ArrayNum` |
| `FString::Len`, `IsEmpty` | `Data.ArrayNum - 1` (0 if empty), `Data.ArrayNum <= 1` | `Data` |
| `TSet::Num` | sparse: `Elements.Data.ArrayNum - Elements.NumFreeIndices` (`UE_USE_COMPACT_SET_AS_DEFAULT` is 0 here too) | `Elements` not seen in the PDB yet |
| `TMap::Num` | `Pairs.Num()` | `Pairs`, a `TSet` |
| `IsValid(Object)` | not null, and the object's `FUObjectItem` has neither `Garbage` (1<<21) nor `Unreachable` (1<<28) | `UObjectBase::InternalIndex`; `GUObjectArray.ObjObjects.Objects[i / 65536][i % 65536]`, 64K per chunk; `FlagsAndRefCount`, flags in the upper half |
| `Weak.IsValid()` | index and serial number match the item, then the same flags | `WeakPtr.ObjectIndex`, `ObjectSerialNumber`; item `SerialNumber` |

- **`RF_MirroredGarbage` on the object isn't enough** for `IsValid`: it misses `Unreachable`, so the item has to be read.
- `FWeakObjectPtr::IsValid()` and `FString::Len()` have callable copies in CoreUObject and Core: the truth to test the rules against.

**Built** (`inlined_rules.cpp`), approved by the planner. Also `.Get()` on `TWeakObjectPtr` and `TObjectPtr`. Flag values come from the PDB's enum.

| Check | Result |
|---|---|
| Sample with the engine's type names: empty, removed elements, 64-bit sizes, garbage, unreachable, null, unresolved, index out of range | 81 of 81 |
| Sample with other layouts (compact set, remote weak pointer, renamed field) | 10 of 10 refused |
| Editor: weak pointers to 80 live, 20 marked, 20 reused, 20 empty places, 2 unset: rule, engine's `FWeakObjectPtr::IsValid()`, `Get()` and `IsValid(Ptr)` | 142 of 142 the same |
| Editor: a map with 251 entries against its bit array, arrays against natvis | right |

- A class with its own `IsEmpty()` or `IsValid()` (`FConfigFile`, `FDS_DamageTarget`) still says "inlined": the rules know engine types only.
- `this->PersistentLevel->Actors.Num()` fails: the evaluator can't go through a `TObjectPtr` with `->`. `this->PersistentLevel.Get()->Actors.Num()` works.
- `IsValid(Ptr)` on an object that is gone says "there is no valid object there" instead of `false`.
- A call on both sides of a comparison stays unsupported (`A.Num() == B.Num()`).
- **Open: one unexplained failure of `names.py`.** The first full run on this build printed 24 FAIL lines in a row in `values` (from `U16()` on) and
  hit its 200 s limit. No crash dump from that time; its log was overwritten. Not seen again in 61 later runs of `values` on this build.
- The adapter also crashed once in those 61 runs (`dbgeng.dll+0x6f37e`, the known crash), and once in 39 on the D2 build (`installed_d2.exe`).

## Function calls: process log

Kept by the planner session (neovim-planner); the programmer session (neovim-programmer) writes code and tests.
Per step: dates, research sources, approved plan, test time given, results, and each decision with who made it.
Process (set by the user 2026-12-14): research → plan approved by the planner → implement (unit tests pass) →
20–30 min of user-like testing with full DAP logs → results recorded, no test editor or adapter left running.
Important decisions (user-visible behavior, risk to the editor or the user's work, scope, hard to undo) go to the
user; the rest the planner decides and logs here.

| Date | Step | Entry |
|---|---|---|
| 2026-12-14 | 1 | Done before this log: logpoints evaluated outside the Breakpoint callback (patch 11), plus the silent-stop pause/edit fix. Results above ("Step 1 built and measured", editor runs 1–2) |
| 2026-12-14 | 26 | In progress when the planner started: conditions/hit counts/logpoints out of the callback, skipped hits resume with `gc` (`g` dropped a step in progress, 6/6 on a test program), `??` fallback for conditions. Planner told the programmer to finish it, run a 30-min editor test, clean up, push, and report before step 2 |
| 2026-12-15 | 26 | Report: fork `f853793`, notes `dbc0a1c`. Conditions/hit counts/logpoints decided in the wait loop; `??` fallback; disconnect hang fixed (`request_interrupt`). 111/111 unit tests. Editor test ~20 min (pid 2052): 13 scenarios pass; `step_over_skipped` shows the gap; **`mt_condition` failed 3/3** (stray `0x80000003` after clearing while running) and the editor died after the third detach (exit 0x3). Step drop on a skipped hit: unchanged from the old adapter (6/6), five fixes failed. Accepted by the planner |
| 2026-12-15 | 26 | **Decision D1 (planner):** fix the stray break-ins before step 2: swallow only the adapter's own engine break-ins (DbgUiRemoteBreakin threads while an interrupt is outstanding), never a user int3 (`ensure()`/`check()`); detach drains outstanding break-ins (≈2 s cap); find the cause of the editor's exit 0x3. Plan to the planner first; 20 min test incl. `mt_condition` ×3 and a real int3 still stopping |
| 2026-12-15 | 26 | **Decision D2 (planner):** the step dropped by a skipped hit is deferred as a known gap (no regression); revisit after step 2, whose run-to-return machinery it needs. Programmer to add it, and "an unevaluable condition stops", to `debugging-guide.md` |
| 2026-12-15 | 26 | D1 plan from the programmer. Editor death cause (minidump `UECC-…AFB845F1…`): unhandled `0x80000003` on `FAsyncWriter_DarkSwarm` at `SleepNoStats+0`, original byte back: a **late hit on the adapter's own removed breakpoint**, delivered after detach. Plan: (1) log every `0x80000003` (address, thread, start address, rip, current/removed bp, outstanding interrupts) and classify; (2) continue late hits on removed breakpoints handled (rewind rip if needed); (3) swallow only extra engine break-ins; (4) detach drains pending events, 2 s cap. Tests 20 min |
| 2026-12-15 | 26 | **Approved by the planner** with: classification log kept permanently; current-breakpoint check before the removed-set check; decision logic unit-tested as a pure function; simpler break-in rule allowed if counting is fragile; a real user int3 during the drain is the programmer's call, editor survival first; extra test (pause while a `__debugbreak` is due); 15 s post-detach health check on the final `mt_condition` run |
| 2026-12-15 | — | Phone notifications for user decisions: `PushNotification` (Remote Control is on for the planner). Two tests were held back as "terminal is active", even with the screen locked; phone delivery is unproven. Third push (report ping, sent while the user wasn't typing in the planner) reached the phone: confirmed working. Fallback: ask in the planner session and wait; the user can answer from the Claude phone app over Remote Control |
| 2026-12-15 | 26 | **D1 done** (fork `d934fc4`, notes `1963ec3`, patch 13). Pure classifier `util/stray_break.h`; simple break-in rule (no counting: no extra break-ins seen); detach drains with `g` + 200 ms waits, 2 s cap; a real int3 during the drain is continued (detaching at a stop killed `target_i3` 3/6; continuing: 9/9 alive). 119/119 unit tests. `target_i3` 9 runs: late hits continued, real `__debugbreak` always stops, alive after every detach. Editor: `mt_condition` 3/3 pass (was 3/3 fail + death), regression set pass. Caveat: no late hit occurred in the editor runs. Accepted by the planner; this row is uncommitted until the programmer's next commit |
| 2026-12-15 | — | User: stop for the day after the D1 test. Planner shuts the PC down once the programmer reports, everything is closed and the notes are pushed. Work resumes 2026-12-16 |
| 2026-12-15 | 2 | Resumed the same evening (user). Call engine assigned: research and plan first, no adapter code before approval. Scope: run a function at an address with ≤4 args from a test hook; parsing is step 3, return types step 4. The plan must cover: pause/edit/detach during a call, full register restore, resuming off the breakpoint, suspend counts, the return breakpoint vs the D1 classifier, shadow stacks, exceptions, the final timeout, and which stops refuse a call. Expected test budget 30 min |
| 2026-12-15 | — | **Decision (user):** function calls come first. Marking logpoint output in the adapter (replaces the `$LP$ ` prefix workaround) is a separate feature, scheduled after function calls are fully implemented and tested. Planner moved D2 behind step 5 for the same reason |
| 2026-12-15 | 26 | **D1 reopened.** The programmer's probe found that a late hit continued in the callback still leaves the target stopped, with no stop reported (`d934fc4`: frozen 5/5 on the test program; disconnect recovers). The planner accepted D1 wrongly: its tests checked "alive after detach", not "still running after the late hit". Fix first, own commit, 20 min test with a "still running" check |
| 2026-12-15 | 2 | Plan received (research and probe results: "Call engine research and probe", fork `fe34354`). **Approved by the planner:** trampoline page instead of a return breakpoint; `NtCreateThreadStateChange` freezing; full `ymm` context; thaw all threads at 100 ms, no Wait Chain Traversal; an expression whose call crashed is disabled until edited; survival of an adapter killed mid-call not required. Added: no plain breakpoint lost silently while threads are thawed, hand-over scenarios before any editor run, one callee that runs engine code |
| 2026-12-15 | 2 | **Asked the user:** what to do when a call hasn't returned after 10 s. Planner recommends: print `<call failed: still running>`, leave it running, restore the thread when it returns, no force rewind |
| 2026-12-15 | 2 | **Decision (user):** a call that hasn't returned is left running, no force rewind; the limit is **5 s**, not 10. Planner added: while it's still out, other hits of that expression skip the call at once instead of waiting 5 s each |
| 2026-12-15 | 26 | **D1 fixed again** (fork `89b76aa`, notes `d49b41d`, patch 14): int3 filter off (`sxd bpe`), status reset after wait timeouts, lost `SetInterrupt` resent after 500 ms (cause unknown). ~22 min of tests. Test program: 179 rounds, 298 late hits, still running after each; 35/35 real `__debugbreak`s stopped. Editor: `mt_condition` 3/3 and four regression scenarios pass, but none of the faults occurred there. 119 unit tests pass, 16 skipped. Accepted by the planner |
| 2026-12-15 | 3 | **Decision (planner):** a failing logpoint expression costs ~2 s per hit (old behavior). Step 3 must cache the failure per expression, since an uncallable function would hit it every time |
| 2026-12-15 | 2 | **Done** (fork `238cee1`, notes `ea89f90`, patch 15), ~25 min of tests. Engine runs functions from a test hook (`DAPDBGENG_TEST_CALLS`). Test program: all scenarios pass, stress 334/334 pauses, 489/489 left-running calls restored, no corrupt registers. Editor: `FMemory::Malloc` and `UE_LOG` calls work, four regression scenarios pass. Skipped unit tests need SDK dbgeng; with System32's, 141/141. Accepted by the planner |
| 2026-12-15 | 3+4 | **Decision (planner):** parsing and scalar results planned and built as one piece; a parsed call is useless without its result. Logpoints only. Research and plan assigned, incl. a table of which of the user's four calls have a callable copy in DarkSwarm. Must refuse: ambiguous functions, struct-by-value returns, null `this`. Test budget 30 min. Skipped hits during a call get a console notice, at most one per second |
| 2026-12-15 | 3+4 | Plan received (research: "Finding and typing the function", notes `ca179f6`, probes fork `7633c79`). **Approved by the planner:** DIA for symbols, `msdia140.dll` copied by the build; v1 = the four call forms, chains, leading `!`, one comparison; one 5 s limit per log line. Added: refuse on a PDB mismatch or an unreliable object location; plain expressions must print exactly as before; an editor test on a method that reads its object. Missed by the plan: the user's original call is their own `FDS_DamageTarget::IsValid()`, not `IsValid(UObject*)`; to be checked first and used as the acceptance test. Step 5 is needed for `TArray::Num` and `IsValid(UObject*)`, not for `FVector::IsZero` |
| 2026-12-15 | 3+4 | Programmer: the user's `FDS_DamageTarget::IsValid()` has no copy to call; Unreal builds DebugGame with `/Od /Ob2`, so inline functions are still inlined. `GetKind()`, which it wraps, has one: it's now the acceptance test. Options: (A) `bUseInlining=false` in the user's own UBT config (`/Ob0`, full rebuild, untested on the installed engine), (B) `#pragma inline_depth(0)` in the project, (C) step 5 rules. **Asked the user;** planner recommends changing nothing now and trying A before step 5. v1 continues |
| 2026-12-15 | 5 | **Decision (user):** inlining stays on in their builds; they rely on it to speed up slow iteration loops. Build options A and B are dropped. Step 5 is field-reading rules, `TArray::Num()` and `IsValid(UObject*)` first, after v1 is accepted |
| 2026-12-15 | 3+4 | v1 works on the test program (103/103 values, 34 refusals, 74 call-free expressions unchanged). The adapter exited once under 1200+ back-to-back edits. **User asked for a time cap;** planner set 30 min, then record it as an open issue with crash capture and move on to the editor test |
| 2026-12-15 | — | **User: stop the adapter-exit hunt and pause all work.** v1 isn't accepted: editor test, guide and release are still to do. Programmer records its state and parks unfinished code on a separate branch |
| 2026-12-15 | 3+4 | **User: pause cancelled, continue. Stress tests matter, at a pace a person can reach.** Planner's scale: edits 0.3-2 s apart for 5 min, plus clear-all bursts over 10 and 20 files (one `setBreakpoints` per file, from one keypress); after each, a logpoint must print within 2 s. Interrupt delay ships as its own commit if it passes; then v1's game-module test, guide, release |
| 2026-12-16 | 3+4 | **v1 done and accepted by the planner** (fork `d100ff5`, notes `86a4618`, patch 16; installed on the home PC). Editor: `GetKind()` None and Crawler, the `!= None` comparison, the inlined message and `CountOccupied()` all correct; 148/148 unit tests; call-free expressions unchanged. Pace tests pass. Interrupt delay **not shipped**: it froze the target twice, once at a person's pace. Left for the user: the real line `DS_DamageWorldSubsystem.cpp:157` in play; the build on the second PC |
| 2026-12-16 | D2 | **Decision (planner):** lost steps (D2) before step 5. With a call in a busy logpoint 7 of 43 steps were lost, against about 2 of 190 without, so calls worsen it. Research and plan assigned, 60 min cap. The user was told and can swap the order |
| 2026-12-16 | D2 | Research: any skipped hit during a step loses it (14-100 of 100, depending on the case); calls don't make it worse, so the reason for moving D2 forward was wrong, but the gap is bigger than thought. **Approved by the planner:** keep the engine's step and rebuild it with a one-shot, thread-specific breakpoint after a skipped hit (probe: 0 of 1950 lost); include edits during a step; step out reports "step". Added: step in must stop in the entered function; never place the breakpoint on a guess; its address goes through the D1 classifier and drain |
| 2026-12-16 | D2 | **Decision (planner):** logpoint lines printed twice while another thread is stepped: separate commit after D2. Identical registers alone isn't enough to drop a hit, because `/Od` loops can repeat them; the cause must be pinned down too, 30 min cap |
| 2026-12-16 | D2 | Progress 01:16: 3,200 steps on the test program, 0 lost, 0 misplaced; the `events` test still shows 3 wrong stops and a failed detach. **Decision (planner):** work in progress is built in a separate folder and the accepted exe goes back to the installed path, so the user can debug meanwhile. 45 min left for D2; 5-step smoke run before any long run |
| 2026-12-16 | — | **User:** keep working, use the time well; the planner is responsible for keeping the programmer on track. **Planner:** whole queue sent with limits so nobody waits between items: D2 + a hard cap on the detach drain (~02:20, install without asking if all bars are met), double print (30 min), step 5 plan (30 min, the only approval gate). Planner checks in about every 25 min |
| 2026-12-16 | 5 | Planner's scope, from use counts in the DarkSwarm source: `Num()` 1193, `IsValid(Ptr)` ~1840, `.Get()` 1162, `TWeakObjectPtr` 684 declarations, `IsEmpty()` 516, `IsValidIndex()` 138. Rules only on exact engine types, field names from the PDB, memory reads only, each rule checked against compiled code |
| 2026-12-16 | — | **User:** when everything is finished, document the work and shut the PC down. Microsoft Paint may be ended if it's still open (the user said so); nothing else should block. Planner's order: queue above → build step 5 → logpoint output marked by the adapter → docs and pushes → nothing running → `shutdown /s /t 120`, not forced. If something needs the user, document it and shut down anyway |
| 2026-12-16 | — | Usage credits are off; the 5-hour limit (71% at 01:26, resets 02:40) may cut both sessions off. Programmer pushes checkpoints to `wip/d2`, tests clean up after themselves. Planner has wake-up timers at 02:43 and 07:50 and restarts the programmer then; whether a session resumes by itself after a limit is untested |
| 2026-12-16 | — | **User:** push a notification every time the programmer moves to a next step. Programmer messages the planner at each step change; the planner checks it and sends the push |
| 2026-12-16 | D2 | **Done, installed, accepted by the planner** (fork `76a17a6` detach deadline, `14489e0` steps; notes `212e4c3`, patches 17-18). Test program: 3200 steps, 0 lost, 0 misplaced. Editor: 421 of 421 steps in 5 min with 43 pauses and 71 edits; 12 of 13 scenarios, the 13th (`slow_eval_edits`) fails the same on `d100ff5`. Detach with events every 16 ms: 20 of 20. Open: which 8 unit tests are newly skipped; an 8-run detach under nonstop debug output. Next: double print, 30 min |
| 2026-12-16 | — | **Double print accepted:** ~80% of repeats dropped, 0 real hits lost in 16,000 lines; the rest can't be told from a loop that counts in memory, so it's an open issue. Detach under nonstop debug output: 8 of 8, slowest 2.28 s |
| 2026-12-16 | — | The skipped replay tests had never run on this PC (sample programs in another build folder). Now: 13 pass, 4 skip, 8 fail always, also on `d100ff5`. **Decision (planner):** 20 min to compare with upstream's base commit; a regression from the fork is fixed before step 5 is built, otherwise it's noted as an environment limit |
| 2026-12-16 | — | Replay tests found **two regressions from `9628a1a` (2026-12-12)**: setting a struct field from Locals ran the register command instead (a field named like a register would have overwritten it), and stack locals had no address. Fixed on `fix/set-struct-field` (`51f7122`); install approved after an editor check. Six other replay tests fail the same on upstream v0.3.0 with System32's dbgeng, cause unknown; function and data breakpoints and the exception filter get a 10-min hand check. Next: step 5 plan |
| 2026-12-16 | 5 | Regression fixes installed (`c3928ce`). Function and data breakpoints and the C++ exception filter work by hand. **Step 5 plan approved by the planner:** rules only where the interpreter says "inlined": TArray, FString, TSet, TMap, `IsValid(Ptr)`, TWeakObjectPtr, `TObjectPtr::Get()`. `IsValid` reads Garbage and Unreachable from the object's entry in GUObjectArray (the planner's RF_MirroredGarbage was wrong; checked in UE 5.8 `Object.h:1861`). Bars: 0 wrong values, 0 lost steps. Setting a field behind a pointer from Locals: not tonight, to be offered to the user |
| 2026-12-16 | 5 | Built, pushed and installed, but the first full `names.py` run on that build failed (24 FAIL lines in `values`, log lost) and the programmer installed after a passing rerun. Later 60 of 61 `values` runs passed (1 known dbgeng crash). Editor: 142 of 142 object and weak pointer answers match the engine. **Decision (planner):** installed exe goes back to `c3928ce` until the failure is explained or 10 full runs (3 cold) stay clean, 30 min cap. A failed run isn't cancelled by a passing rerun |
| 2026-12-16 | 6 | Logpoint marking plan **approved by the planner:** `source` and `line` on the logpoint's output event; `dap.lua` uses them and falls back to the `$LP$ ` prefix for an older adapter; the prefix is still written for now. The REPL must look the same as before |
| 2026-12-16 | 5 | The failure never repeated (7 full runs on step 5, 3 cold or under the same conditions; 3 on `c3928ce`); lines were missing, not wrong. Open issue. **Found on the way:** after a breakpoint edit the target was resumed before the new logpoint message was recorded, so a hit in between stopped the target; `c3928ce` has it too. **Planner:** fix approved for every kind of edit, as its own commit. Step 5, the fix and the marking are installed once, when all bars are green. Installed until then: `c3928ce` |
| 2026-12-16 | 5+6 | **Stopped for the night, nothing installed.** Final build: the editor froze once in the 2 min session at a person's pace (every thread one suspend count too many). Windows Defender then blocked our own adapter (`Behavior:Win32/DefenseEvasion.A!ml`), including the installed exe. **Planner:** no exclusion and no workaround; that's the user's decision. The freeze is researched before any install |
| 2026-12-16 | — | **User** handled Defender (folder exclusion and restore) and the installed adapter is back. Planner sends the programmer to the freeze |
| 2026-12-16 | freeze | The installed `c3928ce` has the freeze too: 1 in ~4,400 pauses on the test program with a plain logpoint (pause, edit, continue), so the call engine isn't the cause. 0 in ~6,500 on the newer build. Planner told the user: save before debugging with logpoints. Research goes on |
| 2026-12-16 | freeze | **Cause found:** `SetInterrupt` from our pause thread writes dbgeng's global status unlocked; colliding with a logpoint hit it loses the "threads suspended" bit, so continue resumes nothing. Reproduced by clearing the bit (2 of 2) and read live in 3 natural freezes; `DebugBreakProcess` instead: 0 in ~63,000 (SetInterrupt: 3 in ~38,600). Test program only. **Fix approved by the planner:** `DebugBreakProcess` for pause, resend and drain; failed waits reported; safety net after detach; no other cross-thread engine calls. 90 min, planner gives the install go-ahead |
| 2026-12-16 | Freeze | **Fix accepted, install approved** (`e0f9ca0`: freeze fix, step 5, breakpoint-edit race, marking). Checked by the planner: logs and code. ~214,600 break-ins on the test program, 0 freezes; the old way in the same conditions froze, crashed and lost the target once each in 33,400. Editor: 136 pauses in two sessions, clean. Silent starts 0 of 376 without break-ins during the attach; the older 3 of ~70 stay unexplained. **Accepted exception:** one `SetInterrupt` after 3 s without a break-in and 1 s without events, for a target stuck in the loader: with no events the engine isn't writing the flag. Failures accepted because `c3928ce` shows the same: `slow_eval_edits`, `walk`, `names_cost` (hit repeated during a clear). |
| 2026-12-16 | Freeze | **Installed and cleared** (`e0f9ca0`, SHA1 `5cfe2e9b`, home PC 12:01). First smoke failed because the script ran `:UnrealAttach` from an engine file; rolled back, script corrected, installed again, smoke passed on the installed path. Checked by the planner: hash, log, `unreal-fixes` pushed, nothing left running. `unreal-fixes` is cleared for the work PC |
| 2026-12-16 | Repeats | Plan approved for a logpoint hit that repeats while its breakpoint is cleared: reproduce and measure only, 30 min; the fix needs a new go-ahead |
| 2026-12-16 | Repeats | Confirmed: any outstanding break-in repeats a hit, and hit counts count the repeats, so they stop early. **Fix approved**: while a break-in is outstanding let one identical hit through, then drop (0 real lines lost in 413 break-ins in the worst-case loop; dropping every one lost 114). Before the hit counter and the condition. Planner's reason: a hit count that stops early is a wrong answer, an extra line isn't. 30 min, install needs a new go-ahead |
| 2026-12-16 | Config | **User said yes:** `attach_to` in `lua/config/unreal.lua` drops its project check, so `:UnrealAttach` works with an engine file open. Given to the programmer, after the repeat filter |
| 2026-12-16 | Repeats | Filter `178f87c` reviewed by the planner (code and numbers). **Accepted:** a hit count can be up to 1 early per pause or edit; dropping the first one too would lose real lines. **Give-up 1 s instead of 5 s:** a filter that runs on against a late break-in dropped 8,000-10,000 real hits in a forced case. Also: the count of outstanding break-ins goes to 0 at a stop, so a lost one can't hold hits back after it. **Install approved on condition** that the rebuilt version passes clearhit, hitcount, unit and the smoke; any failure comes to the planner |
| 2026-12-16 | Repeats, attach | **Installed and cleared** (`14dff39`, SHA1 `3e30165f`, home PC 13:11; attach fix `3cdde0b`). Planner reran on the installed exe what the programmer hadn't: names 9 of 9, changes, pause loop 40 rounds without a freeze, 17 step rules all ok, `landing` logged twice once in 12 (older issue). `detach_output` 12 rounds overran a 240 s limit; 8 rounds take 188 s on this build and on `e0f9ca0` (slowest detach 2.30 and 2.26 s), so the limit was too short. Not rerun on the final build: replay and `names_cost`. Resetting the break-in count at continue and step instead of at the stop: accepted |

### Resume here

**How the work is organised.** Two Claude Desktop sessions, both in `~/AppData/Local/nvim`:

- **neovim-planner** plans, evaluates and decides. It doesn't edit code or commit. It keeps this log and sends the user phone pushes for reports and decisions.
- **neovim-programmer** writes code, runs tests, records findings in these notes, and commits/pushes both repos (fork `unreal-fixes` → remote `mine`; config `main`).
- Every decision goes from the programmer to the planner. The planner decides the small ones and asks the user about the important ones (with a push).
- Each step runs: research (sources recorded) → plan sent to the planner → approve/adjust → implement (unit tests pass) → 20–30 min test budget set by the planner → report → results in these notes → no test editor or adapter left running.
- Docs are written before any pause, without the user asking.
- Tests stay at a scale the user could reach in a working day (user, 2026-12-15: tens of thousands of breakpoint edits is unrealistic). A fault seen only far beyond that is noted as an open issue, not chased.

**State (2026-12-16, 13:45).**

- Installed on the home PC: `14dff39`. Rollback: `build/kept/e0f9ca0.exe`.
- Work PC: `unreal-fixes` is cleared for use (`6306c98`; one line of docs since). The user hasn't said yet that it's built there. Its Defender may flag the adapter too.
- Sessions never change Defender settings; a new detection goes to the user.
- No work is in progress.

**Next, in order.**

1. Offer the user: setting a field behind a pointer (fields of `this`) from Locals. Not before they say yes.
2. For the user: try `{DamageRequest.Target.GetKind()}` at `DS_DamageWorldSubsystem.cpp:157` in play.

**User decisions that still hold.** Function calls come before everything else. A call is given 5 s, then left running, no force rewind. Inlining stays on in their builds: no `bUseInlining=false`, no `inline_depth` pragma.

## Open issues

- **The adapter can crash when breakpoints are edited many times within milliseconds** (about 1 in 5000 edits, the released build too). The
  target dies with it. Not seen at a person's pace. See "The adapter crash under fast breakpoint edits".
- **`{Member}` without `this->` costs about 1 s per hit in the editor.** Write `{this->Member}`.
- **An interrupt sometimes gets lost in dbgeng** (2 of 880 in the final `latehit.py` run); cause unknown, recovered after 0.5 s by patch 14.
- **The engine misses hits when several threads run the same breakpoint line** (found 2026-12-16, old and new builds). Three threads on one line, no
  stepping: of 100 continues 17 skipped at least one round and 15 reported the same round twice; on a line only one thread runs, 100 of 100 exact. So
  counts and logs from worker-thread code can have gaps, and a step there can be missed.
- **A logpoint line is still printed twice now and then** (about 6% of lines with two busy logpoints, was 20%; patch 19). What's left: the thread's own
  hit is the first event after its resume, with the same registers. A real pass of a loop that counts in memory only looks the same (252 such cases,
  41 of them repeats), so dropping them would lose real hits. Conditions and hit counts see these repeats too.
- **Fields behind a pointer can't be set from Locals or a watch** (`this->Scale`): the engine's `WriteSymbol` refuses, in upstream v0.3.0 too. A field of a
  local struct works. Way round, tested in the editor: `?? this->Scale = 2` in the console. Likely fix: write the bytes at the known address ourselves.
- **Six replay tests fail with System32's dbgeng, in upstream v0.3.0 with the same text** (2026-12-16): memory read/write, set expression, function,
  instruction and data breakpoint, C++ exception filter. Why isn't known. By hand (`tools/unreal/fields/fields.py`) set expression, memory write, function and
  data breakpoints and the exception filter do work; instruction breakpoints weren't tried.
- **Fixed 2026-12-16 (nvim `3cdde0b`): `:UnrealAttach` and F5 refused from an engine file** ("No .uproject above this file"). `attach_to` called `find_project` and never used
  the result. Tested with F5 and the command from an engine file, the `.uproject` and an empty buffer: attach, second attach ("already attached"), no editor running.
- **A hit repeats while the adapter breaks in: at a pause, clear or edit** (found 2026-12-16, `c3928ce` too). Seen in the editor as 7 to 16 equal lines in 25 to 45 ms.
  **Fixed by patch 23**, except: one extra line or count per pause or edit. See "A hit repeats while a break-in is outstanding".
- **Hits can hold a pause off**: with the program on one core and a logpoint in a loop that never sleeps, the break-in thread hardly gets to run (both tries ended at the
  test's deadline). Not looked into.
- **A data breakpoint stops at every write**, also when the value stays the same, and gives "breakpoint" as its reason.
- **A failing expression in a condition or watch is slow** (a misspelled name in a watch: 23 s); in logpoints it costs that once since patch 16. Before: and nearly stops the editor (`{$TID}` on `SleepNoStats`: 4 lines and 0-1 frames in 8 s; without it 2263 lines, 24 frames).
- **A `__debugbreak` is sometimes reported twice** (1 in ~70, 2 ms apart); a second continue clears it. No work planned.
- **Killing the adapter during a function call can kill the target** (patch 15). Survival isn't promised.

- Unprefixed globals only resolve in modules whose symbols are loaded (patch 8). Write `UnrealEditor_Core!GEngineIni`.
- Hover of a word that isn't a variable takes ~1.5 s (search of loaded modules). A watch that fails in the data model
  tries the symbol group, then errors (no command fallback since patch 9).
- Hit counts and logpoints run at ~6 hits/s on the test line (each hit is a real stop + continue in the adapter).
  Unclear whether that is the adapter's overhead or the background editor's tick rate.
- Header breakpoints land in one module only (root cause 9).
- Module guess misses → breakpoint unverified (patch 9). No retry when the module loads later: set it again.
- Type names are HTML-escaped only on the old symbol-group path (registers, watch fallback).
- Upstream-side fixes still worth making in the fork: advertise `supportsEvaluateForHovers` (root cause 19); the
  Neovim config works around it for now.
- `:UnrealAttach` picks the first editor when several run; no picker.
- Logpoint cost per hit not measured (each hit is a real stop + eval + continue inside the adapter; ~6 hits/s seen,
  probably the background editor's tick rate).
- Engine-side console breakpoints always stop (root cause 3).
- Root cause 26: a breakpoint resumed one byte late corrupts the editor's registers (crash in the user's Step Out).
  Not reproduced on a test program or on a test editor's engine line (both clean). Next: the user's own line in the
  game module with PIE running, ideally with `dap.set_log_level("TRACE")` so nvim-dap's requests are logged.
- Root cause 26: with several threads on one breakpoint, detaching can leave a stale single-step/breakpoint trap
  that kills the target (seen on `target_mt.exe`, not yet on the editor).

## Rescue: editor frozen after the adapter died

With detach-on-exit, a killed adapter leaves the editor alive but suspended if it was stopped (CPU time stops moving,
`Responding = False`). Each dead session leaves one extra suspend count per thread. Fix: attach again, run `~` to see
`Suspend: N`, run `~*m` N-1 times (the current session's own count is undone by the detach), then detach.
Tested once: editor came back. **Only after a pause stop.** If the editor was stopped at a breakpoint, it crashes
with `0x80000003` a few seconds after the rescue (root cause 16): save nothing, it's gone. Script:
`rescue.py` logic is `start()`, `~`, `~*m` × (max suspend − 1), `finish()`.

## Testing

Scripts in the fork's `tools/unreal/` (moved there 2026-12-13 with repo-relative paths; the fork's
`docs/unreal/development.md` has the current list; Python 3.14 at `~/AppData/Local/Python/bin/python.exe`, run with `-I`):

- `launch_editor.ps1 -Project <uproject>`: starts a DebugGame editor, waits for the window + 30 s, prints the pid.
- `dbgeng_probe.py`: DAP client (`Dap` class), memory sampling, `alive(pid)`. Adapter path from `DAPDBGENG` env var,
  default the fork's exe. Also the original six-test run.
- `dbgeng_short.py <pid> detach|logpoint|condition`: one isolated session per test. `start()` waits for the
  attach stop (one stop since `7934333`). `finish()` detaches and never kills a stuck adapter.
- `dbgeng_patched.py <pid> <adapter.exe>`: DAP-level conditions + logpoints on `SlateApplication.cpp:1631`.
- `dbgeng_model.py <pid>`: one stop on the test line; locals, expansion, hover, watch through the data model.
- `dbgeng_hits.py <pid>`: hit condition `30`, `% 10` logpoint vs plain logpoint, invalid hit condition.
- `dbgeng_memory.py <pid> [soft_mb] [cap_mb]`: unqualified names, then `ld *` under a low soft limit
  (`700 3000` for a quick run); prints the watchdog's log lines.
- `killtest.py <pid>`: kill the adapter while attached; then a breakpoint set after attach.
- `dap_probe.py`: the old lldb-dap harness; stays in this notes folder (`tools/`), not in the fork.
- `rescue.py <pid>`, `dump.py <dmp> [command …]`, `root-cause-26/`: see the fork's `development.md`.
- `dbgeng_stress.py <pid> [phase ...]`: run with `-I -X utf8`. Phases `cycles stops burst bad churn logpoint exits`,
  plus opt-in `unknownfile`. Checks after each phase that the editor is alive and burning CPU (not suspended).

### Stress results (2026-12-13, adapter at commit `5d9e423`)

| Phase | Result |
|---|---|
| cycles: 10 × attach, stop, scopes, detach | pass; ≤ 4.4 s each, ≤ 0.15 GB |
| stops: 150 stops × (stack 20, scopes, locals, expand, hover, watch) | pass; 0.15 → 0.15 GB, stale ref refused |
| burst: 300 requests sent without waiting | pass; all answered in 0.2 s |
| bad: 23 hostile requests | pass except `bc *` as a watch (root cause 15); 10k-char hover 1.7 s |
| bad: breakpoint in an unknown file | **fail**: never answered, 3.65 GB, queue blocked (root cause 14) |
| churn: 60 `setBreakpoints` while running | pass; 0.8 s total, no stray stops |
| churn: 20 × pause/continue | 2/20: script reused a dead thread id (root cause 18) |
| logpoint `LP {TickType}` for 60 s | pass; 362 lines (6.0/s), every value evaluated, 0.136 GB flat |
| exits: stdin closed while stopped | pass; adapter exits, editor runs |
| exits: stdin closed while running | **fail**: adapter stays attached (root cause 17) |
| exits: stdin closed mid-request | not run (blocked by the previous case) |

Lost one test editor (pid 14820) to root cause 16 during the run.

After patch 9 (same day, editor pid 21868): **52/52 pass** in 211 s. Per-stop work p50 0.01 s, max 0.14 s; adapter
0.147 GB flat over 150 stops; `bc *` watch refused; unknown-file breakpoint unverified in 0.0 s at 0.03 GB;
pause/continue 20/20; all three abrupt exits → adapter exit code 0, editor running. `dbgeng_model.py` and
`dbgeng_hits.py` still pass (GEngineIni watch 0.5 s, hit count 30, ratio 30/3).

Test line: `Engine/Source/Runtime/Slate/Private/Framework/Application/SlateApplication.cpp:1631` in
`FSlateApplication::Tick`, hit every frame, local `TickType`.

## Gotchas

- **Test scripts must always disconnect**, even when an assertion fails: wrap the body in `try/finally: finish()`.
  A crashed script closes the adapter's stdin; before patch 6 that killed the editor (root cause 10).
- **Never stop a test script with Claude Code's `TaskStop`** (or anything that kills the process tree): the adapter is
  a child and dies with it. Let a stuck script finish, or close the adapter's stdin.
- **Never wrap a test in `timeout`** or otherwise kill the adapter: before patch 4 that killed the editor (lost two
  editors that way), after it the editor freezes.
- Engine commands need the module: `` bp `UnrealEditor_Slate!SlateApplication.cpp:1631` `` after `ld UnrealEditor_Slate`.
  A bare file name returns "could not be resolved" because the symbols aren't loaded yet.
- dbgeng shows `UnrealEditor-Slate.dll` as module `UnrealEditor_Slate` (dash → underscore).
- vcpkg + deep folders hit the 260-character path limit (`C1083: Cannot open compiler generated file: ''`). Pass
  `-DVCPKG_INSTALL_OPTIONS=--x-buildtrees-root=<short dir>` to configure; it's a CMake variable, not an env var.
  `~/src/dap-dbgeng` is short enough without it.
- `cmd //c build.cmd` from Git Bash starts in the caller's folder; the script does `cd /d "%~dp0"` first.
- The repo has its own upstream `CLAUDE.md`: project docs, not instructions for this setup.
