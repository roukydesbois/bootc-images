#!/bin/bash
# Run by the build workflow after the image is built: checks that need a
# running container. Usage: ci-check.sh <image>
set -euo pipefail
image="$1"

# The firewall ruleset parses. nft --check needs netlink: its own network
# namespace with NET_ADMIN, nothing is loaded on the runner.
podman run --rm --network none --cap-add NET_ADMIN "$image" \
    nft --check --file /usr/share/public-node/firewall.nft

# The quadlets generate valid units
podman run --rm "$image" /usr/libexec/podman/quadlet -dryrun >/dev/null

# Each logically bound image points at an existing quadlet
podman run --rm "$image" sh -c 'for f in /usr/lib/bootc/bound-images.d/*; do test -e "$f" || { echo "dangling: $f" >&2; exit 1; }; done'

# The public gatus config loads (it has no secrets; the private one needs
# OIDC discovery at startup, so it can't run here). gatus panics on a bad
# config right away; a good one keeps running until --timeout stops it.
gatus_image=$(podman run --rm "$image" sed -n 's/^Image=//p' /usr/share/containers/systemd/gatus-public.container)
gatus_cfg=$(mktemp)
podman run --rm "$image" cat /usr/share/public-node/gatus/public.yaml >"$gatus_cfg"
gatus_out=$(podman run --rm --network none --timeout 10 --tmpfs /data \
    -e GATUS_CONFIG_PATH=/config/config.yaml -v "$gatus_cfg:/config/config.yaml:ro,Z" \
    "$gatus_image" 2>&1 || true)
if grep -qiE 'panic|error parsing config' <<<"$gatus_out"; then
    echo "$gatus_out" >&2
    exit 1
fi

# The Prometheus agent's config is valid (promtool from the same image)
prom_image=$(podman run --rm "$image" sed -n 's/^Image=//p' /usr/share/containers/systemd/prometheus-agent.container)
prom_cfg=$(mktemp)
podman run --rm "$image" cat /usr/share/public-node/prometheus/agent.yml >"$prom_cfg"
# mktemp makes it 0600; the Prometheus image runs as nobody
chmod 0644 "$prom_cfg"
podman run --rm --network none --entrypoint promtool -v "$prom_cfg:/agent.yml:ro,Z" "$prom_image" \
    check config --agent /agent.yml

# NetBird's config renders from the template with every secret in place, and
# the template has no secret left in it
podman run --rm "$image" sh -c '
    set -e
    mkdir -p /tmp/s
    for n in relay-secret datastore-encryption-key idp-client-secret proxy-token; do echo "test-$n" >/tmp/s/$n; done
    SECRETS=/tmp/s OUT=/tmp/o /usr/libexec/public-node/netbird-config
    jq -e ".Relay.Secret == \"test-relay-secret\" and .DataStoreEncryptionKey == \"test-datastore-encryption-key\" and .IdpManagerConfig.ClientConfig.ClientSecret == \"test-idp-client-secret\"" /tmp/o/management.json >/dev/null
    grep -qx NB_AUTH_SECRET=test-relay-secret /tmp/o/relay.env
    grep -qx NB_PROXY_TOKEN=test-proxy-token /tmp/o/proxy.env
    jq -e ".Relay.Secret == \"\" and .DataStoreEncryptionKey == \"\" and .IdpManagerConfig.ClientConfig.ClientSecret == \"\"" /usr/share/public-node/netbird/management.json >/dev/null
'

# Keycloak's env files render from the secret
podman run --rm "$image" sh -c '
    set -e
    mkdir -p /tmp/s && echo "test-db-password" >/tmp/s/db-password
    SECRETS=/tmp/s OUT=/tmp/o /usr/libexec/public-node/keycloak-config
    grep -qx POSTGRES_PASSWORD=test-db-password /tmp/o/postgres.env
    grep -qx KC_DB_PASSWORD=test-db-password /tmp/o/keycloak.env
'

