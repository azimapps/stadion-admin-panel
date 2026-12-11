#!/usr/bin/env bash
# Deploy the admin panel (nextjs-version/) to https://admin.stadion24.uz. Run from your Mac:
#
#     bash deploy.sh            # upload, build on the server, switch to the new release, restart
#     bash deploy.sh --nginx    # the same, and (re)install the vhost; the first run that finds
#                               # DNS pointing here also gets the certificate
#     bash deploy.sh --rollback # switch back to the previous release
#     bash deploy.sh --status   # change nothing, just report
#     bash deploy.sh --logs     # tail the service journal
#
#     admin.stadion24.uz  ->  nginx  ->  127.0.0.1:8160  (next standalone, /opt/stadion24-admin/current)
#
# The API stays on Railway: NEXT_PUBLIC_API_URL (nextjs-version/.env) is baked in at build time.
# It is built on the server, not here, so native packages (sharp, swc) match the box.
#
# The box is shared (mystats, plate, voykino, ...). This touches only /opt/stadion24-admin, the
# stadion24 system user, the stadion24-admin unit, port 8160 and the admin.stadion24.uz vhost
# (backed up, tested with `nginx -t`, restored if the test fails). Certificates come from
# `certbot certonly --webroot`, never the nginx plugin, which rewrites other sites' config.
set -euo pipefail
cd "$(dirname "$0")"

SERVER_IP=77.216.242.207
SERVER=root@$SERVER_IP
DOMAIN=admin.stadion24.uz
NAMES="$DOMAIN"
APP=/opt/stadion24-admin
APP_USER=stadion24
SERVICE=stadion24-admin
PORT=8160
RELEASE=$(date +%Y%m%d-%H%M%S)
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15)
SCP=(scp -o BatchMode=yes -o ConnectTimeout=15)

say() { printf '\n\033[1;36m=== %s\033[0m\n' "$*"; }
die() { printf '\n\033[0;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

# The names that resolve to this box, asked of the zone's own nameserver (as Let's Encrypt does),
# not a resolver that may still hold the old record for an hour; the rest are reported. Only
# these go on the certificate; a later run adds the others once they point here.
names_here() {
    local n ip ns
    ns=$(dig +short NS stadion24.uz @1.1.1.1 | head -1)
    for n in "$@"; do
        ip=$(dig +norecurse +short A "$n" @"${ns:-1.1.1.1}" | tail -1)
        if [[ "$ip" == "$SERVER_IP" ]]; then printf '%s ' "$n"
        else echo "  ! $n -> ${ip:-nothing} (needs an A record: $SERVER_IP)" >&2; fi
    done
}

MODE="${1:-deploy}"

case "$MODE" in
--status)
    say "Status"
    "${SSH[@]}" "$SERVER" "
        echo \"  service:  \$(systemctl is-active $SERVICE) — \$(readlink $APP/current | xargs -r basename)\"
        echo \"  local:    \$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/sign-in)\"
        echo \"  cert:     \$([[ -f /etc/letsencrypt/live/$DOMAIN/fullchain.pem ]] && openssl x509 -enddate -noout -in /etc/letsencrypt/live/$DOMAIN/fullchain.pem || echo none)\"
    "
    echo "  dns ok:   $(names_here $NAMES)"
    echo "  public:   $(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://$DOMAIN/sign-in || true)"
    exit 0 ;;
--logs)
    "${SSH[@]}" "$SERVER" "journalctl -u $SERVICE -n 100 --no-pager"
    exit 0 ;;
