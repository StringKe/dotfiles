#!/usr/bin/env python3
"""macOS / Ubuntu Linux 跨平台适配与 SSH 模板的离线测试（0 网络、临时 HOME）。"""

from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent


def find_clean_jq() -> str:
    """找一个不依赖 HOME 配置的 jq，避免环境里的 mise shim 在临时 HOME 下失败。"""
    for cand in ("/opt/homebrew/bin/jq", "/usr/bin/jq", "/bin/jq", "/usr/local/bin/jq"):
        if os.access(cand, os.X_OK):
            with tempfile.TemporaryDirectory() as td:
                p = subprocess.run(
                    [cand, "--version"],
                    env={"HOME": td, "PATH": "/usr/bin:/bin"},
                    capture_output=True,
                    text=True,
                )
                if p.returncode == 0:
                    return cand
    found = shutil.which("jq")
    if not found:
        raise unittest.SkipTest("找不到可用的 jq")
    return found


def base_env(td: str, jq: str, extra: dict[str, str] | None = None, with_jq: bool = True) -> dict[str, str]:
    bin_dir = pathlib.Path(td) / "test-bin"
    bin_dir.mkdir(exist_ok=True)
    if with_jq and not (bin_dir / "jq").exists():
        (bin_dir / "jq").symlink_to(jq)
    env = {
        "HOME": td,
        "XDG_CONFIG_HOME": str(pathlib.Path(td) / ".config"),
        "PATH": f"{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "C.UTF-8",
        "TERM": "dumb",
    }
    if extra:
        env.update(extra)
    return env


