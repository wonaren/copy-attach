#!/usr/bin/env python3
import argparse
import base64
import json
import os
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_NPCUA_ROOT = Path(os.environ.get("NPCUA_ROOT", "/Users/wonaren/XCCCC/vs/npcua-rs"))
DEFAULT_CONFIG = Path(os.environ.get("NPCUA_CONFIG", str(DEFAULT_NPCUA_ROOT / "config/local.json")))
AGENT_USER = os.environ.get("NPCUA_AGENT_USER", "cua_agent")
SSH_TARGET = f"{AGENT_USER}@127.0.0.1"


def die(msg, code=1):
    sys.stderr.write(f"npcua_driver: {msg}\n")
    sys.exit(code)


def load_config(config_path):
    path = Path(config_path)
    if not path.is_file():
        die(f"config not found: {path}")
    try:
        cfg = json.loads(path.read_text())
        base_url = cfg["daemon"]["base_url"].rstrip("/")
        token = cfg["daemon"]["token"]
    except Exception as exc:
        die(f"invalid config {path}: {exc}")
    if not base_url or not token:
        die(f"missing daemon base_url or token in {path}")
    return base_url, token


def http_json(base_url, token, method, path, payload=None, timeout=20):
    data = None if payload is None else json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        f"{base_url}{path}",
        data=data,
        method=method,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            return exc.code, json.loads(raw)
        except Exception:
            return exc.code, {"ok": False, "raw": raw[:300]}
    except Exception as exc:
        return 0, {"ok": False, "error": str(exc)}


