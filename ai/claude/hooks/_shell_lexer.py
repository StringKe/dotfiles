#!/usr/bin/env python3
"""共享 shell 词法解析与逃生口审计模块（供 guard-rm.sh 与 guard-shell-habits.sh 复用）。"""

from __future__ import annotations

import datetime
import json
import os
import pathlib
import re

WRAPPERS = {
    "sudo", "doas", "command", "builtin", "exec", "env", "nohup",
    "time", "nice", "xargs", "parallel", "watch",
    "then", "do", "else", "if", "while", "until", "!",
}
WRAPPERS_WITH_VAL_OPTS = {
    "sudo": set("uUgCpTrh"),
    "doas": set("u"),
    "env": set("uCS"),
    "nice": set("n"),
    "xargs": set("IELnPsd"),
    "watch": set("n"),
}
ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
REDIR_ONLY_RE = re.compile(r"^(?:\d+)?(?:>>?|<<?|<&|>&|&>>?)(?:.*)?$")
REDIR_OP_ONLY_RE = re.compile(r"^(?:\d+)?(?:>>?|<<?|<&|>&|&>>?)$")
SECRET_REDACT_RE = re.compile(
    r"(sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{10,}|xox[baprs]-[A-Za-z0-9-]{10,}|Bearer\s+[A-Za-z0-9._-]{10,})"
)


def strip_heredocs(text: str) -> str:
    """移除 heredoc 主体，避免文档内容被误判为命令。"""
    lines = text.splitlines(keepends=True)
    out = []
    pending_delims = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if pending_delims:
            delim, strip_tabs = pending_delims[0]
            check = line.lstrip("\t") if strip_tabs else line
            if check.rstrip("\r\n") == delim:
                pending_delims.pop(0)
            i += 1
            continue
        out.append(line)
        j = 0
        n = len(line)
        in_sq = False
        in_dq = False
        while j < n:
            ch = line[j]
            if ch == "\\" and not in_sq and j + 1 < n:
                j += 2
                continue
            if ch == "'" and not in_dq:
                in_sq = not in_sq
            elif ch == '"' and not in_sq:
                in_dq = not in_dq
            elif ch == "#" and not in_sq and not in_dq and (j == 0 or line[j - 1].isspace()):
                break
            elif not in_sq and not in_dq and line[j:j + 2] == "<<" and line[j:j + 3] != "<<<":
                k = j + 2
                strip_tabs = False
                if k < n and line[k] == "-":
                    strip_tabs = True
                    k += 1
                while k < n and line[k] in " \t":
                    k += 1
                m = re.match(r"""(?:'([^']+)'|"([^"]+)"|\\?([A-Za-z_][A-Za-z0-9_-]*))""", line[k:])
                if m:
                    delim = m.group(1) or m.group(2) or m.group(3)
                    pending_delims.append((delim, strip_tabs))
                    j = k + m.end()
                    continue
            j += 1
        i += 1
    return "".join(out)


def extract_paren_subst(text: str, start: int):
    depth = 1
    i = start
    n = len(text)
    in_sq = False
    in_dq = False
    while i < n and depth > 0:
        ch = text[i]
        if in_sq:
            if ch == "'":
                in_sq = False
        elif in_dq:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_dq = False
        else:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == "'":
                in_sq = True
            elif ch == '"':
                in_dq = True
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    return text[start:i], i + 1
        i += 1
    return text[start:n], n


def extract_backtick_subst(text: str, start: int):
    i = start
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "\\" and i + 1 < n:
            i += 2
            continue
        if ch == "`":
            return text[start:i], i + 1
        i += 1
    return text[start:n], n


