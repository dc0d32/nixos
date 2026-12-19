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
# psmux runs one server per workspace: session and pane ids repeat from server to server, `list-panes -a` and
# `set -g` reach only one server, so everything is addressed by workspace name and handled one workspace at a
# time. AGENT_STATUS_PERSESSION=1 forces this mode on tmux (for testing).
PER_SESSION = IS_WIN or os.environ.get("AGENT_STATUS_PERSESSION") == "1"
POLL_SECONDS = float(os.environ.get("AGENT_STATUS_POLL", "1.0"))
SHELLS = {"sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "nu", "pwsh", "powershell", "cmd", "xonsh"}

# ---------------------------------------------------------------- screen rules
# Herdr's Copilot rule for a prompt that waits on you: a footer holding both "enter to select" (or "to confirm", "to submit",
# "accept") and "esc to cancel", in either order, separated by `·` `•` `,` `|`, possibly wrapped onto the next row. Herdr runs it
# with a Rust regex engine (no backtracking); Python's `re` backtracks, so the segments are written to be unambiguous: a segment
# starts with a non-space (otherwise the spaces after the previous delimiter could belong to either) and is delimited by exactly
# one of the delimiter characters. Without that, a line such as `[1, 2, 3, ... 28 items]` took minutes. `classify` also only
# looks at the last lines and caps their length.
_SEG = r"[^│║|·•,\s][^│║|·•,\r\n]*"
_ENTER = (r"\be\r?\n?n\r?\n?t\r?\n?e\r?\n?r (?:[\x20\t]+|[\x20\t]*\r?\n[\x20\t]*)"
          r"(?:(?:to[\x20\t]+)?s\r?\n?e\r?\n?l\r?\n?e\r?\n?c\r?\n?t|to[\x20\t]+(?:confirm|submit)|accept)\b")
_ESC = (r"\be\r?\n?s\r?\n?c (?:[\x20\t]+|[\x20\t]*\r?\n[\x20\t]*)(?:to[\x20\t]+)?"
        r"c\r?\n?a\r?\n?n\r?\n?c\r?\n?e\r?\n?l\b")


def _blocker(first, second):
    return (r"(?imx)^[\x20\t│║|]*(?:" + _SEG + r"[·•,|][\x20\t]*)*" + first +
            r"[\x20\t]*(?:[·•,|]" + _SEG + r")*[\x20\t]*"
            r"(?:[·•,|][\x20\t]*|[\x20\t]+|[\x20\t│║|·•,]*\r?\n[\x20\t│║|·•,]*(?:" + _SEG + r"[·•,|][\x20\t]*)*)" +
            second + r"[\x20\t]*(?:[·•,│║|]|$)")


_BLOCKER_FWD = _blocker(_ENTER, _ESC)
_BLOCKER_REV = _blocker(_ESC, _ENTER)
BLOCKERS = [re.compile(_BLOCKER_FWD), re.compile(_BLOCKER_REV)]
BG_WAIT = re.compile(
    r"(?i)^\s*(?:[a-z][a-z0-9 -]{0,20}\s*·\s*)*[◎◉●○\u2801-\u28ff]\s+Waiting for background agents(?:\s|·|$)")
CANCEL_HINTS = ("esc to cancel", "esc cancel", "esc again to cancel", "esc interrupt")
INTERRUPT = re.compile(
    r"(?im)^[ \t]*(?:[a-z][a-z0-9 -]{0,20}[ \t]*·[ \t]*)*[◎◉●○\u2801-\u28ff][ \t]+\S[^\r\n]*?"
    r"(?:[ \t(]+|\r?\n[ \t]*(?:·[ \t]*)?(?:\d+(?:\.\d+)? [KMG]?i?B[ \t]+)?\(?)(?:ctrl\+c|esc esc)[ \t]+interrupt\b")


MAX_LINE = 300
RECENT_LINES = 60


def classify(screen):
    """waiting | bgwait | working | idle, by herdr's rule priority (300, 110, 105, 100)."""
    raw = [ln[-MAX_LINE:] for ln in screen.splitlines()[-RECENT_LINES:]]
    lines = [ln for ln in raw if ln.strip()]
    bottom = lines[-14:]
    recent = "\n".join(raw)
    if any(rx.search(recent) for rx in BLOCKERS):
        return "waiting"
    if any(BG_WAIT.search(ln) for ln in bottom):
        return "bgwait"
    if INTERRUPT.search("\n".join(bottom)):
        return "working"
    low = recent.lower()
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
ROW_MARK = "#[align=left]#[default]"  # how the rows this daemon writes begin; tmux's own default row does not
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
    base.mkdir(parents=True, exist_ok=True, mode=0o700)
    return base


def log_note(msg):
    """One line in daemon.log (trimmed by prune_state). Used for the decisions that are otherwise invisible, such as why a
    restore did not happen."""
    try:
        with (state_dir() / "daemon.log").open("a", encoding="utf-8") as log:
            log.write(f"{time.ctime()}: {msg}\n")
    except OSError:
        pass


def mux_cmd():
    if os.environ.get("AGENT_STATUS_MUX"):
        return shlex.split(os.environ["AGENT_STATUS_MUX"], posix=not IS_WIN)
    for name in (["psmux"] if IS_WIN else []) + ["tmux"]:
        if shutil.which(name):
            return [name]
    return ["tmux"]


def mux(*args):
    try:
        # UTF-8 explicitly: Windows would decode with the ANSI code page, which cannot represent the glyphs on a Copilot screen
        # (or the workspace names) and would raise on them.
        r = subprocess.run(mux_cmd() + list(args), capture_output=True, text=True, encoding="utf-8", errors="replace",
                           timeout=15)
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
    for attempt in range(6):
        try:
            os.replace(tmp, path)
            return
        except PermissionError:  # Windows: another process has the target open for a moment
            if attempt == 5:
                tmp.unlink(missing_ok=True)
                raise
            time.sleep(0.05 * (attempt + 1))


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


def record_path(sid, key):
    return records_dir() / f"{sid}_{hashlib.sha1(key.encode()).hexdigest()[:12]}.json"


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
    workspace = os.environ.get("PSMUX_SESSION", "") if PER_SESSION else ""
    key = f"{workspace}|{pane}" if workspace else pane
    path = record_path(server_id(), key)
    session = payload.get("sessionId") or payload.get("session_id")
    if event.lower() == "sessionend":
        # Only the session that owns the record may remove it: a second Copilot run in the same pane (copilot -p ...) ends
        # while the main agent is still running.
        rec = read_json(path)
        if rec is None or not session or rec.get("session") == session:
            path.unlink(missing_ok=True)
        return 0
    if not session:
        return 0
    if workspace:  # a bare %N could name a pane in any workspace's server
        rc, out = mux("list-panes", "-s", "-t", workspace, "-F", "#{pane_id} #{pane_pid}")
        pids = dict(ln.split(None, 1) for ln in out.splitlines() if " " in ln) if rc == 0 else {}
        out = pids.get(pane, "")
        rc = 0
    else:
        rc, out = mux("display-message", "-p", "-t", pane, "#{pane_pid}")
    launch = find_launch(int(out.strip())) if rc == 0 and out.strip().isdigit() else None
    rec = {"pane": pane, "key": key, "session": session, "cwd": payload.get("cwd", ""), "time": time.time()}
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
    "#{pane_dead}", "#{pane_current_path}", "#{pane_current_command}", "#{window_layout}", "#{pane_index}", "#{pane_pid}",
]


