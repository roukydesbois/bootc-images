#!/bin/bash
set -euxo pipefail

### Packages
# greenboot: health checks after each update, rollback if they fail. Not
# greenboot-default-health-checks: it makes the checks wait for
# network-online, and ours stay local (see the check scripts).
dnf -y install nftables greenboot jq
# Backups: restic and borg from EPEL, sqlite3 for a consistent copy of
# NetBird's store. borgmatic isn't packaged for EL10, and a handful of paths
# doesn't need it.
dnf -y install epel-release
dnf -y --enablerepo=crb install restic borgbackup sqlite
# Cockpit, over the mesh only (firewall.nft doesn't open 9090): journal,
# services, containers, bootc deployments and rollback, files, terminal
dnf -y install cockpit cockpit-podman cockpit-ostree cockpit-files
# Compressed swap in RAM (usr/lib/systemd/zram-generator.conf): 4 GB host
dnf -y install zram-generator

# NetBird and Tailscale clients. Their repos are only needed at build time.
# NetBird's service unit comes from system_files, so skip the package
# scripts, which would try to install one with `netbird service install`.
cat >/etc/yum.repos.d/netbird.repo <<'REPO'
[netbird]
name=netbird
baseurl=https://pkgs.netbird.io/yum/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.netbird.io/yum/repodata/repomd.xml.key
repo_gpgcheck=1
REPO
dnf -y install --setopt=tsflags=noscripts netbird
rm /etc/yum.repos.d/netbird.repo

curl -fsSL -o /etc/yum.repos.d/tailscale.repo https://pkgs.tailscale.com/stable/centos/10/tailscale.repo
dnf -y install tailscale
rm /etc/yum.repos.d/tailscale.repo

### Configuration
# Shared files first (common/), so this image's own files can override them
cp -avf /ctx/common_files/. /
cp -avf /ctx/system_files/. /
chmod 0440 /etc/sudoers.d/wheel-nopasswd
ln -sf ../usr/share/zoneinfo/Europe/Paris /etc/localtime

# Fail the build rather than ship a sudoers or sshd config that doesn't
# parse. The firewall is checked by ci-check.sh: nft needs netlink, which
# the build doesn't have.
visudo -c -f /etc/sudoers.d/wheel-nopasswd
ssh-keygen -q -t ed25519 -N '' -f /tmp/sshd-check-key
sshd -t -h /tmp/sshd-check-key
test -s /usr/share/bootc-images/ssh/roukydesbois.keys

# zellij, terminal multiplexer for SSH sessions (config: /etc/zellij from
# common/). Upstream's static "no-web" build: Fedora and EPEL don't package
# zellij, and the COPR the desktops use is stuck at 0.42 (too old for this
# config). The published checksum is the binary's, so check after unpacking.
# renovate: datasource=github-releases depName=zellij-org/zellij
ZELLIJ_VERSION=v0.46.2
zellij_name="zellij-no-web-$(uname -m)-unknown-linux-musl"
zellij_url="https://github.com/zellij-org/zellij/releases/download/${ZELLIJ_VERSION}/${zellij_name}"
zellij_tmp=$(mktemp -d)
curl -fsSL --retry 3 -o "$zellij_tmp/zellij.tar.gz" "${zellij_url}.tar.gz"
curl -fsSL --retry 3 -o "$zellij_tmp/zellij.sha256sum" "${zellij_url}.sha256sum"
tar -xzf "$zellij_tmp/zellij.tar.gz" -C "$zellij_tmp" zellij
echo "$(cut -d' ' -f1 "$zellij_tmp/zellij.sha256sum")  $zellij_tmp/zellij" | sha256sum -c -
install -m 0755 "$zellij_tmp/zellij" /usr/bin/zellij
rm -rf "$zellij_tmp"

# CrowdSec bouncer plugin for Traefik (#228), as a local plugin: its source
# (vendored Go dependencies included) is interpreted by Traefik at start, from
# /usr/share/public-node/traefik/plugins-local (traefik.container). Baked in
# so a boot never depends on Traefik's plugin catalog.
# renovate: datasource=github-releases depName=maxlerebourg/crowdsec-bouncer-traefik-plugin
CROWDSEC_PLUGIN_VERSION=v1.8.5
crowdsec_plugin_dir=/usr/share/public-node/traefik/plugins-local/src/github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin
mkdir -p "$crowdsec_plugin_dir"
curl -fsSL --retry 3 "https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin/archive/refs/tags/${CROWDSEC_PLUGIN_VERSION}.tar.gz" |
    tar -xz -C "$crowdsec_plugin_dir" --strip-components=1
