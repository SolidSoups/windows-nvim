# Debugging the Unreal editor from Neovim: user guide

What works as of 2026-12-13, how to drive it, and the habits that keep the editor alive. The internals, numbers
and root causes are in `debugger-dbgeng.md`.

## What you have

- **Attach and detach** to a running editor in about 3 s, with the editor's memory untouched. The adapter stays
  under 0.25 GB in normal use and is capped at 5 GB (it aborts its own symbol search at 4 GB).
- **Breakpoints** in engine and game source, plus **conditions**, **hit counts** and **logpoints** that print
  values without stopping.
- **Readable Unreal types** everywhere values show: `FString` as `"Engine"`, `TArray` as `Num=1, Max=4` with its
  elements as children, plus `[Raw View]` for the real fields. This comes from the engine's own `Unreal.natvis`,
  loaded automatically.
- **Hover** over a name for its value. It only ever evaluates C++, so hovering `g` or `bc` can't run a debugger
  command.
- **Watches**, **locals**, **threads and call stacks**, and a **Debug Console** for raw debugger commands.
- **Safe exits**: closing Neovim, `:UnrealDetach`, or Neovim crashing all leave the editor running, even when it's
  stopped at a breakpoint.

## Keys

| Key | Fallback | Does |
|---|---|---|
| `F5` | `<leader>dc` | Continue; with no session, attach to the running editor (`:UnrealAttach`) |
| `Shift+F5` | `<leader>dd` | Detach, editor keeps running |
| `F6` | `<leader>dp` | Pause the editor |
| `F9` | `<leader>db` | Toggle breakpoint |
| `Shift+F9` | `<leader>dB` | Conditional breakpoint (prompts for a C++ condition) |
| | `<leader>dH` | Hit-count breakpoint (prompts: `20`, `>= 20`, `% 10`, …) |
| | `<leader>dl` | Logpoint (prompts for a message; `{expr}` prints a value) |
| | `<leader>dx` | Clear every breakpoint, conditional, hit-count and logpoint |
| `F10` | `<leader>dn` | Step over |
| `F11` | `<leader>di` | Step into (Windows Terminal no longer takes F11 for fullscreen; `Alt+Enter` still does) |
| `Shift+F11` | `<leader>do` | Step out |
| | `<leader>dh` | Value under the cursor in a float |
| | `<leader>dw` | Add the word under the cursor to Watches |
| | `<leader>dv` | Show or hide the debug panels |

Inside the panels (dap-view): `]v` / `[v` switch panels, `g?` lists the keys.

| Panel | Keys |
|---|---|
| Scopes | `<CR>` expand, `s` set value |
| Watches | `i` / `a` add, `e` edit, `d` delete, `c` copy value, `s` set value, `<CR>` expand |
| Breakpoints | `<CR>` jump, `d` delete, `i` toggle, `s` set condition, `m` set log message |
| Threads | `<CR>` jump to frame, `f` filter, `t` show or hide library frames |
| Repl | debugger commands (`ld UnrealEditor_Engine`, `k`, `lm`, …) |
| Logpoints (`L`) | only logpoint output, with time and `File.cpp:line`; `<CR>` jumps to the logpoint. Workaround (2026-12-15): `<leader>dl` stores messages as `$LP$ <text>` and the tab keeps lines with that prefix, so logpoints set with `m` in Breakpoints don't show. Real fix: the adapter tags logpoint output with its source and line |

Commands: `:UnrealAttach`, `:UnrealDetach`, `:UnrealBuildDebug` (build, launch, attach from the first frame so
startup code can be debugged), and the `<leader>u` menu's Attach Debugger.

## Using it well

**Breakpoints.** Set them before or after attaching; both work. A filled `●` is verified. A hollow `○` means the
adapter couldn't place it. Hover it in the Breakpoints panel for the reason:

- "No loaded module matches this file's folders": the module isn't loaded yet (a plugin that loads later).
  Toggle the breakpoint again once it has loaded.
- "Hit condition … is not valid": use `N`, `== N`, `>= N`, `> N`, `< N`, `<= N` or `% N`.

**Hit counts** follow Visual Studio's rules. `20` (or `== 20`) stops on the 20th hit only. `>= 20` stops on every
hit from the 20th on. `% 10` stops on every 10th hit. With a condition too, only hits where the condition is true
count. The count restarts when you set the breakpoint again or attach again.
Each pause or breakpoint edit while it counts can make it stop up to one hit early.

**Logpoints** print to the Repl panel and keep running: `Tick {TickType}` prints `Tick PlatformAndInput (0x2)`.
Use `{{` and `}}` for literal braces. Combine one with a hit count (`% 10`) to sample a hot line.
For a member of the current object write `{this->Member}`, not `{Member}`: the short form costs about 1 s per hit in the editor.

**Calling functions in logpoints.** Conditions, watches and hover can't call anything: they only read memory.

| Write | Example |
|---|---|
| a method on an object or pointer | `{Request.Target.GetKind()}`, `{Enemy->GetHealth()}` |
| a chain | `{First->Next()->Count()}` |
| a free or static function | `{Twice(4)}`, `{UMyLibrary::Static(Count)}` |
| `!` in front, or one comparison with a plain value | `{!Box.IsEmpty()}`, `{Target.GetKind() != EKind::None}` |

