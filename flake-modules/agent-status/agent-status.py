#!/usr/bin/env python3
# /// script
# requires-python = ">=3.9"
# dependencies = ["psutil"]
# ///
"""agent-status: AI-agent awareness for tmux (Linux, macOS) and psmux (Windows).

One file, one behaviour on every platform. It does four jobs:

  hook <event>    Copilot CLI hook (sessionStart / sessionEnd). Records which pane
                  runs a Copilot session, its session id and the exact command line
                  that launched it (wrapper and flags included).
  daemon          Poller, one per multiplexer server. Reads each agent pane's screen,
                  decides waiting / working / background-wait / done / idle, and
                  writes the workspace row, the window markers and the summary into
                  the multiplexer's options. Also snapshots the layout.
  menu / next     Workspace switcher popup, previous/next workspace, and "jump to the next agent that needs me".
  save / restore  Layout snapshot, and restore after a crash or reboot (not after you closed things), resuming Copilot
                  sessions with their original command line plus --resume=<id>.

A workspace is a multiplexer session. Nothing here looks at folders.

The screen rules below are taken from herdr's GitHub Copilot detection manifest
(herdrdev/herdr, distribution/agent-detection/github-copilot.toml, Apache-2.0, version
2026.12.05.2). Copilot's notification hooks do not reliably clear a prompt, so the
screen is the authority, as it is in herdr. Update the patterns here when Copilot's
footer text changes.
"""
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path

import psutil

