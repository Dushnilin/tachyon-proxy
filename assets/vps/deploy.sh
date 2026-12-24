#!/usr/bin/env bash
# Deploy the private Tachyon server on an unused public IPv4 on Debian/Ubuntu.
set -Eeuo pipefail
umask 077

version=v0.7.6
digest=7a72e5298760afbc8d6aa2c4a17a1a32e3dcff4bab0db2b8c145a300b7975966
certbot_version=5.10.0
cfg=/etc/tachyon-node
core=/opt/tachyon-node/bin/tachyon-core
venv=/opt/tachyon-node-deploy-certbot
web=/var/www/tachyon-node
site=/etc/nginx/sites-available/tachyon-node
link=/etc/nginx/sites-enabled/tachyon-node
unit=tachyon-node.service
renew=tachyon-node-renew
lock=/run/lock/tachyon-node-deploy.lock
handshake=www.cloudflare.com
phase=preflight
stage=
created=0
app_action=
public_port=443

die() {
    printf 'Ошибка (%s): %s\n' "$phase" "$*" >&2
    exit 1
}
preflight_error() {
    local reason=$1
    shift
    if [[ -n $app_action ]]; then printf 'TACHYON_VPS_REASON %s\n' "$reason"; fi
    die "$@"
}
note() { printf '%s\n' "$*" >&2; }
step() {
    phase=$1
    if [[ -n $app_action ]]; then printf 'TACHYON_VPS_STEP %s\n' "$phase"; fi
}
valid_public_ipv4() {
    local a b c d octet
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for octet in "$a" "$b" "$c" "$d"; do (( octet <= 255 )) || return 1; done
    (( a > 0 && a < 224 && a != 10 && a != 127 &&
       !(a == 100 && b >= 64 && b <= 127) && !(a == 169 && b == 254) &&
       !(a == 172 && b >= 16 && b <= 31) && !(a == 192 && b == 168) &&
       !(a == 192 && b == 0 && (c == 0 || c == 2)) &&
       !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) &&
       !(a == 203 && b == 0 && c == 113) ))
}

valid_public_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] &&
        (( $1 <= 65535 && ($1 == 443 || $1 >= 1024) )) &&
        [[ $1 != 8448 && $1 != 8459 && $1 != 27710 && $1 != 19443 ]]
}

set_subscription_origin() {
    subscription_origin="https://$ip"
    if [[ $public_port != 443 ]]; then subscription_origin+=":$public_port"; fi
}

public_port_free() {
    local tcp udp
    tcp=$(ss -H -ltn "sport = :$1") || die 'Не удалось проверить TCP-порты.'
    udp=$(ss -H -lun "sport = :$1") || die 'Не удалось проверить UDP-порты.'
    [[ -z $tcp && -z $udp ]]
}

suggest_public_port() {
    local candidate
    for candidate in 8443 9443 {10443..10543}; do
        if public_port_free "$candidate"; then
            public_port=$candidate
            return 0
        fi
    done
    return 1
}

emit_public_port() {
    if [[ -n $app_action ]]; then printf 'TACHYON_VPS_PORT %s\n' "$public_port"; fi
}

