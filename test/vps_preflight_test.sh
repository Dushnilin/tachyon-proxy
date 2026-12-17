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
            if [[ $1 == -H && $2 == -ltn ]]; then printf '%s' "${FIXTURE_TCP:-}"; fi ;;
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
    bash "$sandbox/deploy.sh" --app-status 8.8.4.4 > "$sandbox/out" 2> "$sandbox/err"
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
FIXTURE_IP=8.8.8.8 expect_reason ip_not_assigned
FIXTURE_TCP='LISTEN 0 128 8.8.4.4:443 0.0.0.0:*' expect_reason tcp_ports_busy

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

printf 'PASS: fresh, busy ports, unmanaged Tachyon, partial config, mismatched IP and read-only status\n'