# A backup and a prune run end to end, against a local restic and borg
# repository (no dumps: no Keycloak or NetBird running in here)
podman run --rm "$image" sh -c '
    set -e
    # Created by tmpfiles on a booted system
    mkdir -p /tmp/sec /tmp/state /etc/public-node/secrets /etc/bootc-images /var/lib/traefik /var/lib/vaultwarden
    echo NTFY_TOKEN=test >/etc/bootc-images/ntfy.env
    # NetBird: the client identity is backed up, management's live store isn't
    mkdir -p /var/lib/netbird/management
    echo "{}" >/var/lib/netbird/default.json
    echo live >/var/lib/netbird/management/store.db
    echo restic-pw >/tmp/sec/restic-password
    printf "RESTIC_REPOSITORY=/tmp/restic\nRESTIC_PASSWORD_FILE=/tmp/sec/restic-password\n" >/tmp/sec/restic.env
    echo borg-pw >/tmp/sec/borg-passphrase
    echo BORG_REPO=/tmp/borg >/tmp/sec/borg.env
    . /tmp/sec/restic.env && export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE && restic init -q
    BORG_PASSCOMMAND="cat /tmp/sec/borg-passphrase" borg init -e repokey-blake2 /tmp/borg
    # A live SQLite database and an attachment, like Vaultwarden has
    sqlite3 /var/lib/vaultwarden/db.sqlite3 "create table t(x); insert into t values (1);"
    mkdir -p /var/lib/vaultwarden/attachments && echo a >/var/lib/vaultwarden/attachments/f
    # No HOME, like under systemd
    env -u HOME SECRETS=/tmp/sec STATE=/tmp/state /usr/libexec/public-node/backup
    env -u HOME SECRETS=/tmp/sec STATE=/tmp/state /usr/libexec/public-node/backup prune
    restic snapshots --json | jq -e "length == 1" >/dev/null
    # The database is in as a consistent copy, the live file is excluded, the
    # attachment is in, the backup secrets are not
    restic ls latest >/tmp/files
    grep -qx /tmp/state/staging/vaultwarden.sqlite3 /tmp/files
    grep -qx /var/lib/vaultwarden/attachments/f /tmp/files
    grep -qx /etc/bootc-images/ntfy.env /tmp/files
    grep -qx /var/lib/netbird/default.json /tmp/files
    if grep -q "^/var/lib/netbird/management" /tmp/files; then echo "live NetBird store in the backup" >&2; exit 1; fi
    if grep -q "^/var/lib/vaultwarden/db.sqlite3" /tmp/files; then echo "live database in the backup" >&2; exit 1; fi
    if grep -q "^/tmp/sec" /tmp/files; then echo "backup secrets in the backup" >&2; exit 1; fi
    BORG_PASSCOMMAND="cat /tmp/sec/borg-passphrase" borg list --short /tmp/borg | grep -q .
'

