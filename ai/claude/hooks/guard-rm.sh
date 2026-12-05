#!/usr/bin/env python3
# guard-rm.sh - PreToolUse hook: 拦截 AI 真删文件的 rm / unlink / find -delete，强制改用 trash（进回收站）
#
# 行为:
#   - 复用同目录 _shell_lexer.py，正确处理多行引号、转义、heredoc、注释、重定向与嵌套命令
#   - 前导环境变量含 RM_OK=1 时放行（支持与 SHELL_OK=1 任意顺序共存），并写入 escape-audit.jsonl 审计日志
#   - rm / grm / unlink 的所有目标路径静态可见地落在 /tmp、/private/tmp、/var/folders、$TMPDIR、$CLAUDE_JOB_DIR/tmp 之下时放行

from __future__ import annotations

import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from _shell_lexer import (  # noqa: E402
    leading_env_flags,
    log_escape_audit,
    strip_redirs,
    tokenize_segments,
    unwrap_command,
)

SHELLS = {"sh", "bash", "zsh", "dash"}
TMP_RE = re.compile(
    r"^(/tmp/|/private/tmp/|/var/folders/|\$TMPDIR/?|\$\{TMPDIR\}/?|\$CLAUDE_JOB_DIR/tmp/|\$\{CLAUDE_JOB_DIR\}/tmp/)[^/\s]"
)


def is_tmp_only_rm(args: list[str]) -> bool:
    paths = []
    parsing_opts = True
    for arg in args:
        if parsing_opts and arg == "--":
            parsing_opts = False
            continue
        if parsing_opts and arg.startswith("-") and arg != "-":
            continue
        paths.append(arg)
    if not paths:
        return False
    for p in paths:
        if ".." in p or not TMP_RE.match(p):
            return False
    return True


def check_command(cmd: str, depth: int = 0):
    if depth > 5 or not cmd.strip():
        return None
    if leading_env_flags(cmd).get("RM_OK") == "1":
        return None

    segments, substitutions = tokenize_segments(cmd)

    for sub in substitutions:
        res = check_command(sub, depth + 1)
        if res:
            return res

    for seg in segments:
        clean = strip_redirs(seg)
        if not clean:
            continue
        name, args = unwrap_command(clean)
        if not name:
            continue

        if name in ("rm", "grm", "unlink"):
            if not is_tmp_only_rm(args):
                return "rm"
            continue

        if name == "find":
            if "-delete" in args:
                return "find-delete"
            i = 0
            while i < len(args):
                if args[i] in ("-exec", "-execdir", "-ok", "-okdir"):
                    j = i + 1
                    sub_tokens = []
                    while j < len(args) and args[j] not in (";", "+"):
                        sub_tokens.append(args[j])
                        j += 1
                    sub_name, sub_args = unwrap_command(sub_tokens)
                    if sub_name in ("rm", "grm", "unlink") and not is_tmp_only_rm(sub_args):
                        return "rm"
                    i = j + 1
                else:
                    i += 1
            continue

        if name in SHELLS:
            i = 0
            while i < len(args):
                a = args[i]
                if a == "--":
                    break
                if a.startswith("-") and "c" in a[1:] and not a.startswith("--"):
                    if i + 1 < len(args):
                        res = check_command(args[i + 1], depth + 1)
                        if res:
                            return res
                    break
                i += 1
            continue

        if name == "eval" and args:
            res = check_command(" ".join(args), depth + 1)
            if res:
                return res
            continue

        if name == "ssh":
            val_opts = set("bcDEeFIiJLlmOopQRSWw")
            i = 0
            while i < len(args):
                a = args[i]
                if a == "--":
                    i += 1
                    break
                if a.startswith("-") and len(a) > 1:
                    i += 2 if (len(a) == 2 and a[1] in val_opts) else 1
                    continue
                break
            if i + 1 < len(args):
                res = check_command(" ".join(args[i + 1:]), depth + 1)
                if res:
                    return res
            continue

    return None


def main() -> None:
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        sys.stderr.write("[guard-rm] 拦截: 无法解析 shell 工具输入。\n")
        sys.exit(2)

    tool_input = payload.get("tool_input") if isinstance(payload, dict) else {}
    if not isinstance(tool_input, dict):
        tool_input = {}
    cmd = (
        tool_input.get("command")
        or tool_input.get("cmd")
        or (payload.get("command") if isinstance(payload, dict) else "")
        or ""
    )
    cwd = (payload.get("cwd") if isinstance(payload, dict) else "") or ""
    if not isinstance(cmd, str) or not cmd.strip():
        sys.exit(0)

    if leading_env_flags(cmd).get("RM_OK") == "1":
        log_escape_audit("guard-rm", "RM_OK=1", cmd, cwd)
        sys.exit(0)

    reason = check_command(cmd)
    if reason == "find-delete":
        sys.stderr.write(
            "[guard-rm] 拦截: find -delete 会真删文件。\n"
            "请改用: find ... -exec trash {} +\n"
            "仅在用户本轮已明确授权不可恢复真删时，命令前加 RM_OK=1（记录审计日志）。\n"
        )
        sys.exit(2)
    if reason == "rm":
        sys.stderr.write(
            "[guard-rm] 拦截: 检测到 rm 真删文件命令。\n"
            "本机 rm 已被有意接管为 trash（进回收站），不得绕过用 /bin/rm 真删。\n"
            "请改用: trash <文件或目录>\n"
            "仅在用户本轮已明确授权不可恢复真删时，命令前加 RM_OK=1（记录审计日志）。\n"
        )
        sys.exit(2)
    sys.exit(0)


if __name__ == "__main__":
    main()