render_payload() {
    local path_ws=$1 path_xhttp=$2 sid=$3 keys=$4 u_ws=$5 u_xhttp=$6 u_tcp=$7 u_quic=$8 hy_pass=$9
    local public
    public=$(awk '$1=="PublicKey:"{print $2}' "$keys")
    [[ ${#public} == 43 ]] || die 'Не удалось сгенерировать ключи Reality.'
    jq -n --arg ip "$ip" --arg host "$handshake" --arg sid "$sid" --rawfile rk "$keys" \
      --arg ws "$path_ws" --arg xhttp "$path_xhttp" --arg uw "$u_ws" --arg ux "$u_xhttp" \
      --arg ut "$u_tcp" --arg uq "$u_quic" --rawfile hp "$hy_pass" --argjson public_port "$public_port" '
      def cert($alpn): {enabled:true,alpn:$alpn,
          certificate_path:"/run/credentials/tachyon-node.service/tls.pem",
          key_path:"/run/credentials/tachyon-node.service/tls.key"};
      {log:{level:"warn"},
       dns:{servers:[{type:"udp",tag:"public",server:"1.1.1.1"}],final:"public",strategy:"ipv4_only"},
       inbounds:[
        {tag:"vless-ws",type:"vless",listen:"127.0.0.1",listen_port:19443,
         users:[{name:"Client",uuid:$uw}],transport:{type:"ws",path:$ws}},
        {tag:"vless-reality-xhttp",type:"vless",listen:$ip,listen_port:8448,users:[{name:"Client",uuid:$ux}],
         transport:{type:"xhttp",path:$xhttp,mode:"auto"},
         tls:{enabled:true,server_name:$host,alpn:["h2","http/1.1"],reality:{enabled:true,
              handshake:{server:$host,server_port:443},private_key:($rk|capture("PrivateKey: (?<key>[A-Za-z0-9_-]+)").key),short_id:[$sid]}}},
        {tag:"tewfai-tcp",type:"tewfai",listen:$ip,listen_port:8459,users:[{uuid:$ut}],
         transport:["tcp"],morph_profile:"auto",shaper:{mode:"adaptive"},tls:cert(["h2","http/1.1"])},
        {tag:"tewfai-quic",type:"tewfai",listen:$ip,listen_port:27710,users:[{uuid:$uq}],
         transport:["quic","tcp"],morph_profile:"auto",shaper:{mode:"adaptive"},mtu:1380,
         inner_cipher:"aes-256-gcm",fec:true,pqc:true,tls:cert(["h3","h2","http/1.1"]),quic:{tls:cert(["h3"])}},
        {tag:"hysteria2-backup",type:"hysteria2",listen:$ip,listen_port:$public_port,
         users:[{name:"Client",password:($hp|rtrimstr("\n"))}],tls:cert(["h3"])}],
       outbounds:[{type:"direct",tag:"direct",inet4_bind_address:$ip}],
       route:{default_domain_resolver:"public",
         rules:[{action:"resolve"},{ip_is_private:true,action:"reject"},{port:[25,465,587],action:"reject"}],final:"direct"}}
      ' > "$stage/core.json"
    {
        printf 'vless://%s@%s:8448?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=xhttp&mode=auto&path=%%2Fxhttp%%2F%s#VLESS%%20REALITY%%20XHTTP\n' \
          "$u_xhttp" "$ip" "$handshake" "$public" "$sid" "${path_xhttp#/xhttp/}"
        printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&type=ws&host=%s&path=%%2Fws%%2F%s#VLESS%%20WS%%20TLS\n' \
          "$u_ws" "$ip" "$public_port" "$ip" "$ip" "${path_ws#/ws/}"
        printf 'tewfai://%s@%s:8459?security=tls&sni=%s&transport=tcp&alpn=h2%%2Chttp%%2F1.1&morph_profile=auto&shaper=1#TewfAI%%20TCP%%20Morph\n' "$u_tcp" "$ip" "$ip"
        printf 'tewfai://%s@%s:27710?security=tls&sni=%s&transport=quic%%2Ctcp&alpn=h3%%2Ch2%%2Chttp%%2F1.1&fec=1&pqc=1&inner_cipher=aes-256-gcm&mtu=1380&morph_profile=auto&shaper=1#TewfAI%%20QUIC%%20%%2B%%20FEC\n' "$u_quic" "$ip" "$ip"
    } > "$stage/client-four.uris"
    printf 'hysteria2://%s@%s:%s?sni=%s#Hysteria2%%20Backup\n' "$(<"$hy_pass")" "$ip" "$public_port" "$ip" > "$stage/client-backup.uris"
}

render_http() {
    printf 'server {\n    listen %s:80;\n    server_name %s;\n' "$ip" "$ip"
    printf '    location ^~ /.well-known/acme-challenge/ { root %s/acme; }\n' "$web"
    printf '    location / { return 404; }\n}\n'
}

render_https() {
    render_http
    # All interpolated values here are installer-generated IPv4s, paths, or hex.
    sed -e "s|@IP@|$ip|g" -e "s|@PORT@|$public_port|g" -e "s|@CERT@|$cert|g" -e "s|@WEB@|$web|g" -e "s|@WS@|$1|g" <<'NGINX'
server {
    listen @IP@:@PORT@ ssl;
    server_name @IP@;
    ssl_certificate @CERT@/fullchain.pem;
    ssl_certificate_key @CERT@/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    location = @WS@ {
        proxy_pass http://127.0.0.1:19443;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection upgrade;
        proxy_read_timeout 180s;
        proxy_send_timeout 180s;
        access_log off;
    }
    location ^~ /sub/ {
        root @WEB@;
        access_log off;
        log_not_found off;
        default_type text/plain;
        add_header Cache-Control no-store always;
        add_header Referrer-Policy no-referrer always;
        disable_symlinks on;
        try_files $uri =404;
    }
    location / { return 404; }
}
NGINX
}

installation_health() {
    local url port service
    for service in nginx "$unit" "$renew.timer"; do
        systemctl is-active --quiet "$service" || return 1
        systemctl is-enabled --quiet "$service" || return 1
    done
    for port in 80 "$public_port" 8448 8459 27710 19443; do
        [[ -n $(ss -H -ltn "sport = :$port") ]] || return 1
    done
    for port in "$public_port" 27710; do [[ -n $(ss -H -lun "sport = :$port") ]] || return 1; done
    url=$(read_subscription subscription.url) || return 1
    subscription_health "$url" client-four.uris
}

read_subscription() {
    local url token
    IFS= read -r url < "$cfg/$1" || return 1
    token=${url#"$subscription_origin/sub/"}
    [[ $token =~ ^[0-9a-f]{48}$ ]] || return 1
    printf '%s/sub/%s\n' "$subscription_origin" "$token"
}

subscription_health() {
    # Keep the bearer URL out of the child process arguments.
    printf 'url = "%s"\n' "$1" | curl -q --noproxy '*' -fsS --connect-timeout 5 --max-time 10 -K - \
      | base64 -d | cmp -s - "$cfg/$2"
}

app_result() {
    printf 'TACHYON_VPS_STATUS %s\n' "$1"
}

app_links() {
    local primary backup
    primary=$(read_subscription subscription.url) || die 'Недоступна основная подписка.'
    backup=$(read_subscription subscription-backup.url) || die 'Недоступна резервная подписка.'
    printf 'TACHYON_VPS_PRIMARY %s\nTACHYON_VPS_BACKUP %s\n' "$primary" "$backup"
}

recover_rotation() {
    local journal=$cfg/.subscription-rotation previous candidate current obsolete
    [[ -e $journal ]] || return 0
    read -r previous candidate < "$journal"
    [[ $previous =~ ^[0-9a-f]{48}$ && $candidate =~ ^[0-9a-f]{48}$ && $candidate != "$previous" ]] \
      || die 'Не удалось прочитать состояние смены ссылки.'
    current=$(read_subscription subscription.url) || die 'Недоступна основная подписка.'
    case "${current##*/}" in
        "$previous") obsolete=$candidate ;;
        "$candidate") obsolete=$previous ;;
        *) die 'Ссылка была изменена извне во время смены.' ;;
    esac
    rm -f -- "$web/sub/$obsolete" "$cfg/.subscription-url.next" "$web/.subscription-feed.next"
    unlink "$journal"
}

rotate_subscription() {
    local previous candidate url
    previous=$(read_subscription subscription.url) || die 'Недоступна основная подписка.'
    candidate=$(openssl rand -hex 24)
    [[ ! -e $web/sub/$candidate ]] || die 'Не удалось выделить новый адрес подписки.'
    url="$subscription_origin/sub/$candidate"
    printf '%s %s\n' "${previous##*/}" "$candidate" > "$cfg/.subscription-rotation.next"
    mv -T -- "$cfg/.subscription-rotation.next" "$cfg/.subscription-rotation"
    # The temporary feed is outside the URL namespace.
    install -m 0640 -g www-data "$web/sub/${previous##*/}" "$web/.subscription-feed.next"
    mv -T -- "$web/.subscription-feed.next" "$web/sub/$candidate"
    if ! subscription_health "$url" client-four.uris; then
        recover_rotation
        die 'Новая ссылка недоступна по HTTPS.'
    fi
    printf '%s\n' "$url" > "$cfg/.subscription-url.next"
    mv -T -- "$cfg/.subscription-url.next" "$cfg/subscription.url"
    recover_rotation
    printf 'TACHYON_VPS_PREVIOUS %s\n' "$previous"
}

cleanup() {
    local result=$?
    trap - EXIT
    if (( result != 0 )) && [[ -n $app_action ]]; then
        printf 'TACHYON_VPS_ERROR %s\n' "$phase"
    fi
    if (( result != 0 && created )); then
        note "Сбой на этапе «$phase». Убираю только файлы и службы этой установки."
        systemctl disable --now "$renew.timer" "$unit" >/dev/null 2>&1 || true
        for path in "$link" "$site" "/etc/systemd/system/$unit" "/etc/systemd/system/$renew.service" \
          "/etc/systemd/system/$renew.timer" "$cfg/core.json" "$cfg/client-four.uris" "$cfg/client-backup.uris" \
          "$cfg/subscription.url" "$cfg/subscription-backup.url" "$cfg/.deployment-v1" "$cfg/.deployment-v1.next"; do
            [[ ! -e $path && ! -L $path ]] || unlink "$path" || true
        done
        if [[ -d $web/sub && -n ${token:-} && -n ${backup_token:-} ]]; then
            for path in "$web/sub/$token" "$web/sub/$backup_token"; do [[ ! -e $path ]] || unlink "$path"; done
        fi
        rmdir "$cfg" "$web/sub" "$web/acme" "$web" 2>/dev/null || true
        systemctl daemon-reload || true
        if nginx -t >/dev/null 2>&1; then systemctl reload nginx || true; fi
        note 'Пакеты и возможный уже выпущенный TLS-сертификат оставлены для повторной попытки.'
    fi
    if [[ -n $stage && -d $stage ]]; then
        find "$stage" -maxdepth 1 -type f -delete
        rmdir "$stage"
    fi
    exit "$result"
}

print_links() {
    [[ $quiet == 1 ]] || { printf '\nОсновная подписка (4 узла): '; sed -n '1p' "$cfg/subscription.url"; printf 'Запасная (Hysteria2): '; sed -n '1p' "$cfg/subscription-backup.url"; }
}

mode=deploy
quiet=0
while [[ ${1:-} == --* ]]; do
    case $1 in
        --check) mode=check ;;
        --quiet-links) quiet=1 ;;
        --render-test) mode=render-test ;;
        --public-port)
            valid_public_port "${2:-}" || die 'Недопустимый порт для HTTPS и Hysteria2.'
            public_port=$2
            shift ;;
        --app-status) app_action=status; mode=check ;;
        --app-install) app_action=install; mode=deploy; quiet=1 ;;
        --app-subscriptions) app_action=subscriptions; mode=check ;;
        --app-restart) app_action=restart; mode=check ;;
        --app-rotate-subscription) app_action=rotate; mode=check ;;
        --app-protocol-version) printf 'TACHYON_VPS_PROTOCOL 1\n'; exit 0 ;;
        --help) printf 'bash deploy.sh [--check] [--quiet-links] [--public-port PORT] PUBLIC_IPV4\n'; exit 0 ;;
        *) die "Неизвестный параметр: $1" ;;
    esac
    shift