def list_panes():
    fmt = "\t".join(PANE_FIELDS)
    if not PER_SESSION:
        rc, out = mux("list-panes", "-a", "-F", fmt)
        if rc != 0:
            return None
        lines = out.splitlines()
    else:
        rc, names = mux("list-sessions", "-F", "#{session_name}")
        if rc != 0:
            return None
        lines = []
        for name in names.splitlines():
            if not name:
                continue
            rc, out = mux("list-panes", "-s", "-t", name, "-F", fmt)
            if rc != 0:
                # A workspace that closed between the two calls is fine; one that is still there but did not answer makes the
                # whole listing incomplete, and an incomplete listing must not be mistaken for "those panes are gone".
                rc2, again = mux("list-sessions", "-F", "#{session_name}")
                if rc2 != 0 or name in again.splitlines():
                    return None
                continue
            lines += out.splitlines()
    panes = []
    for line in lines:
        f = line.split("\t")
        if len(f) < len(PANE_FIELDS):
            continue
        panes.append(dict(
            sid=f[0], session=f[1], created=int(f[2] or 0), attached=int(f[3] or 0), wid=f[4],
            widx=int(f[5] or 0), wname=f[6], wactive=f[7] == "1", pane=f[8], pactive=f[9] == "1",
            dead=f[10] == "1", path=f[11], cmd=f[12], layout=f[13], pidx=int(f[14] or 0),
            ppid=int(f[15]) if f[15].isdigit() else 0,
            key=f"{f[1]}|{f[8]}" if PER_SESSION else f[8]))
    return panes


