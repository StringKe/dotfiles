#!/usr/bin/env python3
"""静态仓库不变量测试（0 网络、0 守护进程、0 $HOME 副作用）。"""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


def strip_jsonc(text: str) -> str:
    """状态机移除 JSONC 注释，严格跳过字符串字面量（保护 https://）。"""
    out = []
    i = 0
    n = len(text)
    in_str = False
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            nl = text.find("\n", i)
            if nl == -1:
                break
            i = nl
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            end = text.find("*/", i + 2)
            if end == -1:
                break
            i = end + 2
            continue
        out.append(ch)
        i += 1
    # 去掉对象/数组尾部逗号
    return re.sub(r",(\s*[}\]])", r"\1", "".join(out))


class TestStaticInvariants(unittest.TestCase):
    def test_hooks_json_scripts_exist_and_executable(self):
        hooks_json = ROOT / "ai/claude/hooks/hooks.json"
        data = json.loads(hooks_json.read_text(encoding="utf-8"))
        seen = 0
        for entries in data.get("hooks", {}).values():
            for entry in entries:
                for h in entry.get("hooks", []):
                    cmd = h.get("command", "")
                    self.assertIn("${CLAUDE_PLUGIN_ROOT}/", cmd)
                    rel = cmd.replace("${CLAUDE_PLUGIN_ROOT}/", "")
                    target = ROOT / "ai/claude" / rel
                    self.assertTrue(target.is_file(), msg=f"hook 脚本不存在: {target}")
                    self.assertTrue(os.access(target, os.X_OK), msg=f"hook 脚本不可执行: {target}")
                    seen += 1
        self.assertGreaterEqual(seen, 4)

    def test_opencode_jsonc_valid_and_no_legacy_haiku_or_grok(self):
        p = ROOT / "ai/opencode/opencode.jsonc"
        raw = p.read_text(encoding="utf-8")
        cleaned = strip_jsonc(raw)
        data = json.loads(cleaned)
        dumped = json.dumps(data).lower()
        self.assertNotIn("haiku-4", dumped)
        self.assertNotIn("grok", dumped)
        agents = data.get("agents", {})
        self.assertEqual(agents.get("general", {}).get("model"), "magpie/group/claude-worker")
        self.assertEqual(agents.get("compaction", {}).get("model"), "magpie/group/claude-worker")

    def test_repo_subagents_model_and_readonly_guidance(self):
        explore = (ROOT / "ai/claude/agents/Explore.md").read_text(encoding="utf-8")
        researcher = (ROOT / "ai/claude/agents/researcher.md").read_text(encoding="utf-8")
        self.assertNotIn("haiku-4", explore.lower())
        self.assertIn("model: sonnet", researcher.lower())
        for name, text in (("Explore.md", explore), ("researcher.md", researcher)):
            self.assertTrue("不改" in text or "只读" in text, msg=f"{name} 缺少只读/不改代码声明")

    def test_gitleaks_toml_has_use_default_if_present(self):
        p = ROOT / ".gitleaks.toml"
        if not p.is_file():
            # Worktree / 新机器缺失时不阻断提交，仅提示
            print("WARN: .gitleaks.toml 不存在，将使用 gitleaks 默认规则", file=sys.stderr)
            return
        text = p.read_text(encoding="utf-8")
        self.assertRegex(text, r"useDefault\s*=\s*true", msg=".gitleaks.toml 必须包含 useDefault = true")

    def test_merge_claude_settings_idempotent_in_sandbox(self):
        with tempfile.TemporaryDirectory() as td:
            dst = pathlib.Path(td) / "settings.json"
            initial = {
                "env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:3425"},
                "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "rtk-hook"}]}]},
            }
            dst.write_text(json.dumps(initial), encoding="utf-8")
            cmd = (
                f'source "{ROOT}/bin/setup-ai.sh"; '
                f'merge_claude_settings "{ROOT}/ai/claude/settings.json" "{dst}"; '
                f'merge_claude_settings "{ROOT}/ai/claude/settings.json" "{dst}"'
            )
            env = os.environ.copy()
            env["HOME"] = td
            p = subprocess.run(["bash", "-c", cmd], env=env, cwd=td, text=True, capture_output=True)
            self.assertEqual(p.returncode, 0, msg=p.stderr)
            merged = json.loads(dst.read_text(encoding="utf-8"))
            self.assertEqual(merged["env"]["ANTHROPIC_BASE_URL"], "http://127.0.0.1:3425")
            self.assertEqual(len(merged["hooks"]["PreToolUse"]), 1)
            self.assertIn("Read(~/.ssh/**)", merged["permissions"]["deny"])
            self.assertIn("Write(~/.ssh/**)", merged["permissions"]["deny"])


if __name__ == "__main__":
    unittest.main()
