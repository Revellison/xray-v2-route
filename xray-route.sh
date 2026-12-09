#!/bin/sh
set -eu
usage() {
    cat <<'HELP'
xray-route.sh enable BRIDGE_IP [PUBLIC_PORT [PROXY_PORT]]
xray-route.sh enable     # reuse saved settings
xray-route.sh disable    # stop redirecting new connections, retain port guard
xray-route.sh remove     # delete the table, port guard and saved configuration
xray-route.sh status
Requires Linux, nft, flock and root. Use a dedicated PROXY listener port.
Rules are runtime-only. On boot restore rules before starting the listener.
HELP
}
fail() { echo "$*" >&2; exit 1; }
case ${1:-help} in
    help|-h|--help) usage; exit 0 ;;
    enable|disable|remove|status) action=$1; shift ;;
    *) usage >&2; exit 2 ;;
esac
[ "$(id -u)" = 0 ] || fail 'Run as root.'
command -v nft >/dev/null || fail 'Install nftables.'
umask 077
dir=/etc/xray-route
table=xray_bridge_route
mkdir -p "$dir"
exec 9>"$dir/lock"
flock -x 9
tables=$(nft list tables)
exists=false
if printf '%s\n' "$tables" | grep -Fxq "table inet $table"; then exists=true; fi
if [ "$action" = status ]; then
    [ "$#" = 0 ] || fail 'status takes no arguments.'
    if [ -f "$dir/config" ]; then echo "Saved (bridge public-port proxy-port): $(cat "$dir/config")"; fi
    if "$exists"; then nft list table inet "$table"; else echo 'No runtime rules.'; fi
    exit 0
fi
if [ "$action" = remove ]; then
    [ "$#" = 0 ] || fail 'remove takes no arguments.'
    if "$exists"; then nft delete table inet "$table"; fi
    rm -f "$dir/config"
    echo 'Route, port guard and saved configuration removed.'
    exit 0
fi
if [ "$action" = disable ]; then
    [ "$#" = 0 ] || fail 'disable takes no arguments.'
    if ! "$exists"; then echo 'No runtime rules.'; exit 0; fi
    nft flush chain inet "$table" redirect_bridge
    echo 'Redirect disabled. Port guard active.'
    exit 0
fi
if [ "$#" = 0 ]; then
    [ -f "$dir/config" ] || fail 'First use: enable BRIDGE_IP [PUBLIC_PORT [PROXY_PORT]]'
    read -r bridge public backend < "$dir/config"
else
    [ "$#" -le 3 ] || fail 'Too many arguments.'
    bridge=$1; public=${2-443}; backend=${3-8443}
fi
# Only numeric address literals may enter the nft batch.
case "$bridge" in
    ''|*[!0-9a-fA-F:.]*) fail 'Expected a single IP address.' ;;
    *:*) family=ip6 ;;
    *.*) family=ip ;;
    *) fail 'Expected a single IP address.' ;;
esac
for port in "$public" "$backend"; do
    case "$port" in ''|0*|*[!0-9]*) fail 'Invalid port.' ;; esac
    [ "${#port}" -le 5 ] && [ "$port" -le 65535 ] || fail 'Invalid port.'
done
[ "$public" != "$backend" ] || fail 'Ports must differ.'
if [ -f "$dir/config" ]; then
    read -r old_bridge old_public old_backend < "$dir/config"
    [ "$old_backend" = "$backend" ] || echo "Changing protected port: stop the old listener on $old_backend first." >&2
fi
tmp=$(mktemp "$dir/config.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s %s %s\n' "$bridge" "$public" "$backend" > "$tmp"
{
    if "$exists"; then echo "delete table inet $table"; fi
    cat <<RULES
table inet $table {
    chain redirect_bridge {
        type nat hook prerouting priority dstnat; policy accept;
        fib daddr type local $family saddr $bridge tcp dport $public counter redirect to :$backend
    }
    chain guard {
        type filter hook input priority -10; policy accept;
        $family saddr $bridge tcp dport $backend ct status dnat ct original proto-dst $public counter return
        tcp dport $backend counter drop
    }
}
RULES
} | nft -f -
mv "$tmp" "$dir/config"
echo "Enabled: $bridge TCP/$public -> local TCP/$backend"