def ssh_agent(cmd, timeout=15):
    return subprocess.run(
        ["ssh", "-F", "/dev/null", "-o", "BatchMode=yes", SSH_TARGET, cmd],
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def find_agent_pid(process_name="CopyAttach"):
    quoted = shlex.quote(process_name)
    r = ssh_agent(
        f"ps -u {shlex.quote(AGENT_USER)} -o pid=,comm= | awk -v n={quoted} '$2 ~ n {{print $1; exit}}'"
    )
    if r.returncode != 0:
        return None
    s = r.stdout.strip()
    return int(s) if s.isdigit() else None


def observe_windows(base_url, token):
    st, body = http_json(
        base_url,
        token,
        "POST",
        "/observe",
        {"include_image": False, "include_ax": False, "video_frame": True},
    )
    if st != 200 or not body.get("ok"):
        die(f"observe windows failed status={st} body={body}")
    return body.get("windows") or []


def is_popup_window(w):
    if w.get("owner") != "CopyAttach":
        return False
    frame = w.get("frame_logical") or [0, 0, 0, 0]
    width, height = frame[2], frame[3]
    return abs(width - 500) < 4 and 180 <= height <= 720


def is_preview_window(w):
    if w.get("owner") != "CopyAttach":
        return False
    frame = w.get("frame_logical") or [0, 0, 0, 0]
    return frame[2] > 1000


def find_popup_id(base_url, token):
    for w in observe_windows(base_url, token):
        if is_popup_window(w):
            return w["window_id"]
    return None


def find_preview_id(base_url, token):
    for w in observe_windows(base_url, token):
        if is_preview_window(w):
            return w["window_id"]
    return None


def act(base_url, token, payload):
    st, body = http_json(base_url, token, "POST", "/act", payload)
    if st != 200 or not body.get("ok"):
        die(f"act failed status={st} body={body}")
    return body


def observe_ax(base_url, token, pid, max_elements=60):
    st, body = http_json(
        base_url,
        token,
        "POST",
        "/observe",
        {
            "include_image": False,
            "include_ax": True,
            "ax_pid": pid,
            "ax_max_elements": max_elements,
            "video_frame": True,
        },
    )
    if st != 200 or not body.get("ok"):
        die(f"observe ax failed status={st} body={body}")
    return body.get("ax_snapshot") or {}


def quit_agent_copyattach(timeout=8.0):
    pid = find_agent_pid("CopyAttach")
    if not pid:
        return
    ssh_agent(f"kill -TERM {pid} 2>/dev/null || true")
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if find_agent_pid("CopyAttach") != pid:
            return
        time.sleep(0.15)
    ssh_agent(f"kill -KILL {pid} 2>/dev/null || true")
    time.sleep(0.2)


def make_dir_agent_accessible(data_dir):
    root = Path(data_dir)
    if not root.exists():
        die(f"data dir does not exist: {root}")
    for parent in (root.parent, root):
        try:
            os.chmod(parent, 0o777)
        except OSError:
            pass
    for item in root.iterdir():
        try:
            os.chmod(item, 0o777 if item.is_dir() else 0o666)
        except OSError:
            pass


def startup_hint():
    root = str(DEFAULT_NPCUA_ROOT)
    return (
        f"启动/恢复 npcua：\n"
        f"  1) 静默拉起 daemon（不干扰主用户）：ssh -F /dev/null -o BatchMode=yes {SSH_TARGET} "
        f"'u=$(id -u); launchctl kickstart -k gui/$u/com.npcua.rs.daemon || launchctl bootstrap gui/$u ~/Library/LaunchAgents/com.npcua.rs.daemon.plist'\n"
        f"  2) 重启后冷启动或副会话锁屏：cd {root} && ./target/release/npcua --config config/local.json session up"
        f"（若提示缺少 127.0.0.2 先执行 sudo ifconfig lo0 alias 127.0.0.2 up）\n"
        f"  3) 首次安装/重装 LaunchAgent：cd {root} && ./target/release/npcua --config config/local.json deploy"
    )


def check_health_once(base_url, token):
    st, body = http_json(base_url, token, "GET", "/health")
    if st != 200 or not body.get("ok"):
        return False, f"daemon unhealthy status={st} body={body}", st, body
    perms = body.get("permissions") or {}
    sess = body.get("session") or {}
    if not perms.get("accessibility_trusted") or not perms.get("screen_recording_ok"):
        return False, f"missing TCC permissions: {perms}", st, body
    if sess.get("screen_locked"):
        return False, "cua_agent session is locked", st, body
    return True, "", st, body


def print_health_summary(body):
    print(
        json.dumps(
            {
                "ok": True,
                "user": body.get("user"),
                "pid": body.get("pid"),
                "display": body.get("display"),
                "vnc_warmed": (body.get("vnc") or {}).get("warmed"),
            },
            ensure_ascii=False,
        )
    )


def cmd_health(args, base_url, token):
    ok, reason, _st, body = check_health_once(base_url, token)
    if not ok:
        die(f"{reason}\n{startup_hint()}")
    print_health_summary(body)


def cmd_ensure(args, base_url, token):
    ok, reason, st, body = check_health_once(base_url, token)
    if ok:
        print_health_summary(body)
        return
    if st == 0:
        kick = ssh_agent(
            'u=$(id -u); '
            'launchctl kickstart -k "gui/$u/com.npcua.rs.daemon" 2>/dev/null || '
            '(launchctl bootstrap "gui/$u" ~/Library/LaunchAgents/com.npcua.rs.daemon.plist 2>/dev/null && '
            'launchctl kickstart -k "gui/$u/com.npcua.rs.daemon" 2>/dev/null)',
            timeout=15,
        )
        if kick.returncode == 0:
            deadline = time.monotonic() + args.timeout
            while time.monotonic() < deadline:
                ok, reason, st, body = check_health_once(base_url, token)
                if ok:
                    print_health_summary(body)
                    return
                if st == 200:
                    break
                time.sleep(0.3)
    if args.session_up:
        npcua_bin = Path(os.environ.get("NPCUA_BIN", str(DEFAULT_NPCUA_ROOT / "target/release/npcua")))
        if not npcua_bin.is_file() or not os.access(npcua_bin, os.X_OK):
            die(f"npcua binary not executable: {npcua_bin}\n{startup_hint()}")
        r = subprocess.run([str(npcua_bin), "--config", args.config, "session", "up"], check=False)
        if r.returncode == 0:
            deadline = time.monotonic() + args.timeout
            while time.monotonic() < deadline:
                ok, reason, st, body = check_health_once(base_url, token)
                if ok:
                    print_health_summary(body)
                    return
                time.sleep(0.3)
    die(f"{reason}\n{startup_hint()}")


def cmd_start_pip(args, base_url, token):
    pip_bin = Path(os.environ.get("NPCUA_RS_PIP_BIN", str(DEFAULT_NPCUA_ROOT / "target/release/npcua-pip")))
    if not pip_bin.is_file() or not os.access(pip_bin, os.X_OK):
        die(f"npcua-pip not executable: {pip_bin}")
    run_dir = Path(args.run_dir).resolve()
    run_dir.mkdir(parents=True, exist_ok=True)
    cmd = [
        str(pip_bin),
        "--run-dir",
        str(run_dir),
        "--video-url",
        f"{base_url}/video",
        "--token-stdin",
    ]
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        text=True,
    )
    assert proc.stdin is not None
    proc.stdin.write(token + "\n")
    proc.stdin.flush()
    proc.stdin.close()
    time.sleep(0.3)
    if proc.poll() is not None:
        die(f"npcua-pip exited early rc={proc.returncode}")
    print(proc.pid)