def pane_target(p):
    """A target for commands on this pane that names its workspace when ids repeat across servers."""
    return f"{p['session']}:{p['widx']}.{p['pidx']}" if PER_SESSION else p["pane"]


def session_target(p):
    return p["session"] if PER_SESSION else p["sid"]


def window_target(p):
    return f"{p['session']}:{p['widx']}" if PER_SESSION else p["wid"]


def script_version():
    """Identity of this script's code, so a daemon from an older version can be replaced."""
    try:
        return hashlib.sha1(Path(__file__).read_bytes()).hexdigest()[:10]
    except OSError:
        return ""


def config_files():
    """The multiplexer config files the user edits: what the server loaded, else the usual place."""
    if os.environ.get("AGENT_STATUS_CONF"):
        return [f for f in os.environ["AGENT_STATUS_CONF"].split(os.pathsep) if f]
    rc, out = mux("display-message", "-p", "#{config_files}")
    files = [f for f in out.strip().split(",") if f] if rc == 0 else []
    if files:
        return files
    home = Path.home()
    candidates = [home / ".psmux.conf"] if IS_WIN else [home / ".config" / "tmux" / "tmux.conf", home / ".tmux.conf"]
    return [str(c) for c in candidates if c.exists()][:1]


def config_signature(files):
    """Changes when a config file is edited or, for a Nix symlink, re-pointed at a new store path."""
    sig = []
    for f in files:
        try:
            st = os.stat(f)
            sig.append((os.path.realpath(f), st.st_mtime_ns, st.st_size))
        except OSError:
            sig.append((f, 0, 0))
    return sig


