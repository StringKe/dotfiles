#!/usr/bin/env bash
# [TOOL] AI 的原生配置部署（claude-code statusline/settings、跨端 CLI 脚本与 opencode 配置）
#
# statusline、跨端 CLI（opx/wt-flow/route-check）与 opencode 配置用符号链接指回仓库 ai/：
# 在 ~ 里编辑等于改仓库，git status 可见。仓库里删除或迁移到插件的条目，对应的旧链接会被清掉。
# 共享指令、MCP、个人技能（dotfiles-skills）与 Claude agents/hooks（dotfiles-claude）由 Magpie Library 插件统一分发。
# ~/.claude/settings.json 由 Claude Code 运行时改写，用 jq 深合并（本地字段保留，仓库同名 key 覆盖）。
# 被替换的旧文件 / 目录放进废纸篓。
#
# 用法:
#   bin/setup-ai.sh

set -euo pipefail

DOTFILES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AI="$DOTFILES_ROOT/ai"

log() { printf '  %s\n' "$*"; }

linked=()

# macOS 用 macos-trash；Linux 优先 gio trash，都没有时直接删除旧链接/旧文件
remove_path() {
    if command -v trash >/dev/null 2>&1; then
        trash "$@"
    elif command -v gio >/dev/null 2>&1; then
        gio trash "$@"
    else
        rm -rf -- "$@"
    fi
}

link() {
    local src=$1 dst=$2
    linked+=("$dst")
    mkdir -p "$(dirname "$dst")"
    if [[ -L $dst && $(readlink "$dst") == "$src" ]]; then
        log "ok      $dst"
        return
    fi
    if [[ -e $dst || -L $dst ]]; then
        remove_path "$dst"
        log "removed $dst"
    fi
    ln -s "$src" "$dst"
    log "linked  $dst -> $src"
}

