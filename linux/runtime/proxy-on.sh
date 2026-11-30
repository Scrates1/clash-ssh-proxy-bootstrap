# shellcheck shell=sh
# Enable the account-wide proxy in the current shell.

_clash_ssh_config="$HOME/.config/clash-ssh-proxy/config.sh"
if [ ! -r "$_clash_ssh_config" ]; then
    echo "clash-ssh-proxy: missing $_clash_ssh_config" >&2
    unset _clash_ssh_config
    # shellcheck disable=SC2317
    return 1 2>/dev/null || exit 1
fi

# shellcheck disable=SC1090
. "$_clash_ssh_config"
unset _clash_ssh_config

: "${CLASH_SSH_NO_PROXY:=localhost,127.0.0.1,::1,[::1]}"

export CLASH_SSH_PROXY
export CLASH_SSH_NO_PROXY
export http_proxy="$CLASH_SSH_PROXY"
export https_proxy="$CLASH_SSH_PROXY"
export HTTP_PROXY="$CLASH_SSH_PROXY"
export HTTPS_PROXY="$CLASH_SSH_PROXY"
export ALL_PROXY="$CLASH_SSH_PROXY"
export all_proxy="$CLASH_SSH_PROXY"
export NO_PROXY="$CLASH_SSH_NO_PROXY"
export no_proxy="$CLASH_SSH_NO_PROXY"

# Opt supported Node.js releases into using HTTP_PROXY, HTTPS_PROXY, and
# NO_PROXY for native network requests. Older releases ignore this variable.
export NODE_USE_ENV_PROXY=1