class Poller:
    def __init__(self):
        self.srv = server_id()
        self.mem = read_json(state_dir() / f"mem_{self.srv}.json", {}) or {}
        self.applied = {}
        self.last_snapshot = self.pending = None
        self.pending_n = 0
        self.hold_until = self.last_write = 0.0
        self.last_apply = 0.0
        self.conf_files = None
        self.conf_sig = self.conf_pending = None

    def agents(self, panes, prune=False):
        """Agent records of panes that exist and whose process is still running, by pane key.

        Read-only unless `prune` is set. Only the daemon prunes, and only after a complete pane listing: a failed or partial
        listing looks like "every pane is gone", and a deleted record is never recreated (the hook runs once per session).
        """
        live = {p["key"] for p in panes}
        out = {}
        for f in records_dir().glob(f"{self.srv}_*.json"):
            rec = read_json(f)
            if not rec:
                continue
            key = rec.get("key") or rec["pane"]
            if key not in live or ("pid" in rec and not alive(rec["pid"], rec["created"])):
                if prune:
                    f.unlink(missing_ok=True)
                continue
            out[key] = rec
        return out

    def observe(self, panes, agents):
        """Per agent pane: waiting / working / bgwait / done / idle, with hysteresis and 'seen'."""
        result, notes = {}, []
        for p in panes:
            rec = agents.get(p["key"])
            if not rec:
                continue
            rc, screen = mux("capture-pane", "-p", "-t", pane_target(p))
            raw = classify(screen) if rc == 0 else "idle"
            m = self.mem.setdefault(p["key"], {"state": "idle", "quiet": 0})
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
            result[p["key"]] = new
        for gone in set(self.mem) - set(result):
            del self.mem[gone]
        write_json(state_dir() / f"mem_{self.srv}.json", self.mem)
        return result, notes

    def compose(self, panes, states):
        sessions = {}
        for p in panes:
            s = sessions.setdefault(p["session"], dict(sid=p["sid"], name=p["session"], created=p["created"],
                                                       states=[], windows={}))
            w = s["windows"].setdefault(p["wid"], dict(states=[]))
            if p["key"] in states:
                s["states"].append(states[p["key"]])
                w["states"].append(states[p["key"]])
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
        for _, s in order:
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
            chip = f"#{{?#{{==:#{{session_name}},{name}}},{cur},{other}}}"
            # A custom status line is clickable only where a range says so. The session range carries the
            # session id, which repeats from server to server on psmux, so it is left out there.
            chips.append(chip if PER_SESSION else f"#[range=session|{s['sid']}]{chip}#[norange]")
        row0 = (f"{ROW_MARK} {' '.join(chips)}#[align=right]{self.summary(counts)}"
                f"{st(MUTED, BAR)} #H {st(ACCENT, BAR)}%H:%M #[default] ")
        row1 = (f"#[align=left]#[default]{st(MUTED, BAR)} #S {st(ACCENT, BAR)}› #[default]"
                f"#{{W:#[range=window|#{{window_index}}]{norm_fmt}#[norange] ,"
                f"#[range=window|#{{window_index}}]{cur_fmt}#[norange] }}")
        return row0, row1

    def actual(self):
        """What is really set right now, for the options this daemon owns (tmux only; psmux reloads are caught by the watcher)."""
        def get(*opt):
            rc, out = mux("show-options", "-gq" + ("w" if opt[0] == "w" else ""), "-v", opt[-1])
            return out.rstrip("\n") if rc == 0 else None
        return {"wsf": get("w", "window-status-format"), "wsc": get("w", "window-status-current-format"),
                "sum": get("@agent_summary"), "row0": get("status-format[0]"), "row1": get("status-format[1]"),
                "status": get("status")}

    def apply(self, order, states, verify=False):
        counts = {}
        for v in states.values():
            counts[v] = counts.get(v, 0) + 1
        multi = len(order) > 1
        summary = self.summary(counts)
        # One server holds every workspace on tmux; on psmux each workspace is a server of its own and
        # gets its own copy of the options, with window ids that are only meaningful inside it.
        groups = [(name, [(name, s)]) for name, s in order] if PER_SESSION else [(None, order)]
        applied = {}
        for target, sub_order in groups:
            norm, cur = self.window_formats(sub_order)
            row0, row1 = self.workspace_rows(order, norm, cur, counts)
            want = {"wsf": norm, "wsc": cur, "sum": summary, "multi": multi, "row0": row0, "row1": row1}
            old, cmds = dict(self.applied.get(target, {})), []
            if verify and not PER_SESSION:
                # Compare with what is set now, so a config reload or a hand edit of the bar is put back, while options this
                # daemon does not own (`status` in single-workspace mode) are left as the user set them.
                act = self.actual()
                for k in ("wsf", "wsc", "sum", "row0", "row1"):
                    if act[k] != want[k] and not (k.startswith("row") and not multi):
                        old[k] = None
                if multi and act["status"] != "2":
                    old["multi"] = False
                if not multi and (act["row0"] or "").startswith(ROW_MARK):
                    old["multi"] = True  # rows left by an earlier daemon (or before a reload): take them down
            scope = ["-g"] + (["-t", target] if target else [])
            window_opt = "set-option" if PER_SESSION else "set-window-option"
            if want["wsf"] != old.get("wsf"):
                cmds.append([window_opt, *scope, "window-status-format", norm])
            if want["wsc"] != old.get("wsc"):
                cmds.append([window_opt, *scope, "window-status-current-format", cur])
            if want["sum"] != old.get("sum"):
                cmds.append(["set-option", *scope, "@agent_summary", summary])
            if multi:
                if want["row0"] != old.get("row0"):
                    cmds.append(["set-option", *scope, "status-format[0]", row0])
                if want["row1"] != old.get("row1"):
                    cmds.append(["set-option", *scope, "status-format[1]", row1])
                if not old.get("multi"):
                    cmds.append(["set-option", *scope, "status", "2"])
            elif old.get("multi"):
                # Back to one workspace. The whole array: unsetting one element deletes it and leaves a blank row, not the default.
                unset = ["-gu"] + (["-t", target] if target else [])
                cmds += [["set-option", *unset, "status-format"], ["set-option", *scope, "status", "on"]]
            if PER_SESSION:
                for c in cmds:  # one invocation each: a chain would stay on the first workspace's server
                    mux(*c)
            elif cmds:
                mux_batch(cmds)
            applied[target] = want
        self.applied = applied

    def notify(self, notes):
        for state, p in notes:
            g = STATES[state][0]
            text = (f"{g} {p['session']}:{p['wname']} is waiting for you" if state == "waiting"
                    else f"{g} {p['session']}:{p['wname']} finished")
            # display-message expands formats, and the names in `text` come from the user or from a terminal title.
            mux("display-message", *(["-t", p["session"]] if PER_SESSION else []), "-d", "4000", text.replace("#", "##"))
            if os.environ.get("AGENT_STATUS_NOTIFY", "1") == "0":
                continue
            try:
                quiet = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if sys.platform == "darwin" and shutil.which("osascript"):
                    # The text goes in as an argument, not into the script: AppleScript has no \u escapes (so no JSON quoting)
                    # and a name containing a quote would otherwise end the string.
                    subprocess.Popen(["osascript", "-e", "on run argv", "-e",
                                      'display notification (item 1 of argv) with title "agent"', "-e", "end run", text], **quiet)
                elif shutil.which("notify-send"):
                    subprocess.Popen(["notify-send", "-a", "agent", "--", text], **quiet)
            except OSError:
                pass

    def snapshot(self, panes, agents):
        sessions = {}
        for p in panes:
            s = sessions.setdefault(p["session"], dict(name=p["session"], created=p["created"], attached=p["attached"],
                                                   windows={}))
            w = s["windows"].setdefault(p["wid"], dict(index=p["widx"], name=p["wname"], layout=p["layout"],
                                                       active=p["wactive"], panes=[], custom_name=False))
            entry = dict(path=p["path"], active=p["pactive"])
            rec = agents.get(p["key"])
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

    def watch_config(self):
        """Reload the multiplexer config when it changes on disk (it is only read at server start otherwise).

        The new signature must be seen on two polls in a row, so a file that is still being copied is not
        sourced half-written.
        """
        if self.conf_files is None:
            self.conf_files = config_files()
            self.conf_sig = config_signature(self.conf_files)
            return
        sig = config_signature(self.conf_files)
        if sig == self.conf_sig:
            self.conf_pending = None
        elif sig != self.conf_pending:
            self.conf_pending = sig
        else:
            self.conf_sig, self.conf_pending = sig, None
            self.reload_config()

    def reload_config(self):
        if PER_SESSION:  # every workspace is a server of its own
            rc, names = mux("list-sessions", "-F", "#{session_name}")
            targets = [["-t", n] for n in names.splitlines() if n] if rc == 0 else []
        else:
            targets = [[]]
        for target in targets:
            for f in self.conf_files:
                mux("source-file", *target, f)
        self.applied = {}  # the config puts its own bar back; ours is re-applied on the next poll
        self.last_apply = time.time()
        mux("display-message", *(["-t", names.splitlines()[0]] if PER_SESSION and targets else []),
            "config reloaded")

    def tick(self, first=False):
        panes = list_panes()
        if panes is None:
            return False
        if first and not os.environ.get("AGENT_STATUS_NORESTORE") and auto_restore(panes):
            panes = list_panes() or panes
            # Restored agents re-register a few seconds later; a snapshot taken before that would lose them.
            self.hold_until = time.time() + 45
        agents = self.agents(panes, prune=True)
        states, notes = self.observe(panes, agents)
        verify = time.time() - self.last_apply > 5
        if verify:
            self.last_apply = time.time()
        self.apply(self.compose(panes, states), states, verify)
        self.notify(notes)
        self.track(panes, agents)
        self.watch_config()
        return True