IS_WIN = os.name == "nt"
POLL_SECONDS = float(os.environ.get("AGENT_STATUS_POLL", "1.0"))
SHELLS = {"sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "nu", "pwsh", "powershell", "cmd", "xonsh"}

# ---------------------------------------------------------------- screen rules
_BLOCKER_FWD = r"""(?imx)^[\x20\t│║|]*(?:[^│║|·•,\r\n]+[·•,|][\x20\t]*)*
 \be\r?\n?n\r?\n?t\r?\n?e\r?\n?r (?:[\x20\t]+|[\x20\t]*\r?\n[\x20\t]*)(?:(?:to[\x20\t]+)?s\r?\n?e\r?\n?l\r?\n?e\r?\n?c\r?\n?t|to[\x20\t]+(?:confirm|submit)|accept)\b
 [\x20\t]*(?:[·•,|][^│║|·•,\r\n]+)*[\x20\t]*
 (?:[·•,|][\x20\t]*|[\x20\t]+|[\x20\t│║|·•,]*\r?\n[\x20\t│║|·•,]*(?:[^│║|·•,\r\n]+[·•,|][\x20\t]*)*)
 \be\r?\n?s\r?\n?c (?:[\x20\t]+|[\x20\t]*\r?\n[\x20\t]*)(?:to[\x20\t]+)?c\r?\n?a\r?\n?n\r?\n?c\r?\n?e\r?\n?l\b
 [\x20\t]*(?:[·•,│║|]|$)"""
_BLOCKER_REV = r"""(?imx)^[\x20\t│║|]*(?:[^│║|·•,\r\n]+[·•,|][\x20\t]*)*
 \be\r?\n?s\r?\n?c (?:[\x20\t]+|[\x20\t]*\r?\n[\x20\t]*)(?:to[\x20\t]+)?c\r?\n?a\r?\n?n\r?\n?c\r?\n?e\r?\n?l\b
 [\x20\t]*(?:[·•,|][^│║|·•,\r\n]+)*[\x20\t]*
 (?:[·•,|][\x20\t]*|[\x20\t]+|[\x20\t│║|·•,]*\r?\n[\x20\t│║|·•,]*(?:[^│║|·•,\r\n]+[·•,|][\x20\t]*)*)
 \be\r?\n?n\r?\n?t\r?\n?e\r?\n?r (?:[\x20\t]+|[\x20\t]*\r?\n[\x20\t]*)(?:(?:to[\x20\t]+)?s\r?\n?e\r?\n?l\r?\n?e\r?\n?c\r?\n?t|to[\x20\t]+(?:confirm|submit)|accept)\b
 [\x20\t]*(?:[·•,│║|]|$)"""
BLOCKERS = [re.compile(_BLOCKER_FWD), re.compile(_BLOCKER_REV)]
BG_WAIT = re.compile(
    r"(?i)^\s*(?:[a-z][a-z0-9 -]{0,20}\s*·\s*)*[◎◉●○\u2801-\u28ff]\s+Waiting for background agents(?:\s|·|$)")
CANCEL_HINTS = ("esc to cancel", "esc cancel", "esc again to cancel", "esc interrupt")
INTERRUPT = re.compile(
    r"(?im)^[ \t]*(?:[a-z][a-z0-9 -]{0,20}[ \t]*·[ \t]*)*[◎◉●○\u2801-\u28ff][ \t]+\S[^\r\n]*?"
    r"(?:[ \t(]+|\r?\n[ \t]*(?:·[ \t]*)?(?:\d+(?:\.\d+)? [KMG]?i?B[ \t]+)?\(?)(?:ctrl\+c|esc esc)[ \t]+interrupt\b")


def classify(screen):
    """waiting | bgwait | working | idle, by herdr's rule priority (300, 110, 105, 100)."""
    lines = [ln for ln in screen.splitlines() if ln.strip()]
    bottom = lines[-14:]
    if any(rx.search(screen) for rx in BLOCKERS):
        return "waiting"
    if any(BG_WAIT.search(ln) for ln in bottom):
        return "bgwait"
    if INTERRUPT.search("\n".join(bottom)):
        return "working"
    low = screen.lower()
    if any(h in low for h in CANCEL_HINTS):
        return "working"
    return "idle"


# --------------------------------------------------------------------- palette
ACCENT, BAR, DARK, MUTED, TEXT = "colour39", "colour235", "colour232", "colour245", "colour250"
CAP_L, CAP_R = "\ue0b6", "\ue0b4"
# state -> (glyph, bright colour on the bar, dark colour on the accent pill, word)
STATES = {
    "waiting": ("✗", "colour203", "colour88", "waiting"),
    "done": ("✓", "colour78", "colour22", "done"),
    "working": ("●", "colour214", "colour94", "working"),
    "bgwait": ("◐", "colour141", "colour54", "background"),
    "idle": ("○", "colour243", "colour240", "idle"),
}
PRIORITY = ["waiting", "done", "working", "bgwait", "idle"]
RED = STATES["waiting"][1]


def st(fg=None, bg=None, bold=False):
    # One attribute per directive: a comma inside a #{?...} branch would split the branch.
    return (f"#[fg={fg}]" if fg else "") + (f"#[bg={bg}]" if bg else "") + ("#[bold]" if bold else "#[nobold]")


def esc(text):
    return text.replace(";", " ").replace("#", "##").replace(",", "#,").replace("}", "#}")


def top_state(states):
    for s in PRIORITY:
        if s in states:
            return s
    return None


# ------------------------------------------------------------------- plumbing
def state_dir():
    if os.environ.get("AGENT_STATUS_DIR"):
        base = Path(os.environ["AGENT_STATUS_DIR"])
    elif IS_WIN:
        base = Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local") / "agent-status"
    else:
        base = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state") / "agent-status"
    base.mkdir(parents=True, exist_ok=True)
    return base


def mux_cmd():
    if os.environ.get("AGENT_STATUS_MUX"):
        return shlex.split(os.environ["AGENT_STATUS_MUX"], posix=not IS_WIN)
    for name in (["psmux"] if IS_WIN else []) + ["tmux"]:
        if shutil.which(name):
            return [name]
    return ["tmux"]


def mux(*args):
    try:
        r = subprocess.run(mux_cmd() + list(args), capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return 1, ""
    return r.returncode, r.stdout


def mux_batch(commands):
    """Several multiplexer commands in one invocation (';'-joined)."""
    args = []
    for i, c in enumerate(commands):
        if i:
            args.append(";")
        args.extend(c)
    return mux(*args)


def self_cmd():
    """How to run this script again from a multiplexer binding."""
    path = os.path.abspath(sys.argv[0])
    return f'uv run --quiet --script "{path}"' if IS_WIN else shlex.quote(path)


_SERVER_ID = []


def server_id():
    """Stable id of the multiplexer server, the same from a hook, the daemon and a binding."""
    if not _SERVER_ID:
        rc, out = mux("display-message", "-p", "#{socket_path}")
        sock = out.strip() if rc == 0 else ""
        sock = sock or os.environ.get("TMUX", "").split(",")[0]
        _SERVER_ID.append(hashlib.sha1(sock.encode()).hexdigest()[:10])
    return _SERVER_ID[0]


def read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def write_json(path, data):
    tmp = Path(f"{path}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=1), encoding="utf-8")
    os.replace(tmp, path)


def alive(pid, created):
    try:
        p = psutil.Process(pid)
        return abs(p.create_time() - created) < 2 and p.status() != psutil.STATUS_ZOMBIE
    except (psutil.Error, OSError):
        return False


def records_dir():
    d = state_dir() / "panes"
    d.mkdir(exist_ok=True)
    return d


def record_path(sid, pane):
    return records_dir() / f"{sid}_{pane.lstrip('%')}.json"


# ----------------------------------------------------------------------- hook
def find_launch(pane_pid):
    """The process the pane's shell started: what the user typed, wrapper included."""
    p = psutil.Process()
    while True:
        try:
            parent = p.parent()
        except psutil.Error:
            return None
        if parent is None:
            return None
        if parent.pid == pane_pid:
            try:
                is_shell = parent.name().lower().removesuffix(".exe") in SHELLS
            except psutil.Error:
                is_shell = True
            return p if is_shell else parent
        p = parent


def cmd_hook(event):
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        payload = {}
    pane = os.environ.get("TMUX_PANE")
    if not pane:
        return 0
    path = record_path(server_id(), pane)
    if event.lower() == "sessionend":
        path.unlink(missing_ok=True)
        return 0
    session = payload.get("sessionId") or payload.get("session_id")
    if not session:
        return 0
    rc, out = mux("display-message", "-p", "-t", pane, "#{pane_pid}")
    launch = find_launch(int(out.strip())) if rc == 0 and out.strip().isdigit() else None
    rec = {"pane": pane, "session": session, "cwd": payload.get("cwd", ""), "time": time.time()}
    if launch is not None:
        try:
            rec.update(pid=launch.pid, created=launch.create_time(), argv=launch.cmdline())
            typed = typed_line(pane, rec["created"])
            if typed:
                rec["typed"] = typed
        except psutil.Error:
            pass
    write_json(path, rec)
    return 0


def typed_line(pane, started):
    """The command line the user typed, as the shell's preexec hook saved it (zsh), when it fits this launch.

    The process command line is not enough: a wrapper that exec()s copilot leaves only the final
    `node /nix/store/.../index.js ...`, whose store path disappears on the next garbage collection.
    """
    sock = os.path.basename(os.environ.get("TMUX", "").split(",")[0])
    f = state_dir() / "typed" / f"{sock}_{pane.lstrip('%')}"
    try:
        mtime, text = f.stat().st_mtime, f.read_text(encoding="utf-8").strip()
    except OSError:
        return ""
    return text if started - 30 <= mtime <= started + 1 else ""


# ------------------------------------------------------------------ gathering
PANE_FIELDS = [
    "#{session_id}", "#{session_name}", "#{session_created}", "#{session_attached}", "#{window_id}",
    "#{window_index}", "#{window_name}", "#{window_active}", "#{pane_id}", "#{pane_active}",
    "#{pane_dead}", "#{pane_current_path}", "#{pane_current_command}", "#{window_layout}",
]


def list_panes():
    rc, out = mux("list-panes", "-a", "-F", "\t".join(PANE_FIELDS))
    if rc != 0:
        return None
    panes = []
    for line in out.splitlines():
        f = line.split("\t")
        if len(f) < len(PANE_FIELDS):
            continue
        panes.append(dict(
            sid=f[0], session=f[1], created=int(f[2] or 0), attached=int(f[3] or 0), wid=f[4],
            widx=int(f[5] or 0), wname=f[6], wactive=f[7] == "1", pane=f[8], pactive=f[9] == "1",
            dead=f[10] == "1", path=f[11], cmd=f[12], layout=f[13]))
    return panes


class Poller:
    def __init__(self):
        self.srv = server_id()
        self.mem = read_json(state_dir() / f"mem_{self.srv}.json", {}) or {}
        self.applied = {}
        self.last_snapshot = self.pending = None
        self.pending_n = 0
        self.hold_until = self.last_write = 0.0
        self.last_apply = 0.0

    def agents(self, panes):
        live = {p["pane"] for p in panes}
        out = {}
        for f in records_dir().glob(f"{self.srv}_*.json"):
            rec = read_json(f)
            if not rec:
                continue
            if rec["pane"] not in live or ("pid" in rec and not alive(rec["pid"], rec["created"])):
                f.unlink(missing_ok=True)
                continue
            out[rec["pane"]] = rec
        return out

    def observe(self, panes, agents):
        """Per agent pane: waiting / working / bgwait / done / idle, with hysteresis and 'seen'."""
        result, notes = {}, []
        for p in panes:
            rec = agents.get(p["pane"])
            if not rec:
                continue
            rc, screen = mux("capture-pane", "-p", "-t", p["pane"])
            raw = classify(screen) if rc == 0 else "idle"
            m = self.mem.setdefault(p["pane"], {"state": "idle", "quiet": 0})
            prev = m["state"]
            visible = p["attached"] > 0 and p["wactive"] and p["pactive"]
            if raw == "idle":
                m["quiet"] += 1
                if prev in ("working", "bgwait", "waiting"):
                    new = ("idle" if visible else "done") if m["quiet"] >= 2 else prev
                elif prev == "done":
                    new = "idle" if visible else "done"
                else:
                    new = "idle"
            else:
                m["quiet"] = 0
                new = raw
            if new != prev:
                if new == "waiting" or (new == "done" and prev != "done"):
                    notes.append((new, p))
                m["state"] = new
            result[p["pane"]] = new
        for gone in set(self.mem) - set(result):
            del self.mem[gone]
        write_json(state_dir() / f"mem_{self.srv}.json", self.mem)
        return result, notes

    def compose(self, panes, states):
        sessions = {}
        for p in panes:
            s = sessions.setdefault(p["sid"], dict(name=p["session"], created=p["created"], states=[], windows={}))
            w = s["windows"].setdefault(p["wid"], dict(states=[]))
            if p["pane"] in states:
                s["states"].append(states[p["pane"]])
                w["states"].append(states[p["pane"]])
        return sorted(sessions.items(), key=lambda kv: (kv[1]["created"], kv[1]["name"]))

    def window_formats(self, order):
        normal, current = [], []
        for _, s in order:
            for wid, w in s["windows"].items():
                top = top_state(w["states"])
                if not top:
                    continue
                g, bright, dark, _ = STATES[top]
                n = sum(1 for x in w["states"] if x == top)
                label = g + (str(n) if n > 1 else "")
                if top == "waiting":
                    norm = f"{st(RED, BAR)}{CAP_L}{st(DARK, RED, True)} {label} #I:#W {st(RED, BAR)}{CAP_R}#[default]"
                else:
                    norm = f" {st(bright, BAR)}{label}{st(MUTED, BAR)} #I:#W #[default]"
                cur = (f"{st(ACCENT, BAR)}{CAP_L}{st(dark, ACCENT, True)} {label}"
                       f"{st(DARK, ACCENT, True)} #I:#W {st(ACCENT, BAR)}{CAP_R}#[default]")
                normal.append((wid, norm))
                current.append((wid, cur))
        plain = f"{st(MUTED, BAR)} #I:#W #[default]"
        plain_cur = f"{st(ACCENT, BAR)}{CAP_L}{st(DARK, ACCENT, True)} #I:#W {st(ACCENT, BAR)}{CAP_R}#[default]"

        def chain(items, default):
            out = default
            for wid, fmt in reversed(items):
                out = f"#{{?#{{==:#{{window_id}},{wid}}},{fmt},{out}}}"
            return out
        return chain(normal, plain), chain(current, plain_cur)

    def summary(self, counts):
        parts = []
        for s in ("waiting", "done", "working", "bgwait"):
            if counts.get(s):
                g, bright, _, word = STATES[s]
                parts.append(f"{st(bright, BAR, s == 'waiting')}{g} {counts[s]} {word}")
        return " ".join(parts) + "#[default]  " if parts else ""

    def workspace_rows(self, order, norm_fmt, cur_fmt, counts):
        chips = []
        for sid, s in order:
            top = top_state(s["states"])
            name = esc(s["name"])
            if top:
                g, bright, dark, _ = STATES[top]
                n = sum(1 for x in s["states"] if x == top)
                label = g + (str(n) if n > 1 else "")
            else:
                bright = dark = label = None
            glyph_cur = f"{st(dark, ACCENT, True)}{label}{st(DARK, ACCENT, True)} " if label else ""
            cur = (f"{st(ACCENT, BAR)}{CAP_L}{st(DARK, ACCENT, True)} {glyph_cur}{name} "
                   f"{st(ACCENT, BAR)}{CAP_R}#[default]")
            if top == "waiting":
                other = f"{st(RED, BAR)}{CAP_L}{st(DARK, RED, True)} {label} {name} {st(RED, BAR)}{CAP_R}#[default]"
            elif top:
                other = f" {st(bright, BAR)}{label} {st(TEXT, BAR)}{name} #[default]"
            else:
                other = f" {st(MUTED, BAR)}{name} #[default]"
            chips.append(f"#{{?#{{==:#{{session_id}},{sid}}},{cur},{other}}}")
        row0 = (f"#[align=left]#[default] {' '.join(chips)}#[align=right]{self.summary(counts)}"
                f"{st(MUTED, BAR)} #H {st(ACCENT, BAR)}%H:%M #[default] ")
        row1 = (f"#[align=left]#[default]{st(MUTED, BAR)} #S {st(ACCENT, BAR)}› #[default]"
                f"#{{W:{norm_fmt} ,{cur_fmt} }}")
        return row0, row1

    def apply(self, order, states):
        counts = {}
        for s in states.values():
            counts[s] = counts.get(s, 0) + 1
        norm, cur = self.window_formats(order)
        row0, row1 = self.workspace_rows(order, norm, cur, counts)
        want = {"wsf": norm, "wsc": cur, "sum": self.summary(counts), "multi": len(order) > 1,
                "row0": row0, "row1": row1}
        old, cmds = self.applied, []
        if want["wsf"] != old.get("wsf"):
            cmds.append(["set-window-option", "-g", "window-status-format", norm])
        if want["wsc"] != old.get("wsc"):
            cmds.append(["set-window-option", "-g", "window-status-current-format", cur])
        if want["sum"] != old.get("sum"):
            cmds.append(["set-option", "-g", "@agent_summary", want["sum"]])
        if want["multi"]:
            if want["row0"] != old.get("row0"):
                cmds.append(["set-option", "-g", "status-format[0]", row0])
            if want["row1"] != old.get("row1"):
                cmds.append(["set-option", "-g", "status-format[1]", row1])
            if not old.get("multi"):
                cmds.append(["set-option", "-g", "status", "2"])
        elif old.get("multi") is not False:
            # The whole array: unsetting one element deletes it and leaves a blank row, not the default.
            cmds += [["set-option", "-gu", "status-format"], ["set-option", "-g", "status", "on"]]
        if cmds:
            mux_batch(cmds)
        self.applied = want

    def notify(self, notes):
        for state, p in notes:
            g = STATES[state][0]
            text = (f"{g} {p['session']}:{p['wname']} is waiting for you" if state == "waiting"
                    else f"{g} {p['session']}:{p['wname']} finished")
            mux("display-message", "-d", "4000", text)
            if os.environ.get("AGENT_STATUS_NOTIFY", "1") == "0":
                continue
            try:
                quiet = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if sys.platform == "darwin" and shutil.which("osascript"):
                    subprocess.Popen(["osascript", "-e", f"display notification {json.dumps(text)} with title \"agent\""], **quiet)
                elif shutil.which("notify-send"):
                    subprocess.Popen(["notify-send", "-a", "agent", text], **quiet)
            except OSError:
                pass

    def snapshot(self, panes, agents):
        sessions = {}
        for p in panes:
            s = sessions.setdefault(p["sid"], dict(name=p["session"], created=p["created"], attached=p["attached"],
                                                   windows={}))
            w = s["windows"].setdefault(p["wid"], dict(index=p["widx"], name=p["wname"], layout=p["layout"],
                                                       active=p["wactive"], panes=[], custom_name=False))
            entry = dict(path=p["path"], active=p["pactive"])
            rec = agents.get(p["pane"])
            if rec and (rec.get("argv") or rec.get("typed")):
                entry["agent"] = dict(session=rec["session"], argv=rec.get("argv", []), typed=rec.get("typed", ""))
            w["panes"].append(entry)
            if p["pactive"] and p["wname"] != p["cmd"]:
                w["custom_name"] = True
        out = []
        for _, s in sorted(sessions.items(), key=lambda kv: (kv[1]["created"], kv[1]["name"])):
            out.append(dict(name=s["name"], attached=s["attached"],
                            windows=sorted(s["windows"].values(), key=lambda w: w["index"])))
        return dict(version=1, saved=time.time(), sessions=out)

    def write_snapshot(self, snap):
        path = state_dir() / f"layout_{self.srv}.json"
        if path.exists():
            shutil.copyfile(path, state_dir() / f"layout_{self.srv}.prev.json")
        write_json(path, dict(snap, clean=False))
        self.last_write = time.time()

    def track(self, panes, agents):
        """Keep the snapshot equal to what is open now, so closing something on purpose is saved too.

        A change is written once it has been the same for two polls; the layout of a server that died
        is then exactly what was open just before it died.
        """
        if time.time() < self.hold_until:
            return
        snap = self.snapshot(panes, agents)
        body = json.dumps([{k: v for k, v in s.items() if k != "attached"} for s in snap["sessions"]],
                          sort_keys=True)
        if body == self.last_snapshot:
            self.pending = None
        elif body != self.pending:
            self.pending, self.pending_n = body, 1
        else:
            self.pending_n += 1
            if self.pending_n >= 2 and time.time() - self.last_write >= 3:
                self.write_snapshot(snap)
                self.last_snapshot, self.pending = body, None

    def tick(self, first=False):
        panes = list_panes()
        if panes is None:
            return False
        if first and not os.environ.get("AGENT_STATUS_NORESTORE") and auto_restore(panes):
            panes = list_panes() or panes
            # Restored agents re-register a few seconds later; a snapshot taken before that would lose them.
            self.hold_until = time.time() + 45
        agents = self.agents(panes)
        states, notes = self.observe(panes, agents)
        if time.time() - self.last_apply > 5:
            self.applied = {}  # a config reload resets the formats; put ours back
            self.last_apply = time.time()
        self.apply(self.compose(panes, states), states)
        self.notify(notes)
        self.track(panes, agents)
        return True


def server_pid():
    rc, out = mux("display-message", "-p", "#{pid}")
    return out.strip() if rc == 0 else ""


def cmd_daemon():
    lock = state_dir() / f"daemon_{server_id()}.json"
    me = psutil.Process()
    for _ in range(4):
        cur = read_json(lock)
        if not (cur and cur.get("pid") != me.pid and alive(cur["pid"], cur["created"])):
            break
        spid = server_pid()
        if spid and cur.get("spid") == spid:
            return 0  # already running for this server
        time.sleep(1.5)  # a daemon whose server died is about to notice and exit
    else:
        return 0
    spid = server_pid()
    write_json(lock, {"pid": me.pid, "created": me.create_time(), "spid": spid})
    poller, first, misses = Poller(), True, 0
    while True:
        cur = read_json(lock)
        if cur and cur.get("pid") != me.pid:
            return 0  # a newer daemon took over
        now = server_pid()
        if spid and now and now != spid:
            return 0  # the server was replaced (it crashed and tmux was started again)
        if now and not spid:
            spid = now
            write_json(lock, {"pid": me.pid, "created": me.create_time(), "spid": spid})
        try:
            ok = poller.tick(first)
        except Exception as e:  # keep polling through a transient failure
            ok = True
            (state_dir() / "daemon.log").open("a").write(f"{time.ctime()}: {e!r}\n")
        if ok:
            misses = 0
            first = False
        else:
            misses += 1
            if misses >= 10:
                if (read_json(lock) or {}).get("pid") == me.pid:
                    lock.unlink(missing_ok=True)
                return 0
        time.sleep(POLL_SECONDS)


# ------------------------------------------------------------ restore / save
def strip_resume(argv):
    """Drop --resume (with or without a value) and --continue; the id is re-added by the caller."""
    out, i = [], 0
    while i < len(argv):
        a = argv[i]
        i += 1
        if a == "--continue" or a.startswith("--resume="):
            continue
        if a == "--resume":
            if i < len(argv) and not argv[i].startswith("-"):
                i += 1
            continue
        out.append(a)
    return out


def quote(args):
    if not IS_WIN:
        return shlex.join(args)
    safe = re.compile(r"^[\w@%+=:,./\\-]+$")
    toks = [a if safe.match(a) else "'" + a.replace("'", "''") + "'" for a in args]
    return ("& " if toks and toks[0].startswith("'") else "") + " ".join(toks)


def typed_tokens(typed):
    """Tokens of a plain one-command line, or None when it has pipes, && , ; and the like."""
    try:
        lex = shlex.shlex(typed, posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        tokens = list(lex)
    except ValueError:
        return None
    return None if not tokens or any(re.fullmatch(r"[;&|<>()]+", t) for t in tokens) else tokens


def resume_command(agent):
    """The original launch with any --resume/--continue removed and --resume=<session id> added."""
    tokens = typed_tokens(agent["typed"]) if agent.get("typed") and not IS_WIN else None
    return quote(strip_resume(tokens or agent["argv"]) + [f"--resume={agent['session']}"])


def restore_snapshot(sessions):
    rc, out = mux("list-sessions", "-F", "#{session_name}")
    existing = set(out.split()) if rc == 0 else set()
    made, active = [], None
    for s in sessions:
        if s["name"] in existing or not s["windows"]:
            continue
        first, sel_win = True, None
        for w in s["windows"]:
            p0 = w["panes"][0]
            target = ["new-session", "-d", "-s", s["name"]] if first else ["new-window", "-d", "-t", s["name"] + ":"]
            rc, out = mux(*target, "-c", p0["path"] or ".", "-P", "-F", "#{window_id} #{pane_id}")
            first = False
            if rc != 0 or len(out.split()) < 2:
                continue
            wid, pid0 = out.split()[:2]
            pane_ids = [pid0]
            for p in w["panes"][1:]:
                # Split the newest pane so pane order, and with it the layout cells, match the saved order.
                rc, out = mux("split-window", "-d", "-t", pane_ids[-1], "-c", p["path"] or ".", "-P", "-F",
                              "#{pane_id}")
                if rc == 0 and out.strip():
                    pane_ids.append(out.strip())
            if len(w["panes"]) > 1:
                mux("select-layout", "-t", wid, w["layout"])
            if w.get("custom_name"):
                mux("rename-window", "-t", wid, w["name"])
            for pid, p in zip(pane_ids, w["panes"]):
                if p.get("agent"):
                    mux("send-keys", "-t", pid, resume_command(p["agent"]), "Enter")
                if p.get("active"):
                    mux("select-pane", "-t", pid)
            if w.get("active"):
                sel_win = wid
        if sel_win:
            mux("select-window", "-t", sel_win)
        made.append(s["name"])
        if s.get("attached"):
            active = s["name"]
    return made, active or (made[0] if made else None)


def worth_restoring(sessions):
    """False for nothing at all or a single bare shell."""
    if not sessions:
        return False
    one = len(sessions) == 1 and len(sessions[0]["windows"]) == 1 and len(sessions[0]["windows"][0]["panes"]) == 1
    return not (one and "agent" not in sessions[0]["windows"][0]["panes"][0])


def system_stopping():
    """True while the machine is shutting down (systemd); panes dying then are not the user closing them."""
    if not shutil.which("systemctl"):
        return False
    for scope in ([], ["--user"]):
        try:
            r = subprocess.run(["systemctl", *scope, "is-system-running"], capture_output=True, text=True, timeout=2)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if r.stdout.strip() == "stopping":
            return True
    return False


def cmd_closed():
    """Hook for a closed session. When it was the last one, the user closed everything (or ran kill-server):
    mark the snapshot so the next fresh server does not bring it back. A crash or a reboot never runs this
    hook (tmux does not run hooks when it is killed or told to stop), so those still restore."""
    rc, out = mux("list-sessions", "-F", "#{session_name}")
    if rc == 0 and out.split():
        return 0
    if system_stopping():
        return 0
    path = state_dir() / f"layout_{server_id()}.json"
    snap = read_json(path)
    if snap:
        snap["clean"] = True
        write_json(path, snap)
    return 0


def auto_restore(panes):
    """On a fresh server (one default-named session, one window, one pane) restore the last snapshot."""
    if len(panes) != 1 or not panes[0]["session"].isdigit():
        return False
    snap = read_json(state_dir() / f"layout_{server_id()}.json")
    if not snap or snap.get("clean") or not worth_restoring(snap.get("sessions", [])):
        return False
    placeholder = panes[0]["session"]
    mux("rename-session", "-t", placeholder, "_agent_new")
    made, active = restore_snapshot(snap["sessions"])
    if not made:
        mux("rename-session", "-t", "_agent_new", placeholder)
        return False
    if active:
        mux("switch-client", "-t", active)
    mux("kill-session", "-t", "_agent_new")
    return True


def cmd_restore():
    snap = read_json(state_dir() / f"layout_{server_id()}.json")
    if not snap:
        mux("display-message", "no saved layout")
        return 1
    made, active = restore_snapshot(snap["sessions"])
    if active:
        mux("switch-client", "-t", active)
    mux("display-message", f"restored {len(made)} workspace(s)")
    return 0


def cmd_save():
    panes = list_panes()
    if panes is None:
        return 1
    p = Poller()
    p.write_snapshot(p.snapshot(panes, p.agents(panes)))
    mux("display-message", "layout saved")
    return 0


# --------------------------------------------------------------- menu / jump
def esc_menu(text):
    return text.replace("#", "##").replace(";", " ")


def cmd_menu(mode="switch", client="", current="", window=""):
    panes = list_panes() or []
    po = Poller()
    agents = po.agents(panes)
    states = {k: po.mem.get(k, {}).get("state", "idle") for k in agents}
    cflag = ["-c", client] if client else []
    me = self_cmd()
    # Name the window to move: a command from a menu does not reliably act on the window you were looking at.
    src = f"-s '{window}' " if window else ""
    rows, n = [], 0
    keys = "123456789abcdefghijklmnopqrstuvwxyz"
    order = po.compose(panes, states)
    width = max([len(s["name"]) for _, s in order] + [8])
    for sid, s in order:
        here = s["name"] == current
        if mode == "move" and here:
            continue
        top = top_state(s["states"])
        marker = f"#[fg={ACCENT},bold]▸ #[default]" if here else "  "
        badge = " " * 13
        if top:
            g, bright, _, word = STATES[top]
            badge = f"#[fg={bright}]{(g + ' ' + word).ljust(13)}#[default]"
        label = (f"{marker}{esc_menu(s['name'].ljust(width))}  {badge}"
                 f"#[fg={MUTED}]{len(s['windows'])} win#[default]")
        go = f"switch-client {' '.join(cflag)} -t '{sid}'"
        rows.append((label, keys[n], go if mode == "switch" else f"move-window {src}-t '{sid}:' ; {go}"))
        n += 1
    rows.append(None)
    # %1, not %%: tmux substitutes only the first %% in a template.
    fresh = "new-session -d -s '%1' ; " + (f"move-window {src}-t '%1:' ; " if mode == "move" else "")
    if mode == "switch":
        rows.append((f"#[fg={RED}]✗#[default] Jump to next waiting", "a", f"run-shell '{me} next'"))
    rows.append((f"#[fg={ACCENT}]＋#[default] New workspace", "N",
                 f"command-prompt -p 'new workspace:' \"{fresh}switch-client {' '.join(cflag)} -t '%1'\""))
    if mode == "switch":
        rows.append(("  Move this window to…", "M", f"run-shell \"{me} menu move '{client}' '{current}' '{window}'\""))
    flat = []
    for r in rows:
        flat += list(r) if r else ["", "", ""]
    title = "Workspaces" if mode == "switch" else "Move window to"
    mux("display-menu", *cflag, "-T", f"#[align=centre] {title} ", "-x", "C", "-y", "C", *flat)
    return 0


def cmd_next():
    panes = list_panes() or []
    po = Poller()
    agents = po.agents(panes)

    def pick(state):
        return [p for p in panes if p["pane"] in agents and po.mem.get(p["pane"], {}).get("state") == state]
    want = pick("waiting") or pick("done")
    if not want:
        mux("display-message", "no agent needs you")
        return 0
    rc, out = mux("display-message", "-p", "-t", os.environ.get("TMUX_PANE", ""), "#{pane_id}")
    ids = [p["pane"] for p in want]
    here = out.strip()
    target = want[(ids.index(here) + 1) % len(want)] if here in ids else want[0]
    mux_batch([["switch-client", "-t", target["sid"]], ["select-window", "-t", target["wid"]],
               ["select-pane", "-t", target["pane"]]])
    return 0


def cmd_workspace(step="1", client=""):
    """Switch to the next (1) or previous (-1) workspace in the order of the top row, wrapping round."""
    # The caller passes only the client: a session id is `$N`, which the shell running a binding would expand.
    rc, out = mux("display-message", "-p", *(["-c", client] if client else []), "#{session_id}")
    current = out.strip() if rc == 0 else ""
    panes = list_panes() or []
    seen = {}
    for p in panes:
        seen.setdefault(p["sid"], (p["created"], p["session"]))
    order = [sid for sid, _ in sorted(seen.items(), key=lambda kv: kv[1])]
    if len(order) < 2:
        return 0
    i = order.index(current) if current in order else -1
    target = order[(i + int(step)) % len(order)]
    mux("switch-client", *(["-c", client] if client else []), "-t", target)
    return 0


def cmd_status():
    panes = list_panes() or []
    po = Poller()
    agents = po.agents(panes)
    for p in panes:
        rec = agents.get(p["pane"])
        if rec:
            print(f"{p['session']}:{p['widx']} {p['pane']} {po.mem.get(p['pane'], {}).get('state', '?'):8} "
                  f"{rec['session']} {quote(rec.get('argv', []))}")
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    cmd, rest = argv[1], argv[2:]
    if cmd == "hook":
        return cmd_hook(rest[0] if rest else "")
    if cmd == "daemon":
        return cmd_daemon()
    if cmd == "menu":
        return cmd_menu(*rest[:4])
    if cmd == "next":
        return cmd_next()
    if cmd == "save":
        return cmd_save()
    if cmd == "restore":
        return cmd_restore()
    if cmd == "workspace":
        return cmd_workspace(*rest[:2])
    if cmd == "closed":
        return cmd_closed()
    if cmd == "status":
        return cmd_status()
    if cmd == "classify":
        print(classify(sys.stdin.read()))
        return 0
    print(f"unknown command: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
