#!/usr/bin/env bash
set -euo pipefail

quiet=false
if [[ "${1:-}" == "--quiet" ]]; then
    quiet=true
elif [[ $# -gt 0 ]]; then
    echo "Usage: $0 [--quiet]" >&2
    exit 2
fi

config_dir="$HOME/.config/clash-ssh-proxy"
[[ -r "$config_dir/proxy-on.sh" ]] || {
    echo "Missing $config_dir/proxy-on.sh" >&2
    exit 1
}

caller_proxy_active=false
if [[ -n "${http_proxy:-}${HTTP_PROXY:-}${https_proxy:-}${HTTPS_PROXY:-}${all_proxy:-}${ALL_PROXY:-}" ]]; then
    caller_proxy_active=true
fi

# shellcheck disable=SC1091
. "$config_dir/proxy-on.sh"

port="${CLASH_SSH_PROXY##*:}"
if command -v ss >/dev/null 2>&1; then
    if listeners="$(ss -ltn 2>/dev/null)" && [[ -n "$listeners" ]]; then
        if grep -E "(^|[[:space:]])(0[.]0[.]0[.]0|[*]|\[::\]|:::):${port}([[:space:]]|$)" >/dev/null <<< "$listeners"; then
            if [[ "$quiet" == false ]]; then
                printf 'Warning: Clash SSH proxy port %s is bound to all interfaces (check sshd GatewayPorts)\n' "$port" >&2
            fi
        elif ! grep -E "(^|[[:space:]])(127[.]0[.]0[.]1|\[::ffff:127[.]0[.]0[.]1\]|::ffff:127[.]0[.]0[.]1):${port}([[:space:]]|$)" >/dev/null <<< "$listeners"; then
            if [[ "$quiet" == false ]]; then
                printf 'Clash SSH proxy tunnel is not listening on 127.0.0.1:%s\n' "$port" >&2
            fi
            exit 1
        fi
    fi
fi

health_urls=(
  'https://www.gstatic.com/generate_204'
  'https://cp.cloudflare.com/generate_204'
  'https://www.google.com/generate_204'
)

working_url=''
for health_url in "${health_urls[@]}"; do
    if curl -fsS -o /dev/null --connect-timeout 2 --max-time 4 \
      --noproxy '' -x "$CLASH_SSH_PROXY" "$health_url" 2>/dev/null; then
        working_url="$health_url"
        break
    fi
done

if [[ -z "$working_url" ]]; then
    if [[ "$quiet" == false ]]; then
        echo 'Clash SSH proxy unavailable: all health check endpoints failed' >&2
    fi
    exit 1
fi

if [[ "$quiet" == false ]]; then
    printf 'Clash SSH proxy OK: %s (via %s)\n' "$CLASH_SSH_PROXY" "$working_url"
    if [[ "$caller_proxy_active" == false ]]; then
        printf 'Note: proxy variables are currently disabled in your shell (run proxy_on to enable).\n'
    fi
fi