def server_pid():
    rc, out = mux("display-message", "-p", "#{pid}")
    return out.strip() if rc == 0 else ""


def prune_state(max_days=30):
    """Drop state that nothing will read again: other servers' files and typed-line captures older than a week or a month."""
    now = time.time()
    try:
        os.chmod(state_dir(), 0o700)
    except OSError:
        pass
    keep = ("layout_", "mem_", "daemon_", "restored_")
    for f in state_dir().iterdir():
        try:
            if f.is_file() and f.name.startswith(keep) and f"_{server_id()}" not in f.name \
                    and now - f.stat().st_mtime > max_days * 86400:
                f.unlink()
        except OSError:
            pass
    for sub_dir, days in ((records_dir(), 7), (state_dir() / "typed", 7)):
        if not sub_dir.is_dir():
            continue
        try:
            os.chmod(sub_dir, 0o700)  # typed lines and session ids: private, whatever umask created them
        except OSError:
            pass
        for f in sub_dir.iterdir():
            try:
                other_server = sub_dir == records_dir() and not f.name.startswith(server_id())
                if f.is_file() and now - f.stat().st_mtime > days * 86400 and (other_server or sub_dir != records_dir()):
                    f.unlink()
            except OSError:
                pass
    log = state_dir() / "daemon.log"
    try:
        if log.exists() and log.stat().st_size > 256 * 1024:
            log.write_text(log.read_text(encoding="utf-8", errors="replace")[-64 * 1024:], encoding="utf-8")
    except OSError:
        pass