def tokenize_segments(cmd: str):
    """按 shell 词法切分为命令段列表，同时收集 $(...) 和 `...` 里的命令替换。"""
    cmd = strip_heredocs(cmd)
    segments = []
    substitutions = []
    cur_seg = []
    cur_tok = []
    in_tok = False
    i = 0
    n = len(cmd)
    in_sq = False
    in_dq = False

    def flush_tok():
        nonlocal cur_tok, in_tok
        if in_tok:
            cur_seg.append("".join(cur_tok))
            cur_tok = []
            in_tok = False

    def flush_seg():
        nonlocal cur_seg
        flush_tok()
        if cur_seg:
            segments.append(cur_seg)
            cur_seg = []

    while i < n:
        ch = cmd[i]
        if in_sq:
            if ch == "'":
                in_sq = False
            else:
                cur_tok.append(ch)
            i += 1
            continue

        if in_dq:
            if ch == "\\" and i + 1 < n:
                cur_tok.append(cmd[i + 1])
                i += 2
                continue
            if ch == '"':
                in_dq = False
                i += 1
                continue
            if ch == "$" and i + 1 < n and cmd[i + 1] == "(":
                sub, end_idx = extract_paren_subst(cmd, i + 2)
                substitutions.append(sub)
                cur_tok.append(cmd[i:end_idx])
                i = end_idx
                continue
            if ch == "`":
                sub, end_idx = extract_backtick_subst(cmd, i + 1)
                substitutions.append(sub)
                cur_tok.append(cmd[i:end_idx])
                i = end_idx
                continue
            cur_tok.append(ch)
            i += 1
            continue

        if ch == "\\" and i + 1 < n:
            in_tok = True
            cur_tok.append(cmd[i + 1])
            i += 2
            continue
        if ch == "'":
            in_sq = True
            in_tok = True
            i += 1
            continue
        if ch == '"':
            in_dq = True
            in_tok = True
            i += 1
            continue
        if ch == "#" and not in_tok:
            nl = cmd.find("\n", i)
            if nl == -1:
                break
            flush_seg()
            i = nl + 1
            continue
        if ch == "$" and i + 1 < n and cmd[i + 1] == "(":
            sub, end_idx = extract_paren_subst(cmd, i + 2)
            substitutions.append(sub)
            in_tok = True
            cur_tok.append(cmd[i:end_idx])
            i = end_idx
            continue
        if ch == "`":
            sub, end_idx = extract_backtick_subst(cmd, i + 1)
            substitutions.append(sub)
            in_tok = True
            cur_tok.append(cmd[i:end_idx])
            i = end_idx
            continue
        if ch in " \t\r":
            flush_tok()
            i += 1
            continue
        if ch in ";\n()":
            flush_seg()
            i += 1
            continue
        if ch in "|&":
            if ch == "&" and cur_tok and cur_tok[-1] in (">", "<"):
                cur_tok.append(ch)
                i += 1
                continue
            if ch == "&" and i + 1 < n and cmd[i + 1] == ">" and not in_tok:
                in_tok = True
                cur_tok.append("&>")
                i += 2
                continue
            flush_seg()
            i += 2 if (i + 1 < n and cmd[i + 1] == ch) else 1
            continue
        if ch in "{}" and not in_tok:
            flush_seg()
            i += 1
            continue

        in_tok = True
        cur_tok.append(ch)
        i += 1

    flush_seg()
    return segments, substitutions


def strip_redirs(tokens: list[str]) -> list[str]:
    out = []
    skip_next = False
    for tok in tokens:
        if skip_next:
            skip_next = False
            continue
        if REDIR_OP_ONLY_RE.match(tok):
            skip_next = True
            continue
        if REDIR_ONLY_RE.match(tok):
            continue
        out.append(tok)
    return out


def unwrap_command(tokens: list[str]):
    """剥离前导环境变量赋值与包装命令，返回 (cmd_name, args)。"""
    idx = 0
    n = len(tokens)
    while idx < n:
        tok = tokens[idx]
        if ASSIGN_RE.match(tok):
            idx += 1
            continue
        base = os.path.basename(tok)
        if base in WRAPPERS:
            idx += 1
            val_opts = WRAPPERS_WITH_VAL_OPTS.get(base, set())
            while idx < n and tokens[idx].startswith("-") and tokens[idx] != "-":
                opt = tokens[idx]
                idx += 1
                if opt == "--":
                    break
                if len(opt) == 2 and opt[1] in val_opts and idx < n:
                    idx += 1
            continue
        return base, tokens[idx + 1:]
    return "", []


def leading_env_flags(cmd: str) -> dict[str, str]:
    """解析命令最开头连续的 KEY=VAL 赋值（支持 RM_OK=1 SHELL_OK=1 任意顺序共存）。"""
    flags: dict[str, str] = {}
    segments, _ = tokenize_segments(cmd)
    if not segments:
        return flags
    for tok in segments[0]:
        m = ASSIGN_RE.match(tok)
        if not m:
            break
        flags[m.group(1)] = m.group(2)
    return flags


def log_escape_audit(hook: str, flag: str, cmd: str, cwd: str = "") -> None:
    """将逃生口放行事件以 0600 权限追加到审计日志，脱敏疑似内联凭据。"""
    try:
        state_dir = pathlib.Path(os.environ.get("XDG_STATE_HOME", str(pathlib.Path.home() / ".local/state"))) / "ai-hooks"
        state_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(state_dir, 0o700)
        log_file = state_dir / "escape-audit.jsonl"
        redacted = SECRET_REDACT_RE.sub("[REDACTED]", cmd.strip())[:400]
        record = {
            "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "hook": hook,
            "flag": flag,
            "cwd": cwd or os.getcwd(),
            "cmd": redacted,
        }
        fd = os.open(str(log_file), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
        os.chmod(log_file, 0o600)
    except Exception:
        pass
