#!/usr/bin/env python3
# guard-shell-habits.sh - PreToolUse(Bash) hook：仅拦截不可逆、多会话污染与对外副作用高危命令。
#   1. git ... add -A / . / -u 与 git ... commit -a（含 git -C <dir>）-> 逐路径暂存，保护并发会话
#   2. brew bundle cleanup -> 绝对硬禁（改用 brew autoremove / brew uninstall）
#   3. tailscale funnel（放行 reset / status）-> 经用户授权后才暴露公网
#   4. gh 对外写操作（含 gh api -f/-F/--field/--input 默认 POST）-> 用户点名要求时才做
#   5. rex session rename（已命名会话保护）与 rex window/block rename 内部批次代号拦截
# 逃生口: 前导环境变量含 SHELL_OK=1 时放行（支持与 RM_OK=1 共存），并写入 0600 审计日志。

from __future__ import annotations

import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from _shell_lexer import (  # noqa: E402
    leading_env_flags,
    log_escape_audit,
    strip_redirs,
    tokenize_segments,
    unwrap_command,
)

GIT_GLOBAL_VAL_OPTS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env"}
GH_WRITE_ACTIONS = {"create", "comment", "edit", "close", "reopen", "merge", "review", "lock"}
GH_API_WRITE_METHODS = {"POST", "PATCH", "PUT", "DELETE"}
REX_BAD_LABEL_RE = re.compile(r"(?i)(^|[-_])(batch|step|milestone)[0-9]")
REX_DEFAULT_SESSION_RE = re.compile(r"^Session [0-9a-f]+$", re.I)


def block(msg: str, allow_escape: bool = True) -> None:
    if allow_escape:
        sys.stderr.write(f"[guard-shell-habits] {msg}\n仅在用户本轮明确授权时，命令前加 SHELL_OK=1（记录审计日志）。\n")
    else:
        sys.stderr.write(f"[guard-shell-habits] {msg}\n")
    sys.exit(2)


def parse_git_subcommand(args: list[str]):
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            i += 1
            break
        if a in GIT_GLOBAL_VAL_OPTS:
            i += 2
            continue
        if a.startswith("-"):
            i += 1
            continue
        return a, args[i + 1:]
    return "", []


def inspect_rex_session_label(target_session: str | None) -> str:
    cmd = ["rex", "session", "inspect"]
    if target_session:
        cmd.append(target_session)
    elif os.environ.get("REX_SESSION"):
        cmd.append(os.environ["REX_SESSION"])
    cmd.append("--json")
    try:
        out = subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL, timeout=3)
        data = json.loads(out)
        return (data.get("label") or "").strip()
    except Exception:
        return ""


def check_segments(cmd: str) -> None:
    segments, _ = tokenize_segments(cmd)

    for seg in segments:
        clean = strip_redirs(seg)
        if not clean:
            continue
        name, args = unwrap_command(clean)
        if not name:
            continue

        # 1. git add -A/. 与 git commit -a（保护并发会话）
        if name == "git":
            sub, sub_args = parse_git_subcommand(args)
            if sub == "add":
                for a in sub_args:
                    if a in ("-A", "--all", "-u", "--update", "."):
                        block("git add -A / . / -u 会把别的会话的半成品一起收进 commit。逐个写路径暂存：git add <文件> ...，再 git commit。")
            elif sub == "commit":
                for a in sub_args:
                    if a == "--":
                        break
                    if a in ("-a", "--all") or (a.startswith("-") and not a.startswith("--") and "a" in a[1:]):
                        block("git commit -a 会把别的会话的改动一起提交。逐路径 git add 后再 git commit。")

        # 2. brew bundle cleanup（绝对硬禁）
        if name == "brew":
            non_opts = [a for a in args if not a.startswith("-")]
            if len(non_opts) >= 2 and non_opts[0] == "bundle" and non_opts[1] == "cleanup":
                block("严禁执行 brew bundle cleanup（会卸掉所有不在 Brewfile 里的本机软件）。清孤儿用 brew autoremove，单个卸载用 brew uninstall。", allow_escape=False)

        # 3. tailscale funnel（放行 reset 与 status）
        if name == "tailscale" and args and args[0] == "funnel":
            sub = [a for a in args[1:] if not a.startswith("-")]
            if not sub or sub[0] not in ("reset", "status"):
                block("tailscale funnel 会将本地服务暴露到公网，必须经用户本轮授权后才可执行（关闭清理用 tailscale funnel reset 可直接运行）。")

        # 4. gh 对外写操作（含 gh api -f/-F/--field/--input 默认 POST）
        if name == "gh" and args:
            if args[0] in ("pr", "issue") and len(args) >= 2 and args[1] in GH_WRITE_ACTIONS:
                block("不自行向 GitHub 提交 PR、issue、评论或合并。用户本轮点名要求时才做。")
            if args[0] == "repo" and len(args) >= 2 and args[1] == "fork":
                block("不自行 fork 仓库。用户本轮点名要求时才做。")
            if args[0] == "api":
                api_args = args[1:]
                for idx, a in enumerate(api_args):
                    if a in ("-X", "--method") and idx + 1 < len(api_args) and api_args[idx + 1].upper() in GH_API_WRITE_METHODS:
                        block("不自行通过 gh api 执行写请求（POST/PATCH/PUT/DELETE）。")
                    if a.startswith(("-X=", "--method=")) and a.split("=", 1)[1].upper() in GH_API_WRITE_METHODS:
                        block("不自行通过 gh api 执行写请求（POST/PATCH/PUT/DELETE）。")
                    if a in ("-f", "-F", "--raw-field", "--field", "--input") or a.startswith(("-f=", "-F=", "--raw-field=", "--field=", "--input=")):
                        block("gh api 带 -f/-F/--field/--input 默认发起 POST 写请求，用户本轮点名要求时才做。")

        # 5. rex 命名保护（仅在命中 rex 命令时按需触发）
        if name == "rex" and len(args) >= 2:
            if args[0] == "session" and args[1] == "rename":
                pos = [a for a in args[2:] if not a.startswith("-")]
                target_session = pos[0] if len(pos) >= 2 else None
                cur_label = inspect_rex_session_label(target_session)
                if cur_label and not REX_DEFAULT_SESSION_RE.match(cur_label):
                    block(f"当前 Rex 会话已命名为「{cur_label}」，不要覆盖多标签共用会话名；给当前标签起名请用 rex window rename 与 rex block rename。")
            elif args[0] in ("window", "block") and args[1] == "rename":
                pos = [a for a in args[2:] if not a.startswith("-")]
                new_label = pos[-1] if pos else ""
                if new_label and REX_BAD_LABEL_RE.search(new_label):
                    block(f"Rex 标签名「{new_label}」包含内部批次/步骤代号（Batch/Step/Milestone），请改为「项目或仓库名-一句话主题」。")


def main() -> None:
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        sys.exit(0)
    tool_input = payload.get("tool_input") if isinstance(payload, dict) else {}
    if not isinstance(tool_input, dict):
        sys.exit(0)
    cmd = tool_input.get("command") or tool_input.get("cmd") or ""
    if not isinstance(cmd, str) or not cmd.strip():
        sys.exit(0)

    cwd = (payload.get("cwd") if isinstance(payload, dict) else "") or ""

    if leading_env_flags(cmd).get("SHELL_OK") == "1":
        log_escape_audit("guard-shell-habits", "SHELL_OK=1", cmd, cwd)
        sys.exit(0)

    check_segments(cmd)
    sys.exit(0)


if __name__ == "__main__":
    main()
