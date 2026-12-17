#!/usr/bin/env python3
"""Layer Copilot settings: flake defaults, a machine overlay, and what the tools wrote.

Copilot CLI and the GitHub Copilot app read one user file, ~/.copilot/settings.json (JSONC), and
write to it themselves (`/settings`, the app's UI, and herdr's hook installer). A read-only file
from Nix would break that, and a file Nix overwrites would lose those edits. So three layers:

  defaults  chosen in the flake, shared by every machine
  overlay   per machine, never overwritten by a deploy; wins over the defaults
  settings.json = defaults + overlay, rewritten on every `apply`

Edits made inside Copilot are not lost: before merging, `apply` compares settings.json with what
it wrote last time, and folds anything that differs into the overlay. On the first run on a
machine there is no "last", so whatever the existing file holds that differs from the defaults
becomes the overlay (existing choices win over the defaults).

Merge rule: objects merge key by key; anything else (strings, numbers, lists) from the overlay
replaces the default. A key you delete from settings.json comes back from the defaults.

  copilot-settings.py apply --defaults FILE [--dry-run]
  copilot-settings.py show  --defaults FILE
  copilot-settings.py selftest

Files (override the directory with --state-dir; the settings file with --target, default
$COPILOT_HOME/settings.json):
  <state-dir>/copilot-settings.overlay.json   the machine overlay (edit by hand if you like)
  <state-dir>/copilot-settings.last.json      what apply wrote last time
"""
import argparse
import json
import os
import sys
import tempfile
import time
from pathlib import Path

KEEP_BACKUPS = 5


def _skip_string(text, i):
    """Index just past the string literal that starts at text[i] (a double quote)."""
    j = i + 1
    while j < len(text) and text[j] != '"':
        j += 2 if text[j] == "\\" else 1
    return j + 1


