#!/usr/bin/env bash
# Only fixture paths and fake service commands are used.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
sandbox=$(mktemp -d)
trap 'find "$sandbox" -depth -delete' EXIT
export sandbox
mkdir -p "$sandbox/systemd" "$sandbox/run"
printf 'ID=ubuntu\nVERSION_ID=24.04\n' > "$sandbox/os-release"

cat > "$sandbox/commands" <<'FIXTURE'
id() { printf '0\n'; }
uname() { printf 'Linux x86_64\n'; }
ip() { printf '1: eth0 inet %s/24\n' "${FIXTURE_IP:-8.8.4.4}"; }
ss() {
    case "$3" in
        *:80) return 0 ;;
        *"or sport"*)
            if [[ $2 == -ltn ]]; then printf '%s' "${FIXTURE_FIXED_TCP:-}"; fi ;;
        'sport = :27710')
            if [[ $2 == -lun ]]; then printf '%s' "${FIXTURE_FIXED_UDP:-}"; fi ;;
        *)
            local port=${3##*:}
            local busy=${FIXTURE_BUSY_TCP:-}
            if [[ $2 == -lun ]]; then busy=${FIXTURE_BUSY_UDP:-}; fi
            if [[ " $busy " == *" $port "* ]]; then printf 'fixture listener'; fi ;;
    esac
}
flock() { return "${FIXTURE_LOCK_STATUS:-0}"; }
apt-get() { printf 'Unexpected package install\n' >&2; return 73; }
systemctl() { printf 'Unexpected service operation\n' >&2; return 74; }
FIXTURE

sed \
    -e "s|/run/systemd/system|$sandbox/systemd|g" \
    -e "s|/run/lock/tachyon-node-deploy.lock|$sandbox/run/lock|g" \
    -e "s|/etc/os-release|$sandbox/os-release|g" \
    -e "s|/etc/systemd/system/|$sandbox/systemd/|g" \
    -e "s|/etc/nginx/|$sandbox/nginx/|g" \
    -e "s|^cfg=.*|cfg=$sandbox/config|" \
    -e "s|^core=.*|core=$sandbox/core|" \
    -e "s|^web=.*|web=$sandbox/web|" "$repo/assets/vps/deploy.sh" |
    awk -v fixture="$sandbox/commands" '
      /^mode=deploy$/ {printf ". \"%s\"\n", fixture}
      {print}
    ' > "$sandbox/deploy.sh"

check() {
    bash "$sandbox/deploy.sh" --app-status "$@" 8.8.4.4 > "$sandbox/out" 2> "$sandbox/err"
}

expect_reason() {
    if check; then
        printf 'Expected preflight refusal with reason %s\n' "$1" >&2
        exit 1
    fi
    grep -Fxq 'TACHYON_VPS_ERROR preflight' "$sandbox/out"
    grep -Fxq "TACHYON_VPS_REASON $1" "$sandbox/out"
}

check
grep -Fxq 'TACHYON_VPS_STATUS ready' "$sandbox/out"
[[ ! -e $sandbox/run/lock ]]
grep -Fxq 'TACHYON_VPS_PORT 443' "$sandbox/out"
FIXTURE_IP=8.8.8.8 expect_reason ip_not_assigned
FIXTURE_FIXED_TCP='fixture listener on 8448' expect_reason tcp_ports_busy
FIXTURE_FIXED_UDP='fixture listener on 27710' expect_reason udp_ports_busy

FIXTURE_BUSY_TCP=443 check
grep -Fxq 'TACHYON_VPS_STATUS ready' "$sandbox/out"
grep -Fxq 'TACHYON_VPS_PORT 8443' "$sandbox/out"
FIXTURE_BUSY_UDP='443 8443' check
grep -Fxq 'TACHYON_VPS_PORT 9443' "$sandbox/out"

if FIXTURE_BUSY_TCP=8443 bash "$sandbox/deploy.sh" --app-install --public-port 8443 8.8.4.4 > "$sandbox/out" 2> "$sandbox/err"; then
    printf 'An occupied confirmed port must stop installation.\n' >&2
    exit 1
fi
grep -Fxq 'TACHYON_VPS_REASON public_port_busy' "$sandbox/out"
! grep -Fq 'Unexpected package install' "$sandbox/err"
rm -f -- "$sandbox/run/lock"

mkdir "$sandbox/config"
expect_reason existing_config
printf '{"fixture":true}\n' > "$sandbox/config/core.json"
touch "$sandbox/systemd/tachyon-node.service"
expect_reason existing_tachyon
grep -Fxq '{"fixture":true}' "$sandbox/config/core.json"
[[ ! -e $sandbox/config/.deployment-v1 && ! -e $sandbox/run/lock ]]

printf '8.8.8.8\n' > "$sandbox/config/.deployment-v1"
expect_reason mismatched_ip
printf '8.8.4.4\n' > "$sandbox/config/.deployment-v1"
# Status must leave a pending transaction for the management operation to recover.
printf 'fixture pending journal\n' > "$sandbox/config/.subscription-rotation"
printf 'fixture lock file\n' > "$sandbox/run/lock"
FIXTURE_LOCK_STATUS=1 expect_reason busy
check
grep -Fxq 'TACHYON_VPS_STATUS unhealthy' "$sandbox/out"
grep -Fxq 'fixture pending journal' "$sandbox/config/.subscription-rotation"
grep -Fxq 'fixture lock file' "$sandbox/run/lock"

grep -Fxq 'TACHYON_VPS_PORT 443' "$sandbox/out"
printf '8.8.4.4\n8443\n' > "$sandbox/config/.deployment-v1"
check
grep -Fxq 'TACHYON_VPS_PORT 8443' "$sandbox/out"
printf '8.8.4.4\n0\n' > "$sandbox/config/.deployment-v1"
expect_reason existing_config
printf '8.8.4.4\n8443\n' > "$sandbox/config/.deployment-v1"
rm -- "$sandbox/config/.subscription-rotation"
printf -v demo_token '%048d' 0
printf 'https://8.8.4.4:8443/sub/%s\n' "$demo_token" |
    tee "$sandbox/config/subscription.url" > "$sandbox/config/subscription-backup.url"
bash "$sandbox/deploy.sh" --app-subscriptions 8.8.4.4 > "$sandbox/out"
grep -Fxq "TACHYON_VPS_PRIMARY https://8.8.4.4:8443/sub/$demo_token" "$sandbox/out"
grep -Fxq "TACHYON_VPS_BACKUP https://8.8.4.4:8443/sub/$demo_token" "$sandbox/out"

printf 'PASS: default and suggested ports, occupied confirmed port, subscription URLs, existing installations and read-only status\n'