def cmd_daemon():
    lock = state_dir() / f"daemon_{server_id()}.json"
    me = psutil.Process()
    version = script_version()
    for _ in range(4):
        cur = read_json(lock)
        if not (cur and cur.get("pid") != me.pid and alive(cur["pid"], cur["created"])):
            break
        if cur.get("ver") != version:
            break  # a daemon from older code (the config was reloaded after an upgrade): replace it
        if PER_SESSION:
            # Every workspace's server runs the config's daemon line, but one daemon serves them all.
            if cur.get("ok", True):
                return 0
            break  # the holder has lost its multiplexer and is about to exit: take over
        spid = server_pid()
        if spid and cur.get("spid") == spid:
            return 0  # already running for this server
        time.sleep(1.5)  # a daemon whose server died is about to notice and exit
    else:
        log_note("daemon not started: an older daemon for this socket was still running after 6 s")
        return 0
    spid = "" if PER_SESSION else server_pid()

    def stamp(ok=True):
        write_json(lock, {"pid": me.pid, "created": me.create_time(), "spid": spid, "ok": ok, "ver": version})
    stamp()
    prune_state()
    poller, first, misses = Poller(), True, 0
    while True:
        cur = read_json(lock)
        if cur and cur.get("pid") != me.pid:
            return 0  # a newer daemon took over
        if not PER_SESSION:
            now = server_pid()
            if spid and now and now != spid:
                return 0  # the server was replaced (it crashed and tmux was started again)
            if now and not spid:
                spid = now
                stamp()
        try:
            ok = poller.tick(first)
        except Exception as e:  # keep polling through a transient failure
            ok = True
            log_note(repr(e))
        if ok:
            if misses:
                stamp()
            misses = 0
            first = False
        else:
            misses += 1
            if misses == 1:
                stamp(False)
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
    """Raw words of a plain one-command line, or None when it has pipes, && , ; and the like.

    Non-POSIX mode keeps every word exactly as typed (quotes, `$VAR`, `~` included), so a restored line means what it meant when it
    was typed; joining them with spaces only normalises the gaps between words.
    """
    try:
        lex = shlex.shlex(typed, posix=False, punctuation_chars=True)
        lex.whitespace_split = True
        tokens = list(lex)
    except ValueError:
        return None
    return None if not tokens or any(re.fullmatch(r"[;&|<>()]+", t) for t in tokens) else tokens


def resume_command(agent):
    """The original launch with any --resume/--continue removed and --resume=<session id> added."""
    tokens = typed_tokens(agent["typed"]) if agent.get("typed") and not IS_WIN else None
    resume = f"--resume={agent['session']}"
    if tokens:
        return " ".join(strip_resume(tokens) + [resume])
    return quote(strip_resume(agent["argv"]) + [resume])


def restore_snapshot(sessions):
    rc, out = mux("list-sessions", "-F", "#{session_name}")
    # One name per line: a workspace called `my work` must not look absent, or a restore would add its windows to the live one.
    existing = set(out.splitlines()) if rc == 0 else set()
    made, active = [], None
    for s in sessions:
        if s["name"] in existing or not s["windows"]:
            continue
        first, sel_win, failed = True, None, False
        for w in s["windows"]:
            p0 = w["panes"][0]
            target = ["new-session", "-d", "-s", s["name"]] if first else ["new-window", "-d", "-t", s["name"] + ":"]
            rc, out = mux(*target, "-c", p0["path"] or ".", "-P", "-F",
                          "#{window_id} #{pane_id} #{window_index} #{pane_index}")
            if rc != 0 or len(out.split()) < 4:
                if first:
                    failed = True  # the workspace was not created; later windows would land in somebody else's
                    break
                continue
            first = False
            wid, pid0, widx, pidx0 = out.split()[:4]
            if PER_SESSION:  # ids repeat from server to server; name the workspace
                wid, pid0 = f"{s['name']}:{widx}", f"{s['name']}:{widx}.{pidx0}"
            pane_ids = [pid0]
            for p in w["panes"][1:]:
                # Split the newest pane so pane order, and with it the layout cells, match the saved order.
                rc, out = mux("split-window", "-d", "-t", pane_ids[-1], "-c", p["path"] or ".", "-P", "-F",
                              "#{pane_id} #{pane_index}")
                if rc == 0 and len(out.split()) >= 2:
                    pane_id, pane_idx = out.split()[:2]
                    pane_ids.append(f"{s['name']}:{widx}.{pane_idx}" if PER_SESSION else pane_id)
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
        if failed:
            continue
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
        log_note("last session closed while the system is stopping: layout kept for restore")
        return 0
    path = state_dir() / f"layout_{server_id()}.json"
    snap = read_json(path)
    if snap:
        snap["clean"] = True
        write_json(path, snap)
        log_note("last session closed: layout marked clean, so the next server will not restore it")
    return 0


FRESH_SECONDS = float(os.environ.get("AGENT_STATUS_FRESH", "30"))
FRESH_SECONDS_PSMUX = 600  # psmux can hand out a pre-started (warm) server, so its session may be older


