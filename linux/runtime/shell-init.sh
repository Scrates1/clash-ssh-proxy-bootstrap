# shellcheck shell=sh
# Shell integration for the account-wide Clash SSH reverse proxy.

proxy_on() {
    # shellcheck disable=SC1091
    . "$HOME/.config/clash-ssh-proxy/proxy-on.sh"
}
proxy_off() {
    # shellcheck disable=SC1091
    . "$HOME/.config/clash-ssh-proxy/proxy-off.sh"
}
proxy_status() {
    "$HOME/.config/clash-ssh-proxy/check-linux.sh"
}

proxy_on
