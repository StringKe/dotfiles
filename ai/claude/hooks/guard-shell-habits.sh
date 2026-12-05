#!/usr/bin/env python3
# guard-shell-habits.sh - PreToolUse(Bash) hook：基于共享 shell 词法解析器拦截高危与不良命令形状。
#   1. cat / head / tail / nl / sed -n 直接输出文件正文（未接管道）-> 用 Read 加 offset/limit
#   2. 测试 / ci / check 接 | tail / | head -> 日志直接流出，长任务放后台
#   3. mise.toml 定义了 <app>:test 时直接跑 pest / phpunit / artisan test -> 走 mise run <app>:test
#   4. 顶层再包一层 zsh -c / bash -c -> 直接写命令或写成脚本
#   5. git ... add -A / . / -u 与 git ... commit -a（含 git -C <dir>）-> 逐路径暂存
#   6. gh 对外写操作（含 gh api -f/-F/--field/--input 默认 POST）-> 用户点名要求时才做
#   7. 压测工具（k6/wrk/ab/autocannon/hey/vegeta/siege/oha/bombardier）-> 不在本机与生产压测
#   8. 往 .github/workflows 写文件 -> 任何仓库都不建 GitHub Actions
#   9. ego-browser nodejs 脚本清 cookie 或站点数据 -> 沿用登录态
#  10. sleep >= 600 秒 -> 用后台任务或事件触发
#  11. brew bundle cleanup -> 改用 brew autoremove / brew uninstall
#  12. tailscale funnel（放行 reset / status）-> 经用户授权后才暴露公网
#  13. rex session rename（已命名会话保护）与 rex window/block rename 内部批次代号拦截
# 逃生口: 前导环境变量含 SHELL_OK=1 时放行（支持与 RM_OK=1 共存），并写入 escape-audit.jsonl 审计日志。

from __future__ import annotations

import json
import os
import pathlib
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

LOAD_TEST_TOOLS = {"k6", "wrk", "wrk2", "ab", "autocannon", "hey", "vegeta", "siege", "oha", "bombardier"}
GIT_GLOBAL_VAL_OPTS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env"}
GH_WRITE_ACTIONS = {"create", "comment", "edit", "close", "reopen", "merge", "review", "lock"}
GH_API_WRITE_METHODS = {"POST", "PATCH", "PUT", "DELETE"}
REX_BAD_LABEL_RE = re.compile(r"(?i)(^|[-_])(batch|step|milestone)[0-9]")
REX_DEFAULT_SESSION_RE = re.compile(r"^Session [0-9a-f]+$", re.I)

EXT_RE = r"\.(php|md|mdx|ts|tsx|js|mjs|cjs|vue|json|ya?ml|toml|go|rs|py|sh|zsh|css|scss|html|sql|log|txt|neon|xml|ini|conf)"
LEAD_RE = r"(^|[;&(]|&&|\|\|)[ \t]*"
TAIL_UNPIPED_RE = r"([ \t\"'][^|;&]*)?($|[;&])"
P_READ = re.compile(
    rf"{LEAD_RE}(cat|nl|bat|less|more|head|tail)([ \t]+-[^vfF \t][^ \t]*)*[ \t]+[^-|;&<>][^|;&<>]*{EXT_RE}[\"']?{TAIL_UNPIPED_RE}",
    re.M,
)
P_SED = re.compile(
    rf"{LEAD_RE}sed[ \t]+-n[ \t]+['\"]?[0-9,$]+p['\"]?[ \t]+[^-|;&<>][^|;&<>]*{EXT_RE}[\"']?{TAIL_UNPIPED_RE}",
    re.M,
)
P_TESTPIPE = re.compile(
    r"(mise run[^|;&]*:(test|ci|check|typecheck|lint|sync|copy)|vendor/bin/(pest|phpunit)|artisan test|(npm|pnpm|bun) (run )?test|cargo (test|clippy|check)|go test)([^|;&]|[0-9]?>&[0-9])*\|[ \t]*(tail|head)([ \t]|$)"
)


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