test -s "$crowdsec_plugin_dir/bouncer.go"
test -d "$crowdsec_plugin_dir/vendor"

### Services

systemctl enable public-node-firewall.service
systemctl enable sshd.service
systemctl enable netbird.service
systemctl enable tailscaled.service tailscale-netfilter-off.service
# First boot only: they run when the install left a key on the disk
systemctl enable public-node-netbird-enroll.service public-node-tailscale-enroll.service
# greenboot 0.16 (the Rust rewrite): the checks, and the boot counter that
# makes a failing image roll back
systemctl enable greenboot-healthcheck.service greenboot-set-rollback-trigger.service
# Quadlets in /usr/share/containers/systemd are enabled by their [Install]
# section. Their images are also logically bound: `bootc upgrade` pulls them
# before rebooting, so a reboot never waits on a registry.
mkdir -p /usr/lib/bootc/bound-images.d
for quadlet in traefik.container netbird-management.container netbird-signal.container \
    netbird-relay.container netbird-dashboard.container netbird-proxy.container \
    keycloak-postgres.container keycloak.container vaultwarden.container ntfy.container \
    gatus-public.container gatus-private.container homepage.container \
    homepage-oauth2-proxy.container node-exporter.container prometheus-agent.container \
    alloy.container forgejo.container crowdsec.container; do
    ln -sf "/usr/share/containers/systemd/$quadlet" "/usr/lib/bootc/bound-images.d/$quadlet"
done
systemctl enable public-node-backup.timer public-node-backup-prune.timer
systemctl enable public-node-memory-check.timer
# Forgejo mirror: setup + new mirrors every 6 hours, issue/MR export weekly
systemctl enable public-node-forgejo-sync.timer public-node-forgejo-export.timer
# Socket-activated: cockpit-ws only runs while someone uses it
systemctl enable cockpit.socket
# Nightly updates (timer drop-in in system_files)
systemctl enable bootc-fetch-apply-updates.timer

# rpm-ostree's weekly anonymous "count me" ping to the CentOS mirrors: it
# fails on carcavelos (and showed up in systemctl --failed), and a bootc
# server updates from its own image, not from these repositories.
systemctl mask rpm-ostree-countme.timer rpm-ostree-countme.service
# The stock nftables.service would `flush ruleset` on reload/stop, wiping
# NetBird's, Tailscale's and podman's tables
systemctl mask nftables.service

### Image signature check
# bootc only accepts updates of this image signed with its cosign key
# (images/public-node/cosign.pub): a sigstoreSigned scope for this repository in
# containers-policy.json, with the signatures read from the registry
# (use-sigstore-attachments). The default policy stays as it is, so other
# images (quadlets, flatpak runtimes, ...) aren't affected. This also works
# with a plain `bootc switch` (no --enforce-container-sigpolicy, which
# refuses a policy whose default is insecureAcceptAnything).
image=ghcr.io/roukydesbois/bootc-images/public-node
key=/etc/pki/containers/public-node.pub
install -Dm0644 /ctx/cosign.pub "$key"
# Fedora ships the default policy in /usr/share/containers (read when /etc
# has none); ublue's base images have their own in /etc. Start from the one
# in effect and write the result to /etc, which takes precedence.
current=/etc/containers/policy.json
[ -f "$current" ] || current=/usr/share/containers/policy.json
policy=$(jq --arg image "$image" --arg key "$key" \
    '.transports.docker[$image] = [{type: "sigstoreSigned", keyPath: $key, signedIdentity: {type: "matchRepository"}}]' \
    "$current")
mkdir -p /etc/containers/registries.d
printf '%s\n' "$policy" >/etc/containers/policy.json
cat >/etc/containers/registries.d/bootc-images-public-node.yaml <<YAML
docker:
  $image:
    use-sigstore-attachments: true
YAML
jq -e --arg image "$image" '.transports.docker[$image][0].type == "sigstoreSigned"' /etc/containers/policy.json
