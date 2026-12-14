"""Drives lldb-dap against a running Unreal editor the way nvim-dap does, and measures it.

usage: dap_probe.py <pid> <variant> <detach_mode>
  variant:     default | nopreload | ondemand   (LLDB symbol settings sent as initCommands)
  detach_mode: plain  -> disconnect while stopped, then kill the adapter at once (nvim-dap's order)
               clear  -> clear breakpoints, continue, then disconnect and kill the adapter
"""
import ctypes
import ctypes.wintypes as wt
import json
import os
import subprocess
import sys
import threading
import time

LLDB_DAP = r"C:\Program Files\LLVM\bin\lldb-dap.exe"
PYTHON_DIR = r"C:\Users\elima\AppData\Local\Python\pythoncore-3.14-64"
DIA_DIR = r"C:\Program Files\Microsoft Visual Studio\18\Community\Common7\IDE\CommonExtensions\Platform\DiagnosticsHub\amd64"
SLATE = r"C:\Program Files\Epic Games\UE_5.8\Engine\Source\Runtime\Slate\Private\Framework\Application\SlateApplication.cpp"
SLATE_LINE = 1631
GAME = r"C:\Repositories\darkswarm\Source\DarkSwarm\Debug\ImGui\DS_ImGuiDebugSubsystem.cpp"
GAME_LINE = 49

SETTINGS = {
    "default": [],
    "nopreload": ["settings set target.preload-symbols false"],
    "logged": ["log enable -f ./lldb_log.txt lldb dyld module symbol", "log enable -f ./lldb_log.txt windows process", "settings set target.preload-symbols false"],
    "native": ["settings set plugin.symbol-file.pdb.reader native", "settings set target.preload-symbols false"],
    "dia": ["settings set plugin.symbol-file.pdb.reader dia", "settings set target.preload-symbols false"],
    "ondemand": ["settings set target.preload-symbols false", "settings set symbols.load-on-demand true"],
}


class PMC(ctypes.Structure):
    _fields_ = [("cb", wt.DWORD), ("PageFaultCount", wt.DWORD)] + [
        (n, ctypes.c_size_t)
        for n in ("PeakWorkingSetSize", "WorkingSetSize", "QuotaPeakPagedPoolUsage", "QuotaPagedPoolUsage",
                  "QuotaPeakNonPagedPoolUsage", "QuotaNonPagedPoolUsage", "PagefileUsage", "PeakPagefileUsage",
                  "PrivateUsage")
    ]


def memory(handle):
    pmc = PMC()
    pmc.cb = ctypes.sizeof(PMC)
    ctypes.windll.psapi.GetProcessMemoryInfo(handle, ctypes.byref(pmc), pmc.cb)
    return pmc.PrivateUsage / 2**30, pmc.PeakWorkingSetSize / 2**30


def alive(pid):
    h = ctypes.windll.kernel32.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
    if not h:
        return False
    code = wt.DWORD()
    ctypes.windll.kernel32.GetExitCodeProcess(h, ctypes.byref(code))
    ctypes.windll.kernel32.CloseHandle(h)
    return code.value == 259  # STILL_ACTIVE


class Dap:
    def __init__(self):
        env = dict(os.environ)
        env["PATH"] = PYTHON_DIR + ";" + DIA_DIR + ";" + env.get("PATH", "")
        env["LLDB_USE_LLDB_SERVER"] = "0"
        self.proc = subprocess.Popen([LLDB_DAP], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=open("lldb_dap_stderr.txt", "wb"), env=env)
        self.seq = 0
        self.responses = {}
        self.events = []
        self.cv = threading.Condition()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        out = self.proc.stdout
        while True:
            header = b""
            while not header.endswith(b"\r\n\r\n"):
                ch = out.read(1)
                if not ch:
                    return
                header += ch
            length = int(header.split(b"Content-Length:")[1].split(b"\r\n")[0])
            msg = json.loads(out.read(length))
            with self.cv:
                if msg["type"] == "response":
                    self.responses[msg["request_seq"]] = msg
                elif msg["type"] == "event":
                    self.events.append(msg)
                self.cv.notify_all()

    def send(self, command, args=None):
        self.seq += 1
        body = json.dumps({"seq": self.seq, "type": "request", "command": command, "arguments": args or {}}).encode()
        self.proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.proc.stdin.flush()
        return self.seq

    def request(self, command, args=None, timeout=300):
        seq = self.send(command, args)
        with self.cv:
            self.cv.wait_for(lambda: seq in self.responses, timeout)
        return self.responses.get(seq)

    def wait_event(self, name, timeout, after=0):
        with self.cv:
            self.cv.wait_for(lambda: any(e["event"] == name for e in self.events[after:]), timeout)
            for e in self.events[after:]:
                if e["event"] == name:
                    return e
        return None