merge_claude_settings() {
    local src=$1 dst=$2
    mkdir -p "$(dirname "$dst")"
    local tmp="$dst.tmp.$$" current="$dst"
    if [[ ! -f $current ]]; then current=/dev/null; fi
    # hooks 由 Magpie Library 插件（dotfiles-claude）、rtk 等管理，合并时保留本机已有 hooks
    if ! jq -n --slurpfile current "$current" --slurpfile template "$src" '
        ($current[0] // {}) as $l | ($template[0] // {}) as $r |
        ($l * $r) | .hooks = (($l.hooks // {}) as $lh | ($r.hooks // {}) as $rh |
            reduce (($lh + $rh) | keys[]) as $k ({}; .[$k] = (($rh[$k] // []) + (($lh[$k] // []) - ($rh[$k] // []))))) |
        if .hooks == {} then del(.hooks) else . end
    ' > "$tmp"; then
        rm -f "$tmp"
        log "error   $dst 不是合法 JSON，修正后重跑"
        return 1
    fi
    mv "$tmp" "$dst"
    log "merged  $dst"
}

# rex skill setup 追加的 SessionStart hook 与 dotfiles-claude 的 rex-session-start.sh 跑同一条命令，留着会把 Rex 说明注入两遍。
drop_rex_session_hook() {
    local dst="$HOME/.claude/settings.json" tmp
    [[ -f $dst ]] || return 0
    tmp="$dst.tmp.$$"
    if jq 'if .hooks.SessionStart then .hooks.SessionStart |= map(select(any(.hooks[]?; (.command // "") | contains("rex __internal session-start")) | not)) else . end' "$dst" > "$tmp"; then
        mv "$tmp" "$dst"
    else
        rm -f "$tmp"
    fi
}

# 仓库里删除或迁移到 Magpie 插件的条目：清掉本脚本以前建的、本次不再建的指回 ai/ 的链接
prune_links() {
    local dir entry keep
    for dir in "$HOME/.claude/rules" "$HOME/.claude/hooks" "$HOME/.claude/agents" "$HOME/.claude/skills" \
        "$HOME/.agents/skills" "$HOME/.agents/plugins" "$HOME/.config/opencode/skills" "$HOME/.local/bin"; do
        [[ -d $dir ]] || continue
        for entry in "$dir"/*; do
            [[ -L $entry && $(readlink "$entry") == "$AI/"* ]] || continue
            keep=false
            for l in "${linked[@]}"; do [[ $l == "$entry" ]] && { keep=true; break; }; done
            if ! $keep; then
                remove_path "$entry"
                log "pruned  $entry"
            fi
        done
    done
}

# 没有 Magpie（典型是云端 Linux）时直接把仓库共享技能、指令与 hooks 部署到 Claude Code。
# 有 Magpie 时仍由 Magpie Library 统一分发，不在这里重复链接。
write_managed_block() {
    local src=$1 dst=$2 tmp
    mkdir -p "$(dirname "$dst")"
    tmp="$dst.tmp.$$"
    {
        if [[ -f $dst ]]; then
            awk '
                /^<!-- magpie:begin([[:space:]]|-->|$)/ { skip = 1; next }
                skip && /^<!-- magpie:end[[:space:]]*-->$/ { skip = 0; next }
                skip { next }
                { print }
            ' "$dst"
        fi
        printf '<!-- magpie:begin -->\n'
        cat "$src"
        [[ -n $(tail -c 1 "$src" 2>/dev/null) ]] && printf '\n'
        printf '<!-- magpie:end -->\n'
    } > "$tmp"
    mv "$tmp" "$dst"
    log "wrote   ${dst}（共享指令区块）"
}

merge_claude_hooks() {
    local dst="$HOME/.claude/settings.json" src="$AI/claude/hooks/hooks.json" tmp
    [[ -f $src ]] || return 0
    mkdir -p "$(dirname "$dst")"
    local current="$dst"
    [[ -f $current ]] || current=/dev/null
    tmp="$dst.tmp.$$"
    if ! jq -n --slurpfile cur "$current" --slurpfile tpl "$src" --arg root "$AI/claude" '
        ($cur[0] // {}) as $c |
        ($tpl[0].hooks // {}) as $th |
        ($th | map_values(map(.hooks |= map(.command |= gsub("\\$\\{CLAUDE_PLUGIN_ROOT\\}"; $root))))) as $new |
        ($c.hooks // {}) as $lh |
        $c | .hooks = (
            reduce ($new | keys[]) as $k ($lh;
                .[$k] = (
                    ((.[$k] // []) as $old |
                     ($new[$k] | map(.hooks[]?.command) | flatten) as $newcmds |
                     ($old | map(select(. as $e |
                        ((($e.hooks // []) | map(.command)) as $cmds |
                         any($cmds[]; . as $x | ($newcmds | index($x)) != null)) | not))) + $new[$k])
                )
            )
        )
    ' > "$tmp"; then
        rm -f "$tmp"
        log "error   $dst hooks 合并失败"
        return 1
    fi
    mv "$tmp" "$dst"
    log "merged  ${dst}（共享 hooks）"
}

link_shared_ai() {
    local skill agent
    for skill in "$AI"/skills/*/; do
        [[ -f $skill/SKILL.md ]] || continue
        link "${skill%/}" "$HOME/.claude/skills/$(basename "$skill")"
    done
    for agent in "$AI"/claude/agents/*.md; do
        [[ -f $agent ]] || continue
        link "$agent" "$HOME/.claude/agents/$(basename "$agent")"
    done
    write_managed_block "$AI/AGENTS.md" "$HOME/.claude/CLAUDE.md"
    merge_claude_hooks
}

main() {
    # Claude Code statusline（agents 与 hooks 由 Magpie Library 插件 dotfiles-claude 管理）
    link "$AI/claude/statusline-command.sh" "$HOME/.claude/statusline-command.sh"

    # 跨端共享 CLI 脚本进入 ~/.local/bin（$PATH）
    link "$AI/skills/op-session/scripts/opx" "$HOME/.local/bin/opx"
    link "$AI/skills/worktree-done/scripts/wt-flow" "$HOME/.local/bin/wt-flow"
    link "$AI/skills/magpie-route/scripts/route-check" "$HOME/.local/bin/route-check"

    # opencode 配置
    link "$AI/opencode/opencode.jsonc" "$HOME/.config/opencode/opencode.jsonc"
    link "$AI/opencode/tui.json" "$HOME/.config/opencode/tui.json"

    # 没有 Magpie 的环境直接部署共享技能、指令和 hooks
    if command -v magpie >/dev/null 2>&1; then
        :
    else
        link_shared_ai
    fi

    prune_links

    # Claude Code 设置
    merge_claude_settings "$AI/claude/settings.json" "$HOME/.claude/settings.json"

    # 第三方 skill：Rex 自带安装器
    if command -v rex >/dev/null 2>&1; then
        rex skill setup --agent claude --agent opencode >/dev/null
        drop_rex_session_hook
        log "rex     skill setup"
    fi

    # 公开仓库：链接文件在 ~ 里编辑后提交，先过 gitleaks
    if command -v pre-commit >/dev/null 2>&1; then
        (cd "$DOTFILES_ROOT" && pre-commit install >/dev/null)
        log "hook    pre-commit (gitleaks)"
    fi

    log ""
    log "MCP 的 key / token 按 config/zsh/zsh_secrets.template 在 ~/.zsh_secrets 填写"
    if command -v magpie >/dev/null 2>&1; then
        log "个人技能与 Claude 插件由 Magpie Library 接管："
        log "  magpie library plugin import StringKe/dotfiles dotfiles-skills"
        log "  magpie library plugin import StringKe/dotfiles dotfiles-claude agents=claude"
        log "  后续更新：magpie library plugin update dotfiles-skills && magpie library plugin update dotfiles-claude"
    else
        log "未检测到 magpie：已直接链接共享技能、子代理与 hooks，共享指令写入 ~/.claude/CLAUDE.md"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
