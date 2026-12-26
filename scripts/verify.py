import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple


class Scope(NamedTuple):
    level: str
    suites: tuple = ()
    evidence: tuple = ()
    build: bool = False


SCOPES = {
    "docs": Scope("E0"),
    "tools": Scope("E1"),
    "rust": Scope("E1"),
    "db": Scope("E2", ("rust_suite", "data_suite")),
    "capture": Scope("E2", ("data_suite",), ("log",)),
    "ffi": Scope("E2", (), ("log",), True),
    "preview": Scope("E3", ("ui_suite",), ("screenshot", "perf", "vmmap"), True),
    "ui": Scope("E3", ("ui_suite",), ("screenshot", "log", "perf"), True),
    "update": Scope("E3", (), ("screenshot", "install-log"), True),
}


def features():
    rows = {}
    for number, line in enumerate(Path("docs/feature-map.md").read_text().splitlines(), 1):
        if not line.startswith("|"):
            continue
        cells = [s.strip() for s in line.strip().strip("|").split("|")]
        if cells[0] == "功能" or set(cells[0]) <= set("-: "):
            continue
        if len(cells) != 6 or not all(cells) or cells[0] in rows:
            raise ValueError(f"feature-map 第 {number} 行需要六个非空字段和唯一功能名")
        name, scope, *details = cells
        if scope not in {f"`{key}`" for key in SCOPES}:
            raise ValueError(f"feature-map 第 {number} 行 scope 无效：{scope}")
        rows[name] = (scope[1:-1], *details)
    missing = SCOPES.keys() - {r[0] for r in rows.values()}
    if missing:
        raise ValueError(f"feature-map 缺少范围：{sorted(missing)}")
    return rows


def profiles():
    source = json.loads(Path("docs/verification-profiles.json").read_text())
    if source.get("schema") != 1 or not isinstance(source.get("features"), dict):
        raise ValueError("verification-profiles.json schema 无效")
    rows = source["features"]
    feature_names = set(features())
    if set(rows) != feature_names:
        missing = sorted(feature_names - set(rows))
        extra = sorted(set(rows) - feature_names)
        raise ValueError(f"验证配置与 feature-map 不一致：缺少={missing} 多余={extra}")
    allowed_suites = {"data_suite", "rust_suite", "ui_suite"}
    allowed_evidence = {"screenshot", "log", "perf", "vmmap", "install-log"}
    allowed_scenarios = {"scope", "all", "search", "favorite", "preview", "queue", "popup", "manual"}
    for name, profile in rows.items():
        if not isinstance(profile, dict):
            raise ValueError(f"功能验证配置必须是对象：{name}")
        suites = profile.get("suites", [])
        evidence = profile.get("evidence", [])
        rounds = profile.get("rounds")
        if any(s not in allowed_suites for s in suites):
            raise ValueError(f"功能验证配置含未知套件：{name}")
        if any(e not in allowed_evidence for e in evidence):
            raise ValueError(f"功能验证配置含未知证据：{name}")
        if not isinstance(rounds, int) or rounds < 1:
            raise ValueError(f"功能验证配置的 rounds 必须是正整数：{name}")
        if profile.get("scenario") not in allowed_scenarios:
            raise ValueError(f"功能验证配置含未知自动化场景：{name}")
        if not isinstance(profile.get("acceptance"), str) or not profile["acceptance"].strip():
            raise ValueError(f"功能验证配置缺少验收描述：{name}")
    return rows


def resolve(query, parser):
    if query in SCOPES:
        return query, "", ()
    rows = features()
    if query in rows:
        return rows[query][0], query, rows[query][1:]
    key = query.casefold()
    matches = [n for n in rows if key in n.casefold()]
    if not matches:
        matches = [n for n, row in rows.items() if key in " ".join(row[1:3]).casefold()]
    if len(matches) != 1:
        parser.error("请指定唯一功能：" + ("、".join(matches) or "未找到，请用 plan 查看列表"))
    name = matches[0]
    return rows[name][0], name, rows[name][1:]


def profile_for(scope, feature):
    if feature:
        configured = profiles()[feature]
        return Scope(SCOPES[scope].level, tuple(configured["suites"]), tuple(configured["evidence"]), scope in {"ffi", "preview", "ui", "update"})
    return SCOPES[scope]