# The failure alert (common/): the handler keeps the log and calls the
# sender with the unit name, priority and tags (stub instead of ntfy)
podman run --rm "$image" sh -c '
    set -e
    test -f /usr/lib/systemd/system/bootc-images-notify-failure@.service
    mkdir -p /tmp/failures
    printf "#!/bin/sh\necho \"\$1|\$3|\$4\" >/tmp/sent\n" >/tmp/stub && chmod +x /tmp/stub
    FAILURES=/tmp/failures NOTIFY=/tmp/stub /usr/libexec/bootc-images/notify-unit-failure test.service
    grep -qx "test.service failed|high|warning" /tmp/sent
    ls /tmp/failures/*-test.service.log >/dev/null
'

# The memory check alerts once when low, stays quiet while low, and alerts
# once on recovery (fake /proc/meminfo, stub sender)
podman run --rm "$image" sh -c '
    set -e
    printf "#!/bin/sh\necho \"\$1\" >>/tmp/sent\n" >/tmp/stub && chmod +x /tmp/stub
    run() { MEMINFO=/tmp/meminfo STATE=/tmp/state/low NOTIFY=/tmp/stub /usr/libexec/public-node/memory-check; }
    meminfo() { printf "MemTotal: 4000000 kB\nMemAvailable: %s kB\nSwapTotal: 2000000 kB\nSwapFree: 1500000 kB\n" "$1" >/tmp/meminfo; }
    meminfo 400000; run; run
    meminfo 2000000; run; run
    test "$(cat /tmp/sent)" = "$(printf "memory low\nmemory back to normal")"
'
# zram is configured
podman run --rm "$image" test -s /usr/lib/systemd/zram-generator.conf

# The enabled units exist (a renamed unit would only show at boot). Quadlet
# units like traefik.service are generated at boot: checked by -dryrun above.
podman run --rm "$image" systemctl --root=/ is-enabled \
    public-node-firewall.service sshd.service netbird.service tailscaled.service \
    tailscale-netfilter-off.service public-node-netbird-enroll.service \
    public-node-tailscale-enroll.service greenboot-healthcheck.service \
    greenboot-set-rollback-trigger.service bootc-fetch-apply-updates.timer \
    public-node-backup.timer public-node-backup-prune.timer cockpit.socket \
    public-node-memory-check.timer

# zellij (common/ config, upstream binary from build.sh): runs, and the
# config in /etc/zellij parses with this exact version
podman run --rm -e HOME=/tmp "$image" sh -c '
    set -e
    zellij --version
    zellij setup --check | grep -q "\[CONFIG FILE\]: Well defined"
    zellij setup --check | grep -q "LOOKING FOR CONFIG FILE FROM\]: \"/etc/zellij/config.kdl\""
'

# CrowdSec (#228): the bouncer key renders for both sides and is kept
podman run --rm "$image" sh -c '
    set -e
    SECRETS=/tmp/s OUT=/tmp/o /usr/libexec/public-node/crowdsec-config
    key=$(cat /tmp/s/bouncer-key)
    test -n "$key"
    grep -qx "BOUNCER_KEY_traefik=$key" /tmp/o/crowdsec.env
    grep -qx "CROWDSEC_BOUNCER_KEY=$key" /tmp/o/traefik.env
    SECRETS=/tmp/s OUT=/tmp/o /usr/libexec/public-node/crowdsec-config
    test "$(cat /tmp/s/bouncer-key)" = "$key"
'

# CrowdSec bouncer end to end (#228): Traefik (traefik.container's image) with
# this image's static and dynamic config and vendored plugin, and CrowdSec's
# local API (crowdsec.container's image), in one pod. In a pod they share a
# network namespace, so the test copy moves Traefik's localhost dashboard off
# 8080 and points the plugin at the API's own 8080 (published as
# 127.0.0.1:8180 on the host), and swaps the ACME resolver for the default
# TLS options (no Let's Encrypt calls from CI). Checks: 1. crowdsec down, requests still go through
# (fail-open); 2. a banned IP gets 403 on an app route, with the key from the
# environment; 3. never on netbird.thomelab.net nor ntfy.thomelab.net. No backend runs, so "going
# through" is a 502; a broken plugin or middleware shows as 404 or 500.
cs_dir=$(mktemp -d)
cs_cid=$(podman create "$image")
podman cp "$cs_cid:/usr/share/public-node/traefik" "$cs_dir/traefik"
podman cp "$cs_cid:/usr/share/public-node/crowdsec" "$cs_dir/crowdsec"
podman rm -f "$cs_cid" >/dev/null
sed -i -e 's/127\.0\.0\.1:8080/127.0.0.1:9080/' -e 's/certResolver: letsencrypt/options: default/' "$cs_dir/traefik/traefik.yml"
sed -i 's/127\.0\.0\.1:8180/127.0.0.1:8080/' "$cs_dir/traefik/dynamic/00-common.yml"
traefik_image=$(podman run --rm "$image" sed -n 's/^Image=//p' /usr/share/containers/systemd/traefik.container)
crowdsec_image=$(podman run --rm "$image" sed -n 's/^Image=//p' /usr/share/containers/systemd/crowdsec.container)
podman pod create --name cs-test --add-host sso.thomelab.net:127.0.0.1 \
    --add-host netbird.thomelab.net:127.0.0.1 --add-host ntfy.thomelab.net:127.0.0.1 >/dev/null
trap 'podman pod rm -f cs-test >/dev/null 2>&1 || true' EXIT
podman run -d --pod cs-test --name cs-traefik -e CROWDSEC_BOUNCER_KEY=ci-test-key \
    --tmpfs /data --tmpfs /plugins-storage \
    -v "$cs_dir/traefik/traefik.yml:/etc/traefik/traefik.yml:ro,Z" \
    -v "$cs_dir/traefik/dynamic:/etc/traefik/dynamic:ro,Z" \
    -v "$cs_dir/traefik/plugins-local:/plugins-local:ro,Z" \
    "$traefik_image" >/dev/null
# HTTP status of https://<host>/ as Traefik answers it (busybox wget, SNI = host)
cs_status() {
    podman exec cs-traefik sh -c "wget -q -S -O /dev/null --no-check-certificate https://$1/ 2>&1 |
        sed -n 's/^ *HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' | tail -n 1"
}
cs_fail() { echo "crowdsec check: $1" >&2; podman logs cs-traefik >&2 || true; exit 1; }
for _ in $(seq 1 30); do
    [ "$(podman inspect -f '{{.State.Running}}' cs-traefik)" = true ] || cs_fail "Traefik exited"
    [ -n "$(cs_status sso.thomelab.net)" ] && break
    sleep 2
done
s=$(cs_status sso.thomelab.net)
[ "$s" = 502 ] || cs_fail "with crowdsec down, sso answered '$s', expected 502 (fail-open)"
# Traefik loaded the local plugin. (The plugin's own "unreachable" errors are
# expected here: crowdsec isn't running yet.)
# (Log captured first: with pipefail, grep -q closing the pipe early would
# fail `podman logs | grep -q` on SIGPIPE.)
cs_log=$(podman logs cs-traefik 2>&1)
grep -q 'Plugins loaded' <<<"$cs_log" || cs_fail "Traefik didn't load the plugin"
if grep -qiE 'plugins are disabled|error.*(loading|setting up|creating).*(plugin|middleware)|middleware .* does not exist' <<<"$cs_log"; then
    cs_fail "Traefik couldn't set up the plugin or the middleware"
fi
# Its data dir must be a mount (the image refuses to start otherwise), as the
# bind mount from /var/lib/crowdsec is on the host
podman run -d --pod cs-test --name cs-crowdsec -e DISABLE_AGENT=true -e DISABLE_ONLINE_API=true \
    -e BOUNCER_KEY_traefik=ci-test-key --tmpfs /var/lib/crowdsec/data \
    -v "$cs_dir/crowdsec/netbird-operator-whitelist.yaml:/etc/crowdsec/parsers/s02-enrich/public-node-netbird-operator-whitelist.yaml:ro,Z" \
    -v "$cs_dir/crowdsec/terraform-keycloak-whitelist.yaml:/etc/crowdsec/parsers/s02-enrich/public-node-terraform-keycloak-whitelist.yaml:ro,Z" \
    "$crowdsec_image" >/dev/null
ok=
for _ in $(seq 1 60); do
    if podman exec cs-crowdsec cscli decisions add --ip 127.0.0.1 --duration 10m --reason ci >/dev/null 2>&1; then ok=1; break; fi
    sleep 3
done
[ -n "$ok" ] || { podman logs cs-crowdsec >&2; cs_fail "couldn't add a decision"; }
# The acquisition's lines parse (#230): a Traefik access-log line in
# journalctl's short output, the shape the journald source hands over, goes
# through syslog-logs and traefik-logs. In cs-crowdsec, whose local API is up
# by now: cscli explain runs the engine, which signs in to it. The collection
# crowdsec.container sets in COLLECTIONS is installed by hand: the start script
# skips COLLECTIONS when the agent is disabled, as in this test.
cs_type=$(podman run --rm "$image" sed -n 's/^ *type: *//p' /usr/share/public-node/crowdsec/acquis.yaml)
cs_line='Dec 17 12:30:00 carcavelos traefik[1234]: {"ClientAddr":"203.0.113.5:44179","ClientHost":"203.0.113.5","ClientPort":"44179","ClientUsername":"-","DownstreamContentSize":548,"DownstreamStatus":404,"Duration":1944658,"OriginContentSize":548,"OriginDuration":1800000,"OriginStatus":404,"Overhead":144658,"RequestAddr":"sso.thomelab.net","RequestContentSize":0,"RequestCount":12,"RequestHost":"sso.thomelab.net","RequestMethod":"GET","RequestPath":"/.env","RequestPort":"-","RequestProtocol":"HTTP/2.0","RequestScheme":"https","RetryAttempts":0,"RouterName":"keycloak@file","ServiceAddr":"127.0.0.1:8090","ServiceName":"keycloak@file","ServiceURL":"http://127.0.0.1:8090","StartLocal":"2026-12-17T12:30:00.000000000Z","StartUTC":"2026-12-17T12:30:00.000000000Z","TLSCipher":"TLS_AES_128_GCM_SHA256","TLSVersion":"1.3","entryPointName":"websecure","level":"info","msg":"","request_User-Agent":"curl/8.0","time":"2026-12-17T12:30:00Z"}'
cs_explain=$(podman exec cs-crowdsec sh -c 'cscli hub update >/dev/null 2>&1; cscli collections install crowdsecurity/traefik >/dev/null 2>&1; cscli explain --type "$1" --log "$2" 2>&1' sh "$cs_type" "$cs_line" || true)
grep -q '🟢 crowdsecurity/traefik-logs' <<<"$cs_explain" || { echo "$cs_explain" | tail -n 30 >&2; cs_fail "a Traefik line with type '$cs_type' doesn't parse"; }
# The NetBird operator's resync reads are whitelisted (#234), and only them:
# the same request from another user agent still counts
cs_api='Dec 17 12:30:00 carcavelos traefik[1234]: {"ClientAddr":"203.0.113.5:44179","ClientHost":"203.0.113.5","ClientPort":"44179","ClientUsername":"-","DownstreamContentSize":312,"DownstreamStatus":200,"Duration":1944658,"OriginContentSize":312,"OriginDuration":1800000,"OriginStatus":200,"Overhead":144658,"RequestAddr":"netbird.thomelab.net","RequestContentSize":0,"RequestCount":12,"RequestHost":"netbird.thomelab.net","RequestMethod":"GET","RequestPath":"/api/networks/abc/resources/def","RequestPort":"-","RequestProtocol":"HTTP/2.0","RequestScheme":"https","RetryAttempts":0,"RouterName":"netbird-api@file","ServiceAddr":"127.0.0.1:8081","ServiceName":"netbird-management@file","ServiceURL":"http://127.0.0.1:8081","StartLocal":"2026-12-17T12:30:00.000000000Z","StartUTC":"2026-12-17T12:30:00.000000000Z","TLSCipher":"TLS_AES_128_GCM_SHA256","TLSVersion":"1.3","entryPointName":"websecure","level":"info","msg":"","request_User-Agent":"UA","time":"2026-12-17T12:30:00Z"}'
cs_wl() { podman exec cs-crowdsec cscli explain --type "$cs_type" --log "${cs_api/UA/$1}" 2>&1 || true; }
cs_out=$(cs_wl "netbird-operator/devel (linux/amd64)")
grep -q 'public-node/netbird-operator-whitelist' <<<"$cs_out" && grep -qi 'whitelisted' <<<"$cs_out" \
    || { echo "$cs_out" | tail -n 30 >&2; cs_fail "the operator's API read isn't whitelisted"; }