def ensure_debug_log_writable(log_path="/tmp/copyattach_debug.log"):
    p = Path(log_path)
    try:
        if not p.exists():
            p.touch()
        os.chmod(p, 0o666)
    except OSError:
        ssh_agent(f"chmod 666 {shlex.quote(log_path)} 2>/dev/null || true")


def cmd_launch(args, base_url, token):
    app_path = str(Path(args.app).resolve())
    if not Path(app_path).exists():
        die(f"app not found: {app_path}")
    quit_agent_copyattach()
    ensure_debug_log_writable()
    if args.preserve_perms:
        try:
            os.chmod(Path(args.data_dir).parent, 0o777)
        except OSError:
            pass
    else:
        make_dir_agent_accessible(args.data_dir)
    if args.debug_log:
        ssh_agent("defaults write cc.wonaren.copyattach DebugLogging -bool true")
    env = {"COPYATTACH_DATA_DIR": str(Path(args.data_dir).resolve())}
    if args.perf:
        env["COPYATTACH_PERF"] = "1"
    act(
        base_url,
        token,
        {"action": {"type": "open_app", "app_name": app_path, "env": env, "args": []}},
    )
    deadline = time.monotonic() + args.timeout
    pid = None
    while time.monotonic() < deadline:
        pid = find_agent_pid("CopyAttach")
        if pid:
            break
        time.sleep(0.2)
    if not pid:
        die("CopyAttach did not launch in cua_agent")
    print(pid)


def cmd_quit(args, _base_url, _token):
    quit_agent_copyattach(timeout=args.timeout)


def cmd_windows(args, base_url, token):
    wins = observe_windows(base_url, token)
    if args.owner:
        wins = [w for w in wins if w.get("owner") == args.owner]
    print(json.dumps(wins, ensure_ascii=False))


def cmd_popup_id(_args, base_url, token):
    wid = find_popup_id(base_url, token)
    if wid is not None:
        print(wid)


def cmd_preview_id(_args, base_url, token):
    wid = find_preview_id(base_url, token)
    if wid is not None:
        print(wid)


def cmd_open_popup(args, base_url, token):
    wid = find_popup_id(base_url, token)
    if wid is not None:
        print(wid)
        return
    app_path = str(Path(args.app).resolve())
    act(
        base_url,
        token,
        {"action": {"type": "open_app", "app_name": app_path, "env": {}, "args": []}},
    )
    deadline = time.monotonic() + args.timeout
    while time.monotonic() < deadline:
        wid = find_popup_id(base_url, token)
        if wid is not None:
            print(wid)
            return
        time.sleep(0.2)
    die("popup did not open")


def cmd_close_popup(args, base_url, token):
    for _ in range(3):
        if find_popup_id(base_url, token) is None:
            return
        act(base_url, token, {"action": {"type": "key", "key": "escape", "modifiers": []}})
        deadline = time.monotonic() + min(args.timeout, 2.0)
        while time.monotonic() < deadline:
            if find_popup_id(base_url, token) is None:
                return
            time.sleep(0.15)
    if find_popup_id(base_url, token) is not None:
        die("popup did not close")


def cmd_ax(args, base_url, token):
    snap = observe_ax(base_url, token, args.pid, max_elements=args.max_elements)
    print(json.dumps(snap, ensure_ascii=False))


def cmd_key(args, base_url, token):
    mods = [m for m in (args.modifiers or "").split(",") if m]
    act(base_url, token, {"action": {"type": "key", "key": args.key, "modifiers": mods}})


def cmd_hotkey(args, base_url, token):
    keys = [k for k in args.keys.split(",") if k]
    if len(keys) < 2:
        die(f"hotkey requires at least 2 keys: {args.keys}")
    act(base_url, token, {"action": {"type": "hotkey", "keys": keys}})


def cmd_type(args, base_url, token):
    act(
        base_url,
        token,
        {
            "action": {
                "type": "type_text",
                "text": args.text,
                "target": None,
                "clear_first": args.clear,
                "press_enter": args.enter,
            }
        },
    )


def match_element(elements, substr, role=None):
    for e in elements:
        if role and e.get("role") != role:
            continue
        blob = " ".join(str(e.get(k, "")) for k in ("title", "label"))
        if substr in blob:
            return e
    return None


