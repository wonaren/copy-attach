import os
import base64
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class Verification(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        (self.root / "scripts/stress").mkdir(parents=True)
        (self.root / "scripts/models").mkdir(parents=True)
        (self.root / "docs").mkdir()
        for path in ("scripts/verify.sh", "scripts/verify.py", "scripts/models/paste_queue_model.py", "docs/feature-map.md", "docs/verification-profiles.json", "Cargo.toml"):
            shutil.copyfile(ROOT / path, self.root / path)
        (self.root / ".gitignore").write_text("proof/\nCopyAttach.app/\n")
        self.trace = self.root / "proof/trace"
        self.script("scripts/guardrails.sh", "echo guards >> proof/trace")
        self.script("cargo", 'echo "$1" >> proof/trace')
        self.script("build.sh", """echo build >> proof/trace
mkdir -p CopyAttach.app/Contents/{MacOS,Frameworks}
echo swift > CopyAttach.app/Contents/MacOS/CopyAttach
echo rust > CopyAttach.app/Contents/Frameworks/libcopy_attach.dylib""")
        for name in ("data_suite", "ui_suite", "rust_suite"):
            self.script(f"scripts/stress/{name}.sh", f"echo {name} >> proof/trace")
        self.script("scripts/check_update_notes.sh", "echo update >> proof/trace")
        self.script("scripts/check_preview_session.sh", "echo preview >> proof/trace")
        for cmd in (["init", "-q"], ["add", "."], ["-c", "user.name=test", "-c", "user.email=t@example.invalid",
                                             "-c", "commit.gpgsign=false", "commit", "-qm", "fixture"]):
            subprocess.run(["git", *cmd], cwd=self.root, check=True)
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}")

    def script(self, path, body):
        file = self.root / path
        file.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
        file.chmod(0o755)

    def cli(self, *args, code=0):
        result = subprocess.run(["/bin/bash", "scripts/verify.sh", *args], cwd=self.root, env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode, code, result.stdout)
        return result.stdout

    def start(self, scope, *args, code=0):
        out = self.cli(scope, "--claim", "执行用户动作得到预期结果", *args, code=code)
        return (self.root / out.split("收据：")[-1].strip()).parent

    def nonce_text(self, folder, name="evidence.log"):
        nonce = __import__("json").loads((folder / ".state.json").read_text())["nonce"]
        path = folder / name
        path.write_text(f"Verification nonce: {nonce}\nVerification source-sha256: {'0' * 64}\n真实路径观察\n")
        return path

    def test_plan_is_read_only_and_ambiguous_matches_stop(self):
        self.assertIn("ui · E3", self.cli("plan", "粘贴队列"))
        self.assertIn("粘贴队列", self.cli("plan", "PasteQueueManager.swift"))
        self.assertIn("粘贴队列", self.cli("plan", "粘贴", code=2))
        self.cli("docs", "--claim", "  ", code=2)
        self.assertFalse((self.root / "proof").exists())

    def test_resume_only_missing_steps_then_accept(self):
        folder = self.start("图片捕获与缩略图", code=3)
        args = ["accept", folder, "--before-command", "pbcopy sample", "--after-command", "pbcopy sample", "--before-observation", "复制后没有条目", "--after-observation", "复制后出现一条", "--rounds", "8"]
        self.cli(*args, code=3)
        self.cli("append", folder, "--with-suites", code=3)
        self.cli("append", folder, "--with-suites", code=2)
        self.cli("append", folder, "log=" + str(self.nonce_text(folder)))
        self.assertIn("未验收", self.cli("check", folder))
        self.cli("accept", folder, "--before-command", "same", "--after-command", "same", "--before-observation", "相同", "--after-observation", "相同", "--rounds", "8", code=2)
        self.cli(*args)
        self.assertIn("已验收", self.cli("check", folder))
        self.cli("append", folder, "extra=Cargo.toml", code=1)
        self.assertEqual(self.trace.read_text().split(), ["guards", "clippy", "test", "build", "data_suite"])

    def test_scope_matrix(self):
        self.start("db", "--with-suites")
        self.start("preview", "--with-suites", code=3)
        self.start("update", code=3)
        folder = self.start("ffi", code=3)
        self.cli("append", folder, "log=" + str(self.nonce_text(folder)))
        self.assertEqual(self.trace.read_text().split(),
                         "guards clippy test build rust_suite data_suite guards clippy test build preview ui_suite "
                         "guards clippy test build update guards clippy test build".split())

    def test_manual_feature_does_not_claim_adjacent_ui_suite(self):
        self.start("两阶段粘贴", code=3)
        self.assertNotIn("ui_suite", self.trace.read_text())

    def test_stale_source_and_untracked_file(self):
        folder = self.start("docs")
        manifest = folder / "manifest.md"
        original = manifest.read_bytes()
        cargo = self.root / "Cargo.toml"
        old = cargo.read_bytes()
        cargo.write_bytes(old + b"\n")
        self.cli("append", folder, "log=Cargo.toml", code=1)
        cargo.write_bytes(old)
        self.cli("check", folder)
        (self.root / "new file").write_text("new")
        self.cli("check", folder, code=1)
        self.assertEqual(manifest.read_bytes(), original)

    def test_lost_log_or_mutated_copy(self):
        folder = self.start("ffi", code=3)
        self.cli("append", folder, "log=" + str(self.nonce_text(folder)))
        (folder / "evidence/log/sample.log").write_text("changed")
        self.cli("check", folder, code=1)
        other = self.start("ffi", code=3)
        (other / "e0-guardrails.log").unlink()
        self.cli("append", other, "log=" + str(self.nonce_text(other)), code=1)

    def test_bad_evidence_does_not_replace_previous_receipt(self):
        folder = self.start("ui", code=3)
        for label in ("screenshot", "perf", "vmmap", "../outside"):
            self.cli("append", folder, label + "=Cargo.toml", code=1)
        self.cli("append", folder, "log=" + str(self.nonce_text(folder)), code=3)
        self.cli("append", folder, "log=" + str(self.nonce_text(folder, "second.log")), code=1)
        self.cli("check", folder, code=3)
        (self.root / "CopyAttach.app/Contents/MacOS/CopyAttach").write_text("other build")
        self.cli("append", folder, "--with-suites", code=1)
        self.assertNotIn("ui_suite", self.trace.read_text())

    def test_screenshot_requires_matching_nonce_and_hash_sidecar(self):
        folder = self.start("ui", code=3)
        image = folder / "shot.png"
        image.write_bytes(base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        nonce = json.loads((folder / ".state.json").read_text())["nonce"]
        sidecar = image.with_suffix(".json")
        sidecar.write_text(json.dumps({"nonce": nonce, "sha256": "0" * 64}))
        self.cli("append", folder, "screenshot=" + str(image), code=1)
        sidecar.write_text(json.dumps({"nonce": nonce, "sha256": hashlib.sha256(image.read_bytes()).hexdigest()}))
        self.cli("append", folder, "screenshot=" + str(image), code=3)
        self.assertTrue((folder / "evidence/screenshot/metadata.json").is_file())

    def test_failed_prerequisite_blocks_build_and_suite(self):
        self.script("scripts/guardrails.sh", 'echo guards >> proof/trace; exit 1')
        folder = self.start("ui", "--with-suites", code=1)
        self.assertEqual(self.trace.read_text().split(), ["guards"])
        self.cli("append", folder, "--with-suites", code=1)
        self.assertIn("FAILED", (folder / "manifest.md").read_text())


class Backup(unittest.TestCase):
    def test_guarded_backup(self):
        with tempfile.TemporaryDirectory() as folder:
            def backup(body):
                return subprocess.run(["/bin/bash", "-c", """source scripts/stress/common.sh
REAL_DB="$RUN_DIR/source.db"
BACKUP_DIR="$RUN_DIR/backups"
""" + body], env=dict(os.environ, RUN_DIR=folder, RUN_ID="fixture"), cwd=ROOT,
                                      capture_output=True, text=True)
            db = Path(folder) / "source.db"
            db.write_text("not a database, invalid SQLite header")
            failed = backup('if backup_real_db; then exit 9; fi; test -z "$BACKUP_PATH"')
            self.assertEqual(failed.returncode, 0, failed)
            self.assertNotEqual(backup("backup_real_db\necho should-not-continue").returncode, 0)
            db.unlink()
            with sqlite3.connect(db) as con:
                con.execute("CREATE TABLE clipboard_history(id)")
                con.execute("INSERT INTO clipboard_history VALUES (1)")
            con.close()
            ok = backup('backup_real_db\ncopy_db_into_scratch "$BACKUP_PATH"')
            self.assertEqual(ok.returncode, 0, ok)
            self.assertEqual(ok.stdout.count("1 行"), 2)
            self.assertNotEqual(backup("backup_real_db").returncode, 0)
            self.assertNotEqual(backup('copy_db_into_scratch "$SCRATCH_DATA/history.db"').returncode, 0)
            self.assertTrue((Path(folder) / "data/history.db").is_file())


class NpcuaDriver(unittest.TestCase):
    def test_window_and_element_matching_and_fail_closed_config(self):
        sys.path.insert(0, str(ROOT / "scripts/stress"))
        import npcua_driver as drv
        self.assertTrue(drv.is_popup_window({"owner": "CopyAttach", "frame_logical": [485, 93, 500, 720]}))
        self.assertFalse(drv.is_popup_window({"owner": "CopyAttach", "frame_logical": [121, 93, 1228, 720]}))
        self.assertFalse(drv.is_popup_window({"owner": "Safari", "frame_logical": [0, 0, 500, 720]}))
        self.assertTrue(drv.is_preview_window({"owner": "CopyAttach", "frame_logical": [121, 93, 1228, 720]}))
        self.assertFalse(drv.is_preview_window({"owner": "CopyAttach", "frame_logical": [485, 93, 500, 720]}))
        elems = [
            {"id": "e1", "role": "AXTextField", "title": "", "label": "zzz"},
            {"id": "e2", "role": "AXButton", "title": "", "label": "备份并重建"},
        ]
        self.assertEqual(drv.match_element(elems, "备份并重建", role="AXButton")["id"], "e2")
        self.assertIsNone(drv.match_element(elems, "备份并重建", role="AXTextField"))
        with tempfile.TemporaryDirectory() as folder:
            missing = Path(folder) / "missing.json"
            with self.assertRaises(SystemExit) as ctx:
                drv.load_config(missing)
            self.assertEqual(ctx.exception.code, 1)
            empty = Path(folder) / "empty.json"
            empty.write_text(json.dumps({"daemon": {"base_url": "http://127.0.0.1:7843", "token": ""}}))
            with self.assertRaises(SystemExit) as ctx2:
                drv.load_config(empty)
            self.assertEqual(ctx2.exception.code, 1)
        parser = drv.build_parser()
        parsed_launch = parser.parse_args(["launch", "--app", "CopyAttach.app", "--data-dir", "/tmp/d", "--perf", "--debug-log", "--preserve-perms"])
        self.assertTrue(parsed_launch.perf and parsed_launch.debug_log and parsed_launch.preserve_perms)
        parsed_batch = parser.parse_args(["pbcopy-batch", "--prefix", "P-", "--count", "3", "--pad", "4", "--interval", "0.1"])
        self.assertEqual((parsed_batch.prefix, parsed_batch.count, parsed_batch.pad), ("P-", 3, 4))
        parsed_ensure = parser.parse_args(["ensure", "--session-up", "--timeout", "15"])
        self.assertTrue(parsed_ensure.session_up and parsed_ensure.timeout == 15.0)
        for required_cmd in ("health", "ensure", "start-pip", "launch", "quit", "toggle-popup", "pbcopy", "pbcopy-batch", "alive", "kill-hard", "proc-stats", "vmmap", "screenshot"):
            self.assertIn(required_cmd, drv.DISPATCH)


if __name__ == "__main__":
    unittest.main(verbosity=2)