def restore_blocker(panes):
    """None for a server that has just been started and has nothing of the user's in it; otherwise why it is not one.

    A single default-named session holding one idle shell is also what a long-running server looks like, and replacing it would
    kill whatever the user is doing (a live Copilot session, an editor). So the session must be new, its pane an idle shell with
    nothing running under it and no agent record, and the restore must not have been done for it already.
    """
    if len(panes) != 1:
        return f"{len(panes)} panes, not exactly one"
    p = panes[0]
    if not p["session"].isdigit():
        return f"session {p['session']!r} is not default-named"
    age = time.time() - p["created"]
    if age > (FRESH_SECONDS_PSMUX if PER_SESSION else FRESH_SECONDS):
        return f"session is {age:.0f}s old (limit {FRESH_SECONDS_PSMUX if PER_SESSION else FRESH_SECONDS:.0f}s)"
    shell = p["cmd"].lstrip("-").lower().removesuffix(".exe")
    if shell not in SHELLS:
        return f"pane runs {shell!r}, not a shell"
    if record_path(server_id(), p["key"]).exists():
        return "pane has an agent record"
    try:
        if not p["ppid"]:
            return "pane's shell is unknown"
        kids = psutil.Process(p["ppid"]).children()
        if kids:
            return "pane's shell has a child process (" + ", ".join(k.name() for k in kids[:3]) + ")"
    except psutil.Error:
        return "pane's shell could not be inspected"
    done = read_json(state_dir() / f"restored_{server_id()}.json")
    if done and done.get("created") == p["created"] and done.get("name") == p["session"]:
        return "this session was already restored"
    return None


def auto_restore(panes):
    """On a fresh server restore the last snapshot (see restore_blocker for what that means).

    Every decision is written to daemon.log: a restore that silently does not happen is the failure worth explaining."""
    why = restore_blocker(panes)
    if why:
        log_note(f"no restore: {why}")
        return False
    snap = read_json(state_dir() / f"layout_{server_id()}.json")
    if not snap:
        log_note("no restore: no saved layout")
        return False
    if snap.get("clean"):
        log_note("no restore: the saved layout was marked clean (everything was closed on purpose, or the server shut down "
                 "and ran the session-closed hook)")
        return False
    if not worth_restoring(snap.get("sessions", [])):
        log_note("no restore: the saved layout is a single bare shell")
        return False
    p = panes[0]
    write_json(state_dir() / f"restored_{server_id()}.json", {"created": p["created"], "name": p["session"]})
    placeholder = p["session"]
    mux("rename-session", "-t", placeholder, "_agent_new")
    made, active = restore_snapshot(snap["sessions"])
    if not made:
        mux("rename-session", "-t", "_agent_new", placeholder)
        log_note("no restore: nothing could be recreated from the saved layout")
        return False
    if active:
        mux("switch-client", "-t", active)
    mux("kill-session", "-t", "_agent_new")
    log_note(f"restored {len(made)} workspace(s) from the layout saved {time.ctime(snap.get('saved', 0))}")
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


def here_session(current=""):
    """The workspace the key was pressed in.

    tmux bindings pass `#{pane_id}` (`%N`: safe in any shell quoting) and the name is looked up here, so a workspace called
    `a"b$c` or `it's` never has to travel through the shell command a binding builds. ($TMUX_PANE is not usable for this: in a
    run-shell it names the server's current pane, not the pane of the client that pressed the key.) psmux passes the name itself.
    """
    if PER_SESSION or not re.fullmatch(r"%\d+", current or ""):
        return current
    rc, out = mux("display-message", "-p", "-t", current, "#{session_name}")
    return out.rstrip("\n") if rc == 0 else ""


