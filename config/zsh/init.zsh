# ============================================================
# [TEMPLATE] zsh/init.zsh - 交互式 shell 全部配置
#
# 部署目标: ~/.zsh/init.zsh（bin/deploy.sh init / sync 复制），由 ~/.zshrc 末尾 source。
# 别名 / 函数 / 工具激活 / fzf-tab zstyle / prompt 全在此。
# ============================================================

(( $+functions[_prof] )) && _prof "init.zsh start"

# ============================================================
# OrbStack 补全（bin 已在 zshenv PATH，不 source 其 init，避免重复改 PATH）
# ============================================================
if [[ -d ~/.orbstack/shell/completions/zsh ]]; then
    fpath=(~/.orbstack/shell/completions/zsh $fpath)
fi
(( $+functions[_prof] )) && _prof "OrbStack"

# ============================================================
# mise - 运行时版本管理器（全局默认）
# ============================================================
if command -v mise &>/dev/null; then
    eval "$(mise activate zsh)"
fi
(( $+functions[_prof] )) && _prof "mise activate"

# ============================================================
# fzf - 模糊搜索（键绑定：CTRL-T / CTRL-R / ALT-C）
# 注意：fzf-tab（Tab 补全 UI）由 zimrc 中的 zmodule Aloxaf/fzf-tab 加载，
#   此处 fzf --zsh 提供的是额外的键绑定和 ** glob 展开，两者互补不冲突。
# fzf 不设 --color hex：默认走终端 ANSI 16 色，由终端主题渲染
# （Rex 用 rex/themes 的 GitHub Light Colorblind 时为色盲友好配色）。
# ============================================================
if command -v fzf &>/dev/null; then
    source <(fzf --zsh)
fi
(( $+functions[_prof] )) && _prof "fzf --zsh"

# ============================================================
# Atuin - 历史搜索（替换 CTRL-R）
# ============================================================
if command -v atuin &>/dev/null; then
    eval "$(atuin init zsh)"
fi
(( $+functions[_prof] )) && _prof "atuin init"

# ============================================================
# Zoxide - 智能目录跳转（`cd` 替换为 zoxide）
# ============================================================
# Claude Code 下不接管 cd：目录不存在时会静默跳到历史里的同名目录。
if command -v zoxide &>/dev/null && [[ -z $CLAUDECODE ]]; then
    eval "$(zoxide init zsh --cmd cd)"
fi
(( $+functions[_prof] )) && _prof "zoxide init"