**A call runs the real code in the editor, at every hit, with everything it does**: a function that spawns, logs, locks
or changes a value does so each time the line is reached. Call only functions that just look something up.

**Unreal's small helpers work although they are inlined** (adapters from 2026-12-16 on; an older one prints "is inlined here"). The adapter reads the fields the engine's code would read; nothing runs:

| On | Works |
|---|---|
| `TArray` | `Num()`, `IsEmpty()`, `IsValidIndex(3)` |
| `TMap`, `TSet` | `Num()`, `IsEmpty()` |
| `FString` | `Len()`, `IsEmpty()` |
| An object pointer | `IsValid(Ptr)`, `!IsValid(Ptr)` |
| `TWeakObjectPtr` | `IsValid()`, `Get()`, `Weak.Get()->GetX()` |
| `TObjectPtr` | `Get()`; use it to go further: `{this->PersistentLevel.Get()->Actors.Num()}` (`->` straight on it fails) |

`IsValid(Ptr)` on a pointer whose object is gone says `there is no valid object there`. A class with its own `IsValid()` or `IsEmpty()` is
not covered.

What is refused, with `<error: reason>` in the log line:

- **Inlined functions:** `IsValid is inlined here, no copy to call`. Unreal inlines small functions in DebugGame too, so your own
  short getters are often gone. Read the fields instead. Unreal's common ones work anyway, see below.
- More than one function that fits, a wrong argument count, unknown names.
- Functions that return a struct or string by value (`GetName()`, `GetActorLocation()`).
- A null or unreadable object, or a variable the compiler has dropped at that line.
- Modules whose PDB isn't from the same build as the loaded DLL.

Cost in an editor: about 2 ms per call at each hit, on top of 2-3 ms for the hit itself (a field: 0.3 ms).

Limits: all calls of one log line together get 5 seconds. A call that takes longer is left running and the line says so. A call that
crashes is caught, and that logpoint doesn't call it again until you edit it. Other threads run on when a call takes over 0.1 s; breakpoint hits
they pass in that time are counted in a console line.

A **condition that can't be evaluated stops**, as in Visual Studio: a typo, a function call, or a variable the
compiler optimized out at that line (engine code is optimized; `TickType` reads at the top of
`FSlateApplication::Tick` but not a few lines down). If a "false" condition keeps stopping, check the variable in
Locals at that stop.

**Stepping** works with logpoints and false conditions in or around the code you step through. A real breakpoint, a crash or
a `__debugbreak` on any thread during a step stops there, and the step is over. If the console says
`step lost, press pause`, the adapter couldn't find its way back: press `F6`.

**Changing a value:** locals and fields of a local struct can be set in the variables window. A field behind a pointer, such as anything in `this`, can't:
type `?? this->Scale = 2` in the debug console instead (`1` and `0` for a bool).

**Other breakpoints** the adapter knows, checked on a small program: by function name (`Module!Class::Function`), on a variable (stops at every write, also of the
same value), and on C++ exceptions (filter `cpp`).

**Hover and watch** take C++ expressions in the stopped frame: locals, `this->SlateWindows`, member chains,
casts. Function calls (`Actor->GetName()`) are untested; read fields or expand the value instead. A global from a
module whose symbols aren't loaded needs the module name: `UnrealEditor_Core!GEngineIni`,
`UnrealEditor_Engine!GWorld`.

**A misspelled name in a logpoint** is searched for in every module once: the editor stands still for about 12 s, and the Repl says so
first. After that it prints `<error: ...>` at no cost until you edit the breakpoint. Inside a call, an unknown name is refused at once.

**Pause** stops the editor on a thread Windows injects for the break, which has no source. Open the Threads panel
and pick the game thread (its stack runs through `FEngineLoop::Tick`), then step or inspect from there.

## Workflow changes

1. **Each hit of any breakpoint is a real stop**, conditions, hit counts and logpoints included: the adapter
   stops the editor, checks, and resumes. On a once-per-frame line in a background editor that came to about
   6 hits per second; whether the adapter or the editor's frame rate set that limit isn't measured yet. Prefer
   lines that run a few times, sample hot lines with `% N`, and remove them when done.
2. **Detach instead of closing the editor from the debugger.** `Shift+F5` or quitting Neovim leaves it running.
   Never end the adapter from Task Manager while the editor is stopped at a breakpoint: the editor crashes later
   when it resumes, and nothing can save it. A frozen editor that was paused (not at a breakpoint) can be
   rescued (`debugger-dbgeng.md` → Rescue).
3. **One editor at a time.** `:UnrealAttach` picks the first editor it finds.
4. **Use the Repl for debugger commands, Watches for C++.** Watches never run commands now, so a typo in a watch
   only shows an error.
5. **Breakpoints in headers** land in one module only. If a template or inline function in a header doesn't stop,
   set the breakpoint in the `.cpp` that calls it.
6. **Debug startup code with `:UnrealBuildDebug`**, which attaches from the editor's first moment, instead of
   attaching after the editor is up.
7. **Expect the first stop in a module to take a moment** while its symbols load. Later stops in the same module
   are instant (about 0.01 s of adapter work per stop).
