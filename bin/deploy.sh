#!/usr/bin/env bash
# [TOOL - DEPLOY ONLY] dotfiles 部署脚本
#
# 此脚本只读仓库（部署的模板在 config/），只写用户 home。绝不向仓库内写文件。
# 任何运行此脚本的 AI 不得 git add / 不得在仓库新建文件 / 不得修改仓库现有文件。
#
# 用法:
#   bin/deploy.sh init <STORAGE_ROOT>    首次部署或重配（STORAGE_ROOT 是绝对路径）
#   bin/deploy.sh sync                   同步 zsh 入口与工具配置（沿用已部署的 STORAGE_ROOT）
#   bin/deploy.sh check                  验证部署状态

set -euo pipefail

DOTFILES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_ROOT="$DOTFILES_ROOT/config"
# 测试可用 DOTFILES_PLATFORM 覆盖平台探测
PLATFORM="${DOTFILES_PLATFORM:-$(uname -s)}"

log() { printf '  %s\n' "$*"; }
err() { printf 'ERROR: %s\n' "$*" >&2; }

usage() {
    cat <<EOF
用法:
  bin/deploy.sh init <STORAGE_ROOT>
      首次部署或重配。STORAGE_ROOT 必须是绝对路径（如 /Volumes/Storage 或 \$HOME）。
      在 sync 的基础上再覆盖 ~/.config/mise/config.toml，合并 VS Code 设置，
      给 ~/.gitconfig 加 [include]，首次创建 ~/.zsh_secrets 与 Languages 目录。

  bin/deploy.sh sync
      覆盖 zsh 入口、~/.zsh/init.zsh、Rex 与 btop 主题、infat 配置；
      其余工具配置仅当不存在时部署，与仓库不同时提示。
      STORAGE_ROOT 从已部署的 ~/.zshenv 读取；不动 mise 配置。
      ~/.gitconfig 的 [include] 还指向旧位置 git/config 时，原位改到 config/git/config。

  bin/deploy.sh check
      验证部署状态：缺失文件、残留占位符、AI 配置链接与 MCP、~/.zsh_secrets 权限。

完整安装（brew bundle / zimfw / mise / AI CLI 等）用 bin/setup.sh，它会调用本脚本。
EOF
}