done
ip=${1:-}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
[[ $# == 1 ]] && valid_public_ipv4 "$ip" || die 'Укажи один публичный IPv4: bash deploy.sh PUBLIC_IPV4'
set_subscription_origin
cert_name=tachyon-node-ip-$ip
cert=/etc/letsencrypt/live/$cert_name

if [[ $mode == render-test ]]; then
    # No elevation, network calls, real credentials or writes outside a temporary directory.
    stage=$(mktemp -d "${TMPDIR:-/tmp}/tachyon-render.XXXXXX")
    printf 'PrivateKey: %043d\nPublicKey: %043d\n' 0 0 > "$stage/keys"
    printf 'synthetic-only\n' > "$stage/hy"
    stub=11111111-2222-4333-8444-555555555555
    render_payload /ws/test /xhttp/test 0102030405060708 "$stage/keys" "$stub" "$stub" "$stub" "$stub" "$stage/hy"
    jq -e --arg ip "$ip" --argjson port "$public_port" '
      (.inbounds|length) == 5 and .outbounds[0].inet4_bind_address == $ip and
      .inbounds[3].fec and .inbounds[4].listen_port == $port
    ' "$stage/core.json" >/dev/null
    [[ $(wc -l < "$stage/client-four.uris" | tr -d ' ') == 4 ]]
    sed -n '2p' "$stage/client-four.uris" | grep -Fq "@$ip:$public_port?"
    grep -Fq "@$ip:$public_port?" "$stage/client-backup.uris"
    render_https /ws/test > "$stage/nginx"
    grep -Fq "listen $ip:$public_port ssl;" "$stage/nginx"
    note 'Локальная проверка JSON, подписок и шаблона Nginx прошла.'
    exit 0
fi

[[ $(id -u) == 0 ]] || preflight_error privileges 'Нужен root.'
[[ $(uname -sm) == 'Linux x86_64' && -d /run/systemd/system ]] \
    || preflight_error unsupported_platform 'Нужен VPS Linux x86_64 с systemd.'
[[ -r /etc/os-release ]] || preflight_error unsupported_os 'Не удалось определить дистрибутив.'
# shellcheck source=/dev/null
. /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
    ubuntu:24.04|ubuntu:26.04|debian:12|debian:13) ;;
    *) preflight_error unsupported_os 'Поддерживаются Ubuntu 24.04/26.04 и Debian 12/13 x86_64.' ;;