cs_out=$(cs_wl "curl/8.0")
if grep -qi 'whitelisted' <<<"$cs_out"; then echo "$cs_out" | tail -n 30 >&2; cs_fail "an API read from another user agent got whitelisted"; fi
# Same for tofu's reads of the Keycloak admin API (#274): only from its user
# agent, and only when they succeed
cs_api=${cs_api//netbird.thomelab.net/sso.thomelab.net}
cs_api=${cs_api/"/api/networks/abc/resources/def"/"/admin/realms/self-hosted-apps/clients/abc"}
cs_tf_ua='HashiCorp Terraform/1.13.0 (+https://www.terraform.io) Terraform Plugin SDK/2.40.1'
cs_out=$(cs_wl "$cs_tf_ua")
grep -q 'public-node/terraform-keycloak-whitelist' <<<"$cs_out" && grep -qi 'whitelisted' <<<"$cs_out" \
    || { echo "$cs_out" | tail -n 30 >&2; cs_fail "tofu's Keycloak read isn't whitelisted"; }
cs_out=$(cs_wl "curl/8.0")
if grep -qi 'whitelisted' <<<"$cs_out"; then echo "$cs_out" | tail -n 30 >&2; cs_fail "a Keycloak admin read from another user agent got whitelisted"; fi
cs_api=${cs_api//'Status":200'/'Status":401'}
cs_out=$(cs_wl "$cs_tf_ua")
if grep -qi 'whitelisted' <<<"$cs_out"; then echo "$cs_out" | tail -n 30 >&2; cs_fail "a refused Keycloak admin read got whitelisted"; fi
# The plugin pulls the ban list every 60 s
for _ in $(seq 1 36); do [ "$(cs_status sso.thomelab.net)" = 403 ] && break; sleep 5; done
s=$(cs_status sso.thomelab.net)
[ "$s" = 403 ] || { podman logs cs-crowdsec >&2; cs_fail "banned IP got '$s' on sso, expected 403"; }
s=$(cs_status netbird.thomelab.net)
[ "$s" != 403 ] || cs_fail "banned IP got 403 on netbird.thomelab.net, which must stay unfiltered"
s=$(cs_status ntfy.thomelab.net)
[ "$s" != 403 ] || cs_fail "banned IP got 403 on ntfy.thomelab.net, which must stay unfiltered (alerts)"
podman pod rm -f cs-test >/dev/null
trap - EXIT
