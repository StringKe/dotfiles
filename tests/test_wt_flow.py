#!/usr/bin/env python3
"""wt-flow 隔离临时 Git 仓库边界测试（覆盖 dirty、non-ancestor、dead/alive lock pid、主检出 dirty）。"""

from __future__ import annotations

import json
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
WT_FLOW = str(ROOT / "ai/plugins/worktree/skills/worktree-done/scripts/wt-flow")


def git(cwd: str, *args: str) -> str:
    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": "test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
        }
    )
    return subprocess.check_output(["git", "-C", cwd, *args], text=True, env=env, stderr=subprocess.STDOUT)


class TestWtFlow(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.base = pathlib.Path(self.td.name)
        self.origin = str(self.base / "origin.git")
        self.main = str(self.base / "repo")
        os.makedirs(self.origin)
        git(self.origin, "init", "--bare", "-b", "main")
        subprocess.check_call(["git", "clone", self.origin, self.main], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        (pathlib.Path(self.main) / "README.md").write_text("init\n", encoding="utf-8")
        git(self.main, "add", "README.md")
        git(self.main, "commit", "-m", "init")
        git(self.main, "push", "-u", "origin", "main")

    def tearDown(self):
        self.td.cleanup()

    def test_inspect_and_cleanup_boundaries(self):
        wt_dir = str(self.base / "wt-feat")
        git(self.main, "worktree", "add", "-b", "worktree-feat", wt_dir, "origin/main")

        # 1. inspect --json 返回主检出 + worktree
        out = subprocess.check_output([WT_FLOW, "inspect", "--repo", self.main, "--json"], text=True)
        info = json.loads(out)
        self.assertEqual(info["default_branch"], "main")
        self.assertEqual(len(info["worktrees"]), 2)

        # 2. dirty 拒绝清理
        (pathlib.Path(wt_dir) / "dirty.txt").write_text("x\n", encoding="utf-8")
        p_dirty = subprocess.run([WT_FLOW, "cleanup", "--path", wt_dir, "--dry-run"], text=True, capture_output=True)
        self.assertEqual(p_dirty.returncode, 2)
        (pathlib.Path(wt_dir) / "dirty.txt").unlink()

        # 3. non-ancestor 拒绝清理
        (pathlib.Path(wt_dir) / "unmerged.txt").write_text("u\n", encoding="utf-8")
        git(wt_dir, "add", "unmerged.txt")
        git(wt_dir, "commit", "-m", "unmerged")
        p_unmerged = subprocess.run([WT_FLOW, "cleanup", "--path", wt_dir, "--dry-run"], text=True, capture_output=True)
        self.assertEqual(p_unmerged.returncode, 2)

        # 4. 合并到 origin/main 后，测试 alive pid 锁拒绝、dead pid 锁放行并真正清理
        git(wt_dir, "push", "origin", "worktree-feat:main")
        git(self.main, "fetch", "origin", "main")
        git(self.main, "worktree", "lock", "--reason", f"pid={os.getpid()}", wt_dir)
        p_alive = subprocess.run([WT_FLOW, "cleanup", "--path", wt_dir, "--dry-run"], text=True, capture_output=True)
        self.assertEqual(p_alive.returncode, 2)

        git(self.main, "worktree", "unlock", wt_dir)
        git(self.main, "worktree", "lock", "--reason", "pid=999999", wt_dir)
        p_apply = subprocess.run([WT_FLOW, "cleanup", "--path", wt_dir, "--apply"], text=True, capture_output=True)
        self.assertEqual(p_apply.returncode, 0, msg=p_apply.stderr)
        self.assertFalse(os.path.exists(wt_dir))

        # 5. 主检出 dirty 时 sync-main 拒绝
        (pathlib.Path(self.main) / "README.md").write_text("changed\n", encoding="utf-8")
        p_sync_dirty = subprocess.run([WT_FLOW, "sync-main", "--repo", self.main, "--dry-run"], text=True, capture_output=True)
        self.assertEqual(p_sync_dirty.returncode, 2)
        git(self.main, "checkout", "--", "README.md")
        p_sync_ok = subprocess.run([WT_FLOW, "sync-main", "--repo", self.main, "--apply"], text=True, capture_output=True)
        self.assertEqual(p_sync_ok.returncode, 0, msg=p_sync_ok.stderr)


if __name__ == "__main__":
    unittest.main()
