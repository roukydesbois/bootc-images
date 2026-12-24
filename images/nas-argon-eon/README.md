# nas-argon-eon

This repository, a copy of Universal Blue's image template, builds a bootc image (Fedora bootc 45, arm64) meant to run a NAS on a RPI4 inside an Argon40 EON case.

## Argon EON case

The scripts come from Argon40's EON installer ([argoneon.sh](https://download.argon40.com/argoneon.sh), version 2608001) and are shipped through `system_files/` instead of being installed at runtime, like in [my-private-os](https://github.com/roukydesbois/my-private-os):

- the code (and the OLED fonts/backgrounds) lives in `/usr/share/argon/` since `/usr` is immutable on bootc,
- the configuration lives in `/etc/argon/` (upstream puts it directly in `/etc`), so it can be edited on the machine:
  - `argononed.conf` / `argononed-hdd.conf`: fan speed curves for the CPU and HDD temperatures,
  - `argoneonoled.conf`: OLED screens,
  - `argoneonrtc.conf`: RTC power on/off schedules,
  - `argonunits.conf`: temperature unit.

Services:

- `argononed.service`: fan, power button and OLED display,
- `argoneond.service`: RTC (system time sync and power schedules),
- `/usr/lib/systemd/system-shutdown/argon-shutdown.sh`: turns the fan off and tells the case to cut power on poweroff.

The fan, OLED and RTC are all on the Pi's I2C bus (`/dev/i2c-1`):

- Fedora IoT boots with the Raspberry Pi firmware's device tree, where that bus is off by default. `argon-enable-i2c.service` adds `dtparam=i2c_arm=on` to `/boot/efi/config.txt` (a backup is kept next to it) if it's missing. bootc doesn't manage the EFI partition, so this runs on the machine, and the bus appears after the **next reboot**.
- The `i2c-dev` module is loaded at boot (`/usr/lib/modules-load.d/argon-i2c.conf`).

Changes from Argon's scripts:

- The power button uses the libgpiod flavour of Argon's script, which supports libgpiod v2 as shipped by Fedora. Fedora 45's `python3-libgpiod` installs its compiled `_ext` in the wrong directory, so the build links it back into place and checks that `import gpiod, smbus` works.
- `argoneond` only sets the system clock from the RTC when the RTC is *ahead* of it. Upstream always copied it, so an unreadable RTC (read as 2000-01-01) set the clock back to 2000 over NTP.
- `argononed` also writes the fan speed it set and the HDD temperatures it read to node_exporter's textfile collector (see [Metrics](#metrics)).

Status of the machine can be checked with `python3 /usr/share/argon/argonstatus.py` or `python3 /usr/share/argon/argondashboard.py`.

## NAS

The OS runs from the SD card. The three data disks are LUKS2 + btrfs, independent from each other (no RAID).

### Disks