esac
for binary in ip ss awk grep flock; do
    command -v "$binary" >/dev/null || preflight_error missing_tools "Не найдена системная утилита: $binary."
done
ip -o -4 addr show scope global | awk '{split($4,a,"/"); print a[1]}' | grep -Fx "$ip" >/dev/null \
    || preflight_error ip_not_assigned 'Этот IPv4 не назначен интерфейсу сервера. Сначала настрой адрес у провайдера и на VPS.'
if [[ $app_action == status ]]; then
    if [[ -e $lock ]]; then
        exec 9<"$lock"
        flock -sn 9 || preflight_error busy 'На VPS выполняется другая операция Tachyon.'
    fi
elif [[ $mode == deploy || -n $app_action ]]; then
    exec 9>>"$lock"
    flock -n 9 || preflight_error busy 'На VPS выполняется другая операция Tachyon.'
fi
if [[ -f $cfg/.deployment-v1 ]]; then
    deployment=$(<"$cfg/.deployment-v1")
    [[ ${deployment%%$'\n'*} == "$ip" ]] \
        || preflight_error mismatched_ip 'Эта установка привязана к другому адресу.'
    public_port=443
    if [[ $deployment == *$'\n'* ]]; then
        public_port=${deployment#*$'\n'}
        valid_public_port "$public_port" \
            || preflight_error existing_config 'Недопустимый порт в настройках установки.'
    fi
    set_subscription_origin
    emit_public_port
    if [[ $app_action == status ]]; then
        if [[ ! -e $cfg/.subscription-rotation && ! -d $cfg/.admin-pending ]] && installation_health; then
            app_result healthy
        else
            app_result unhealthy
        fi
        exit 0
    fi
    if [[ -n $app_action ]]; then recover_rotation; fi
    case "$app_action" in
        subscriptions)
            app_links
            app_result subscriptions
            exit 0 ;;
        restart)
            step services
            systemctl restart "$unit" || die 'Служба Tachyon не перезапустилась.'
            for _ in {1..10}; do
                if installation_health; then app_result healthy; exit 0; fi
                sleep 1
            done
            die 'Служба перезапущена, но проверка не прошла.' ;;
        rotate)
            step subscription
            rotate_subscription
            app_links
            app_result subscriptions
            exit 0 ;;
    esac
    installation_health || die 'Tachyon уже установлен, но проверка не прошла; файлы и ключи не перезаписываю.'
    note 'Tachyon уже работает. Ключи и подписка не изменены.'
    [[ $mode == check ]] || print_links
    if [[ $app_action == install ]]; then app_links; app_result healthy; fi
    exit 0
