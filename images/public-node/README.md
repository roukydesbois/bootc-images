# public-node

bootc image for the public entry point: NetBird (management, signal, relay, reverse proxy) and the always-on apps. The machine is **carcavelos**, an OVH VPS (`vps-2027-model1` in Warsaw), ordered by tofu (thomelab-ops `tofu/public-node`), which also holds its OVH firewall and reverse DNS. Everything about the host itself is in this image and arrives with `bootc upgrade`.

The host layer, the reverse proxy, NetBird, Keycloak, Vaultwarden, ntfy, gatus, the homepage and the backups are in place. The other apps come as quadlets in later changes.

## What's in the image

- **Base**: CentOS Stream 10 bootc, amd64. It moves more slowly than Fedora, and every public service depends on this box.
- **Firewall** (`public-node-firewall.service`, rules in `/usr/share/public-node/firewall.nft`): a stateful nftables input chain that drops by default. Open publicly: 80 and 443/tcp (reverse proxy), 3478/udp (NetBird STUN), 51820/udp (NetBird WireGuard) and 41641/udp (Tailscale direct connections). Everything from `wt0` (NetBird) and `tailscale0` is accepted, and those tools' own ACLs decide what gets in. The service only touches its own table. The stock `nftables.service` is masked, because it flushes the whole ruleset on reload and stop, including NetBird's, Tailscale's and podman's tables.
  Ports published by podman are DNAT'ed before this chain, so quadlets publish on `127.0.0.1` only, except the reverse proxy.
- **SSH**: keys only, no root login, members of `wheel` only (`/etc/ssh/sshd_config.d/30-public-node.conf`). Port 22 isn't open on the public interface: SSH goes over NetBird, or over Tailscale when NetBird is down.
- **Admin user** `roukydesbois` (`sysusers.d`): no password, `sudo` without one, public keys from `/usr/share/bootc-images/ssh/roukydesbois.keys` (`common/`, the same as https://github.com/roukydesbois.keys, synced by a PR). Changing keys means an image update.
- **NetBird** client (`netbird.service`, logs in `/var/log/netbird/client.log`) and **Tailscale** (`tailscaled.service`), the emergency path. `tailscale-netfilter-off.service` keeps Tailscale's netfilter rules off: they drop `100.64.0.0/10` traffic that doesn't come from `tailscale0`, which is also NetBird's range, and NetBird's DNS and SSH break.
- **Updates**: `bootc-fetch-apply-updates.timer` installs a new image and reboots every night around 04:00 (Europe/Paris). The image must be signed with `cosign.pub` (signature policy, see the [root README](../../README.md)).
- **Traefik** (`/usr/share/containers/systemd/traefik.container`), the reverse proxy for everything public. It has to be Traefik: NetBird's self-hosted reverse proxy needs TLS passthrough to its own proxy. Traefik runs on the host network, so the firewall applies to it, and the apps listen on `127.0.0.1`. Routes are files in `/usr/share/public-node/traefik/dynamic/`, one per app, shipped with the image. There's no podman socket in the container. Certificates come from Let's Encrypt over HTTP-01 on port 80 (not TLS-ALPN, because 443 also carries NetBird's passthrough) and are stored in `/var/lib/traefik`. The dashboard is on `127.0.0.1:8080` only: `ssh -L 8080:127.0.0.1:8080 roukydesbois@<NETBIRD_NAME>`.
- **NetBird** server side, same versions and config as the public cluster (0.83.1, dashboard v2.97.0, SQLite store, Keycloak at `sso.thomelab.net`): `netbird-management`, `-signal`, `-relay`, `-dashboard` and `-proxy` quadlets on their own podman network (`netbird.network`), each publishing on `127.0.0.1` only (8081 to 8084, and 8443 for the proxy). Traefik routes `netbird.thomelab.net` by path like the cluster's IngressRoute (`/api`, gRPC on `/management` and `/signalexchange` over h2c, `/ws-proxy`, `/relay`, dashboard for the rest), and passes every other TLS connection untouched to the NetBird proxy, which terminates it with its own certificates (`dynamic/netbird.yml`). `management.json` is rendered at start from `/usr/share/public-node/netbird/management.json` and the secrets into `/run/public-node/netbird` (`public-node-netbird-config.service`). State is in `/var/lib/netbird` (`management/`: SQLite store, `proxy-certs/`).
  **The NetBird units only start once `/etc/public-node/secrets/netbird/datastore-encryption-key` exists.** Before the cutover the cluster's NetBird serves the peers, and two management servers for the same peers must never run at once.