`/etc/crypttab` opens the disks as `hdd4tb`, `ssd2tb` and `ssd1tb`. They have no key file: each LUKS header holds a [Tang](https://github.com/latchset/tang) binding, and `clevis-luks-askpass` answers the passphrase prompt once the network is up. The passphrase still works, from the console or over SSH (`systemd-tty-ask-password-agent`), when Tang is not reachable.

- The entries are `_netdev`, so `remote-cryptsetup.target` is enabled to start them, and `nofail`, so boot and SSH don't wait for the disks.
- What depends on the disks waits for them as long as needed (`JobRunningTimeoutSec=infinity` on each `/dev/mapper` device): mounts, then NFS and Garage.

Each disk is mounted whole (top-level subvolume) under `/var/srv/<disk>`, and its NFS subvolume directly under `/export/`:

| Disk | Whole filesystem | NFS export |
|---|---|---|
| 4 TB HDD | `/var/srv/hdd4tb` | `/export/thomelab-dynamic-4tb-hdd` |
| 2 TB SSD | `/var/srv/ssd2tb` | `/export/thomelab-dynamic-2tb-ssd` |
| 1 TB SSD | `/var/srv/ssd1tb` | `/export/thomelab-dynamic-1tb-ssd` |

### NFS

`nfs-server` only starts once the three exports are mounted. The exports file isn't part of the image since it holds the LAN range: create `/etc/exports.d/thomelab.exports` on the machine (see `/etc/exports.d/README`). NFS v3 and v4.1/4.2 are enabled (4.0 is off).

`/export` is a 1 MB tmpfs (`export.mount`) exported with `fsid=0`, the NFSv4 root, with the three subvolumes mounted on top. The root filesystem is composefs, which nfsd can't make file handles for, so a v4 root on it makes v4 mounts hang. As a result the paths depend on the version: NFSv4 clients mount `/thomelab-dynamic-*`, NFSv3 clients `/export/thomelab-dynamic-*`.

### Firewall

`nas-firewall.service` loads its own nftables table (`/usr/share/nas-argon-eon/firewall.nft`) before the network comes up. NetBird's and podman's tables are left alone. Inbound connections are dropped except:

- the NetBird mesh (`wt0`, NetBird's ACLs decide) and NetBird's WireGuard port
- Tailscale (`tailscale0`, the tailnet ACL's `tag:nas` rules decide) and its direct-connection port (41641/udp)
- from the **clients** set: NFS (2049, and for v3 rpcbind 111, mountd 20048, statd 662, lockd 32803/32769, pinned in `/etc/nfs.conf.d/`) and Garage's S3, web and admin ports
- from the **admins** set: SSH, Cockpit, Garage's admin API

Garage's ports are published by podman, so they're filtered in a `forward` chain (DNAT'ed traffic never reaches `input`). Garage's RPC port (3901) is closed: single node.

The sets hold LAN ranges, which don't belong in this public image. They live in `/etc/nas-argon-eon/firewall-local.nft`, and the service doesn't start without that file. An update therefore never cuts NFS by itself. Create the file (see `/etc/nas-argon-eon/README`), `sudo systemctl start nas-firewall`, and check NFS and Garage from the cluster. `sudo systemctl stop nas-firewall` removes the table at once. statd and lockd only move to the pinned ports after a restart of NFS (or the next reboot), and NFS clients mounted before that keep working.

### Garage

[Garage](https://garagehq.deuxfleurs.fr/) runs as a Podman Quadlet (`/usr/share/containers/systemd/garage.container`, image logically bound so `bootc upgrade` pulls it before restarting; a failure sends a ntfy alert), with its config and metadata on the 1 TB SSD and its data on the 4 TB HDD. `garage.toml` holds secrets, so it stays on the data disk: `/var/srv/ssd1tb/compose-files/garage/garage.toml`.

Garage upgrades its metadata in place: a newer version can't be undone (v2.2.0 → v2.5.0, November 2026). Its version comes with the image, so a rollback (`bootc rollback`, or greenboot after a failed boot) would bring back the older Garage. `garage-version-guard` (the unit's `ExecCondition`) keeps the highest version that ever ran in `/var/srv/ssd1tb/compose-data/garage/highest-version`. An older Garage isn't started: the unit is skipped and a ntfy alert says so. Go forward again (`sudo bootc rollback && sudo systemctl reboot` back to the newer image, or update). Don't delete the file. Before merging a Garage version bump, read its release notes: once it has run, there's no way back.

### Cockpit

[Cockpit](https://cockpit-project.org/) listens on port 9090 (`cockpit.socket`), with the system, storage (disks, LUKS, btrfs), networking, SELinux, Podman (the Garage container), files and bootc deployments pages. From outside the LAN it's reached through the NetBird reverse proxy, for NetBird admins only.

Cockpit logs in with a password, but the user created by Ignition has none (SSH is key-only). Set one once: `sudo passwd roukydesbois`. SSH stays key-only (`PasswordAuthentication no`). Administrative access in Cockpit goes through `sudo`.

### Notifications and disk health

Alerts go to ntfy through the sender shared by the images, `/usr/libexec/bootc-images/notify` (from [`common/`](../../common/README.md)). Its server, topic and token live in `/etc/nas-argon-eon/ntfy.env`, created on the machine (see `/etc/nas-argon-eon/README`). `/etc/bootc-images/ntfy.env`, where the shared sender looks, is a symlink to it. Without it, the checks still run and log, but nothing is sent.

| What | When | Alerts when |
|---|---|---|
| `smartd` | short self-test daily 03:00, long test on the 1st 04:00 | (logs only, see below) |
| `nas-smart-check.timer` | daily 07:15 | SMART health fails, reallocated/pending/uncorrectable sectors, UDMA CRC errors (disk ↔ USB bridge transfers), ≥ 55 °C, failed self-test. Only when that list changes, not every day |
| `nas-btrfs-errors.timer` | daily 07:00 | any btrfs error counter is non-zero, or a disk isn't mounted |
| `nas-btrfs-scrub-<disk>.timer` | monthly: SSD 1 TB on the 1st, SSD 2 TB on the 8th, HDD on the 15th, 02:00 | the scrub fails or finds errors |
| `nas-check-update.timer` | Mondays 09:00 | a new image is available (once per image) |

smartd runs confined (SELinux `fsdaemon_t`, dropped capabilities), so it only runs the self-tests; the daily check reads the results with `smartctl`. A failed check, scrub or backup sends the end of its journal (`OnFailure=bootc-images-notify-failure@%n.service`); delivery is retried for up to about 10 minutes if ntfy can't be reached.

The journal is capped at 200 MB (SD card) and only covers a few days, so each failure's last 200 journal lines are also saved to `/var/log/bootc-images/failures/` (kept 90 days; older ones in `/var/log/nas-argon-eon/failures/`).

### Backups

Daily at 03:30 (`nas-backup.timer`; after a missed run, at the next boot once chrony has synced the clock), [borgmatic](https://torsion.org/borgmatic/) sends each job in `/etc/borgmatic.d/` to a BorgBase repository. There's one file per job, and each keeps its own archive names and retention (7 daily, 4 weekly, 3 monthly):

| Job | Source | Not backed up |
|---|---|---|
| `immich-pictures` | Immich library | thumbnails, transcoded videos |
| `nextcloud-data` | Nextcloud data | `appdata_*` (previews, caches) |
| `paperless` | Paperless media | |
| `cryptpad-files` | CryptPad blobs | |
| `garage` | Garage config, node key and layout, and a fresh snapshot of its metadata database (`garage-meta-snapshot` copies it to `compose-data/garage/meta-backup`) | the live database (`meta/db.lmdb`: 7 GB that never deduplicated, against ~0.5 GB for a compacted snapshot) and Garage's own snapshots (`meta/snapshots`) |
| `garage-buckets` | the Nextcloud, Paperless, Immich and Mealie CNPG backups (`cnpg-thomelab/<cluster>`) and the `openbao-snapshots` bucket, mirrored first by `garage-buckets-prepare` (rclone, read-only key, host-local `/etc/nas-argon-eon/garage-backup-copy.env`): the only other copy of them | the other CNPG clusters (Matrix, litellm: can be recreated) and buckets (Longhorn/Velero backups: too big for the plan) |
| `karakeep-assets` | Karakeep assets (page archives, screenshots, images) | videos, listed by `karakeep-video-excludes` from each asset's `metadata.json`. No btrfs snapshot for this job: the generated excludes wouldn't match snapshot paths |
| `system` | `/etc`, `/var/lib/netbird`, and from `system-backup-prepare`: each data disk's LUKS header, the `/etc` files changed from the image (`ostree admin config-diff`), `bootc status` | `/var/home` |

- Each source's btrfs subvolume is snapshotted first, so the backup is consistent while the apps keep writing.
- `compact` runs after `prune`, so pruned archives actually free space.
- ssh sends a keepalive to BorgBase every 30 seconds (`ServerAliveInterval` in each job's `ssh_command`), so a quiet stretch (borg reading and hashing a large file) doesn't let a NAT or ISP idle timer drop the session. After 3 minutes without an answer ssh gives up, and the job is retried.
- A dropped connection (borg exit 87) is retried 3 times, after 1, 2 then 3 minutes. Each job commits a checkpoint every 2 minutes, so a retry only uploads what the last checkpoint didn't save. Fedora's borgmatic 2.2.1 also re-ran jobs that had succeeded (upstream #1399): `build.sh` applies the 2.2.2 fix until Fedora ships it.
- The repository is checked every 2 weeks, archive data every 3 months (it reads the data back from BorgBase).
- A failed run sends a ntfy notification.
- Restoring Garage's metadata (Garage's [recovery guide](https://garagehq.deuxfleurs.fr/documentation/operations/recovering/), option 2): extract `meta-backup` from the newest `garage` archive, `sudo systemctl stop garage`, move `meta/db.lmdb` aside, copy `meta-backup` (without its `SOURCE` file) to `meta/db.lmdb`, start Garage, then `sudo podman exec garage /garage repair -a --yes tables`. Single node: whatever was written after the snapshot (see `SOURCE` for its time) is lost. Garage's own snapshots in `meta/snapshots` (the 2 newest, local) are the first thing to try.
- The `garage` job was called `composePlugin` (OMV's compose plugin) until November 2026. Its old `composePlugin-*` archives aren't pruned anymore; delete them once the `garage` archives have some history:
  ```bash
  sudo systemd-run --wait --pipe -p EnvironmentFile=/etc/nas-argon-eon/borg.env borgmatic delete --match-archives 'sh:composePlugin-*' -c /etc/borgmatic.d/garage.yaml
  sudo systemd-run --wait --pipe -p EnvironmentFile=/etc/nas-argon-eon/borg.env borgmatic compact -c /etc/borgmatic.d/garage.yaml
  ```
- The repository URL, passphrase and SSH key live on the machine, in `/etc/nas-argon-eon/` (see its README).

### Offline copy (USB drives)

The third copy of the backups, offline: a USB drive plugged into evora from time to time, then unplugged and put away. Several drives can rotate (`offline-backup-1`, `offline-backup-2`, …); each holds its own borg repository with the same jobs and retention as BorgBase (about 520 GB in December 2026, so a 1 TB drive leaves room to grow).

- **Plugging a drive starts the copy.** udev sees a LUKS2 header labelled `offline-backup-<n>` (`90-nas-offline-backup.rules`) and starts `nas-offline-backup@offline-backup-<n>.service`, which runs `offline-backup`: unlock the drive with `/etc/nas-argon-eon/offline-backup.key`, mount it, run every job in `/etc/borgmatic.d/` against `borg/` on the drive (`borgmatic --repositories`), lock the drive again. ntfy then says **"Offline backup done: you can unplug it"**; a failure sends the usual alert.
- The first run on a drive creates the repository (same passphrase as BorgBase) and copies everything: several hours. Later runs only add what changed.
- One run at a time: the nightly BorgBase run and an offline run take the same lock (`/run/nas-backup.lock`), so the second one waits.
- Each successful run writes `nas_offline_backup_last_success_timestamp_seconds{drive="offline-backup-<n>"}` (textfile collector), for thomelab's `NasOfflineBackupStale` alert.
- Prefer a drive with its own power supply: the Pi's USB ports have a small power budget, and the Argon EON's USB-SATA bridge has already reset under load (see Metrics).

**Preparing a drive** (wipes it). The key, once for all drives:

```bash
sudo sh -c 'umask 077; head -c 64 /dev/urandom > /etc/nas-argon-eon/offline-backup.key'
sudo base64 -w0 /etc/nas-argon-eon/offline-backup.key   # into the password manager
```

Then for each drive, plugged in. Find it by its `usb` transport, model and serial, and use its `/dev/disk/by-id/usb-…` name, never `/dev/sdX` (the data disks are USB too):

```bash
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,FSTYPE,LABEL
ls -l /dev/disk/by-id/ | grep usb
DEV=/dev/disk/by-id/usb-<model>_<serial>-0:0
LABEL=offline-backup-1
sudo wipefs -a "$DEV"
sudo cryptsetup luksFormat --type luks2 --label "$LABEL" --key-file /etc/nas-argon-eon/offline-backup.key "$DEV"
sudo cryptsetup luksAddKey --key-file /etc/nas-argon-eon/offline-backup.key "$DEV"   # fallback passphrase, keep it in the password manager
sudo cryptsetup open --key-file /etc/nas-argon-eon/offline-backup.key "$DEV" offline-setup
sudo mkfs.ext4 -m 0 -L "$LABEL" /dev/mapper/offline-setup
sudo cryptsetup close offline-setup
```

Unplug it and plug it back in: the first copy starts. Follow it with `journalctl -fu nas-offline-backup@offline-backup-1`.

**Stopping a copy.** Don't unplug a drive while it's being written: on 2026-12-22 that aborted its ext4 journal and turned the copy into a failure alert. Stop it instead, wait for the ntfy message "Offline backup stopped", then unplug:

```bash
sudo systemctl stop nas-offline-backup@offline-backup-1
```

The next plug-in resumes from borg's last checkpoint (every 2 minutes). Each run starts with `e2fsck -p`, which replays and repairs the drive's filesystem after an unclean unplug. If it can't repair it alone, the run fails before writing anything; then, with the drive plugged in: `sudo cryptsetup open --key-file /etc/nas-argon-eon/offline-backup.key /dev/disk/by-label/offline-backup-1 offline-fsck && sudo e2fsck -f /dev/mapper/offline-fsck; sudo cryptsetup close offline-fsck`.

**Restoring from a drive:** on any Linux machine with borg, `cryptsetup open` it (key file or passphrase), mount it, then `borg list <mount>/borg` with the BorgBase passphrase. On evora, borgmatic works too: `borgmatic list --repositories "[{path: <mount>/borg, label: offline}]"`.
- **New SD card.** The `system` job holds what isn't in the image. Install the image as usual (see [Installation](#installation)), put back the borg secrets from the password manager, then restore with `borgmatic extract --archive latest -c /etc/borgmatic.d/system.yaml --path etc/exports.d --path etc/nas-argon-eon ...`. Start from `etc-config-diff.txt` (in `/var/lib/nas-argon-eon/system-backup/`) to see which files were set up by hand. Don't restore all of `/etc` over a different image version.
- **Damaged LUKS header.** `cryptsetup luksHeaderRestore <device> --header-backup-file luks-header-<disk>.img`. The headers keep the Tang bindings and the passphrase slot as they were at backup time.

### Metrics

`node-exporter.container` (host metrics on `127.0.0.1:9100`: CPU, memory, temperatures, disks, btrfs, systemd) is scraped every minute by Prometheus in **agent mode** (`prometheus-agent.container`), which pushes to thomelab's Prometheus over the NetBird mesh (remote write; thomelab-ops policy `evora - metrics`, tcp/9090 only). Series carry `cluster="evora"` and keep the `node-exporter` job name, so the cluster's node alerts and dashboards apply. thomelab alerts with `NasMetricsMissing` when the push stops.

The agent also scrapes:

- No SMART exporter: polling SMART through the Argon EON's USB-SATA bridge every few minutes (smartctl_exporter, 19–20 November 2026) was followed by two bridge resets within a day, which forced a disk's btrfs read-only each time. SMART stays with `nas-smart-check` (daily) and smartd's self-tests.
- Garage's own metrics (admin API, `127.0.0.1:3903/metrics`). If `garage.toml` sets `metrics_token`, copy it into `/etc/nas-argon-eon/prometheus/garage-metrics-token`; it's created empty, which works when no token is set. A wrong or missing token shows as the `garage` target down on thomelab.
- The Argon EON fan, from `argononed` (`/var/lib/node-exporter/textfile/argon_fan.prom`, rewritten every 30–60 s): `argon_fan_speed_percent`, the duty cycle last set on the case (no tachometer, so no RPM), and `argon_hdd_temp_celsius{device,name}`, the HDD temperatures its fan curve reads anyway (`name` is the disk's LUKS mapping, `hdd4tb`/`ssd2tb`/`ssd1tb`: the bridge reports every model as "SATA") (no extra SMART polling). The file is removed when the service stops, so a stopped daemon shows as no data, not a stale speed. Graphed on thomelab's *Node hardware* Grafana dashboard.
- **Logs** (`alloy.container`): Alloy reads the systemd journal and pushes it to thomelab's log receiver over the mesh (Alloy's push-only `loki.source.api`, Service `monitoring/alloy-push`; thomelab-ops policy `evora - logs`, tcp/3500 only), which masks secrets and stores it in Loki for 31 days (thomelab-infra#765). Labels: `cluster="evora"`, `node`, `role`, plus `unit`, `container` (podman), `syslog_identifier`, `level` and `transport` from the journal. In Grafana: `{cluster="evora", unit="nas-backup.service"}`. Its read position (a journal cursor) is in `/var/lib/alloy`. While thomelab is unreachable Alloy retries with backoff, then drops what it can't send; the local journal still has everything. prometheus-agent scrapes Alloy's own metrics (job `alloy`).
- The time of the last successful backup, `nas_backup_last_success_timestamp_seconds`. `nas-backup.service` writes it to `/var/lib/node-exporter/textfile` and node_exporter serves it. thomelab alerts with `NasBackupStale` when it gets old. The agent's write-ahead log (`/var/lib/prometheus-agent`) holds samples while thomelab is unreachable. Same setup as the public node.

### NetBird SSH

The NetBird client is installed so admins can use NetBird SSH (`netbird ssh roukydesbois@evora.internal.thomelab`), independently of the LAN path through the router. The peer, its setup key and the SSH policy are managed in thomelab-ops (`tofu/netbird`). Enroll once on the machine:

```bash
sudo netbird up --management-url https://netbird.thomelab.net --setup-key <setup key> --hostname evora --allow-server-ssh
sudo netbird status -d | grep -i ssh    # SSH Server: Enabled
```

NetBird's SSH server starts sessions through `login`, which SELinux blocks by default (netbirdio/netbird#4931). The image ships a one-rule policy module allowing just that transition (`/usr/share/nas-argon-eon/selinux/netbird-ssh-login.cil`).

### Tailscale (emergency path)

When NetBird is down (its management and Keycloak both run on carcavelos), Tailscale is the way in, as on public-node: Tailscale SSH (`tailscale ssh roukydesbois@evora`) or OpenSSH and Cockpit (22, 9090) from tailnet admins. The `tag:nas` ACL and the one-off key live in thomelab-ops (`tofu/tailscale`). Enroll once: put the key in `/etc/tailscale/authkey` (see `/etc/nas-argon-eon/README`), then `sudo systemctl start nas-tailscale-enroll`, which joins with `--netfilter-mode=off --ssh=true --accept-dns=false` and deletes the key.

`tailscale-netfilter-off.service` keeps Tailscale's netfilter rules off: they drop `100.64.0.0/10` traffic that doesn't come from `tailscale0`, which is also NetBird's range, so NetBird's DNS and SSH would break. Our firewall accepts `tailscale0` itself.

Tailscale SSH starts sessions through `login` like NetBird SSH. If SELinux blocks it the same way (see above), OpenSSH over Tailscale with a key from the list still works.

### Updates

Automatic updates are off (`bootc-fetch-apply-updates.timer` is masked): a reboot takes NFS and Garage down. `nas-check-update.timer` sends a ntfy notification when a new image is available. Update by hand when convenient:

```bash
sudo nas-update
```

`nas-update` runs `bootc upgrade --apply`: a full reboot into the new image. No soft reboot: after one, ostree keeps treating the kernel's deployment as the booted one and the next update loses every `/etc` change made since (`common/README.md`, "No soft reboot"). The Argon case's power-off hook and `config.txt` changes (I2C) need a full reboot anyway.

`sudo bootc rollback` goes back to the previous image.

**greenboot** checks every boot. The required checks (`/usr/lib/greenboot/check/required.d`) must pass, or the Pi reboots and, after a few failed attempts, goes back to the previous image. They are sshd running and Garage's unit generated. Then, once the data disks are mounted: NFS serving its exports and Garage answering `/health`. The disks unlock through Tang on another host. If they aren't mounted after 5 minutes, the disk checks are skipped instead of rolling back a good image. `wanted.d` only logs warnings: NetBird, Tailscale, the metrics units, the Argon fan/RTC services (also when masked), the disks unlocked. A failed health check sends a ntfy alert. Check the result with `journalctl -b -u greenboot-healthcheck`.

If the first boot with greenboot fails its checks, GRUB can be left with `boot_counter=-1` and boot the rollback entry after the next update (seen on the public node). Reset it with `sudo mount -o remount,rw /boot && sudo grub2-editenv /boot/grub2/grubenv unset boot_counter && sudo grub2-editenv /boot/grub2/grubenv set boot_success=1`. A stale `/etc/motd.d/boot-status` from Fedora IoT's own greenboot can be deleted.

### Installation

On a Raspberry Pi 4, install Fedora IoT first (with an SSH public key for the user, see [`ignition/`](ignition/README.md)), then switch to this image.

1. Check that the root filesystem fills the SD card: `df -h /sysroot`. If it's still the image's ~3.5 GB (`--resizefs` not used), grow the partition first: the switch downloads more than that and fails.
2. Switch and reboot:
   ```bash
   sudo bootc switch ghcr.io/roukydesbois/bootc-images/nas-argon-eon:latest
   sudo systemctl reboot
   ```
3. After the reboot:
   - `diff /usr/etc/crypttab /etc/crypttab` is empty: `/etc` files changed locally are kept over the image's.
   - Reboot once more so the I2C bus is on (see [Argon EON case](#argon-eon-case)).

SSH only accepts public keys, and only those in the image's own list, `/usr/share/bootc-images/ssh/roukydesbois.keys` (`common/`, the GitHub account's keys, one per device; `/etc/ssh/sshd_config.d/40-authorized-keys-ignition.conf`, #165). `~/.ssh/authorized_keys` and Ignition's `~/.ssh/authorized_keys.d/ignition` are ignored: Ignition's keys only serve the first login on Fedora IoT, before the rebase. A device added to the list gets in after the next image update, without touching the NAS; one removed from it loses access the same way.

After choosing an older entry by hand in the boot menu, check `sudo bootc status`: during the evora install that made the old Fedora IoT deployment the default. `sudo bootc rollback` switches back.
