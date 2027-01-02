#!/usr/bin/env bash
# [TOOL] 安装 SSH ControlMaster 多路复用模板
#
# 把 config/ssh/controlmaster.conf 装到 ~/.ssh/config.d/dotfiles-controlmaster.conf，
# 并在 ~/.ssh/config 顶部加 `Include ~/.ssh/config.d/*.conf`（已存在则跳过）。
# 只新增 Include 与被管理的 config.d 文件，不改动已有 Host 块。
#
# 用法:
#   bin/install-ssh-config.sh
#   bin/install-ssh-config.sh --dry-run

set -euo pipefail

DOTFILES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$DOTFILES_ROOT/config/ssh/controlmaster.conf"
CONFIG_DIR="$HOME/.ssh"
DROPIN_DIR="$CONFIG_DIR/config.d"
DROPIN="$DROPIN_DIR/dotfiles-controlmaster.conf"
SSH_CONFIG="$CONFIG_DIR/config"
INCLUDE_LINE="Include ~/.ssh/config.d/*.conf"
DRY_RUN=false

log() { printf '  %s\n' "$*"; }

case "${1:-}" in
    --dry-run) DRY_RUN=true ;;
    -h|--help|help)
        sed -n '2,10p' "$0"
        exit 0
        ;;
    "") ;;
    *) printf 'ERROR: 未知参数: %s\n' "$1" >&2; exit 1 ;;
esac

[[ -f $SRC ]] || { printf 'ERROR: 缺少模板 %s\n' "$SRC" >&2; exit 1; }

if $DRY_RUN; then
    log "[dry-run] 写入 $DROPIN"
    log "[dry-run] 确保 $SSH_CONFIG 顶部包含: $INCLUDE_LINE"
    exit 0
fi

umask 077
mkdir -p "$DROPIN_DIR"
chmod 700 "$CONFIG_DIR"

if [[ -f $DROPIN ]] && cmp -s "$SRC" "$DROPIN"; then
    log "ok      $DROPIN"
else
    cp "$SRC" "$DROPIN"
    chmod 600 "$DROPIN"
    log "wrote   $DROPIN"
fi

if [[ ! -f $SSH_CONFIG ]]; then
    printf '%s\n' "$INCLUDE_LINE" >| "$SSH_CONFIG"
    chmod 600 "$SSH_CONFIG"
    log "wrote   $SSH_CONFIG"
elif grep -qxF "$INCLUDE_LINE" "$SSH_CONFIG"; then
    log "ok      $SSH_CONFIG 已包含 Include"
else
    tmp="$SSH_CONFIG.tmp.$$"
    { printf '%s\n\n' "$INCLUDE_LINE"; cat "$SSH_CONFIG"; } >| "$tmp"
    mv "$tmp" "$SSH_CONFIG"
    chmod 600 "$SSH_CONFIG"
    log "updated ${SSH_CONFIG}（顶部加入 Include）"
fi

log "在 ~/.ssh/config 里补上各主机的 Host 块（地址 / User / IdentityFile），示例见 config/ssh/config.example"
log "验证: ssh -G devbox-dxb | grep -E '^(controlmaster|controlpath|controlpersist) '"
