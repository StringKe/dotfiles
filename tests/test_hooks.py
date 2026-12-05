#!/usr/bin/env python3
"""Claude hooks 回归测试 + 确定性种子 Fuzz 测试套件（0 网络、独立隔离、毫秒~秒级）。"""

from __future__ import annotations

import json
import os
import pathlib
import random
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
HOOKS = ROOT / "ai/claude/hooks"


def run_hook(name: str, payload: dict, env_extra: dict | None = None) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [str(HOOKS / name)],
        input=json.dumps(payload, ensure_ascii=False),
        text=True,
        capture_output=True,
        env=env,
    )


class TestGuardRm(unittest.TestCase):
    def test_allow_and_block_regressions(self):
        cases = [
            ("git rm", "git rm foo.txt", 0),
            ("magpie plugin rm + tmp", "magpie library plugin rm p && rm -rf /tmp/p 2>/dev/null", 0),
            ("tmp with space", "rm -rf '/tmp/my dir'", 0),
            ("heredoc", "cat <<'EOF'\nrm -rf /etc\nEOF", 0),
            ("multiline commit", "git commit -m 'fix:\nrm old\ndone'", 0),
            ("comment", "# rm -rf foo\necho ok", 0),
            ("bare rm", "rm -rf ./foo", 2),
            ("bin rm", "/bin/rm -f a.txt", 2),
            ("sudo rm", "sudo -u root rm -rf /var/log/x", 2),
            ("tmp traversal", "rm -rf /tmp/../etc/passwd", 2),
            ("tmp root", "rm -rf /tmp", 2),
            ("mixed tmp", "rm -rf /tmp/ok ./bad", 2),
            ("bash -c", "bash -c 'echo ok && rm -rf ./x'", 2),
            ("subst", "echo $(rm -f ./secret)", 2),
            ("find delete", "find . -name '*.tmp' -delete", 2),
            ("find exec rm", "find . -name '*.tmp' -exec rm -f {} +", 2),
            ("ssh rm", "ssh prod-box 'rm -rf /srv/app'", 2),
            ("unlink", "unlink ./file", 2),
        ]
        for label, cmd, exp in cases:
            with self.subTest(label=label):
                p = run_hook("guard-rm.sh", {"tool_input": {"command": cmd}})
                self.assertEqual(p.returncode, exp, msg=p.stderr)

    def test_dual_escape_and_audit_log_0600(self):
        with tempfile.TemporaryDirectory() as td:
            env = {"XDG_STATE_HOME": td}
            # 双逃生口任意顺序共存
            for cmd in (
                "SHELL_OK=1 RM_OK=1 /bin/rm -rf ./dist sk-secret1234567890",
                "RM_OK=1 SHELL_OK=1 /bin/rm -rf ./dist",
            ):
                p1 = run_hook("guard-rm.sh", {"tool_input": {"command": cmd}}, env)
                p2 = run_hook("guard-shell-habits.sh", {"tool_input": {"command": cmd}}, env)
                self.assertEqual(p1.returncode, 0, msg=p1.stderr)
                self.assertEqual(p2.returncode, 0, msg=p2.stderr)
            audit = pathlib.Path(td) / "ai-hooks/escape-audit.jsonl"
            self.assertTrue(audit.is_file())
            mode = stat.S_IMODE(audit.stat().st_mode)
            self.assertEqual(mode, 0o600)
            content = audit.read_text(encoding="utf-8")
            self.assertNotIn("sk-secret1234567890", content)
            self.assertIn("[REDACTED]", content)

    def test_deterministic_fuzz_invariants(self):
        rng = random.Random(42)
        wrappers = ["", "sudo ", "env FOO=1 ", "command ", "nohup "]
        redirs = ["", " 2>/dev/null", " >/dev/null 2>&1"]
        for i in range(20):
            w = rng.choice(wrappers)
            r = rng.choice(redirs)
            # 非 /tmp 真删必拦
            bad_cmd = f"{w}rm -rf ./target_{i}{r}"
            self.assertEqual(
                run_hook("guard-rm.sh", {"tool_input": {"command": bad_cmd}}).returncode,
                2,
                msg=f"missed: {bad_cmd}",
            )
            # 纯 /tmp 必放行
            ok_cmd = f"{w}rm -rf /tmp/fuzz_{i}{r}"
            self.assertEqual(
                run_hook("guard-rm.sh", {"tool_input": {"command": ok_cmd}}).returncode,
                0,
                msg=f"false positive: {ok_cmd}",
            )