def check_segments(cmd: str, cwd: str, project_dir: str) -> None:
    segments, _ = tokenize_segments(cmd)

    # 1-2. 文件正文直出 & 测试接 | tail / | head（需感知管道上下文）
    if P_READ.search(cmd) or P_SED.search(cmd):
        block("检测到用 cat/head/tail/sed -n 直接输出文件正文。读文件用 Read（大文件带 offset/limit），定位行号先用 rg -n。")
    if P_TESTPIPE.search(cmd):
        block("测试、ci、check、i18n:sync、review:copy 的输出不接 | tail / | head：让日志直接流出，长任务放后台。")

    for seg in segments:
        clean = strip_redirs(seg)
        if not clean:
            continue
        name, args = unwrap_command(clean)
        if not name:
            continue

        # 5. git add -A/. 与 git commit -a（支持任意 git -C <dir> 全局选项）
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

        # 6. gh 对外写操作（含 gh api -f/-F/--field/--input 默认 POST）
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

        # 7. 压测工具
        if name in LOAD_TEST_TOOLS:
            block("压测不在本机工作机与生产上跑。容量评估用文档、供应商限额与小样本探测。")

        # 8. 往 .github/workflows 写文件
        if name in ("mkdir", "touch", "cp", "mv", "install", "tee") and any(".github/workflows" in a for a in args):
            block("任何仓库都不建 .github/workflows：本地验证是门槛，GitHub Actions 会烧掉配额。")

        # 10. sleep >= 600s
        if name == "sleep" and args:
            try:
                sec = float(args[0].rstrip("s"))
                if sec >= 600:
                    block("不睡 10 分钟以上干等。要等的事放后台任务或按事件触发。")
            except ValueError:
                pass

        # 11. brew bundle cleanup（绝对硬禁）
        if name == "brew":
            non_opts = [a for a in args if not a.startswith("-")]
            if len(non_opts) >= 2 and non_opts[0] == "bundle" and non_opts[1] == "cleanup":
                block("严禁执行 brew bundle cleanup（会卸掉所有不在 Brewfile 里的本机软件）。清孤儿用 brew autoremove，单个卸载用 brew uninstall。", allow_escape=False)

        # 12. tailscale funnel（放行 reset 与 status）
        if name == "tailscale" and args and args[0] == "funnel":
            sub = [a for a in args[1:] if not a.startswith("-")]
            if not sub or sub[0] not in ("reset", "status"):
                block("tailscale funnel 会将本地服务暴露到公网，必须经用户本轮授权后才可执行（关闭清理用 tailscale funnel reset 可直接运行）。")

        # 13. rex 命名保护（仅在命中 rex 命令时按需触发）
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

        # 4. 顶层包一层 zsh -c / bash -c / sh -c
        if name in ("zsh", "bash", "sh") and any(a.startswith("-") and not a.startswith("--") and "c" in a[1:] for a in args):
            block("Bash 工具本身就是加载了用户配置的 zsh，不再包一层 zsh -c / bash -c。多步逻辑写成临时脚本再执行。")

    # 8b. 重定向写 .github/workflows
    if ".github/workflows" in cmd and re.search(r"(>>?|\btee\b)", cmd):
        block("任何仓库都不建 .github/workflows：本地验证是门槛，GitHub Actions 会烧掉配额。")

    # 9. ego-browser 脚本清 cookie/站点数据
    m_ego = re.search(r"ego-browser[ \t]+nodejs[ \t]+([^\s;&|]+)", cmd)
    if m_ego:
        script = m_ego.group(1)
        f = pathlib.Path(script) if script.startswith("/") else pathlib.Path(cwd or ".") / script
        if f.is_file() and re.search(
            r"clearBrowserCookies|deleteCookies|clearBrowserCache|clearCookies|clearDataForOrigin|clearDataForStorageKey|document\.cookie\s*=|localStorage\.clear|sessionStorage\.clear",
            f.read_text(encoding="utf-8", errors="ignore"),
        ):
            block("ego-browser 脚本里不清 cookie 与站点数据：沿用 ego lite 已有的登录态，未登录视角用 curl。")

    # 3. mise.toml 定义了 <app>:test 时禁直接跑 pest/phpunit/artisan test
    if project_dir:
        mise_file = pathlib.Path(project_dir) / "mise.toml"
        if mise_file.is_file() and re.search(r'^\[tasks\."[A-Za-z0-9_-]+:test"\]', mise_file.read_text(encoding="utf-8", errors="ignore"), re.M):
            if re.search(r"(^|[;&(]|&&|\|\||\$\()[ \t]*([A-Za-z_][A-Za-z0-9_]*=[^\s]*[ \t]+)*(([^\s;&|]*/)?php([ \t]+-d[ \t]*[^\s]+)*[ \t]+)?([^\s;&|]*/)?(vendor/bin/(pest|phpunit)|artisan[ \t]+test)([\s\"')]|$)", cmd):
                block("本项目的测试走 mise run <应用>:test（任务负责准备测试库与隔离），不直接跑 pest、phpunit 或 artisan test。")


def main() -> None:
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        sys.exit(0)
    tool_input = payload.get("tool_input") if isinstance(payload, dict) else {}
    if not isinstance(tool_input, dict):
        sys.exit(0)
    cmd = tool_input.get("command") or ""
    if not isinstance(cmd, str) or not cmd.strip():
        sys.exit(0)

    cwd = (payload.get("cwd") if isinstance(payload, dict) else "") or ""
    project_dir = os.environ.get("CLAUDE_PROJECT_DIR") or cwd

    if leading_env_flags(cmd).get("SHELL_OK") == "1":
        log_escape_audit("guard-shell-habits", "SHELL_OK=1", cmd, cwd)
        sys.exit(0)

    check_segments(cmd, cwd, project_dir)
    sys.exit(0)


if __name__ == "__main__":
    main()