# sed 替换串里 & | \ 有特殊含义
check_sed_safe() {
    local name=$1 value=$2
    if [[ $value == *'&'* || $value == *'|'* || $value == *'\'* ]]; then
        err "$name 含 & | 或 \\，无法安全替换：$value"
        exit 1
    fi
}

deploy_template() {
    local src=$1 dst=$2 storage_root=$3
    check_sed_safe STORAGE_ROOT "$storage_root"
    check_sed_safe DOTFILES_ROOT "$DOTFILES_ROOT"
    mkdir -p "$(dirname "$dst")"
    sed -e "s|__STORAGE_ROOT__|$storage_root|g" \
        -e "s|__DOTFILES_ROOT__|$DOTFILES_ROOT|g" \
        "$CONFIG_ROOT/$src" >| "$dst"
    log "wrote   $dst"
}

deploy_copy() {
    local src=$1 dst=$2
    mkdir -p "$(dirname "$dst")"
    cp "$CONFIG_ROOT/$src" "$dst"
    log "wrote   $dst"
}

deploy_if_absent() {
    local src=$1 dst=$2
    if [[ -f $dst ]]; then
        if cmp -s "$CONFIG_ROOT/$src" "$dst"; then
            log "ok      $dst"
        else
            log "differs ${dst}（与仓库不同；要用仓库版先 trash 再跑 sync）"
        fi
        return
    fi
    mkdir -p "$(dirname "$dst")"
    cp "$CONFIG_ROOT/$src" "$dst"
    log "wrote   $dst"
}

deploy_zsh() {
    local storage_root=$1
    deploy_template zsh/zshenv "$HOME/.zshenv" "$storage_root"
    deploy_copy zsh/zshrc    "$HOME/.zshrc"
    deploy_copy zsh/zprofile "$HOME/.zprofile"
    deploy_copy zsh/zimrc    "$HOME/.zimrc"
    deploy_copy zsh/init.zsh "$HOME/.zsh/init.zsh"
}

deploy_tool_configs() {
    # 每次覆盖：主题文件与 infat（之后跑 bin/apply-file-associations.sh）
    deploy_copy btop/themes/github_light_colorblind.theme "$HOME/.config/btop/themes/github_light_colorblind.theme"
    if [[ $PLATFORM == Darwin ]]; then
        deploy_copy "rex/themes/GitHub Light Colorblind" "$HOME/.config/rex/themes/GitHub Light Colorblind"
        deploy_copy infat/config.toml "$HOME/.config/infat/config.toml"
    else
        log "skip    Rex 主题与 infat（macOS 专属）"
    fi

    # 仅当不存在时部署，避免覆盖本机自定义
    deploy_if_absent starship/starship.toml "$HOME/.config/starship.toml"
    deploy_if_absent ripgrep/config         "$HOME/.config/ripgrep/config"
    deploy_if_absent yazi/keymap.toml       "$HOME/.config/yazi/keymap.toml"
    deploy_if_absent yazi/theme.toml        "$HOME/.config/yazi/theme.toml"
    deploy_if_absent atuin/config.toml      "$HOME/.config/atuin/config.toml"
    deploy_if_absent btop/btop.conf         "$HOME/.config/btop/btop.conf"
    deploy_if_absent bat/config             "$HOME/.config/bat/config"
    deploy_if_absent git/ignore             "$HOME/.config/git/ignore"
}

deploy_vscode_settings() {
    local src="$CONFIG_ROOT/vscode/settings.json"
    local dst
    if [[ $PLATFORM == Darwin ]]; then
        dst="$HOME/Library/Application Support/Code/User/settings.json"
        if [[ ! -d "/Applications/Visual Studio Code.app" ]]; then
            log "skip    VS Code 设置（未安装 VS Code）"
            return
        fi
    else
        dst="${XDG_CONFIG_HOME:-$HOME/.config}/Code/User/settings.json"
        if ! command -v code >/dev/null 2>&1 && [[ ! -d ${XDG_CONFIG_HOME:-$HOME/.config}/Code ]]; then
            log "skip    VS Code 设置（未安装 VS Code）"
            return
        fi
    fi
    mkdir -p "$(dirname "$dst")"
    if [[ ! -f $dst ]]; then
        cp "$src" "$dst"
        log "wrote   $dst"
        return
    fi
    # 深合并：本地字段保留，仓库同名 key 覆盖。本机文件含 JSONC 注释时 jq 解析失败，列出要手工同步的键
    local tmp="$dst.tmp.$$"
    if jq -s '(.[0] // {}) * (.[1] // {})' "$dst" "$src" > "$tmp"; then
        mv "$tmp" "$dst"
        log "merged  $dst"
    else
        rm -f "$tmp"
        log "warn    $dst 不是纯 JSON，未合并；手工同步这些键：$(jq -r 'keys | join(", ")' "$src")"
    fi
}

# 早先部署的机器引用的是 git/config：原位改到 config/git/config，[include] 留在本机覆盖项之前
relocate_gitconfig_include() {
    local old="$DOTFILES_ROOT/git/config"
    git config --global --get-all include.path 2>/dev/null | grep -qxF "$old" || return 0
    git config --global --fixed-value --replace-all include.path "$CONFIG_ROOT/git/config" "$old"
    log "moved   ~/.gitconfig [include] -> $CONFIG_ROOT/git/config"
}

setup_gitconfig() {
    local include_path="$CONFIG_ROOT/git/config"
    local gitconfig="$HOME/.gitconfig"
    if [[ ! -f $gitconfig ]]; then
        cat >| "$gitconfig" <<EOF
# [user] 由 git config --global user.name/email/signingkey 单独设置
[include]
	path = $include_path
EOF
        log "created ~/.gitconfig with [include]"
        return
    fi
    if grep -qF "path = $include_path" "$gitconfig"; then
        log "ok      ~/.gitconfig ([include] 已指向仓库 config/git/config)"
    else
        cat >> "$gitconfig" <<EOF

[include]
	path = $include_path
EOF
        log "appended [include] -> $include_path"
    fi
}

# Linux 上仓库 config/git/config 里的 macOS 绝对路径（1Password 签名程序、Homebrew gh）不可用，
# 在本机 ~/.gitconfig 写覆盖项，[include] 的通用规则保持不变。
apply_linux_git_overrides() {
    [[ $PLATFORM == Linux ]] || return 0
    git config --global gpg.ssh.program ssh-keygen
    local host
    for host in github.com gist.github.com; do
        git config --global --unset-all "credential.https://$host.helper" 2>/dev/null || true
        git config --global --add "credential.https://$host.helper" ""
        git config --global --add "credential.https://$host.helper" "!gh auth git-credential"
    done
    log "linux   ~/.gitconfig 覆盖 gpg.ssh.program=ssh-keygen 与 gh credential helper"
}

cmd_init() {
    local storage_root="${1:-}"
    [[ -z $storage_root ]] && { err "缺少 STORAGE_ROOT"; usage; exit 1; }
    [[ $storage_root != /* ]] && { err "STORAGE_ROOT 必须是绝对路径，收到 $storage_root"; exit 1; }
    [[ $storage_root == *'$'* || $storage_root == *'~'* ]] && { err "STORAGE_ROOT 不接受 \$ 或 ~，请展开为字面路径"; exit 1; }

    log "DOTFILES_ROOT = $DOTFILES_ROOT"
    log "STORAGE_ROOT  = $storage_root"
    log ""

    deploy_zsh "$storage_root"
    deploy_template mise/mise_config.toml "$HOME/.config/mise/config.toml" "$storage_root"
    deploy_tool_configs
    deploy_vscode_settings
    relocate_gitconfig_include
    setup_gitconfig
    apply_linux_git_overrides

    if [[ ! -f $HOME/.zsh_secrets ]]; then
        cp "$CONFIG_ROOT/zsh/zsh_secrets.template" "$HOME/.zsh_secrets"
        chmod 600 "$HOME/.zsh_secrets"
        log "wrote   ~/.zsh_secrets（模板，编辑填入实际值）"
    else
        log "ok      ~/.zsh_secrets (exists)"
    fi

    mkdir -p \
        "$storage_root/Code/SelfCode" \
        "$storage_root/Languages/cli/zoxide" \
        "$storage_root/Languages/cli/atuin" \
        "$storage_root/Languages/cli/helm" \
        "$storage_root/Languages/cli/starship" \
        "$storage_root/Languages/mise/data" \
        "$storage_root/Languages/mise/cache" \
        "$storage_root/Languages/go" \
        "$storage_root/Languages/rust/rustup" \
        "$storage_root/Languages/rust/cargo" \
        "$storage_root/Languages/nodejs/npm-cache" \
        "$storage_root/Languages/nodejs/npm-global" \
        "$storage_root/Languages/nodejs/pnpm-global" \
        "$storage_root/Languages/nodejs/pnpm-store" \
        "$storage_root/Languages/nodejs/yarn-global" \
        "$storage_root/Languages/nodejs/node-gyp" \
        "$storage_root/Languages/bun" \
        "$storage_root/Languages/deno" \
        "$storage_root/Languages/java/gradle" \
        "$storage_root/Languages/java/maven" \
        "$storage_root/Languages/python/pip-cache" \
        "$storage_root/Languages/python/pipx/bin" \
        "$storage_root/Languages/python/uv/cache" \
        "$storage_root/Languages/python/uv/python" \
        "$storage_root/Languages/python/uv/tools" \
        "$storage_root/Languages/python/uv/bin" \
        "$storage_root/Languages/python/huggingface" \
        "$storage_root/Languages/php/composer"
    log "ensured $storage_root/{Code/SelfCode, Languages/*}"

    log ""
    log "deploy 完成。"
}

cmd_sync() {
    local storage_root
    storage_root=$(sed -n 's|^export CODE_LANGUAGES_HOME="\(.*\)/Languages"$|\1|p' "$HOME/.zshenv" 2>/dev/null || true)
    [[ -z $storage_root ]] && { err "读不到 ~/.zshenv 里的 CODE_LANGUAGES_HOME，先跑 init <STORAGE_ROOT>"; exit 1; }

    deploy_zsh "$storage_root"
    deploy_tool_configs
    relocate_gitconfig_include
    apply_linux_git_overrides
    log "重开终端或 exec zsh 生效"
}

magpie_block_matches() {
    awk '
        NR == FNR { source[++lines] = $0; next }
        /^<!-- magpie:begin([[:space:]]|-->|$)/ { begins++; inside = 1; next }
        /^<!-- magpie:end[[:space:]]*-->$/ {
            ends++
            if (!inside || matched != lines) bad = 1
            inside = 0
            next
        }
        inside && matched < lines { if ($0 != source[++matched]) bad = 1 }
        END { exit !(begins == 1 && ends == 1 && matched == lines && !bad) }
    ' "$1" "$2"
}

check_magpie_library() {
    local config_dir=${XDG_CONFIG_HOME:-$HOME/.config}
    local library="$config_dir/magpie/library.json"
    local source="$DOTFILES_ROOT/ai/AGENTS.md" linked agents agent file checked=0 failed=0
    local claude_dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude} codex_dir=${CODEX_HOME:-$HOME/.codex}
    local opencode_dir=${OPENCODE_CONFIG_DIR:-$config_dir/opencode}

    if ! linked=$(jq -er '.instructions.active as $id | .instructions.sets[] | select(.id == $id) | .file' "$library" 2>/dev/null) ||
        [[ ! -s $source || ! $source -ef $linked ]]; then
        log "FAIL   Magpie Library 的活动指令组未引用 $source"
        return 1
    fi
    if ! agents=$(jq -er '.instructions.agents | select(length > 0) | .[]' "$library" 2>/dev/null); then
        log "FAIL   Magpie Library 的活动指令组未选客户端"
        return 1
    fi

    while IFS= read -r agent; do
        case "$agent" in
            claude) file="$claude_dir/CLAUDE.md" ;;
            codex)
                file="$codex_dir/AGENTS.md"
                if [[ -s $codex_dir/AGENTS.override.md ]]; then file="$codex_dir/AGENTS.override.md"; fi
                ;;
            agy|antigravity) file="$HOME/.gemini/config/GEMINI.md" ;;
            opencode) file="$opencode_dir/AGENTS.md" ;;
            cursor) file="$HOME/.cursor/rules/magpie.mdc" ;;
            copilot) file="${COPILOT_HOME:-$HOME/.copilot}/copilot-instructions.md" ;;
            goose) file="$config_dir/goose/.goosehints" ;;
            grok) file="${GROK_HOME:-$HOME/.grok}/AGENTS.md" ;;
            *) log "SKIP   $agent 的指令路径请在 Magpie Library 核对"; continue ;;
        esac
        checked=$((checked + 1))
        if [[ -f $file ]] && magpie_block_matches "$source" "$file"; then
            log "OK     $agent  $file 中的指令与源一致，且只有一个 Magpie 区块"
        else
            log "FAIL   $agent  $file 的区块缺失、重复或过期（运行 magpie library sync）"
            failed=1
        fi
    done <<< "$agents"

    if (( checked == 0 )); then
        log "FAIL   未核到部署检查支持的 Magpie 指令客户端"
        return 1
    fi
    return "$failed"
}

check_ai_fallback() {
    local failed=0 source="$DOTFILES_ROOT/ai/AGENTS.md" skill dir
    if [[ -f $HOME/.claude/CLAUDE.md ]] && magpie_block_matches "$source" "$HOME/.claude/CLAUDE.md"; then
        log "OK     ~/.claude/CLAUDE.md 中的共享指令与源一致（无 Magpie 直接部署）"
    else
        log "FAIL   ~/.claude/CLAUDE.md 缺少与 ai/AGENTS.md 一致的共享指令区块（跑 bin/setup-ai.sh）"
        failed=1
    fi
    for skill in "$DOTFILES_ROOT"/ai/skills/*/; do
        [[ -f $skill/SKILL.md ]] || continue
        dir="$HOME/.claude/skills/$(basename "$skill")"
        [[ -L $dir && $(readlink "$dir") == "$DOTFILES_ROOT/ai/skills/$(basename "$skill")" ]] || {
            log "FAIL   $dir 未链接到仓库共享技能（跑 bin/setup-ai.sh）"
            failed=1
        }
    done
    return "$failed"
}

cmd_check() {
    local errors=0
    check_file() {
        local f=$1 desc=$2
        if [[ -f $f ]]; then
            log "OK     $f ($desc)"
        else
            log "MISS   $f ($desc)"
            errors=$((errors + 1))
        fi
    }
    check_file "$HOME/.zshenv"                "环境变量"
    check_file "$HOME/.zshrc"                 "zimfw 引导"
    check_file "$HOME/.zprofile"              "登录 shell"
    check_file "$HOME/.zimrc"                 "zim 模块列表"
    check_file "$HOME/.zsh/init.zsh"          "交互式配置"
    check_file "$HOME/.config/mise/config.toml" "mise 全局配置"
    check_file "$HOME/.gitconfig"             "git 主配置"
    if [[ $PLATFORM == Darwin ]]; then
        check_file "$HOME/.config/rex/themes/GitHub Light Colorblind" "Rex 主题"
        check_file "$HOME/.config/infat/config.toml" "文件关联"
    fi
    check_file "$HOME/.zsh_secrets"           "密钥"

    if grep -qE '__STORAGE_ROOT__|__DOTFILES_ROOT__' "$HOME/.zshenv" 2>/dev/null; then
        log "FAIL   ~/.zshenv 含未替换的占位符"
        errors=$((errors + 1))
    fi
    if grep -q '__STORAGE_ROOT__' "$HOME/.config/mise/config.toml" 2>/dev/null; then
        log "FAIL   ~/.config/mise/config.toml 含未替换的占位符"
        errors=$((errors + 1))
    fi
    local secret_mode=""
    if [[ -f $HOME/.zsh_secrets ]]; then
        # GNU stat 与 BSD stat 参数不同，两种都试
        secret_mode=$(stat -c %a "$HOME/.zsh_secrets" 2>/dev/null || stat -f %Lp "$HOME/.zsh_secrets" 2>/dev/null || true)
    fi
    if [[ -f $HOME/.zsh_secrets && $secret_mode != 600 ]]; then
        log "FAIL   ~/.zsh_secrets 权限不是 600"
        errors=$((errors + 1))
    fi
    if [[ -f $HOME/.gitconfig ]] && ! grep -qF "path = $CONFIG_ROOT/git/config" "$HOME/.gitconfig"; then
        log "WARN   ~/.gitconfig 未通过 [include] 引用 $CONFIG_ROOT/git/config"
    fi

    # AI 配置（bin/setup-ai.sh 负责部署）；bin/setup.sh 记录的模块里没有 ai 时跳过
    local modules="$HOME/.config/dotfiles/modules"
    if [[ ! -f $modules ]] || grep -qx ai "$modules"; then
        if [[ -f ${XDG_CONFIG_HOME:-$HOME/.config}/magpie/library.json ]] || command -v magpie >/dev/null 2>&1; then
            if ! check_magpie_library; then errors=$((errors + 1)); fi
        else
            if ! check_ai_fallback; then errors=$((errors + 1)); fi
        fi
        if command -v magpie >/dev/null 2>&1; then
            if [[ -f $HOME/.claude.json ]] && jq -e '.mcpServers | has("magpie")' "$HOME/.claude.json" >/dev/null; then
                log "OK     ~/.claude.json 有 magpie 的 MCP 入口"
            else
                log "FAIL   ~/.claude.json 没有 magpie 的 MCP 入口（跑 magpie library sync）"
                errors=$((errors + 1))
            fi
        else
            log "skip   Magpie 未安装，跳过 MCP 入口检查"
        fi
        if [[ -f $DOTFILES_ROOT/tests/check_ai_docs.py ]]; then
            if python3 "$DOTFILES_ROOT/tests/check_ai_docs.py" >/dev/null; then
                log "OK     AI 文档与常驻预算静态检查通过"
            else
                log "FAIL   AI 文档与常驻预算静态检查未通过（运行 python3 $DOTFILES_ROOT/tests/check_ai_docs.py）"
                errors=$((errors + 1))
            fi
        fi
        if command -v magpie >/dev/null 2>&1 && [[ -x $DOTFILES_ROOT/ai/skills/magpie-route/scripts/route-check ]]; then
            if "$DOTFILES_ROOT/ai/skills/magpie-route/scripts/route-check" --static >/dev/null; then
                log "OK     Magpie 路由与网关静态不变量检查通过"
            else
                log "FAIL   Magpie 路由与网关静态检查未通过（运行 route-check --static）"
                errors=$((errors + 1))
            fi
        fi
    fi

    log ""
    if (( errors == 0 )); then
        log "PASS   all checks"
    else
        log "FAIL   $errors checks"
        exit 1
    fi
}

case "${1:-}" in
    init)  shift; cmd_init "$@" ;;
    sync)  cmd_sync ;;
    check) cmd_check ;;
    -h|--help|help|"") usage; [[ -z ${1:-} ]] && exit 1 || exit 0 ;;
    *) err "未知子命令: $1"; usage; exit 1 ;;
esac
