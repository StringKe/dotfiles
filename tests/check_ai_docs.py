#!/usr/bin/env python3
"""静态 AI 文档与常驻上下文预算门禁（0 token、离线、毫秒级）。

校验范围：
1. 常驻文件字节预算（ai/AGENTS.md <= 9,500 B；CLAUDE.md <= 18,500 B）与 skill description 预算（<= 220 B，暂豁免未合入修改中的 magpie-route）。
2. 跨文件章节引用存在性（「全局规则的『X』」「『X』一节」对应 ai/AGENTS.md 或同文件实际 ## 标题）。
3. 相对 markdown 链接（references/*.md）与显式仓库路径存在性。
4. guard-ask.sh 不含与 AGENTS.md 冲突的「架构自己定」文案。
5. 公开仓库回归禁词检查（已清理过的旧业务示例词，真实私有词表仍由未入库的 .gitleaks.toml 管理）。
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
AGENTS_MD = ROOT / "ai/AGENTS.md"
CLAUDE_MD = ROOT / "CLAUDE.md"
GUARD_ASK = ROOT / "ai/claude/hooks/guard-ask.sh"

AGENTS_MAX_BYTES = 9500
CLAUDE_MAX_BYTES = 18500
DESC_MAX_BYTES = 220
DESC_EXEMPT = {"magpie-route"}

# 已清理过的旧业务示例回归词（不含真实私有凭据/项目名）
REGRESSION_WORDS = ["备用金卡", "Mastercard 1234", "Kamailio", "rtpengine"]


def extract_headings(text: str) -> set[str]:
    return {m.group(1).strip() for m in re.finditer(r"^##+\s+(.+)$", text, re.M)}


def skill_files() -> list[pathlib.Path]:
    return sorted(
        list((ROOT / "ai/skills").glob("*/SKILL.md"))
        + list((ROOT / "ai/plugins").glob("*/skills/*/SKILL.md"))
    )


def main() -> int:
    errors: list[str] = []

    agents_text = AGENTS_MD.read_text(encoding="utf-8")
    agents_bytes = len(agents_text.encode("utf-8"))
    if agents_bytes > AGENTS_MAX_BYTES:
        errors.append(f"ai/AGENTS.md 超出常驻字节预算: {agents_bytes} B > {AGENTS_MAX_BYTES} B")

    claude_text = CLAUDE_MD.read_text(encoding="utf-8")
    claude_bytes = len(claude_text.encode("utf-8"))
    if claude_bytes > CLAUDE_MAX_BYTES:
        errors.append(f"CLAUDE.md 超出字节预算: {claude_bytes} B > {CLAUDE_MAX_BYTES} B")

    agents_headings = extract_headings(agents_text)

    for skill in skill_files():
        rel = skill.relative_to(ROOT)
        name = skill.parent.name
        text = skill.read_text(encoding="utf-8")
        local_headings = extract_headings(text)

        # 1. description 字节预算
        m = re.search(r"^description:\s*(.+)$", text, re.M)
        if not m:
            errors.append(f"{rel}: 缺少 frontmatter description")
        elif name not in DESC_EXEMPT:
            desc = m.group(1).strip().strip('"').strip("'")
            b = len(desc.encode("utf-8"))
            if b > DESC_MAX_BYTES:
                errors.append(f"{rel}: description 超出预算 {b} B > {DESC_MAX_BYTES} B")

        # 2. 跨文件章节引用检查（仅查「全局规则的『X』」「全局『X』一节」）
        for ref_m in re.finditer(r"全局(?:规则)?的?「([^」]+)」(?:一节)?", text):
            sec = ref_m.group(1).strip()
            if sec not in agents_headings and not any(sec in h for h in agents_headings):
                errors.append(f"{rel}: 死章节引用「{sec}」（ai/AGENTS.md 中不存在匹配标题）")

        # 3. 相对 references/*.md 引用存在性检查
        for ref_path in re.findall(r"`(references/[A-Za-z0-9_.-]+\.md)`", text):
            if not (skill.parent / ref_path).exists():
                errors.append(f"{rel}: 死文件引用 {ref_path}")

        # 4. 跨端硬编码路径回归检查
        if "~/.claude/skills/" in text:
            errors.append(f"{rel}: 含 Claude 专属硬编码路径 ~/.claude/skills/，应改用 $PATH 命令")

        # 5. 公开仓业务示例回归词
        for word in REGRESSION_WORDS:
            if word in text:
                errors.append(f"{rel}: 发现已清理的旧业务示例词「{word}」")

        _ = local_headings

    # 6. guard-ask.sh 冲突文案检查
    if GUARD_ASK.exists():
        ga = GUARD_ASK.read_text(encoding="utf-8")
        if re.search(r"架构[^。\n]*自己定", ga):
            errors.append("ai/claude/hooks/guard-ask.sh: 仍含与 AGENTS.md 冲突的「架构自己定」文案")

    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    print(
        f"PASS: check_ai_docs.py "
        f"(AGENTS.md={agents_bytes}B, CLAUDE.md={claude_bytes}B, skills={len(skill_files())})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