def cmd_click_ref(args, base_url, token):
    deadline = time.monotonic() + max(0.0, args.timeout)
    while True:
        snap = observe_ax(base_url, token, args.pid, max_elements=args.max_elements)
        snap_id = snap.get("snapshot_id")
        target = match_element(snap.get("elements") or [], args.match, role=args.role)
        if target and snap_id:
            act(
                base_url,
                token,
                {
                    "action": {
                        "type": "click",
                        "target": {"kind": "ref", "ref": target["id"]},
                    },
                    "expected_snapshot_id": snap_id,
                },
            )
            print(json.dumps(target, ensure_ascii=False))
            return
        if time.monotonic() >= deadline:
            die(f"element matching {args.match!r} role={args.role!r} not found for pid={args.pid}")
        time.sleep(0.25)


def cmd_screenshot(args, base_url, token):
    st, body = http_json(
        base_url,
        token,
        "POST",
        "/observe",
        {
            "include_image": True,
            "include_ax": False,
            "format": args.format,
            "max_width": args.max_width,
        },
        timeout=25,
    )
    if st != 200 or not body.get("ok"):
        die(f"screenshot observe failed status={st} body={body}")
    img = body.get("image") or {}
    b64 = img.get("bytes_b64")
    if not b64:
        die("screenshot observe returned empty image")
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(base64.b64decode(b64))
    print(str(out))


def cmd_vmmap(args, _base_url, _token):
    r = ssh_agent(f"vmmap -summary {int(args.pid)} 2>/dev/null | grep -m1 'Writable regions' || true")
    line = r.stdout.strip()
    print(line if line else "Writable regions: unavailable")


def cmd_toggle_popup(args, base_url, token):
    app_path = str(Path(args.app).resolve())
    act(
        base_url,
        token,
        {"action": {"type": "open_app", "app_name": app_path, "env": {}, "args": []}},
    )