fi
if [[ -f $cfg/core.json && ( -x $core || -f /etc/systemd/system/$unit ) ]]; then
    preflight_error existing_tachyon 'Найдена установка Tachyon без маркера управления.'
fi
case "$app_action" in
    subscriptions|restart|rotate)
        preflight_error unmanaged 'Управляемая установка Tachyon не найдена.' ;;
esac
for path in "$cfg" "$web" "$site" "$link" "/etc/systemd/system/$unit" "/etc/systemd/system/$renew.timer" "/etc/systemd/system/$renew.service"; do
    if [[ -e $path || -L $path ]]; then
        preflight_error existing_config "Найдена конфликтующая конфигурация ($path)."
    fi
done
tcp_listeners=$(ss -H -ltn 'sport = :8448 or sport = :8459 or sport = :27710 or sport = :19443')
[[ -z $tcp_listeners ]] || preflight_error tcp_ports_busy 'Один из TCP-портов 8448, 8459, 27710 или 19443 уже занят.'
udp_listeners=$(ss -H -lun 'sport = :27710')
[[ -z $udp_listeners ]] || preflight_error udp_ports_busy 'UDP-порт 27710 уже занят.'
listeners80=$(ss -H -ltnp 'sport = :80')
if [[ -n $listeners80 ]] && printf '%s\n' "$listeners80" | awk '!/"nginx"/ {found=1} END {exit !found}'; then
    preflight_error http_port_busy 'TCP 80 занят другой службой.'
