#!/usr/bin/env bash
# guard-ask.sh - PreToolUse(AskUserQuestion) hook：一次抛给用户超过 3 个问题时 exit 2，提示技术参数自己定。

export PATH="/opt/homebrew/bin:/usr/bin:/bin:$PATH"
set -uo pipefail

input=$(cat)
count=$(printf '%s' "$input" | jq -r '.tool_input.questions | if type == "array" then length else 0 end' 2>/dev/null) || exit 0
[ "${count:-0}" -gt 3 ] || exit 0

printf '[guard-ask] 一次问了 %s 个问题。常规技术细节（命名、顺序、局部规格）自己定并在总结里写假设；架构取舍与业务分歧合并确认，单次最多 3 项。\n' "$count" >&2
exit 2