def steps(scope, suites, feature=""):
    spec = profile_for(scope, feature)
    yield "e0-guardrails", ["bash", "scripts/guardrails.sh"]
    if scope == "tools":
        yield "e1-guardrails-test", ["bash", "scripts/guardrails.sh", "--selftest"]
        yield "e1-state-model", ["python3", "scripts/models/paste_queue_model.py"]
        yield "e1-statechart", ["bash", "scripts/check_statechart.sh"]
        yield "e1-verify-test", ["python3", "scripts/test_verify.py"]
    elif scope != "docs":
        yield "e0-clippy", ["cargo", "clippy", "--all-targets", "--", "-D", "warnings"]
        yield "e1-cargo-test", ["cargo", "test"]
    if spec.build or (suites and spec.suites):
        yield "e0-build", ["bash", "build.sh"]
    if scope == "preview":
        yield "e1-preview-session", ["bash", "scripts/check_preview_session.sh"]
    if scope == "update":
        yield "e1-update-notes", ["bash", "scripts/check_update_notes.sh"]
    if suites:
        for suite in spec.suites:
            yield "e2-" + suite.replace("_", "-"), ["bash", f"scripts/stress/{suite}.sh"]


def plan(scope, name, details):
    spec = profile_for(scope, name)
    print(f"{name or scope} · {scope} · {spec.level}")
    for label, value in zip(("用户路径", "入口", "已有覆盖", "按主张选取验收项"), details):
        print(f"{label}：{value}")
    print("最低重复轮数：" + str(profiles()[name]["rounds"] if name else 1))
    print("验收目标：" + (profiles()[name]["acceptance"] if name else "按范围主张核对用户结果"))
    print("自动化场景：" + (profiles()[name].get("scenario", "scope") if name else "scope"))
    print("自动检查：" + " → ".join(shlex.join(cmd) for _, cmd in steps(scope, True, name)))
    flags = ""
    if spec.suites:
        print("套件会切换运行实例、操作剪贴板，先保护现场。去掉 --with-suites 可分步执行。")
        flags += " --with-suites"
    for label in spec.evidence:
        flags += f" --record {label}=<文件>"
    print(f'命令：bash scripts/verify.sh {shlex.quote(name or scope)} --claim "动作与预期结果"{flags}')
    print("停止条件：检查通过并核对本次用户路径。无对应实测时只报告已覆盖范围和缺口。")


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def git(*args):
    return subprocess.check_output(["git", *args])


def snapshot():
    head = git("rev-parse", "HEAD").decode().strip()
    diff = git("diff", "--binary", "--no-ext-diff", "--no-textconv", "HEAD", "--")
    h = hashlib.sha256(diff)
    for raw in git("ls-files", "--others", "--exclude-standard", "-z").split(b"\0"):
        if raw:
            path = Path(os.fsdecode(raw))
            content = os.readlink(path) if path.is_symlink() else digest(path)
            h.update(b"\0" + raw + b"\0" + str(path.lstat().st_mode).encode() + b"\0" + os.fsencode(content))
    return {"commit": head, "worktree": h.hexdigest()}


def validate(label, path, state):
    if not path.is_file() or not path.stat().st_size:
        raise ValueError(f"{label} 需要普通非空文件：{path}")
    if label == "screenshot":
        mime = subprocess.check_output(["file", "-b", "--mime-type", "--", str(path)], text=True)
        if not mime.startswith(("image/", "video/")):
            raise ValueError("screenshot 需要真实图片或视频")
    elif label in ("log", "install-log", "perf", "vmmap"):
        text = path.read_text(errors="replace")
        if not text.strip() or "\0" in text:
            raise ValueError(f"{label} 需要非空文本")
        if state and f"Verification nonce: {state['nonce']}" not in text:
            raise ValueError(f"{label} 缺少本次运行的 Verification nonce")
        if state and not re.search(r"Verification source-sha256: [0-9a-f]{64}", text):
            raise ValueError(f"{label} 缺少 proof_text.sh 生成的源文件 SHA-256")
        if label == "perf":
            if (re.findall(r"^Verdict: .+$", text, re.M) != ["Verdict: **VALID**"]
                    or "## Instrument validation" not in text or "## Latency budgets" not in text
                    or "| FAIL |" in text or "| PASS |" not in text):
                raise ValueError("perf 需要 perf/analyze.py 完整输出，且仪表 VALID")
        if label == "vmmap" and not re.search(r"Writable regions:.*written=\S+.*resident=\S+", text):
            raise ValueError("vmmap 需要 Writable regions 的 written / resident")