fi
if ! public_port_free "$public_port"; then
    if [[ $app_action == status && $public_port == 443 ]]; then
        suggest_public_port || preflight_error no_alternative_port 'Не удалось подобрать свободный порт.'
        set_subscription_origin
    else
        preflight_error public_port_busy "Порт $public_port занят по TCP или UDP. Повторите проверку VPS."
    fi
fi
emit_public_port
if [[ $mode == check ]]; then
    note 'Предварительная проверка пройдена. Порты в панели провайдера этим не проверяются.'
    if [[ $app_action == status ]]; then app_result ready; fi
    exit 0
fi

step dependencies
note 'Ставлю зависимости, без обновления ОС целиком.'
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
apt-get -o Acquire::Retries=2 update -qq
apt-get -o Acquire::Retries=2 install -y --no-install-recommends ca-certificates curl jq nginx openssl python3-venv
python3 -m venv "$venv"
"$venv/bin/pip" --disable-pip-version-check --quiet --timeout 15 --retries 2 install "certbot==$certbot_version"

step core
stage=$(mktemp -d /var/tmp/tachyon-node-deploy.XXXXXX)
asset=tachyon-core-linux-amd64-$version
curl -fSsL --proto '=https' --retry 2 --max-time 90 \
    "https://github.com/Dushnilin/tachyon-core/releases/download/$version/$asset.tar.gz" -o "$stage/core.tar.gz"
printf '%s  %s\n' "$digest" "$stage/core.tar.gz" | sha256sum --check
tar -xzf "$stage/core.tar.gz" -C "$stage" -- "./$asset"
install -d -m 0755 "${core%/*}"
[[ ! -e $core ]] || cmp -s "$stage/$asset" "$core" || die 'В каталоге Tachyon находится другое ядро.'
install -m 0755 "$stage/$asset" "$core"
"$core" version

step acme
created=1
install -d -m 0700 "$cfg"
install -d -m 0750 -g www-data "$web" "$web/sub"
install -d -m 0755 "$web/acme"
render_http > "$stage/nginx-http"
install -m 0644 "$stage/nginx-http" "$site"
ln -s "$site" "$link"
nginx -t
systemctl enable --now nginx
systemctl reload nginx
note 'Выпускаю TLS-сертификат на IP. Для этого TCP 80 должен быть доступен из интернета.'
"$venv/bin/certbot" certonly --non-interactive --agree-tos --register-unsafely-without-email \
    --webroot -w "$web/acme" --cert-name "$cert_name" --required-profile shortlived --ip-address "$ip" --no-directory-hooks
openssl x509 -in "$cert/fullchain.pem" -noout -checkip "$ip"
openssl x509 -in "$cert/fullchain.pem" -noout -checkend 3600