--rollback)
    say "Rollback"
    "${SSH[@]}" "$SERVER" "
        set -e
        cur=\$(readlink -f $APP/current | xargs basename)
        prev=\$(ls -1 $APP/releases | grep -v '\.failed$' | sort | grep -v \"^\$cur\$\" | awk -v c=\"\$cur\" '\$0 < c' | tail -1)
        [[ -n \"\$prev\" ]] || { echo '  ✗ no earlier release'; exit 1; }
        ln -sfn $APP/releases/\$prev $APP/current.tmp && mv -T $APP/current.tmp $APP/current
        systemctl restart $SERVICE
        echo \"  ✓ live: \$prev\"
    "
    exit 0 ;;
deploy|--nginx) ;;
*) die "unknown option: $MODE" ;;
esac

say "Preflight"
"${SSH[@]}" "$SERVER" "
    set -e
    if ss -ltn | grep -q ':$PORT '; then
        systemctl is-active --quiet $SERVICE || { echo '  ✗ port $PORT is taken by something else'; exit 1; }
    fi
    id $APP_USER >/dev/null 2>&1 || useradd --system --home-dir $APP --shell /usr/sbin/nologin $APP_USER
    mkdir -p $APP/src $APP/releases
    chown $APP_USER:$APP_USER $APP $APP/src $APP/releases
    echo '  ✓ port $PORT, user $APP_USER, $APP'
"

say "Upload source"
rsync -az --delete --exclude node_modules --exclude .next --exclude .DS_Store \
    -e "ssh -o BatchMode=yes" nextjs-version/ "$SERVER:$APP/src/"

say "Build on the server (a few minutes)"
"${SSH[@]}" "$SERVER" "
    set -e
    chown -R $APP_USER:$APP_USER $APP/src
    cd $APP/src
    sudo -u $APP_USER -H npm ci --legacy-peer-deps --no-audit --no-fund --loglevel=error
    sudo -u $APP_USER -H env NEXT_TELEMETRY_DISABLED=1 npm run build
    [[ -f .next/standalone/server.js ]] || { echo '  ✗ no .next/standalone/server.js — is output: \"standalone\" still in next.config.ts?'; exit 1; }
    R=$APP/releases/$RELEASE
    mkdir -p \$R/.next
    cp -a .next/standalone/. \$R/
    cp -a .next/static \$R/.next/static
    [[ -d public ]] && cp -a public \$R/public
    chown -R $APP_USER:$APP_USER \$R
    echo '  ✓ release $RELEASE'
"

say "Switch and restart"
"${SCP[@]}" deploy/$SERVICE.service "$SERVER:/tmp/$SERVICE.service"
"${SSH[@]}" "$SERVER" "
    set -e
    install -m 644 /tmp/$SERVICE.service /etc/systemd/system/$SERVICE.service
    systemctl daemon-reload
    systemctl enable --quiet $SERVICE
    prev=\$(readlink $APP/current || true)
    ln -sfn $APP/releases/$RELEASE $APP/current.tmp && mv -T $APP/current.tmp $APP/current
    systemctl restart $SERVICE
    code=000
    for i in \$(seq 1 30); do
        code=\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$PORT/sign-in || true)
        [[ \$code == 200 ]] && break
        sleep 1
    done
    if [[ \$code != 200 ]]; then
        journalctl -u $SERVICE -n 30 --no-pager
        mv $APP/releases/$RELEASE $APP/releases/$RELEASE.failed
        if [[ -n \$prev ]]; then
            ln -sfn \$prev $APP/current.tmp && mv -T $APP/current.tmp $APP/current
            systemctl restart $SERVICE
            echo \"  ✗ /sign-in gave \$code — back on \$(basename \$prev)\"
        else
            echo \"  ✗ /sign-in gave \$code\"
        fi
        exit 1
    fi
    echo '  ✓ live: $RELEASE (/sign-in 200)'
    # Keep the live release and the four before it.
    cd $APP/releases && ls -1 | grep -v '^$RELEASE\$' | sort | head -n -4 | xargs -r rm -rf
"

if [[ "$MODE" == "--nginx" ]]; then
    say "nginx vhost"
    HERE=$(names_here $NAMES)
    "${SCP[@]}" deploy/$DOMAIN.conf "$SERVER:/tmp/$DOMAIN.conf.new"
    # Until there is a certificate: plain HTTP, which is all certbot's webroot check needs.
    "${SSH[@]}" "$SERVER" "cat > /tmp/$DOMAIN.http.conf" <<VHOST
# $DOMAIN — HTTP only until the certificate exists. Installed by deploy.sh --nginx.
server {
    listen 80;
    listen [::]:80;
    server_name $NAMES;
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
VHOST
    "${SSH[@]}" "$SERVER" "DOMAIN=$DOMAIN HERE='$HERE' RELEASE=$RELEASE bash -s" <<'REMOTE'
set -euo pipefail
VHOST=/etc/nginx/sites-available/$DOMAIN.conf
LINK=/etc/nginx/sites-enabled/$DOMAIN.conf
install_vhost() {
    local had=no
    [[ -f $VHOST ]] && { cp "$VHOST" "$VHOST.bak-$RELEASE"; had=yes; }
    cp "$1" "$VHOST"
    ln -sfn "$VHOST" "$LINK"
    if nginx -t 2>/tmp/stadion24-nginx-test.log; then
        systemctl reload nginx
        echo "  ✓ $2 vhost live (nginx -t ok)"
    else
        if [[ $had == yes ]]; then cp "$VHOST.bak-$RELEASE" "$VHOST"; else rm -f "$VHOST" "$LINK"; fi
        cat /tmp/stadion24-nginx-test.log
        echo "  ✗ nginx -t failed — old vhost restored, nothing reloaded"
        exit 1
    fi
}
CERT=/etc/letsencrypt/live/$DOMAIN/fullchain.pem
if [[ " $HERE " == *" $DOMAIN "* ]]; then
    # certbot's webroot check comes in over plain HTTP, so that vhost must be up first.
    [[ -f $CERT ]] || install_vhost /tmp/$DOMAIN.http.conf "HTTP-only"
    args=()
    for n in $HERE; do args+=(-d "$n"); done
    # A no-op while the certificate is fresh and already has these names.
    certbot certonly --webroot -w /var/www/html --cert-name "$DOMAIN" "${args[@]}" --quiet \
        --non-interactive --agree-tos --keep-until-expiring --expand --deploy-hook "systemctl reload nginx"
    echo "  ✓ certificate: $(openssl x509 -noout -ext subjectAltName -in $CERT | tail -1 | xargs)"
fi
if [[ -f $CERT ]]; then
    install_vhost /tmp/$DOMAIN.conf.new "HTTPS"
else
    install_vhost /tmp/$DOMAIN.http.conf "HTTP-only"
    echo "  ! no certificate yet: point DNS here, then run deploy.sh --nginx again"
fi
REMOTE
fi

say "Done"
echo "  https://$DOMAIN"