def add_records(folder, state, items):
    new = {}
    for item in items:
        label, _, source = item.partition("=")
        if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", label) or not source or not source.isprintable():
            raise ValueError(f"证据应为 label=文件路径：{item!r}")
        if label in new or label in state["records"]:
            raise ValueError(f"证据名重复：{label}，用不同名称保留不同样本")
        path = Path(source)
        if not path.is_file():
            raise ValueError(f"证据文件不存在：{path}")
        ext = path.suffix if re.fullmatch(r"\.[a-zA-Z0-9]{1,9}", path.suffix) else ""
        dest = folder / "evidence" / label / ("sample" + ext)
        dest.parent.mkdir(parents=True, exist_ok=True)
        sha = digest(path)
        shutil.copyfile(path, dest)
        validate(label, dest, state)
        if sha != digest(dest):
            raise ValueError(f"证据复制时内容变化：{label}")
        if label == "screenshot":
            sidecar = Path(source).with_suffix(".json")
            if not sidecar.is_file():
                raise ValueError(f"screenshot 缺少 proof_capture.sh 生成的同名 JSON sidecar：{sidecar}")
            metadata = json.loads(sidecar.read_text())
            if metadata.get("nonce") != state["nonce"]:
                raise ValueError("screenshot sidecar 不属于本次验证运行")
            if metadata.get("sha256") != sha:
                raise ValueError("screenshot sidecar 的 SHA-256 与截图不一致")
            sidecar_dest = folder / "evidence" / label / "metadata.json"
            shutil.copyfile(sidecar, sidecar_dest)
            state.setdefault("sidecars", {})[label] = {
                "file": str(sidecar_dest.relative_to(folder)),
                "sha": digest(sidecar_dest),
            }
        new[label] = {"file": str(dest.relative_to(folder)), "sha": sha, "source": source}
    state["records"].update(new)


def run_steps(folder, state, suites):
    for key, cmd in steps(state["scope"], suites, state.get("feature", "")):
        if key in state["steps"]:
            continue
        log = folder / (key + ".log")
        print("==> " + shlex.join(cmd), flush=True)
        start = time.monotonic()
        env = os.environ.copy()
        env["COPYATTACH_VERIFY_NONCE"] = state["nonce"]
        env["COPYATTACH_VERIFY_FEATURE"] = state.get("feature", "")
        env["COPYATTACH_VERIFY_ROUNDS"] = str(state.get("rounds", 1))
        env["COPYATTACH_VERIFY_SCENARIO"] = state.get("scenario", "all")
        if key.startswith("e2-"):
            env["APP"] = str(Path("CopyAttach.app").resolve())
            env["RUN_ID"] = folder.name + "-" + key
            env.pop("RUN_DIR", None)
        with log.open("wb") as stream:
            result = subprocess.run(cmd, env=env, stdout=stream, stderr=subprocess.STDOUT)
        elapsed = round(time.monotonic() - start, 2)
        state["steps"][key] = {"cmd": shlex.join(cmd), "file": log.name, "sha": digest(log),
                               "seconds": elapsed, "exit": result.returncode}
        if result.returncode:
            print(f"FAIL · {log}", flush=True)
            lines = log.read_text(errors="replace").splitlines()
            panic = next((i for i, line in enumerate(lines) if "panicked at" in line), None)
            if panic is not None:
                for line in lines[max(0, panic - 12):panic + 3]:
                    print(line)
                print("...")
            subprocess.run(["tail", "-n", "15", str(log)])
            raise ValueError(f"{key} 失败，后续步骤未运行")
        if key == "e0-build":
            state["app"] = app_hashes()
        print(f"PASS · {elapsed}s")


def app_hashes():
    root = Path("CopyAttach.app/Contents")
    return {p: digest(root / p) for p in ("MacOS/CopyAttach", "Frameworks/libcopy_attach.dylib")}


def missing(state):
    spec = profile_for(state["scope"], state.get("feature", ""))
    ids = [key for key, _ in steps(state["scope"], True, state.get("feature", ""))]
    pending = [k for k in ids if k not in state["steps"]]
    records = [label for label in spec.evidence if label not in state["records"]]
    return pending, records