def main():
    pid, variant, mode = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    dap = Dap()
    handle = int(dap.proc._handle)
    peak = [0.0]

    def sample():
        last = 0
        while dap.proc.poll() is None:
            peak[0] = max(peak[0], memory(handle)[0])
            if time.time() - last > 10:
                last = time.time()
                print(f"    [{time.time() - t0:5.0f}s] lldb-dap private={memory(handle)[0]:5.2f} GB editor_alive={alive(pid)}", flush=True)
            time.sleep(0.25)
        print(f"    lldb-dap exited code={dap.proc.returncode:#x} at {time.time() - t0:.0f}s, peak private={peak[0]:.2f} GB", flush=True)
    def report(stage):
        private, _ = memory(handle)
        print(f"{stage:<24} private={private:5.2f} GB  peak_private={max(peak[0], private):5.2f} GB  t={time.time() - t0:6.1f}s", flush=True)

    t0 = time.time()
    threading.Thread(target=sample, daemon=True).start()
    dap.request("initialize", {"adapterID": "lldb", "linesStartAt1": True, "columnsStartAt1": True, "pathFormat": "path"})
    seq = dap.send("attach", {"pid": pid, "initCommands": SETTINGS[variant]})
    got = bool(dap.wait_event("initialized", 300))
    for e in dap.events:
        if e["event"] == "output":
            print("  output:", e["body"].get("output", "").strip()[:300])
    print("  initialized:", got, "attach resp:", dap.responses.get(seq), flush=True)
    bps = {}
    for path, line in ((GAME, GAME_LINE), (SLATE, SLATE_LINE)):
        r = dap.request("setBreakpoints", {"source": {"path": path}, "breakpoints": [{"line": line}]})
        bps[os.path.basename(path)] = [(b.get("verified"), b.get("line")) for b in r["body"]["breakpoints"]]
    dap.request("configurationDone")
    with dap.cv:
        dap.cv.wait_for(lambda: seq in dap.responses, 300)
    report("attached")
    print("  breakpoints:", bps)

    n = len(dap.events)
    dap.request("continue", {"threadId": 0})
    stopped = dap.wait_event("stopped", 60, n)
    if not stopped:
        print("  never stopped at the Slate breakpoint")
    else:
        tid = stopped["body"].get("threadId")
        st = dap.request("stackTrace", {"threadId": tid, "levels": 20})
        frames = st["body"]["stackFrames"]
        print("  stopped in:", frames[0]["name"], "line", frames[0].get("line"))
        sc = dap.request("scopes", {"frameId": frames[0]["id"]})
        for scope in sc["body"]["scopes"][:2]:
            dap.request("variables", {"variablesReference": scope["variablesReference"]})
        ev = dap.request("evaluate", {"expression": "TickType", "frameId": frames[0]["id"], "context": "watch"})
        print("  evaluate TickType:", ev["body"].get("result") if ev.get("success") else ev.get("message"))
        report("stopped + variables")

    if mode == "clear":
        for path in (GAME, SLATE):
            dap.request("setBreakpoints", {"source": {"path": path}, "breakpoints": []})
        if stopped:
            dap.request("continue", {"threadId": stopped["body"].get("threadId")})
            time.sleep(0.5)
    r = dap.request("disconnect", {"terminateDebuggee": False}, timeout=60)
    print("  disconnect:", "ok" if r and r.get("success") else r)
    dap.proc.kill()  # nvim-dap ends the adapter right after the disconnect answer
    report("detached") if False else None

    for _ in range(20):
        time.sleep(1)
        if not alive(pid):
            print(f"  EDITOR DIED after detach")
            return
    print("  editor alive 20s after detach")


if __name__ == "__main__":
    main()