def cmd_menu(mode="switch", client="", current="", window=""):
    pane_arg = current if re.fullmatch(r"%\d+", current or "") else ""
    current = here_session(current)
    if mode == "move" and PER_SESSION:
        mux("display-message", "-t", current, "moving a window to another workspace is not available with psmux")
        return 0
    panes = list_panes() or []
    po = Poller()
    agents = po.agents(panes)
    states = {k: po.mem.get(k, {}).get("state", "idle") for k in agents}
    cflag = ["-c", client] if client and not PER_SESSION else []
    me = self_cmd()
    # Name the window to move: a command from a menu does not reliably act on the window you were looking at.
    src = f"-s '{window}' " if window else ""
    rows, n = [], 0
    keys = "123456789abcdefghijklmnopqrstuvwxyz"
    order = po.compose(panes, states)
    width = max([len(s["name"]) for _, s in order] + [8])
    for name, s in order:
        here = name == current
        if mode == "move" and here:
            continue
        top = top_state(s["states"])
        marker = f"#[fg={ACCENT},bold]▸ #[default]" if here else "  "
        badge = " " * 13
        if top:
            g, bright, _, word = STATES[top]
            badge = f"#[fg={bright}]{(g + ' ' + word).ljust(13)}#[default]"
        label = (f"{marker}{esc_menu(name.ljust(width))}  {badge}"
                 f"#[fg={MUTED}]{len(s['windows'])} win#[default]")
        dest = name if PER_SESSION else s["sid"]
        go = f"switch-client {' '.join(cflag)} -t '{dest}'"
        rows.append((label, keys[n], go if mode == "switch" else f"move-window {src}-t '{dest}:' ; {go}"))
        n += 1
    rows.append(None)
    # %1, not %%: tmux substitutes only the first %% in a template.
    switch_to = f"switch-client {' '.join(cflag)} -t '%1'"
    if PER_SESSION:  # psmux: a plain new-session switches this client to the new session itself (see agent-status.nix)
        fresh = "new-session -s '%1'"
    else:
        fresh = "new-session -d -s '%1' ; " + (f"move-window {src}-t '%1:' ; " if mode == "move" else "")
    if mode == "switch":
        rows.append((f"#[fg={RED}]✗#[default] Jump to next waiting", "a", f"run-shell '{me} next'"))
    rows.append((f"#[fg={ACCENT}]＋#[default] New workspace", "N",
                 f"command-prompt -p 'new workspace:' \"{fresh}{'' if PER_SESSION else switch_to}\""))
    if mode == "switch" and not PER_SESSION:
        rows.append(("  Move this window to…", "M", f"run-shell \"{me} menu move '{client}' '{pane_arg}' '{window}'\""))
    flat = []
    for r in rows:
        flat += list(r) if r else ["", "", ""]
    title = "Workspaces" if mode == "switch" else "Move window to"
    mux("display-menu", *cflag, "-T", f"#[align=centre] {title} ", "-x", "C", "-y", "C", *flat)
    return 0


def cmd_next(session="", pane=""):
    panes = list_panes() or []
    po = Poller()
    agents = po.agents(panes)

    def pick(state):
        return [p for p in panes if p["key"] in agents and po.mem.get(p["key"], {}).get("state") == state]
    want = pick("waiting") or pick("done")
    if not want:
        mux("display-message", *(["-t", session] if PER_SESSION and session else []), "no agent needs you")
        return 0
    pane = pane or os.environ.get("TMUX_PANE", "")
    here = f"{session or os.environ.get('PSMUX_SESSION', '')}|{pane}" if PER_SESSION else pane
    keys = [p["key"] for p in want]
    target = want[(keys.index(here) + 1) % len(want)] if here in keys else want[0]
    if PER_SESSION:  # each command is addressed by workspace name, and goes to that workspace's server
        mux("switch-client", "-t", target["session"])
        mux("select-window", "-t", window_target(target))
        mux("select-pane", "-t", pane_target(target))
    else:
        mux_batch([["switch-client", "-t", session_target(target)], ["select-window", "-t", window_target(target)],
                   ["select-pane", "-t", pane_target(target)]])
    return 0


def cmd_workspace(step="1", client="", current=""):
    """Switch to the next (1) or previous (-1) workspace in the order of the top row, wrapping round."""
    current = here_session(current)
    panes = list_panes() or []
    seen = {}
    for p in panes:
        seen.setdefault(p["session"], (p["created"], session_target(p)))
    order = sorted(seen.items(), key=lambda kv: (kv[1][0], kv[0]))
    if len(order) < 2:
        return 0
    names = [name for name, _ in order]
    i = names.index(current) if current in names else -1
    target = order[(i + int(step)) % len(order)][1][1]
    mux("switch-client", *(["-c", client] if client and not PER_SESSION else []), "-t", target)
    return 0


def cmd_status():
    panes = list_panes() or []
    po = Poller()
    agents = po.agents(panes)
    for p in panes:
        rec = agents.get(p["key"])
        if rec:
            print(f"{p['session']}:{p['widx']} {p['pane']} {po.mem.get(p['key'], {}).get('state', '?'):8} "
                  f"{rec['session']} {quote(rec.get('argv', []))}")
    return 0


def main(argv):
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        try:  # hook payloads are UTF-8 JSON; the default on Windows is the ANSI code page
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass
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
        return cmd_next(*rest[:2])
    if cmd == "save":
        return cmd_save()
    if cmd == "restore":
        return cmd_restore()
    if cmd == "workspace":
        return cmd_workspace(*rest[:3])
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