class TestGuardShellHabits(unittest.TestCase):
    def test_lexical_rules_and_false_positive_guards(self):
        cases = [
            # git -C 漏拦修复
            ("git -C add -A", "git -C /repo add -A", 2),
            ("git -C add dot", "git -C /repo add .", 2),
            ("git -C commit -am", "git -C /repo commit -am 'msg'", 2),
            ("git add single path", "git -C /repo add src/app.py", 0),
            # gh api -f/-F 默认 POST 修复
            ("gh api -f", "gh api repos/o/r/issues -f title=hi", 2),
            ("gh api --input", "gh api repos/o/r/issues --input body.json", 2),
            ("gh api GET", "gh api repos/o/r/issues", 0),
            # brew bundle cleanup 绝对硬禁
            ("brew bundle cleanup", "HOMEBREW_NO_AUTO_UPDATE=1 brew bundle cleanup --force", 2),
            ("brew autoremove", "brew autoremove", 0),
            # tailscale funnel（放行 reset 与 status）
            ("tailscale funnel expose", "tailscale funnel 3000", 2),
            ("tailscale funnel reset", "tailscale funnel reset", 0),
            ("tailscale funnel status", "tailscale funnel status", 0),
            ("tailscale serve", "tailscale serve 3000", 0),
            # Rex window/block 命名反例（零误杀）
            ("rex allow go-redis", "rex window rename 'go-redis-排查'", 0),
            ("rex allow rust-analyzer", "rex window rename 'rust-analyzer-配置'", 0),
            ("rex allow M4", "rex block rename 'M4-编译优化'", 0),
            ("rex block Batch1", "rex window rename 'rust-M0-Batch1对齐'", 2),
            ("rex block Step2", "rex block rename 'app-Step2修复'", 2),
        ]
        for label, cmd, exp in cases:
            with self.subTest(label=label):
                p = run_hook("guard-shell-habits.sh", {"tool_input": {"command": cmd}})
                self.assertEqual(p.returncode, exp, msg=f"{label}: {p.stderr}")


class TestOtherHooks(unittest.TestCase):
    def test_guard_file_writes_relative_and_absolute(self):
        for fp in (".github/workflows/ci.yml", "/repo/.github/workflows/release.yaml"):
            p = run_hook("guard-file-writes.sh", {"tool_input": {"file_path": fp}})
            self.assertEqual(p.returncode, 2, msg=fp)
        p_ok = run_hook("guard-file-writes.sh", {"tool_input": {"file_path": "src/main.py"}})
        self.assertEqual(p_ok.returncode, 0)

    def test_guard_reply_period_fix_and_short_allow(self):
        with tempfile.TemporaryDirectory() as td:
            tr = pathlib.Path(td) / "t.jsonl"
            # 1. 长纯英文带句点必须拦截（修复前 `.` 误删会漏拦）
            eng = " ".join(["All tasks are completed and verified done."] * 8)
            tr.write_text(json.dumps({"type": "assistant", "message": {"content": eng}}) + "\n", encoding="utf-8")
            p = run_hook("guard-reply.sh", {"transcript_path": str(tr), "stop_hook_active": False})
            self.assertEqual(p.returncode, 2, msg="长英文回复应被拦截")

            # 2. 短英文确认（<150 字符）必须放行，防死循环
            tr.write_text(json.dumps({"type": "assistant", "message": {"content": "Done. Fixed."}}) + "\n", encoding="utf-8")
            p2 = run_hook("guard-reply.sh", {"transcript_path": str(tr), "stop_hook_active": False})
            self.assertEqual(p2.returncode, 0)

            # 3. 正常中文夹杂代码/路径必须放行
            zh = "已完成全部检查并修复了 `guard-reply.sh` 的句点匹配问题，详见 `/srv/repo/tests/test_hooks.py`。"
            tr.write_text(json.dumps({"type": "assistant", "message": {"content": zh}}) + "\n", encoding="utf-8")
            p3 = run_hook("guard-reply.sh", {"transcript_path": str(tr), "stop_hook_active": False})
            self.assertEqual(p3.returncode, 0)


if __name__ == "__main__":
    unittest.main()