- **Keycloak** (`sso.thomelab.net`) and its **Postgres**, same versions as the public cluster (Keycloak 26.8.2, Postgres 18.3), on their own podman network (`keycloak.network`). Keycloak publishes on `127.0.0.1:8090`, Postgres publishes nothing. The settings match the cluster's Keycloak CR (hostname, `xforwarded` proxy headers, non-strict hostname), with a local cache because there's a single instance and a 1.5 GB memory limit so the JVM doesn't size its heap from the whole host. The database is in `/var/lib/keycloak/postgres` (owned by UID 999, the image's `postgres` user). Like NetBird, **nothing starts before `/etc/public-node/secrets/keycloak/db-password` exists**. The database moves at cutover with `pg_dump`/`pg_restore`.
- **Vaultwarden** (`passwords.thomelab.net`, 1.37.5) and **ntfy** (`ntfy.thomelab.net`, v2.38.0), same versions and settings as the public cluster, each on its own podman network, publishing on `127.0.0.1:8091` and `:8092`. Both run as UID 1000, like on the cluster. Their data is in `/var/lib/vaultwarden` and in `/var/lib/ntfy` + `/var/cache/ntfy`. ntfy's `server.yml` and Alertmanager template are in `/usr/share/public-node/ntfy/`, copied from thomelab-infra: keep them in sync until the cutover. An ACL entry for a user that isn't in `NTFY_AUTH_USERS` makes ntfy crash at start. So does one for an admin: `roukydesbois` is the admin and reads everything, `thomas` is a regular user that only reads what `server.yml` grants it. ntfy now sees the real client IPs (`behind-proxy`, Traefik on the host), unlike behind the cluster's SNAT. Both stay inactive until their env file is in place.
- **gatus**, two instances, because gatus's login covers its whole UI (configs in `/usr/share/public-node/gatus/`, generated from the cluster's `gatus-patch.yaml` v5.34.0 at the migration). Both are on the host network, listening on `127.0.0.1` only:
  - **public**, `status.thomelab.net` (`:8093`): the `General` and `Personal` checks, with URLs and hostnames hidden, no alerts, and the announcements. It has no secret, so it runs as soon as the box is up. UptimeRobot watches it from outside, which also covers this box being down.
  - **private**, `status-admin.thomelab.net` (`:8094`): Keycloak login (gatus OIDC, client `gatus-admin`), and only the subject in `ADMIN_SUBJECT` gets in. It has every check (including `Infrastructure` and this box's Traefik), the ntfy alerts (topic `ops`, except the `General` and `Personal` groups, the public page's, which go to `status`: the topic the day-to-day ntfy user `thomas` reads), and two heartbeats: `monitoring_thomelab-watchdog` (thomelab's Alertmanager, every 5 minutes) and `backups_public-node` (pushed by the hourly backup, alerts after 2 hours without a successful run). The heartbeat push API isn't behind the login: it checks its own bearer token.
- **Site redirects** (`/usr/share/public-node/traefik/dynamic/site.yml`): the homepage and public docs are on GitLab Pages at `www.thomelab.net`. `thomelab.net` (which must stay this box's address for NetBird's reverse proxy) and `docs.thomelab.net` redirect there with a 301, path kept.
- **Homepage** (`home.thomelab.net`, gethomepage v2.8.0) behind **oauth2-proxy** (v7.15.5), as on the cluster: Keycloak login, members of `homelab-users` only. Both are on `homepage.network`, and only the proxy publishes (`127.0.0.1:8095`). The config is in `/usr/share/public-node/homepage/`, copied from the cluster's configmap: keep it in sync until the cutover. It's mounted read-only, with every file present (empty ones included) so homepage creates none. The Kubernetes integration is gone: no service used it. The proxy stays inactive until its env file is in place.
- **Cockpit** (`cockpit.socket`, port 9090), with `cockpit-podman`, `cockpit-ostree` (bootc deployments, rollback) and `cockpit-files`: `https://<NETBIRD_NAME>:9090` from a device on the mesh. The firewall doesn't open 9090 on the public interface, and a NetBird policy (`admins` → this box, tcp/9090) decides who gets in. It isn't routed through NetBird's reverse proxy: that proxy runs on this box (it's down exactly when Cockpit is most useful), and peer-target services break in NetBird 0.83 (discussion #8600). It's socket-activated, so it only runs while used. The login is PAM: `sudo passwd roukydesbois` once (local to the box, never in the image). SSH stays keys-only. The certificate is self-signed, so expect a browser warning once per device.
- **Forgejo** (`git.thomelab.net`, 17.0.3 rootless): a **read-only mirror** of the Framagit repos, readable and clonable while Framagit is down (thomelab-ops#308, #211). Not a place to work: changes still go to Framagit.
  - **Network:** the host network, like Cockpit, on port 3000. The firewall only lets `wt0`, `tailscale0` and `lo` reach it, and a podman-published port would bypass it. NetBird's reverse proxy serves `git.thomelab.net` from this peer with **NetBird-Only Access** (mesh peers only, set in the dashboard: thomelab-ops `tofu/netbird`, #157), so `git clone` works from any peer without a browser login. No SSH.
  - **Login:** Keycloak only (client `forgejo`, login source `keycloak`), members of `admins` only, who become Forgejo admins. No local passwords, no sign-up. To clone a private mirror, create a token in Forgejo (Settings → Applications) and use it as the password.
  - **Mirrors:** `public-node-forgejo-sync.timer` (every 6 hours, `/usr/libexec/public-node/forgejo-sync sync`) creates the login source, a `mirror-bot` admin and its API token (`/var/lib/public-node/forgejo`), and a pull mirror for every Framagit project the token owns. They're found through the API, so no repo names are in this image. They go into the `framagit` organization, and `bootc-images` from GitHub into `github`. Forgejo refreshes each mirror every 3 hours. A project deleted on Framagit keeps its mirror.
  - **Issues and MRs:** a pull mirror only copies git. `public-node-forgejo-export.timer` (Sunday 02:30, `forgejo-sync export`) saves every project's issues with their notes and every MR with its discussions as JSON in `/var/lib/forgejo-export/<project>/`.
  - **Credentials:** the Framagit token is read-only (`read_api`, `read_repository`), so nothing here can change Framagit.
  - **Storage:** SQLite, everything in `/var/lib/forgejo` (owned by UID 1000), 1 GB memory limit.
- **Memory**: carcavelos has 8 GB since the move to the Strasbourg VPS (2026-11-30). At least 5.3 GiB was available over the week before Forgejo, which is capped at 1 GB. **zram** gives it compressed swap in RAM, half the RAM with zstd (`/usr/lib/systemd/zram-generator.conf`, swappiness tuned for zram), to absorb the peaks: the hourly backup, the nightly update and Keycloak's first start. `public-node-memory-check.timer` sends an ntfy alert when available memory drops below 15 %, listing the biggest processes, and again when it recovers. If memory gets tight for good, move to a bigger VPS plan in the OVH manager.
- **Backups** every hour (around :15), to two independent destinations: restic to Garage (bucket `public-node-backups`) and borg to BorgBase. See [Backups](#backups).
- **Alerts** (shared ntfy alerts from [`common/`](../../common/)): every container, the backups, the nightly update, the post-boot health check (a failure there means a rollback), the config renders and the enrollment units have `OnFailure=bootc-images-notify-failure@%n.service`. A failure sends the end of the unit's journal to ntfy and keeps a longer excerpt in `/var/log/bootc-images/failures/` (90 days). Config: `/etc/bootc-images/ntfy.env` (`NTFY_URL`, `NTFY_TOPIC=ops`, `NTFY_TOKEN` of a `public-node` ntfy user). Until that file exists, the alerts are only logged. ntfy itself will run on this box, so an alert about Traefik being down can't get out until Traefik is back. That case is covered from outside: UptimeRobot watches gatus (`status.thomelab.net`, which will also run here) and alerts through its own channel, and gatus watches ntfy.
- **Container images** of the quadlets are bootc *logically bound images* (`/usr/lib/bootc/bound-images.d`): `bootc upgrade` pulls them before rebooting into the new image, so a reboot never waits on a registry. Renovate updates their tags in the `.container` files.
- **greenboot**: after each boot, the checks in `/usr/lib/greenboot/check/required.d` (firewall loaded, sshd running, Traefik answering its local ping) must pass, or the box reboots and, after a few failed attempts, goes back to the previous image. `wanted.d` (NetBird, Tailscale) only logs a warning. Checks stay local on purpose: one depending on another host would roll back good images during someone else's outage.

- **Metrics** (`node-exporter.container`, `prometheus-agent.container`): node_exporter (host metrics, `127.0.0.1:9100`) and Traefik's own metrics (`127.0.0.1:8080/metrics`) are scraped every minute by Prometheus in **agent mode**, which pushes them to thomelab's Prometheus over the NetBird mesh (remote write to the cluster's Prometheus Service; thomelab-ops policy `carcavelos - metrics`, tcp/9090 only). Series carry `cluster="carcavelos"` and keep the `node-exporter` job name, so the cluster's node alerts and dashboards apply. thomelab alerts with `PublicNodeMetricsMissing` when the push stops. The agent's write-ahead log (`/var/lib/prometheus-agent`) holds samples while thomelab is unreachable.
- **Logs** (`alloy.container`): Alloy reads the systemd journal and pushes it to thomelab's log receiver over the mesh (Alloy's push-only `loki.source.api`, Service `monitoring/alloy-push`; thomelab-ops policy `carcavelos - logs`, tcp/3500 only), which masks secrets and stores it in Loki for 31 days (thomelab-infra#765). Labels: `cluster="carcavelos"`, `node`, `role`, plus `unit`, `container` (podman), `syslog_identifier`, `level` and `transport` from the journal. In Grafana: `{cluster="carcavelos", unit="traefik.service"}`. Its read position is in `/var/lib/alloy`. While thomelab is unreachable Alloy retries with backoff, then drops what it can't send; the local journal still has everything. prometheus-agent scrapes Alloy's own metrics (job `alloy`).
- **CrowdSec** (`crowdsec.container`, #228): the security engine reads Traefik's JSON access log from the journal (`/usr/share/public-node/crowdsec/acquis.yaml`, collection `crowdsecurity/traefik`: scanners, CVE probes, credential stuffing across accounts) and bans the source IP for 4 hours. It's registered with CrowdSec's central API, so it also gets the community blocklist and shares what it detects. The bans are enforced by CrowdSec's **bouncer plugin inside Traefik** (middleware `crowdsec` in `dynamic/00-common.yml`, 403), on Keycloak, Vaultwarden, gatus and homepage only. Not on `netbird.thomelab.net`, so a false positive can't cut the mesh's control plane; not on ntfy, so a ban on the address thomelab's traffic leaves from can't stop its alerts (#232); and not on the TLS passthrough, which Traefik doesn't see at the HTTP layer. The plugin's source is baked into the image (`/usr/share/public-node/traefik/plugins-local`, version in `build.sh`), so Traefik never downloads it at boot. It **fails open**: while CrowdSec is down or still starting, every request goes through. The engine's local API is on `127.0.0.1:8180`; its config and database are in `/var/lib/crowdsec`. The bouncer key is generated on the first start (`public-node-crowdsec-config.service`, see [Secrets](#secrets)). Two local whitelist parsers leave out clients that were taken for crawlers: thomelab's NetBird operator, whose resync reads all its resources from the NetBird API every 15 minutes (`/usr/share/public-node/crowdsec/netbird-operator-whitelist.yaml`, #234), and tofu's reads of the Keycloak admin API (`terraform-keycloak-whitelist.yaml`, #274). See [CrowdSec](#crowdsec) to unban or allowlist an IP.

## Installation

The install runs from the Debian 13 that OVH delivers, with `bootc install to-existing-root`: the image goes onto the existing root filesystem and takes over at the next boot. (OVH's rescue system doesn't work for this: its RAM disk is too small to pull the image.) You need two one-off keys made by tofu in thomelab-ops, a NetBird setup key and a Tailscale auth key.

1. In thomelab-ops `tofu/public-node`, set `public_ssh = true` and `tofu apply`. That lifts the OVH firewall's tcp/22 deny. SSH in as `debian` with the password OVH emailed at delivery, then `sudo -i`.
2. Check the layout and install podman. `to-existing-root` keeps the partition table and the root filesystem. It needs an ESP (UEFI) or a BIOS boot partition, which Debian's cloud layout has:
   ```bash
   lsblk -f; [ -d /sys/firmware/efi ] && echo UEFI || echo BIOS
   apt-get update && apt-get install -y podman
   ```
3. Install. The hostname is a kernel argument, set before NetBird and Tailscale enroll, which take it as the peer name. `--cleanup` deletes Debian's leftover files on the first boot, and `--bound-images pull` pulls the logically bound images (Traefik, NetBird, the apps) straight into the new system (the default expects them in the host's podman storage already):
   ```bash
   podman run --rm --privileged --pid=host \
     -v /dev:/dev -v /var/lib/containers:/var/lib/containers -v /:/target \
     --security-opt label=type:unconfined_t \
     ghcr.io/roukydesbois/bootc-images/public-node:latest \
     bootc install to-existing-root --acknowledge-destructive --cleanup \
       --bound-images pull --karg systemd.hostname=carcavelos
   ```
4. Leave the enrollment keys on the new system, which has no other way in until it's on the mesh. The new deployment's `/etc` is on the same root filesystem:
   ```bash
   etc=$(echo /ostree/deploy/default/deploy/*.0/etc)
   install -d -m 0700 "$etc/netbird" "$etc/tailscale"
   echo '<NETBIRD_MANAGEMENT_URL>' > "$etc/netbird/management-url"
   echo '<PASTE_NETBIRD_SETUP_KEY_HERE>' > "$etc/netbird/setup-key"
   echo '<PASTE_TAILSCALE_AUTH_KEY_HERE>' > "$etc/tailscale/authkey"
   chmod 0600 "$etc/netbird/setup-key" "$etc/tailscale/authkey"
   reboot
   ```
   On first boot, `public-node-netbird-enroll.service` and `public-node-tailscale-enroll.service` join the mesh and delete the keys.
5. Back to `public_ssh = false` in thomelab-ops and `tofu apply`. (The host's nftables keeps 22 closed on the public side either way.)
6. Connect: `ssh roukydesbois@carcavelos.<NETBIRD_DNS_DOMAIN>`, or `tailscale ssh roukydesbois@carcavelos` (Tailscale SSH, for `group:admin`). Make the hostname static, then **reboot once more** before restoring or configuring anything:
   ```bash
   sudo hostnamectl set-hostname carcavelos   # DHCP names the box vps-… otherwise; the kernel argument alone isn't enough
   sudo systemctl reboot
   ```
   On the first boot, `--cleanup` prunes podman's unused objects, and the networks of the apps count as unused until their secrets let them start: `podman network ls` shows only `podman` until the next boot recreates them (a restore right after the first boot fails with `network not found`, found in the disaster-recovery test). After the reboot, check `sudo bootc status`, `systemctl --failed`, `podman network ls` (keycloak, netbird, ntfy, vaultwarden, homepage) and `sudo nft list table inet public_node`.
7. Retype Debian's EFI partition. OVH boots the VPS in BIOS mode, so nothing uses it, but bootupd tries to adopt it at every boot and `bootloader-update.service` fails ("opening EFI dir"). On carcavelos it's `sda15`:
   ```bash
   sudo sfdisk --part-type /dev/sda 15 0FC63DAF-8483-4772-8E79-3D69D8477DE4   # EFI System → Linux filesystem
   sudo partx -u /dev/sda
   sudo systemctl restart bootloader-update.service
   ```

If the box doesn't show up on the mesh, use the KVM console in the OVH manager, or boot the rescue system (`netboot_mode = "rescue"` in thomelab-ops, then reboot), mount the root partition and read `/var/log/journal` (for example with `journalctl -D <MOUNTED_ROOT>/var/log/journal -u public-node-netbird-enroll`).

## Secrets

Secrets are root-only files in `/etc/public-node/secrets/` (created 0700 by tmpfiles). They're never in this public image, and they're placed by hand over SSH, from the same source as on the cluster. bootc keeps `/etc` across updates.

| File in `/etc/public-node/secrets/netbird/` | Cluster source (namespace `netbird`) |
|---|---|
| `relay-secret` | `netbird-relay-secret`, key `auth-secret` |
| `datastore-encryption-key` | `netbird-management-secret`, key `datastoreEncryptionKey` |
| `idp-client-secret` | `netbird-management-secret`, key `idpClientSecret` |
| `proxy-token` | `netbird-proxy-token`, key `token` |

| File in `/etc/public-node/secrets/keycloak/` | Cluster source (namespace `keycloak`) |
|---|---|
| `db-password` | `keycloak-pg-app`, key `password` (CNPG's application user) |

| File | Cluster source | Format |
|---|---|---|
| `/etc/public-node/secrets/vaultwarden/vaultwarden.env` | `vaultwarden-config` (namespace `vaultwarden`) | env file, all its keys (`DOMAIN`, `ADMIN_TOKEN`, `SMTP_*`) |
| `/etc/public-node/secrets/ntfy/ntfy.env` | `ntfy-auth` (namespace `ntfy`) | env file, `NTFY_AUTH_USERS` and `NTFY_AUTH_TOKENS` |

| File | Content |
|---|---|
| `/etc/public-node/secrets/homepage/oauth2-proxy.env` | `OAUTH2_PROXY_CLIENT_ID`, `OAUTH2_PROXY_CLIENT_SECRET`, `OAUTH2_PROXY_COOKIE_SECRET` (cluster secret `homepage-oauth2-proxy-secret` in namespace `homepage`, keys `client-id`, `client-secret`, `cookie-secret`) |
| `/etc/public-node/secrets/forgejo/oidc-client-secret` | Secret of the Keycloak client `forgejo` (thomelab-ops `tofu/keycloak`: `tofu output -json keycloak_client_secrets \| jq -r .forgejo`). Forgejo stays inactive until it exists. |
| `/etc/public-node/secrets/forgejo/framagit-token` | Framagit personal access token of `roukydesbois`, scopes **`read_api` and `read_repository` only**, longest expiry Framagit allows. The mirror sync and the export stay inactive until it exists. To rotate it, replace the file: the next sync recreates the mirrors with the new token. |
| `/etc/public-node/secrets/forgejo/secret-key` | **Generated** on the first start (`public-node-forgejo-config.service`), not placed by hand. It encrypts the login source's and the mirrors' credentials in Forgejo's database: never change it. It's in the backup with the other secrets. |
| `/etc/public-node/secrets/crowdsec/bouncer-key` | **Generated** on the first start (`public-node-crowdsec-config.service`), not placed by hand: the key Traefik's bouncer plugin uses on CrowdSec's local API. Rendered into `/run/public-node/crowdsec/` for both containers. Deleting it makes a new one at the next boot. |
| `/etc/public-node/secrets/gatus/gatus.env` | `NTFY_TOKEN` (cluster secret `gatus-ntfy`, key `token`), `HEARTBEAT_TOKEN` (`gatus-heartbeat`, key `token`), `BACKUP_HEARTBEAT_TOKEN` (new random value), `OIDC_CLIENT_SECRET` (Keycloak client `gatus-admin`, thomelab-ops tofu), `ADMIN_SUBJECT` (your Keycloak user ID) |

Env files from a cluster secret: `kubectl -n <NAMESPACE> get secret <SECRET> -o json | jq -r '.data | to_entries[] | "\(.key)=\(.value | @base64d)"'`. The two above are passed to their container as they are (`EnvironmentFile=`), so no render step is needed.

One value per file, mode 0600. Containers that run as another user than root get them through env files rendered into `/run` by root (`public-node-*-config.service`), never by reading these files themselves. The datastore key only works with the SQLite store it encrypted: they move together, at cutover.

## CrowdSec

Everything goes through `cscli` in the container, over SSH (NetBird or Tailscale: SSH isn't on the public interface, so a ban never blocks it):

```bash
sudo podman exec crowdsec cscli decisions list               # current bans (local + manual; the blocklist with -a)
sudo podman exec crowdsec cscli decisions delete --ip <IP>    # unban; Traefik picks it up within a minute
sudo podman exec crowdsec cscli alerts list                   # what was detected, by scenario
sudo podman exec crowdsec cscli metrics                       # lines read and parsed, bouncer pulls
```

To never ban an address (your home IP, for example), add it to an allowlist on the box rather than in this public repo. It's stored in CrowdSec's database in `/var/lib/crowdsec`:

```bash
sudo podman exec crowdsec cscli allowlists create home -d "never ban"
sudo podman exec crowdsec cscli allowlists add home <IP>
```

A ban on your home address (which is also where thomelab's traffic leaves from) blocks `sso.thomelab.net`: new SSO logins fail, for the NetBird-proxied apps, the NetBird dashboard and re-logins, and for thomelab apps that check logins with Keycloak server-side. The mesh itself (`netbird.thomelab.net`), the proxied apps' existing sessions and ntfy keep working.

If you're banned and can't reach `sso.thomelab.net`: SSH over NetBird or Tailscale still works (neither goes through Traefik's HTTP routes), then delete the decision as above.

## Backups

`public-node-backup.timer` runs `/usr/libexec/public-node/backup` every hour:
1. It dumps Keycloak's database (`pg_dump -Fc`) and takes consistent copies (`sqlite3 .backup`) of the SQLite databases of NetBird (`store.db`), Vaultwarden (`db.sqlite3`), ntfy (`user.db`) and Forgejo (`gitea.db`) into `/var/lib/public-node/backup/staging`.
2. It backs up that staging dir, `/etc/public-node/secrets` (the NetBird store is useless without its encryption key), `/var/lib/vaultwarden` without its live database (attachments, sends, keys), `/var/lib/traefik` (certificates), and `/var/lib/forgejo` without its live database (the mirrored repos, `app.ini`) plus `/var/lib/forgejo-export` (issues and MRs): the off-Framagit copy of the code, at Garage and BorgBase too. ntfy's message cache (12 h) isn't backed up. The backup's own secrets are left out: you need them to read the backup anyway.
3. It sends that to each destination that's configured. A failed destination doesn't stop the other one, but makes the run fail.

`public-node-backup-prune.timer` applies the same retention to both every morning: 48 hourly, 14 daily, 8 weekly and 12 monthly backups. Both timers skip until `/etc/public-node/secrets/backup/` has files.

Setup, once (as root):

| File in `/etc/public-node/secrets/backup/` | Content |
|---|---|
| `restic.env` | `RESTIC_REPOSITORY=s3:https://garage-s3.thomelab.net/public-node-backups`, `AWS_DEFAULT_REGION=garage`, `AWS_ACCESS_KEY_ID=` and `AWS_SECRET_ACCESS_KEY=` (from `bao kv get secret/public-node/garage-backup`), `RESTIC_PASSWORD_FILE=/etc/public-node/secrets/backup/restic-password` |
| `restic-password` | a new random password, also kept in the password manager |
| `borg.env` | `BORG_REPO=ssh://<ID>@<ID>.repo.borgbase.com/./repo` (a new BorgBase repository) |
| `borg-passphrase` | a new random passphrase, also kept in the password manager |
| `borg-ssh-key` | a new SSH private key, its public key added to the BorgBase repository |

All five files are mode 0600 (SSH refuses a readable key). The directory is root-only, so the glob has to run as root:

```bash
sudo sh -c 'chmod 0600 /etc/public-node/secrets/backup/*'
```

Then initialise each repository once, with the same borg base dir as the service (systemd gives it no `$HOME`):

```bash
sudo bash -c 'set -a; . /etc/public-node/secrets/backup/restic.env; restic init'
sudo bash -c 'set -a; . /etc/public-node/secrets/backup/borg.env; BORG_BASE_DIR=/var/lib/public-node/backup/borg BORG_PASSCOMMAND="cat /etc/public-node/secrets/backup/borg-passphrase" BORG_RSH="ssh -i /etc/public-node/secrets/backup/borg-ssh-key" borg init -e repokey-blake2'
sudo bash -c 'set -a; . /etc/public-node/secrets/backup/borg.env; BORG_BASE_DIR=/var/lib/public-node/backup/borg BORG_PASSCOMMAND="cat /etc/public-node/secrets/backup/borg-passphrase" BORG_RSH="ssh -i /etc/public-node/secrets/backup/borg-ssh-key" borg key export --paper ::'
sudo systemctl start public-node-backup.service && journalctl -u public-node-backup.service -n 20
```

Without the repository passwords, the backups can't be read: keep them outside this box (password manager), with borg's paper key export (the `repokey` key otherwise only lives in the repository).

Restore (from either destination; restic shown). On a new box: write the five backup secrets first (they're deliberately not in the backup), then everything else comes from it. Data before secrets, since each service starts once its secret exists:

```bash
sudo -i
set -a; . /etc/public-node/secrets/backup/restic.env; set +a
export RESTIC_CACHE_DIR=/var/lib/public-node/backup/cache/restic
restic restore latest --target /var/tmp/restore
S=/var/tmp/restore/var/lib/public-node/backup/staging
# NetBird's store (with NetBird stopped, on a running box)
systemctl stop netbird-proxy netbird-management
install -m 0600 $S/netbird-store.db /var/lib/netbird/management/store.db
# Vaultwarden: its files, then the consistent database copy
systemctl stop vaultwarden
cp -a /var/tmp/restore/var/lib/vaultwarden/. /var/lib/vaultwarden/
install -m 0600 $S/vaultwarden.sqlite3 /var/lib/vaultwarden/db.sqlite3
chown -R 1000:1000 /var/lib/vaultwarden
# ntfy's users and tokens (also recreated from ntfy.env)
install -m 0600 -o 1000 -g 1000 $S/ntfy-user.db /var/lib/ntfy/user.db
# Forgejo: its files (repos, app.ini), then the consistent database copy, and
# the issue/MR export. Or skip it: an empty Forgejo rebuilds its mirrors at the
# next sync, only the export would start over.
systemctl stop forgejo
cp -a /var/tmp/restore/var/lib/forgejo/. /var/lib/forgejo/
install -m 0600 $S/forgejo.db /var/lib/forgejo/data/gitea.db
chown -R 1000:1000 /var/lib/forgejo
cp -a /var/tmp/restore/var/lib/forgejo-export/. /var/lib/forgejo-export/
# this box's NetBird identity (client key and peer config) and the proxy's
# certificates: it rejoins the mesh as the same peer, no setup key needed. Never
# while the box it came from still runs: one identity, one machine.
systemctl stop netbird
cp -a /var/tmp/restore/var/lib/netbird/. /var/lib/netbird/
# certificates, every app secret, the alerts' ntfy token
cp -a /var/tmp/restore/var/lib/traefik/. /var/lib/traefik/
cp -a /var/tmp/restore/etc/public-node/secrets/. /etc/public-node/secrets/
cp -a /var/tmp/restore/etc/bootc-images/. /etc/bootc-images/
# Keycloak's database, with Keycloak stopped and Postgres running
systemctl stop keycloak; systemctl start keycloak-postgres
until podman exec keycloak-postgres pg_isready -U keycloak; do sleep 2; done
podman exec -i keycloak-postgres pg_restore -U keycloak -d keycloak --clean --if-exists --no-owner --role=keycloak <$S/keycloak.pgdump
# then start everything: a reboot is simplest
systemctl reboot
```

From BorgBase instead: `borg list` for the archives, `borg extract ::<archive>` from `/var/tmp/restore` (same `BORG_*` variables as for `borg init` above), then the same steps.

## Recovery

1. **A bad update**: greenboot rolls back on its own when the required checks fail. Otherwise, run `sudo bootc rollback && sudo systemctl reboot` over SSH.
2. **NetBird is down**: `tailscale ssh roukydesbois@carcavelos` (Tailscale SSH for `group:admin`; plain `ssh` over Tailscale needs a key the device may not have).
3. **No network access at all**: OVH's KVM console (in the OVH manager) shows the box's own console; or boot the rescue system (`netboot_mode = "rescue"` in tofu, then reboot), mount the root partition and fix `/etc` in the current deployment (`ostree/deploy/default/deploy/*.0/etc`), or reinstall (steps above) and restore the backups.

## Testing in a VM

`just build` builds the image, `just build-qcow2` turns it into a disk image with bootc-image-builder, and `just run-vm-qcow2` boots it. Without a NetBird or Tailscale key there's no way in except the VM console. That's enough to check the boot, the firewall and greenboot, and to log in as root after setting a password in `disk_config/disk.toml` (local only, don't commit it).