step configuration
"$core" generate reality-keypair > "$stage/reality.keys"
openssl rand -hex 24 > "$stage/hy.password"
token=$(openssl rand -hex 24)
backup_token=$(openssl rand -hex 24)
ws=/ws/$(openssl rand -hex 15)
xhttp=/xhttp/$(openssl rand -hex 12)
render_payload "$ws" "$xhttp" "$(openssl rand -hex 8)" "$stage/reality.keys" \
    "$(</proc/sys/kernel/random/uuid)" "$(</proc/sys/kernel/random/uuid)" \
    "$(</proc/sys/kernel/random/uuid)" "$(</proc/sys/kernel/random/uuid)" "$stage/hy.password"
jq --arg cert "$cert/fullchain.pem" --arg key "$cert/privkey.pem" '
    walk(if type=="object" and has("certificate_path") and has("key_path")
         then .certificate_path=$cert|.key_path=$key else . end)' "$stage/core.json" > "$stage/core.check.json"
"$core" check -c "$stage/core.check.json"
"$core" subscription parse < "$stage/client-four.uris" > "$stage/subscription.check.json"
jq -e --arg ip "$ip" 'length == 4 and all(.[]; .server == $ip) and (map(.type)|sort)==["tewfai","tewfai","vless","vless"]' \
    "$stage/subscription.check.json" >/dev/null
for path in core.json client-four.uris client-backup.uris; do install -m 0600 "$stage/$path" "$cfg/$path"; done
printf '%s/sub/%s\n' "$subscription_origin" "$token" > "$cfg/subscription.url"
printf '%s/sub/%s\n' "$subscription_origin" "$backup_token" > "$cfg/subscription-backup.url"
base64 -w0 < "$stage/client-four.uris" > "$stage/feed"
base64 -w0 < "$stage/client-backup.uris" > "$stage/feed-backup"
install -m 0640 -g www-data "$stage/feed" "$web/sub/$token"
install -m 0640 -g www-data "$stage/feed-backup" "$web/sub/$backup_token"
render_https "$ws" > "$stage/nginx-https"
install -m 0644 "$stage/nginx-https" "$site"
nginx -t

step services
install -m 0644 /dev/stdin "/etc/systemd/system/$unit" <<EOF
[Unit]
Description=Tachyon private VPN for $ip
Wants=network-online.target
After=network-online.target

[Service]
DynamicUser=yes
LoadCredential=core.json:$cfg/core.json
LoadCredential=tls.pem:$cert/fullchain.pem
LoadCredential=tls.key:$cert/privkey.pem
ExecStart=$core run -c %d/core.json
Restart=on-failure
RestartSec=3s
NoNewPrivileges=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
IPAddressDeny=127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 ::1/128 fc00::/7 fe80::/10
IPAddressAllow=127.0.0.1/32

[Install]
WantedBy=multi-user.target
EOF
install -m 0644 /dev/stdin "/etc/systemd/system/$renew.service" <<EOF
[Unit]
Description=Renew the Tachyon IP certificate

[Service]
Type=oneshot
ExecStart=$venv/bin/certbot renew --quiet --no-directory-hooks --cert-name $cert_name --deploy-hook "/usr/bin/systemctl reload nginx && /usr/bin/systemctl restart $unit"
EOF
install -m 0644 /dev/stdin "/etc/systemd/system/$renew.timer" <<'EOF'
[Unit]
Description=Check Tachyon IP certificate twice daily

[Timer]
OnCalendar=*-*-* 02,14:20:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemd-analyze verify "/etc/systemd/system/$unit" "/etc/systemd/system/$renew.service" "/etc/systemd/system/$renew.timer"
systemctl daemon-reload
systemctl enable --now "$unit" "$renew.timer"
systemctl reload nginx

step verification
ready=0
for _ in {1..10}; do
    if installation_health; then ready=1; break; fi
    sleep 1
done
[[ $ready == 1 ]] || die 'Не прошла проверка служб, портов или HTTPS-подписки.'
{
    printf '%s\n' "$ip"
    if [[ $public_port != 443 ]]; then printf '%s\n' "$public_port"; fi
} > "$cfg/.deployment-v1.next"
mv -T -- "$cfg/.deployment-v1.next" "$cfg/.deployment-v1"
created=0
note 'Готово: четыре узла, резервный Hysteria2, автозапуск и продление TLS.'
print_links
if [[ $app_action == install ]]; then app_links; app_result healthy; fi