class TestLinuxSupport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jq = find_clean_jq()

    def run_cmd(self, cmd, env, cwd=None):
        p = subprocess.run(cmd, env=env, cwd=cwd or ROOT, text=True, encoding="utf-8", errors="replace", capture_output=True)
        return p

    def test_shell_scripts_and_zsh_templates_syntax(self):
        scripts = [
            "bin/setup.sh",
            "bin/deploy.sh",
            "bin/setup-ai.sh",
            "bin/install-ai-cli.sh",
            "bin/install-ssh-config.sh",
        ]
        for rel in scripts:
            p = subprocess.run(["bash", "-n", str(ROOT / rel)], text=True, capture_output=True)
            self.assertEqual(p.returncode, 0, msg=f"{rel}: {p.stderr}")
        for rel in ("config/zsh/zshenv", "config/zsh/zprofile", "config/zsh/init.zsh", "config/zsh/zshrc"):
            p = subprocess.run(["zsh", "-n", str(ROOT / rel)], text=True, capture_output=True)
            self.assertEqual(p.returncode, 0, msg=f"{rel}: {p.stderr}")

    def test_deploy_linux_and_macos_paths(self):
        for platform, expect_mac in (("Linux", False), ("Darwin", True)):
            with tempfile.TemporaryDirectory() as td:
                env = base_env(td, self.jq, {"DOTFILES_PLATFORM": platform})
                p = self.run_cmd(["bash", "bin/deploy.sh", "init", f"{td}/data"], env)
                self.assertEqual(p.returncode, 0, msg=p.stderr + p.stdout)
                home = pathlib.Path(td)
                self.assertTrue((home / ".zshenv").is_file())
                self.assertNotIn("__STORAGE_ROOT__", (home / ".zshenv").read_text())
                self.assertNotIn("__DOTFILES_ROOT__", (home / ".zshenv").read_text())
                self.assertTrue((home / ".zsh/init.zsh").is_file())
                self.assertTrue((home / ".config/mise/config.toml").is_file())
                self.assertTrue((home / ".config/starship.toml").is_file())
                self.assertTrue((home / ".config/btop/themes/github_light_colorblind.theme").is_file())
                rex = home / ".config/rex/themes/GitHub Light Colorblind"
                infat = home / ".config/infat/config.toml"
                self.assertEqual(rex.exists(), expect_mac, msg=f"{platform} rex theme")
                self.assertEqual(infat.exists(), expect_mac, msg=f"{platform} infat")
                gitconfig = (home / ".gitconfig").read_text()
                self.assertIn("path = ", gitconfig)
                if expect_mac:
                    self.assertNotIn("program = ssh-keygen", gitconfig)
                else:
                    self.assertIn("program = ssh-keygen", gitconfig)
                    self.assertIn("!gh auth git-credential", gitconfig)
                    self.assertTrue((home / ".zsh_secrets").is_file())
                    self.assertEqual((home / ".zsh_secrets").stat().st_mode & 0o777, 0o600)

    def test_zshenv_detects_platform_at_runtime(self):
        with tempfile.TemporaryDirectory() as td:
            env = base_env(td, self.jq, {"DOTFILES_PLATFORM": "Linux"})
            p = self.run_cmd(["bash", "bin/deploy.sh", "init", f"{td}/data"], env)
            self.assertEqual(p.returncode, 0, msg=p.stderr)
            script = (
                'uname() { echo Linux; }; source $HOME/.zshenv; '
                'print "HOMEBREW=${HOMEBREW_PREFIX:-unset}"; '
                'print "OBJC=${OBJC_DISABLE_INITIALIZE_FORK_SAFETY:-unset}"; '
                'print "PATH=$PATH"'
            )
            p = subprocess.run(
                ["zsh", "-f", "-c", script],
                env={"HOME": td, "PATH": "/usr/bin:/bin"},
                text=True,
                encoding="utf-8",
                errors="replace",
                capture_output=True,
            )
            self.assertEqual(p.returncode, 0, msg=p.stderr)
            out = p.stdout
            self.assertIn("HOMEBREW=unset", out)
            self.assertIn("OBJC=unset", out)
            self.assertNotIn("/opt/homebrew", out)

            script_darwin = (
                'uname() { echo Darwin; }; source $HOME/.zshenv; '
                'print "HOMEBREW=${HOMEBREW_PREFIX:-unset}"; '
                'print "OBJC=${OBJC_DISABLE_INITIALIZE_FORK_SAFETY:-unset}"'
            )
            p = subprocess.run(
                ["zsh", "-f", "-c", script_darwin],
                env={"HOME": td, "PATH": "/usr/bin:/bin"},
                text=True,
                encoding="utf-8",
                errors="replace",
                capture_output=True,
            )
            self.assertEqual(p.returncode, 0, msg=p.stderr)
            self.assertIn("HOMEBREW=/opt/homebrew", p.stdout)
            self.assertIn("OBJC=YES", p.stdout)

    def test_setup_ai_fallback_without_magpie(self):
        with tempfile.TemporaryDirectory() as td:
            env = base_env(td, self.jq)
            # 预置已有 hooks 与本地设置，验证合并保留
            settings = pathlib.Path(td) / ".claude/settings.json"
            settings.parent.mkdir(parents=True)
            settings.write_text('{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"local-hook"}]}]},"env":{"X":"1"}}')

            p = self.run_cmd(["bash", "bin/setup-ai.sh"], env)
            self.assertEqual(p.returncode, 0, msg=p.stderr + p.stdout)
            home = pathlib.Path(td)

            skills = sorted(x.name for x in (home / ".claude/skills").iterdir() if x.is_symlink())
            expected = sorted(x.parent.name for x in (ROOT / "ai/skills").glob("*/SKILL.md"))
            self.assertEqual(skills, expected)
            for name in skills:
                link = home / ".claude/skills" / name
                self.assertEqual(os.readlink(link), str(ROOT / "ai/skills" / name))

            agents = sorted(x.name for x in (home / ".claude/agents").iterdir() if x.is_symlink())
            self.assertEqual(agents, ["Explore.md", "researcher.md"])

            claude_md = (home / ".claude/CLAUDE.md").read_text()
            self.assertEqual(claude_md.count("<!-- magpie:begin"), 1)
            self.assertEqual(claude_md.count("<!-- magpie:end"), 1)
            self.assertIn((ROOT / "ai/AGENTS.md").read_text().splitlines()[0], claude_md)

            merged = __import__("json").loads(settings.read_text())
            self.assertEqual(merged["env"]["X"], "1")
            cmds = [h["command"] for e in merged["hooks"]["PreToolUse"] for h in e["hooks"]]
            self.assertIn("local-hook", cmds)
            self.assertTrue(any(c.endswith("ai/claude/hooks/guard-rm.sh") for c in cmds))
            self.assertIn("SessionStart", merged["hooks"])
            self.assertIn("PreCompact", merged["hooks"])

            # 幂等：重跑不重复区块与 hooks
            p = self.run_cmd(["bash", "bin/setup-ai.sh"], env)
            self.assertEqual(p.returncode, 0, msg=p.stderr + p.stdout)
            again = settings.read_text()
            self.assertEqual(__import__("json").loads(again)["hooks"], merged["hooks"])
            self.assertEqual((home / ".claude/CLAUDE.md").read_text().count("<!-- magpie:begin"), 1)

    def test_install_ssh_config_idempotent_and_preserves_existing(self):
        with tempfile.TemporaryDirectory() as td:
            env = base_env(td, self.jq)
            ssh = pathlib.Path(td) / ".ssh"
            ssh.mkdir()
            (ssh / "config").write_text("Host existing\n  HostName 1.2.3.4\n")
            for _ in range(2):
                p = self.run_cmd(["bash", "bin/install-ssh-config.sh"], env)
                self.assertEqual(p.returncode, 0, msg=p.stderr + p.stdout)
            dropin = ssh / "config.d/dotfiles-controlmaster.conf"
            self.assertTrue(dropin.is_file())
            self.assertEqual(dropin.stat().st_mode & 0o777, 0o600)
            text = dropin.read_text()
            for key in ("ControlMaster auto", "ControlPath ~/.ssh/cm-%r@%h:%p", "ControlPersist 12h"):
                self.assertIn(key, text)
            cfg = (ssh / "config").read_text()
            self.assertEqual(cfg.count("Include ~/.ssh/config.d/*.conf"), 1)
            self.assertIn("Host existing", cfg)
            self.assertEqual((ssh / "config").stat().st_mode & 0o777, 0o600)

    def test_setup_dry_run_linux_skips_macos_only(self):
        with tempfile.TemporaryDirectory() as td:
            env = base_env(td, self.jq, {"DOTFILES_PLATFORM": "Linux"})
            p = self.run_cmd(
                [
                    "bash",
                    "bin/setup.sh",
                    "--dry-run",
                    "--modules",
                    "core,apps,rex,fileassoc,ai",
                    "--storage-root",
                    f"{td}/data",
                ],
                env,
            )
            self.assertEqual(p.returncode, 0, msg=p.stderr + p.stdout)
            self.assertIn("apps：跳过（macOS 专属）", p.stdout)
            self.assertIn("rex：跳过（macOS 专属）", p.stdout)
            self.assertIn("fileassoc：跳过（macOS 专属）", p.stdout)
            self.assertNotIn("brew bundle", p.stdout)
            self.assertIn("bin/setup-ai.sh", p.stdout)

    def test_setup_dry_run_macos_keeps_brew_path(self):
        with tempfile.TemporaryDirectory() as td:
            env = base_env(td, self.jq, {"DOTFILES_PLATFORM": "Darwin"})
            p = self.run_cmd(
                [
                    "bash",
                    "bin/setup.sh",
                    "--dry-run",
                    "--modules",
                    "core,apps",
                    "--storage-root",
                    f"{td}/data",
                ],
                env,
            )
            # 没有 brew 的干净环境会提示安装 Homebrew；有 brew 则显示 brew bundle
            if "未安装 Homebrew" in p.stderr:
                return
            self.assertEqual(p.returncode, 0, msg=p.stderr + p.stdout)
            self.assertIn("brew bundle install --file=" + str(ROOT / "brew/core.Brewfile"), p.stdout)
            self.assertIn("brew bundle install --file=" + str(ROOT / "brew/apps.Brewfile"), p.stdout)


if __name__ == "__main__":
    unittest.main()
