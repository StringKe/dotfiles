#!/usr/bin/env python3
# guard-rm.sh - PreToolUse hook: 拦截 AI 真删文件的 rm / unlink / find -delete，强制改用 trash（进回收站）
#
# 行为:
#   - 读 stdin JSON 的 shell 命令字段（.tool_input.command / .tool_input.cmd / .command）
#   - 正确处理多行引号、转义、heredoc、注释、重定向与嵌套命令（$(...)、`...`、sh -c、eval、ssh、find -exec）
#   - 命令以 RM_OK=1 开头时放行（用户明确授权真删后才加）
#   - rm / grm / unlink 的所有目标路径静态可见地落在 /tmp、/private/tmp、/var/folders、$TMPDIR、$CLAUDE_JOB_DIR/tmp 之下（不含目录本身、不含 ..）时放行

import json
import os
import re
import sys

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
SHELLS = {"sh", "bash", "zsh", "dash"}
ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
TMP_RE = re.compile(
    r"^(/tmp/|/private/tmp/|/var/folders/|\$TMPDIR/?|\$\{TMPDIR\}/?|\$CLAUDE_JOB_DIR/tmp/|\$\{CLAUDE_JOB_DIR\}/tmp/)[^/\s]"
)
REDIR_ONLY_RE = re.compile(r"^(?:\d+)?(?:>>?|<<?|<&|>&|&>>?)(?:.*)?$")
REDIR_OP_ONLY_RE = re.compile(r"^(?:\d+)?(?:>>?|<<?|<&|>&|&>>?)$")


def strip_heredocs(text: str) -> str:
    """移除 heredoc 主体，避免文档内容里的 rm 被误判为命令。"""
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
        # 在非引号区域扫描 <<[-]['"]?WORD['"]?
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
                nxt = cmd[i + 1]
                cur_tok.append(nxt)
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

        # 引号外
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
            # 注释直到换行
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
            # 处理重定向 >& / &> / 2>&1，不作为命令分隔符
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
            if i + 1 < n and cmd[i + 1] == ch:
                i += 2
            else:
                i += 1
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


def strip_redirs(tokens):
    """去掉命令段中的重定向 token（如 2>/dev/null、> /tmp/out）。"""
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


def unwrap_command(tokens):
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


def is_tmp_only_rm(args) -> bool:
    """所有 rm 目标路径都静态可见地落在允许的临时目录下时返回 True。"""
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
        if ".." in p:
            return False
        if not TMP_RE.match(p):
            return False
    return True


def check_command(cmd: str, depth: int = 0):
    """返回 None（放行）、'find-delete' 或 'rm'。"""
    if depth > 5 or not cmd.strip():
        return None
    trimmed = cmd.lstrip()
    if trimmed == "RM_OK=1" or trimmed.startswith("RM_OK=1 ") or trimmed.startswith("RM_OK=1\t"):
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
            # 检查 -exec / -execdir 后的命令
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
            # 查找 -c / -lc 等后面的命令字符串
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

        if name == "eval":
            if args:
                res = check_command(" ".join(args), depth + 1)
                if res:
                    return res
            continue

        if name == "ssh":
            # 跳过 ssh 选项与目标主机，把剩余参数当远端命令检查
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
            # args[i] 是 host，args[i+1:] 是远端命令
            if i + 1 < len(args):
                res = check_command(" ".join(args[i + 1:]), depth + 1)
                if res:
                    return res
            continue

    return None


def main():
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        sys.stderr.write("[guard-rm] 拦截: 无法解析 shell 工具输入。\n")
        sys.exit(2)

    tool_input = payload.get("tool_input") if isinstance(payload, dict) else {}
    if not isinstance(tool_input, dict):
        tool_input = {}
    cmd = tool_input.get("command") or tool_input.get("cmd") or (payload.get("command") if isinstance(payload, dict) else "") or ""
    if not isinstance(cmd, str) or not cmd.strip():
        sys.exit(0)

    reason = check_command(cmd)
    if reason == "find-delete":
        sys.stderr.write(
            "[guard-rm] 拦截: find -delete 会真删文件。\n"
            "请改用: find ... -exec trash {} +\n"
            "确需不可恢复真删且用户已明确授权时，命令前加 RM_OK=1。\n"
        )
        sys.exit(2)
    if reason == "rm":
        sys.stderr.write(
            "[guard-rm] 拦截: 检测到 rm 真删文件命令。\n"
            "本机 rm 已被有意接管为 trash（进回收站），不得绕过用 /bin/rm 真删。\n"
            "请改用: trash <文件或目录>\n"
            "确需不可恢复真删且用户已明确授权时，命令前加逃生标记:\n"
            "RM_OK=1 /bin/rm -rf <path>\n"
        )
        sys.exit(2)
    sys.exit(0)


if __name__ == "__main__":
    main()