def recheck(folder, state):
    if state.get("error"):
        raise ValueError("失败的收据不可复用，修正后重新执行")
    if snapshot() != state["snapshot"]:
        raise ValueError("提交或工作区已变化，请对当前版本重新验证")
    if "e0-build" in state["steps"] and app_hashes() != state["app"]:
        raise ValueError("App 构建产物已变化，不能复用收据")
    available = dict(steps(state["scope"], False, state.get("feature", "")))
    available.update(dict(steps(state["scope"], True, state.get("feature", ""))))
    for key, step in state["steps"].items():
        if key not in available or step["cmd"] != shlex.join(available[key]):
            raise ValueError(f"检查命令已变化：{key}")
    for item in state["steps"].values():
        if item["exit"]:
            raise ValueError("已有失败步骤，不能复用")
    for item in [*state["steps"].values(), *state["records"].values(), *state.get("sidecars", {}).values()]:
        path = folder / item["file"]
        if not path.is_file() or digest(path) != item["sha"]:
            raise ValueError(f"日志或证据丢失或被修改：{path}")


def report(folder, state, save=True):
    scope = state["scope"]
    configured = profile_for(scope, state.get("feature", ""))
    level = configured.level
    pending, labels = missing(state)
    error = state.get("error")
    status = "FAILED" if error else "INCOMPLETE" if pending or labels else "COMPLETE"
    review = state.get("review")
    verdict = "已验收" if review else "未验收"
    summary = f"{status}（{level}） · {verdict}"
    snap = state["snapshot"]
    lines = ["# 验证收据", "", f"- 状态：**{summary}**", f"- 时间：{state['time']}",
             f"- 功能：{state['feature'] or scope} · `{scope}`", f"- 主张：{state['claim']}",
             f"- 提交：`{snap['commit']}` · 版本 `{state['version']}`",
             f"- 工作区指纹：`{snap['worktree']}`",
             f"- Verification nonce：`{state['nonce']}`", "", "## 验收目标", "",
             f"- 最低重复轮数：{state.get('rounds', 1)}",
             f"- 目标：{state.get('acceptance', '按主张核对用户结果')}", "", "## 已执行", ""]
    for step in state["steps"].values():
        result = "FAIL" if step["exit"] else "PASS"
        lines.append(f"- {result} · {step['seconds']}s · `{step['cmd']}` · [{step['file']}]({step['file']}) · `{step['sha']}`")
    for name, item in state["records"].items():
        lines.append(f"- [{name}]({item['file']}) · `{item['sha']}` · 来源 `{item['source']}`")
    for name, item in state.get("sidecars", {}).items():
        lines.append(f"- {name} sidecar：[{item['file']}]({item['file']}) · `{item['sha']}`")
    if review:
        lines.extend(["", "## 验收对照", "",
                      f"- 重复轮数：{review['rounds']}",
                      f"- 改动前命令：`{review['before_command']}`",
                      f"- 改动前观察：{review['before_observation']}",
                      f"- 改动后命令：`{review['after_command']}`",
                      f"- 改动后观察：{review['after_observation']}"])
    print(f"状态：{summary}")
    if error:
        note = error
    elif pending or labels:
        args = (["--with-suites"] if pending else []) + [f"{label}=<文件>" for label in labels]
        note = f"待补：bash scripts/verify.sh append {folder} " + " ".join(args)
    elif not review:
        note = "检查通过。声明修复前需用 accept 记录可复查的前后命令、观察和轮数。"
    else:
        note = "对照由执行者核对。此结论只覆盖所述路径。"
    print(note)
    if save:
        lines.extend(["", note, ""])
        (folder / "manifest.md").write_text("\n".join(lines))
        temp = folder / ".state.tmp"
        temp.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n")
        temp.replace(folder / ".state.json")
    print(f"收据：{folder}/manifest.md")
    return {"FAILED": 1, "COMPLETE": 0, "INCOMPLETE": 3}[status]