def cmd_pbcopy(args, _base_url, _token):
    text = sys.stdin.read() if args.text is None else args.text
    r = subprocess.run(
        ["ssh", "-F", "/dev/null", "-o", "BatchMode=yes", SSH_TARGET, "pbcopy"],
        input=text,
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    if r.returncode != 0:
        die(f"cua_agent pbcopy failed rc={r.returncode}: {r.stderr.strip()}")


def cmd_pbcopy_batch(args, _base_url, _token):
    script = (
        "import subprocess, sys, time\n"
        "prefix, count, pad, delay = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4])\n"
        "for i in range(1, count + 1):\n"
        "    val = f'{prefix}{i:0{pad}d}' if pad > 0 else f'{prefix}{i}'\n"
        "    subprocess.run(['pbcopy'], input=val, text=True, check=True)\n"
        "    if delay > 0:\n"
        "        time.sleep(delay)\n"
    )
    r = subprocess.run(
        [
            "ssh",
            "-F",
            "/dev/null",
            "-o",
            "BatchMode=yes",
            SSH_TARGET,
            "python3",
            "-",
            args.prefix,
            str(args.count),
            str(args.pad),
            str(args.interval),
        ],
        input=script,
        capture_output=True,
        text=True,
        timeout=max(30, int(args.count * args.interval) + 30),
        check=False,
    )
    if r.returncode != 0:
        die(f"cua_agent pbcopy-batch failed rc={r.returncode}: {r.stderr.strip()}")


def cmd_alive(args, _base_url, _token):
    r = ssh_agent(f"kill -0 {int(args.pid)} 2>/dev/null")
    sys.exit(0 if r.returncode == 0 else 1)


def cmd_kill_hard(args, _base_url, _token):
    r = ssh_agent(f"kill -KILL {int(args.pid)} 2>/dev/null || true")
    if r.returncode != 0:
        die(f"kill-hard failed rc={r.returncode}")


def cmd_proc_stats(args, _base_url, _token):
    pid = int(args.pid)
    cmd = (
        f"printf 'threads=%s\\n' \"$(ps -o thcount= -p {pid} 2>/dev/null | tr -d ' ')\";"
        f"printf 'fds=%s\\n' \"$(lsof -p {pid} 2>/dev/null | wc -l | tr -d ' ')\";"
        f"printf 'rss=%s\\n' \"$(ps -o rss= -p {pid} 2>/dev/null | tr -d ' ')\";"
        f"printf 'cpu=%s\\n' \"$(ps -o %cpu= -p {pid} 2>/dev/null | tr -d ' ')\""
    )
    r = ssh_agent(cmd)
    print(r.stdout.strip())


def build_parser():
    p = argparse.ArgumentParser(prog="npcua_driver.py")
    p.add_argument("--config", default=str(DEFAULT_CONFIG))
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("health")

    sp = sub.add_parser("ensure")
    sp.add_argument("--timeout", type=float, default=10.0)
    sp.add_argument("--session-up", action="store_true")

    sp = sub.add_parser("start-pip")
    sp.add_argument("--run-dir", required=True)
    sp.add_argument("--parent-pid", type=int, default=0)

    sp = sub.add_parser("launch")
    sp.add_argument("--app", required=True)
    sp.add_argument("--data-dir", required=True)
    sp.add_argument("--perf", action="store_true")
    sp.add_argument("--debug-log", action="store_true")
    sp.add_argument("--preserve-perms", action="store_true")
    sp.add_argument("--timeout", type=float, default=20.0)

    sp = sub.add_parser("quit")
    sp.add_argument("--timeout", type=float, default=8.0)

    sp = sub.add_parser("windows")
    sp.add_argument("--owner", default="")

    sub.add_parser("popup-id")
    sub.add_parser("preview-id")

    sp = sub.add_parser("open-popup")
    sp.add_argument("--app", required=True)
    sp.add_argument("--timeout", type=float, default=6.0)

    sp = sub.add_parser("close-popup")
    sp.add_argument("--timeout", type=float, default=6.0)

    sp = sub.add_parser("ax")
    sp.add_argument("--pid", type=int, required=True)
    sp.add_argument("--max-elements", type=int, default=60)

    sp = sub.add_parser("key")
    sp.add_argument("key")
    sp.add_argument("--modifiers", default="")

    sp = sub.add_parser("hotkey")
    sp.add_argument("keys")

    sp = sub.add_parser("type")
    sp.add_argument("text")
    sp.add_argument("--clear", action="store_true")
    sp.add_argument("--enter", action="store_true")

    sp = sub.add_parser("click-ref")
    sp.add_argument("--pid", type=int, required=True)
    sp.add_argument("--match", required=True)
    sp.add_argument("--role", default="")
    sp.add_argument("--max-elements", type=int, default=60)
    sp.add_argument("--timeout", type=float, default=0.0)

    sp = sub.add_parser("screenshot")
    sp.add_argument("--out", required=True)
    sp.add_argument("--format", default="png", choices=["png", "jpeg"])
    sp.add_argument("--max-width", type=int, default=1600)

    sp = sub.add_parser("vmmap")
    sp.add_argument("--pid", type=int, required=True)

    sp = sub.add_parser("toggle-popup")
    sp.add_argument("--app", required=True)

    sp = sub.add_parser("pbcopy")
    sp.add_argument("text", nargs="?", default=None)

    sp = sub.add_parser("pbcopy-batch")
    sp.add_argument("--prefix", required=True)
    sp.add_argument("--count", type=int, required=True)
    sp.add_argument("--pad", type=int, default=5)
    sp.add_argument("--interval", type=float, default=0.05)

    sp = sub.add_parser("alive")
    sp.add_argument("--pid", type=int, required=True)

    sp = sub.add_parser("kill-hard")
    sp.add_argument("--pid", type=int, required=True)

    sp = sub.add_parser("proc-stats")
    sp.add_argument("--pid", type=int, required=True)

    return p


DISPATCH = {
    "health": cmd_health,
    "ensure": cmd_ensure,
    "start-pip": cmd_start_pip,
    "launch": cmd_launch,
    "quit": cmd_quit,
    "windows": cmd_windows,
    "popup-id": cmd_popup_id,
    "preview-id": cmd_preview_id,
    "open-popup": cmd_open_popup,
    "close-popup": cmd_close_popup,
    "ax": cmd_ax,
    "key": cmd_key,
    "hotkey": cmd_hotkey,
    "type": cmd_type,
    "click-ref": cmd_click_ref,
    "screenshot": cmd_screenshot,
    "vmmap": cmd_vmmap,
    "toggle-popup": cmd_toggle_popup,
    "pbcopy": cmd_pbcopy,
    "pbcopy-batch": cmd_pbcopy_batch,
    "alive": cmd_alive,
    "kill-hard": cmd_kill_hard,
    "proc-stats": cmd_proc_stats,
}


def main(argv=None):
    args = build_parser().parse_args(argv)
    if args.cmd in ("quit", "vmmap", "pbcopy", "pbcopy-batch", "alive", "kill-hard", "proc-stats"):
        base_url, token = "", ""
    else:
        base_url, token = load_config(args.config)
    DISPATCH[args.cmd](args, base_url, token)


if __name__ == "__main__":
    main()