# ============================================================
# direnv - 目录级环境变量管理
# 自定义为 chpwd-only：避免 direnv 官方 hook 同时挂 precmd 导致每次命令
# 都跑 `direnv export zsh`（265ms fork）。代价：编辑 .envrc 后需 `cd .` 重触发。
# 启动时仅在当前目录链上有 .envrc/.env 才跑一次（避免无谓 fork）。
# ============================================================
if command -v direnv &>/dev/null; then
    [[ -z $NO_COLOR && -z $DIRENV_LOG_FORMAT ]] && export DIRENV_LOG_FORMAT=$'\E[2mdirenv: %s\E[0m'
    _direnv_hook() {
        trap -- '' SIGINT
        eval "$(direnv export zsh)"
        trap - SIGINT
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook chpwd _direnv_hook
    # 启动时检查当前目录链是否需要加载 envrc（避免 home 等无 envrc 目录被 fork）
    () {
        local dir=$PWD
        while [[ $dir != / && -n $dir ]]; do
            [[ -f $dir/.envrc || -f $dir/.env ]] && { _direnv_hook; return }
            dir=${dir:h}
        done
    }
fi
(( $+functions[_prof] )) && _prof "direnv hook (chpwd-only)"

# ============================================================
# fzf-tab 样式配置
# （zstyle 在模块加载后设置同样生效，fzf-tab 调用时读取）
# ============================================================
zstyle ':fzf-tab:*' fzf-flags '--height=50%' '--layout=reverse' '--border=rounded' '--info=inline'
zstyle ':fzf-tab:*' switch-group '<' '>'
zstyle ':fzf-tab:complete:(cd|z|__zoxide_z):*' fzf-preview \
    'eza --tree --level=2 --color=always $realpath 2>/dev/null || ls -la $realpath'
zstyle ':fzf-tab:complete:(kubectl|k):*' fzf-flags \
    '--height=60%' '--layout=reverse' '--border=rounded' '--info=inline'

# ============================================================
# kubectl - 补全 + 别名
# ============================================================
if command -v kubectl &>/dev/null; then
    alias k='kubectl'
    compdef k=kubectl

    if command -v kubectx &>/dev/null; then alias kctx='kubectx'; fi
    if command -v kubens  &>/dev/null; then alias kns='kubens';   fi

    # --- get ---
    alias kg='kubectl get'
    alias kgp='kubectl get pods -o wide'
    alias kgn='kubectl get nodes -o wide'
    alias kgs='kubectl get svc'
    alias kgd='kubectl get deploy'
    alias kging='kubectl get ingress'
    alias kgcm='kubectl get cm'
    alias kgsec='kubectl get secret'
    alias kgns='kubectl get ns'
    alias kgall='kubectl get all'
    alias kgpw='kubectl get pods -o wide -w'
    alias kgdw='kubectl get deploy -w'

    # --- describe ---
    alias kd='kubectl describe'
    alias kdp='kubectl describe pod'
    alias kdn='kubectl describe node'

    # --- logs ---
    alias kl='kubectl logs'
    alias klf='kubectl logs -f'
    alias klfa='kubectl logs -f --all-containers=true'

    # --- exec / run ---
    alias ke='kubectl exec -it'

    # --- apply / delete ---
    alias kaf='kubectl apply -f'
    alias kdf='kubectl delete -f'

    # --- context / namespace ---
    alias kgctx='kubectl config get-contexts'
    alias kuse='kubectl config use-context'
    alias kbn='kubectl config set-context --current --namespace'
fi

# ============================================================
# 别名
# ============================================================
# eza - 现代 ls（--hyperlink 启用 OSC 8）
if command -v eza &>/dev/null && [[ -z $CLAUDECODE ]]; then
    alias ls='eza --hyperlink --icons --group-directories-first'
    alias ll='eza -la --hyperlink --icons --group-directories-first'
    alias lt='eza --tree --hyperlink --icons --group-directories-first'
fi

# bat - 语法高亮（Ubuntu 的 apt 包二进制叫 batcat）
if ! command -v bat &>/dev/null && command -v batcat &>/dev/null; then
    alias bat='batcat'
fi

# fd - 文件搜索（Ubuntu 的 apt 包名是 fd-find，二进制叫 fdfind）
if command -v fd &>/dev/null; then
    alias fd='fd --hyperlink=auto'
elif command -v fdfind &>/dev/null; then
    alias fd='fdfind --hyperlink=auto'
fi

alias hh='atuin search -i'
alias lg='lazygit'

# 不带参数的 claude 默认跳过权限确认；带任何参数时原样透传。
claude() {
    if (( $# == 0 )); then
        command claude --dangerously-skip-permissions --allow-dangerously-skip-permissions
    else
        command claude "$@"
    fi
}

# AI CLI 自更新。安装器禁止改 ~/.zshrc。
aiupdate() {
    command claude update \
        && command opencode upgrade --method curl
}

# ============================================================
# rm -> trash 安全包装
# 真正删除: command rm -rf xxx
# ============================================================
if command -v trash &>/dev/null; then
    function rm() {
        local paths=()
        local dashdash=false force=false
        for arg in "$@"; do
            if $dashdash; then
                paths+=("$arg")
            elif [[ "$arg" == "--" ]]; then
                dashdash=true
            elif [[ "$arg" == --force || ( "$arg" == -[^-]* && "$arg" == *f* ) ]]; then
                force=true
            elif [[ "$arg" != -* ]]; then
                paths+=("$arg")
            fi
        done
        # -f：不存在的路径不报错
        if $force; then
            local p kept=()
            for p in "${paths[@]}"; do
                [[ -e $p || -L $p ]] && kept+=("$p")
            done
            paths=("${kept[@]}")
        fi
        (( ${#paths[@]} )) || return 0
        # trash 不认 --，以 - 开头的路径补成 ./-x，避免被当成选项
        command trash "${paths[@]/#-/./-}"
    }
fi

# ============================================================
# y - yazi 文件管理器（退出时切换到当前目录）
# ============================================================
function y() {
    local tmp="$(mktemp "${TMPDIR:-/tmp}/yazi-cwd.XXXXXX")" cwd
    yazi "$@" --cwd-file="$tmp"
    if cwd="$(command cat -- "$tmp")" && [[ -n "$cwd" ]] && [[ "$cwd" != "$PWD" ]]; then
        builtin cd -- "$cwd"
    fi
    command rm -f -- "$tmp"
}

# ============================================================
# Bun - 补全脚本
# ============================================================
if [[ -s "$BUN_INSTALL/_bun" ]]; then
    source "$BUN_INSTALL/_bun"
fi

# ============================================================
# Vite+：vp() 与补全。env 会把 node/npm shim 插到 PATH 最前，盖住 mise。
# ============================================================
if [[ -f $HOME/.vite-plus/env ]]; then
    source "$HOME/.vite-plus/env"
    path=(${path:#$HOME/.vite-plus/bin})
    path+=("$HOME/.vite-plus/bin")
    typeset -gU path
    export PATH
fi
(( $+functions[_prof] )) && _prof "Vite+"

# ============================================================
# Starship - 提示符（最后加载，接管 precmd）
# ============================================================
if command -v starship &>/dev/null; then
    eval "$(starship init zsh)"
fi
(( $+functions[_prof] )) && _prof "starship init (init.zsh DONE)"

# 仅输出 ~/.zsh_secrets 中定义的环境变量名，绝不打印密钥明文。
function list-secret-keys() {
    local f="${1:-$HOME/.zsh_secrets}"
    [[ -f $f ]] || { echo "list-secret-keys: 未找到 $f" >&2; return 1; }
    grep -E '^(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$f" \
        | sed -E 's/^export[[:space:]]+//; s/=.*//' \
        | sort -u
}

# Claude Code 的 Bash 工具从交互 shell 快照继承选项；AI 按 bash 习惯写 glob、`=` 与 `>`。
if [[ -n $CLAUDECODE ]]; then
    unsetopt NOMATCH EQUALS
    setopt CLOBBER
fi