def main():
    parser = argparse.ArgumentParser(prog="bash scripts/verify.sh", allow_abbrev=False,
                                     description="plan [功能] | 功能或范围 --claim 主张 | check / append / accept 收据目录")
    parser.add_argument("action", help="功能名、" + "、".join(SCOPES) + " 或 plan / check / append / accept")
    parser.add_argument("args", nargs="*")
    parser.add_argument("--claim")
    parser.add_argument("--record", action="append", default=[], metavar="label=path")
    parser.add_argument("--with-suites", action="store_true")
    parser.add_argument("--before-command")
    parser.add_argument("--after-command")
    parser.add_argument("--before-observation")
    parser.add_argument("--after-observation")
    parser.add_argument("--rounds", type=int)
    args = parser.parse_intermixed_args()
    action = args.action
    review = (args.before_command, args.after_command, args.before_observation, args.after_observation, args.rounds)
    if action != "accept" and any(x is not None for x in review):
        parser.error("前后对照仅用于 accept")
    if action in ("check", "plan", "accept") and (args.with_suites or args.record):
        parser.error("补充证据或套件请用 append")
    if action in ("check", "plan", "accept", "append") and args.claim is not None:
        parser.error("主张只在首次验证时填写")
    if action == "plan":
        if not args.args:
            for name, (scope, *_) in features().items():
                print(f"{SCOPES[scope].level} · {scope:8} {name}")
        elif len(args.args) == 1:
            plan(*resolve(args.args[0], parser))
        else:
            parser.error("plan 接受一个功能名、路径关键词或范围")
        return 0

    if action in ("append", "check", "accept"):
        if not args.args or (action != "append" and len(args.args) != 1):
            parser.error(f"{action} 需要一个收据目录")
        folder = Path(args.args[0]).resolve()
        if folder.parent != Path("proof").resolve() or not (folder / ".state.json").is_file():
            parser.error("需要本仓库 proof 下的新收据目录，旧版收据仅供查阅")
        folder = Path("proof") / folder.name
        state = json.loads((folder / ".state.json").read_text())
        recheck(folder, state)
        if action == "check":
            return report(folder, state, save=False)
        if state.get("review"):
            raise ValueError("已有验收对照，不能改写")
        if action == "accept":
            if not all(isinstance(v, str) and v.strip() and v.isprintable() for v in review[:4]):
                parser.error("需提供 --before-command、--after-command、--before-observation、--after-observation")
            if not isinstance(review[4], int) or review[4] < state.get("rounds", 1):
                parser.error(f"--rounds 至少为 {state.get('rounds', 1)}")
            if review[2].strip() == review[3].strip():
                parser.error("改动前后观察不能相同")
            if any(missing(state)):
                return report(folder, state, save=False)
            state["review"] = {
                "before_command": args.before_command.strip(),
                "after_command": args.after_command.strip(),
                "before_observation": args.before_observation.strip(),
                "after_observation": args.after_observation.strip(),
                "rounds": review[4],
            }
            return report(folder, state)
        args.record.extend(args.args[1:])
        if not args.record and not args.with_suites:
            parser.error("append 需要 label=文件 或 --with-suites")
        if args.with_suites and not missing(state)[0]:
            parser.error("无待补套件，请用 check 查看收据")
        add_records(folder, state, args.record)
    else:
        if args.args or not args.claim or not args.claim.strip() or not args.claim.isprintable():
            parser.error('需要 --claim "用户动作与预期结果"')
        scope, feature, _ = resolve(action, parser)
        if args.with_suites and not SCOPES[scope].suites:
            parser.error(f"{scope} 没有套件")
        now = datetime.datetime.now().astimezone()
        configured = profile_for(scope, feature)
        configured_data = profiles().get(feature, {}) if feature else {}
        state = {"scope": scope, "feature": feature, "claim": args.claim.strip(),
                 "time": now.isoformat(timespec="seconds"), "snapshot": snapshot(),
                 "version": re.search(r'^version = "([^"]+)"', Path("Cargo.toml").read_text(), re.M)[1],
                 "nonce": secrets.token_urlsafe(18),
                 "rounds": configured_data.get("rounds", 1),
                 "acceptance": configured_data.get("acceptance", "按主张核对用户结果"),
                 "scenario": configured_data.get("scenario", "all"),
                 "steps": {}, "records": {}, "sidecars": {}}
        Path("proof").mkdir(exist_ok=True)
        prefix = now.strftime("%Y%m%d-%H%M%S-") + scope + "-"
        folder = Path("proof") / Path(tempfile.mkdtemp(prefix=prefix, dir="proof")).name

    try:
        if action != "append":
            add_records(folder, state, args.record)
        run_steps(folder, state, args.with_suites)
        recheck(folder, state)
    except (ValueError, OSError, subprocess.CalledProcessError) as e:
        state["error"] = str(e)
    return report(folder, state)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        sys.exit(f"FAILED：{exc}")