def strip_jsonc(text):
    """Drop // and /* */ comments and trailing commas, leaving string contents alone."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text[i] == '"':
            j = _skip_string(text, i)
            out.append(text[i:j])
            i = j
        elif text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            i = n if end < 0 else end + 2
        else:
            out.append(text[i])
            i += 1
    text, out, i, n = "".join(out), [], 0, len("".join(out))
    while i < n:
        if text[i] == '"':
            j = _skip_string(text, i)
            out.append(text[i:j])
            i = j
        elif text[i] == ",":
            j = i + 1
            while j < n and text[j] in " \t\r\n":
                j += 1
            if not (j < n and text[j] in "}]"):
                out.append(",")
            i += 1
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def load(path):
    """Read a JSON/JSONC object; None when the file does not exist. Raises ValueError if unusable."""
    try:
        raw = Path(path).read_text(encoding="utf-8-sig")
    except FileNotFoundError:
        return None
    if not raw.strip():
        return {}
    try:
        data = json.loads(strip_jsonc(raw))
    except json.JSONDecodeError as e:
        raise ValueError(f"{path}: {e}") from None
    if not isinstance(data, dict):
        raise ValueError(f"{path}: expected a JSON object")
    return data


def merge(base, over):
    """Objects merge recursively; everything else from `over` replaces `base`."""
    if isinstance(base, dict) and isinstance(over, dict):
        res = dict(base)
        for k, v in over.items():
            res[k] = merge(base[k], v) if k in base else v
        return res
    return over


def patch(old, new):
    """The part of `new` that differs from `old`, as something `merge` can apply to `old`."""
    if isinstance(old, dict) and isinstance(new, dict):
        out = {}
        for k, v in new.items():
            if k not in old:
                out[k] = v
            elif old[k] != v:
                out[k] = patch(old[k], v)
        return out
    return new


def write_json(path, data):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write("\n")
        for attempt in range(5):  # Windows: another process may briefly hold the target
            try:
                os.replace(tmp, path)
                return
            except PermissionError:
                if attempt == 4:
                    raise
                time.sleep(0.2)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def backup(path):
    path = Path(path)
    if not path.exists():
        return None
    dest = path.with_name(f"{path.name}.bak.{time.strftime('%Y%m%d%H%M%S')}")
    dest.write_bytes(path.read_bytes())
    for stale in sorted(path.parent.glob(path.name + ".bak.*"))[:-KEEP_BACKUPS]:
        stale.unlink()
    return dest


def paths(args):
    state = Path(args.state_dir).expanduser()
    return Path(args.target).expanduser(), state / "copilot-settings.overlay.json", state / "copilot-settings.last.json"


def compute(defaults, overlay, last, current):
    """Return (new overlay, result) from the four inputs; `overlay`, `last` and `current` may be None."""
    overlay = overlay or {}
    if current is not None:
        # No `last` yet: whatever the file already holds that differs from the defaults is a
        # choice made here. Values equal to a default are not, so a later default change still lands.
        overlay = merge(overlay, patch(defaults if last is None else last, current))
    return overlay, merge(defaults, overlay)


def cmd_apply(args):
    target, overlay_path, last_path = paths(args)
    defaults = load(args.defaults)
    if defaults is None:
        sys.exit(f"copilot-settings: defaults file not found: {args.defaults}")
    try:
        overlay, last, current = load(overlay_path), load(last_path), load(target)
    except ValueError as e:
        sys.exit(f"copilot-settings: {e}\n  Nothing was changed. Fix or remove that file and run again.")
    new_overlay, result = compute(defaults, overlay, last, current)
    if args.dry_run:
        print(json.dumps({"overlay": new_overlay, "settings.json": result}, indent=2, ensure_ascii=False))
        return
    if overlay != new_overlay or overlay is None:
        write_json(overlay_path, new_overlay)
    if current != result:
        if backup(target):
            print(f"  backed up: {target}")
        write_json(target, result)
        print(f"  updated: {target}")
    else:
        print(f"  unchanged: {target}")
    write_json(last_path, result)


def cmd_show(args):
    target, overlay_path, _ = paths(args)
    defaults = load(args.defaults) or {}
    overlay = load(overlay_path) or {}
    print(f"defaults : {args.defaults}")
    print(f"overlay  : {overlay_path}")
    print(f"settings : {target}")
    print("\noverlay (this machine's choices, applied over the defaults):")
    print(json.dumps(overlay, indent=2, ensure_ascii=False))
    print("\neffective (defaults + overlay):")
    print(json.dumps(merge(defaults, overlay), indent=2, ensure_ascii=False))


def selftest():
    assert json.loads(strip_jsonc('{"a": 1, // c\n "b": "x//y", /* m */ "c": [1, 2,],}')) \
        == {"a": 1, "b": "x//y", "c": [1, 2]}, "jsonc"
    assert json.loads(strip_jsonc('{"u": "http://a/b", "e": "q\\"//z,]"}')) == {"u": "http://a/b", "e": 'q"//z,]'}
    d = {"effortLevel": "high", "footer": {"showModel": True, "showBranch": True}}
    # first run: existing choices win, defaults fill the gaps
    ov, res = compute(d, None, None, {"model": "m1", "footer": {"showBranch": False}})
    assert res == {"effortLevel": "high", "footer": {"showModel": True, "showBranch": False}, "model": "m1"}, res
    assert ov == {"model": "m1", "footer": {"showBranch": False}}, ov
    # a later edit inside the app is captured into the overlay and survives a default change
    ov2, res2 = compute(dict(d, effortLevel="medium"), ov, res, dict(res, effortLevel="low"))
    assert ov2["effortLevel"] == "low" and res2["effortLevel"] == "low", (ov2, res2)
    # a default changed in the flake reaches keys this machine never set
    d3 = {"effortLevel": "high", "footer": {"showModel": False, "showBranch": True}}
    _, res3 = compute(d3, ov2, res2, res2)
    assert res3["footer"]["showModel"] is False and res3["footer"]["showBranch"] is False, res3
    # lists are replaced, not concatenated
    assert compute({"x": [1, 2]}, {"x": [3]}, None, None)[1] == {"x": [3]}
    # a tool (herdr) adding a hook is kept
    hooked = dict(res3, hooks={"sessionStart": [{"type": "command"}]})
    assert compute(d, ov2, res3, hooked)[1]["hooks"] == {"sessionStart": [{"type": "command"}]}
    # no settings file yet: defaults only
    assert compute(d, None, None, None) == ({}, d)
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "defaults.json").write_text(json.dumps(d))
        (t / "settings.json").write_text('\ufeff{\n // mine\n "model": "m1",\n}\n', encoding="utf-8")
        a = argparse.Namespace(defaults=str(t / "defaults.json"), target=str(t / "settings.json"),
                               state_dir=str(t / "state"), dry_run=False)
        cmd_apply(a)
        got = json.loads((t / "settings.json").read_text())
        assert got["model"] == "m1" and got["effortLevel"] == "high", got
        assert list(t.glob("settings.json.bak.*")), "backup"
        before = (t / "settings.json").read_text()
        cmd_apply(a)  # a second run changes nothing
        assert (t / "settings.json").read_text() == before
        (t / "settings.json").write_text("{not json")
        try:
            cmd_apply(a)
        except SystemExit:
            assert (t / "settings.json").read_text() == "{not json"
        else:
            raise AssertionError("bad JSON must abort")
    print("selftest ok")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["apply", "show", "selftest"])
    p.add_argument("--defaults", help="the flake's defaults file (JSON)")
    p.add_argument("--target", default=os.path.join(os.environ.get("COPILOT_HOME") or "~/.copilot", "settings.json"),
                   help="default: $COPILOT_HOME/settings.json, else ~/.copilot/settings.json")
    p.add_argument("--state-dir", default="~/.config/nixwin")
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args()
    if args.command == "selftest":
        selftest()
        return
    if not args.defaults:
        p.error("--defaults is required")
    {"apply": cmd_apply, "show": cmd_show}[args.command](args)


if __name__ == "__main__":
    main()
