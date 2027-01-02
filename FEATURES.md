# SymbiOS Features

User-facing platform features, as managed through the WebUI under
**Settings** (plus the main management areas at the end). Each entry names
the Settings page, the Ansible playbook(s) behind it, the `inventory.yml`
variables it manages, and the health check that monitors it.

Docker application services (Nextcloud, Home Assistant, Matrix, …) are
**not** listed here - they are auto-discovered from their `# docs:` header
and documented in the WebUI under **Services**.

Conventions used below: all host operations run through `symbios-exec.sh`
(the WebUI never touches host files directly); a real inventory change
triggers a `uses_vars`-driven playbook apply (live output in the exec modal),
while unchanged, check-only and no-playbook settings do not; secrets are
passed via stdin, never on the command line. Companion: SCRIPTS.md
describes the same domains from the CLI side
(`symbios-settings-<slug>.sh`); documentation index: DOCS.md. The
machine-readable field reference is generated
(`symbios-settings-docs.sh`, committed as settings-fields.md).

---

## Access & Identity

### DNS (`/settings/dns/`)
Public name of the server (e.g. `my-server.dedyn.io`), via deSEC DynDNS or a
self-managed domain. Prerequisite for Traefik routing and Let's Encrypt.
- Playbooks: `base-services/dedyn.yml` (deSEC mode only), then the normal
  `uses_vars`-driven apply of `traefik.yml` and `authelia.yml` (no `--force`)
- Vars: `dns_mode` (`desec`|`self-managed`), `ddns_apikey`, `ddns_host`,
  `ddns_ipv6`, `base_domain`, `dns_configured`

### Mailserver / SMTP (`/settings/mailserver/`)
Outgoing mail account used for 2FA mails and notifications. Includes
provider auto-discovery and a test-mail button.
- Playbook: `base-services/smtp.yml` (plus `authelia.yml` when 2FA mail changes)
- Vars: `smtp_server`, `smtp_port`, `smtp_tls`, `smtp_user`, `smtp_password`, `smtp_from`
- Healthcheck: `smtp`

### Notifications (`/settings/notifications/`)
Health-check alerts and system mails to `root`, delivered by mail and/or
into an E2EE-encrypted Matrix room. At least one channel must work.
A healthcheck that stays in the same error or warning state is repeated every
six hours, so a persistent problem does not disappear after the first mail.
- Playbooks: `base-services/notifications.yml`, `base-services/matrix-client.yml`
- Vars: `notify_mail_enabled`, `notify_mail_to`, `notify_level`,
  `notify_matrix_enabled`

### Matrix Account (`/settings/matrix/`)
Sender account (homeserver, user, room, password or token) used by the
matrix-client daemon for notifications.
- Playbook: `base-services/matrix-client.yml`
- Vars: `matrix_homeserver`, `matrix_user`, `matrix_password`, `matrix_token`, `matrix_room`

### Login & 2FA (`/settings/auth/`)
Authelia second factor enforcement for all web services. Can only be enabled
when an SMTP sender is configured (codes must reach the user).
- Playbook: `base-services/authelia.yml`
- Vars: `twofa_enabled`, `twofa_lan_bypass`
- Healthcheck: `twofa`

With `twofa_lan_bypass` enabled, logins from the standard private ranges
(RFC1918 + ULA + loopback) are downgraded to one factor, so logins from the LAN
skip the second factor while remote logins keep it. This applies to both the
access control rule (forward-auth services) and the named OIDC client
authorization policy `default` (OIDC services such as Nextcloud or Open WebUI).

Per-user exemption: members of the LDAP group `no2fa` skip the second factor
from anywhere (LAN and WAN alike). The playbook creates the group empty on
every system; membership is managed in the WebUI under Users & Groups. The
rules take effect from the next login, no Authelia restart needed.

### Security (`/settings/security/`)
Global password policy (`none`…`paranoid`) for admin/user passwords. Network
exposure of web hosts moved to Settings -> Access; `webui_public_access` is
still honoured as an upgrade fallback for the WebUI router only.
- Playbook: none for the policy (enforced by the WebUI/LDAP tooling)
- Vars: `password_policy`

### Network Access (`/settings/access/`)
Decides per Traefik host whether it accepts only internal traffic
(LAN/VPN/loopback) or also internet traffic. Internet access is the default;
`internal` adds the existing
`allowlocalipsonly@file` middleware to the host's HTTPS router (RFC1918,
IPv6 ULA, link-local, loopback); `internet` adds no network middleware. Ports
80/443 stay open globally, so this is a layer-7 decision per hostname, and
Authelia still applies independently. Deliberately local routers (Home
Assistant Matter) and deliberately public ones (Mastodon federation and
WebFinger, Matrix federation, ACME/TURN challenges, Authelia itself) keep
their intended exposure. The global default can be overridden per service,
including from the "Network access" selector on supported service detail pages.
Reverse-proxy forwards follow the global default too; their `open|local|authelia`
choice stays independent of network exposure.
- Playbooks: `base-services/traefik.yml` and every playbook rendering a
  Traefik provider snippet (via `shared-tasks/traefik-access.yml`)
- Script: `scripts/symbios-settings-access.sh` (single source of truth)
- Vars: `traefik_default_access` (`internal`|`internet`, default `internet`),
  `traefik_service_access` (service name -> `default`|`internal`|`internet`)

### Security Certificates / TLS (`/settings/acme/`)
Which ACME server issues the Let's Encrypt certificates Traefik serves and
auto-renews (production vs. staging).
- Playbook: `base-services/traefik.yml`
- Vars: `acme_server` (plus fixed resolver `acme_resolver: letsencrypt`)
- Healthcheck: `certs`

### SSH Keys (`/settings/ssh-keys/`)
`root` login keys (`/root/.ssh/authorized_keys`). The WebUI's own
exec-gateway key (`symbios-base-webui`) is always preserved and hidden.
- Playbook: `base-services/ssh-keys.yml`
- Script: `scripts/symbios-write-authorized-keys.sh` (stdin, atomic replace)

---

## Network

### Port Forwarding (`/settings/port-forwarding/`)
Opens ports 80/443 (optional: SSH 33) on the home router, automatically via
UPnP/TR-064 (FRITZ!Box incl. static-IP reservation) or with a manual guide.
IPv6 forwards are mirrored into UFW so a reapply re-opens them.
- Scripts: `scripts/symbios-router-upnp.sh` (+ `symbios-router-fritz.py`)
- Vars: `port_forwarding_method` (`auto`|`manual`), `port_forwarding_configured`,
  `port_forwarding_static_ip_configured`, `ufw_extra_inbound`, `router_upnp_user`,
  `router_upnp_password`

### WLAN Access Point (`/settings/wlan-accesspoint/`)
Wireless network via hostapd (WiFi only - no routing/DNS/DHCP). The config
lives on the encrypted volume, so hostapd is deliberately **not**
systemd-enabled; `rc.local` starts it after the mount.
- Playbook: `base-services/wlan-accesspoint.yml`
- Vars: `ap_interface`, `ap_name`, `ap_passphrase`, `ap_country`,
  `ap_enabled`, `ap_configured`
- Healthcheck: `symbios-healthcheck-wlan-ap.check`

### Network Bridges (`/settings/network-bridges/`)
Attaches unused physical interfaces to existing Linux bridges (e.g. `wlan0`
to `br-lan`). Applied immediately, persisted in `/etc/rc.local` across
reboots. Docker/SymbiOS bridges are hidden and cannot be picked.
- Playbook: `base-services/network-bridges.yml`
- Script: `scripts/symbios-bridge-assign.sh` (apply + rc.local block),
  `scripts/symbios-bridge-list.sh` (JSON for the WebUI)
- Vars: `bridge_assignments` (e.g. `{wlan0: br-lan}`)
- Healthcheck: `symbios-healthcheck-network-bridges.check`

### OpenVPN Client (`/settings/openvpn/`)
Client tunnels into remote networks (e.g. an IoT network behind another
router, used by Home Assistant for Shelly & co.). Multiple named tunnels;
per tunnel either **upload** a `.ovpn`/`.conf` once or **fetch** it on a
cron schedule from a command (e.g. `scp` from the router). Start/stop,
enable/disable, re-fetch, delete and a journal viewer per tunnel.
- Playbook: `base-services/openvpn-client.yml`
- Vars: `openvpn_clients` (`{<name>: {enabled, mode (upload|fetch),
  interface, fetch_cmd, cron, ufw_allow: [{port, proto}]}}`),
  `openvpn_configured`
- Scripts: `scripts/symbios-openvpn-client.sh` (`list|status|up|down|
  enable|disable|delete|fetch|log`),
  `scripts/symbios-write-openvpn-config.sh` (stdin upload)
- Healthcheck: `symbios-healthcheck-openvpn.check`
- Security model: tunnel configs hold private keys and live **only**
  encrypted on the data volume (`<base-services>/openvpn/`, 0700). They are
  bind-mounted into `/etc/openvpn` after the mount (no fstab entry, never
  any plaintext on the SD card) and the units have no systemd autostart -
  `rc.local` binds and starts the enabled tunnels after the LUKS unlock,
  so dependents (e.g. Home Assistant) always find the interface ready.

### WireGuard Client (`/settings/wireguard/`)
Client tunnels into remote networks (e.g. an IoT network behind another
router, or a VPN provider). Multiple named tunnels; the config of a peer
is **uploaded** (file picker or paste). Start/stop, enable/disable, delete
and a journal viewer per tunnel. The tunnel name is the interface name.
- Playbook: `base-services/wireguard-client.yml`
- Vars: `wireguard_clients` (`{<name>: {enabled, dns, hooks,
  ufw_allow: [{port, proto}]}}`), `wireguard_configured`
- Scripts: `scripts/symbios-wireguard-client.sh` (`list|status|up|down|
  enable|disable|delete|log|boot-start`),
  `scripts/symbios-write-wireguard-config.sh` (stdin upload + runtime render)
- Healthcheck: `symbios-healthcheck-wireguard.check`
- Security model: the raw config holds the private key and lives **only**
  encrypted on the data volume (`<base-services>/wireguard/`, 0700). Only a
  sanitized runtime copy (`<name>.runtime.conf`) is bind-mounted into
  `/etc/wireguard` after the mount, so no plaintext ever lands on the SD
  card. The sanitizer always drops `SaveConfig`; the `DNS` lines and the
  `PreUp`/`PostUp`/`PreDown`/`PostDown` hooks of the config only reach the
  applied copy when the tunnel enables them (`dns` / `hooks`, both default
  off - hooks run as root, DNS lines rewrite the host resolver). The units
  have no systemd autostart: after the LUKS unlock `rc.local` calls
  `boot-start`, which binds the runtime configs and starts the enabled
  tunnels (the enable flag lives in the inventory, so a disabled tunnel
  never comes back after a reboot).

### Reverse Proxy (`/settings/reverse-proxy/`)
Publishes external targets (other hosts, appliances, AI boxes) under public
hostnames through Traefik. One entry maps one hostname to one backend
(`http(s)://target:port`) with access control (open, local-networks-only,
Authelia) and always gets a Let's Encrypt certificate. Applied without
restarting Traefik (file provider watching); per-route test button included.
- Playbook: `base-services/traefik-proxy.yml` (renders `proxy-<name>.yml`
  into the Traefik providers dir, removes orphaned snippets)
- Script: `scripts/symbios-traefik-proxy-apply.sh` (single source of truth,
  also used by the WebUI: `list|dump|add|set|delete|toggle|apply`,
  `--import <dir>` converts hand-written provider snippets)
- Data: `<config>/traefik/forwards.yml`

---

## Power

### Suspend (`/settings/suspend/`)
Suspends configured hosts over SSH once they have been idle longer than
their timeout (no requests, no active connections, no blocking checks).
A host never suspends itself; `/tmp/no-suspend` (non-empty) blocks a
suspend on both sides. Per-target dry-run shows which check would prevent
a suspend, without suspending.
- Playbook: `base-services/wol-suspend.yml` (shared with Wake-on-LAN)
- Scripts: `scripts/symbios-wol-suspend-apply.sh` (single source of truth,
  also used by the WebUI: `list|dump|add-wake|set-wake|add-suspend|
  set-suspend|delete|toggle-wake|toggle-suspend|apply`, `--check <target>`
  dry-run, `--wake <target>`, `--status`),
  `scripts/symbios-wol-watch-idle.sh` (5-minute loop, systemd instance
  `wol-idle@<name>`), `scripts/symbios-wol-common.sh` (shared checks)
- Data: `<config>/power/targets.yml` (shared)
- Boot model: the watchers are **not** systemd-enabled. `wol-tail@<name>` and
  `wol-idle@<name>` need paths below `/symbios` (scripts, SSH key, access log),
  so they are registered as after-mount units and started by
  `symbios-after-mount.sh` after LUKS unlock, never at boot.
- Sleeping targets pause their Traefik monitoring: on suspend the target's
  hostnames land in `<config>/power/asleep` (skipped by the `traefik`
  healthcheck instead of erroring on expected 502s); the idle watcher
  removes them once the target answers ping again.

### Wake-on-LAN (`/settings/wake-on-lan/`)
Wakes sleeping hosts with a magic packet - automatically when one of their
hostnames is requested (matched against the Traefik access log) or manually
with the Wake button per target. The target needs no agent, only its MAC
address and Wake-on enabled in the BIOS.
- Playbook: `base-services/wol-suspend.yml` (shared)
- Scripts: `scripts/symbios-wol-watch-tail.sh` (log tail, systemd instance
  `wol-tail@<name>`), same apply script as Suspend
- Data: `<config>/power/targets.yml` (shared)
- Two wake signals, same rate limit: the access-log tail (the log line is
  written only when the request completes, so a request held by the retry
  middleware of a woken-on-demand forward can be minutes late) and a
  SYN-SENT watch in the Traefik network namespace (fires seconds after the
  request arrives). Retry forwards get a probe router (`proxy-<name>-probe`,
  rendered by `traefik-proxy.yml`): `GET /` reaches the backend only from
  clients inside the target's own /16 network (an `ipAllowList` guard
  derived from the target), so health checks and polls from elsewhere are
  rejected with 403 without a dial and never pollute the SYN-SENT signal,
  while LAN clients still reach the backend's dashboard at `/`.

---

## Data & Storage

### Data Disk (`/settings/disk/`)
Moves `/symbios` from the SD card to a separate disk, optionally LUKS
encrypted, with rollback/change-password/unmount operations.
- Script: `scripts/symbios-data-partition.sh` (`list|setup|status|…`)
- Healthcheck: `disk`

### Media (`/settings/media/`)
Central media locations (`audio`, `images`, `videos`, `movies`, `series`,
`books`, `documents`, `inbox`, `shared`) plus per-directory quotas. Services
mount these instead of inventing their own paths; missing directories are
created on apply. Details: `mediapaths.md`.
- Playbook: `base-services/media.yml`
- Vars: `media_root`, `media_audio`, `media_images`, `media_videos`,
  `media_movies`, `media_series`, `media_books`, `media_audiobooks`, `media_documents`,
  `media_inbox`, `media_shared`, `media_gid` (fixed `31000`), `media_quota_*`

### Shares (`/settings/shares/`)
Group directories below the media root (`shared/<name>`, mode 2770, owning
LDAP group `shared-<name>` by default). Membership is managed under Users &
Groups; only empty shares can be deleted.
- Script: `scripts/symbios-media-share.sh` (+ `symbios-sftp-share-homes.sh`
  for `home/<uid>` landing dirs)
- Views: `webui/main/views_shares.py`

### Maintenance (`/settings/maintenance/`)
One configurable daily window for both maintenance phases: backup first
(when enabled), then all update modules. One cron job starts
`symbios-maintenance.sh`, so the phases can never overlap. The backup phase
is bounded by `backup_max_runtime` (backup settings), so a stalled remote
target cannot starve the update phase. The page shows
the effective schedule, both last-run results and a run-now button.
- Playbook: `base-services/maintenance.yml`
- Scripts: `scripts/symbios-maintenance.sh`,
  `scripts/symbios-settings-maintenance.sh`
- Vars: `maintenance_time` (24h `HH:MM`, default `00:05`)

### Backup (`/settings/backup/`)
Daily restic snapshots of all data - always encrypted, in the local
repository and/or on your own backup servers over SSH, with per-service
scopes, excludes, snapshot browser, repository password handling, restore
planner and a run-now button. Untested backups are none: restore is a
first-class flow. The nightly run is the backup phase of the maintenance
window (`Settings -> Maintenance`).
- Playbook: `base-services/backup.yml`
- Scripts: `scripts/symbios-backup.sh` + `backup.d/`,
  `scripts/symbios-backup-list.sh`, `scripts/symbios-restore.sh`
- Vars: `backup_servers` (unified target list, plus the legacy
  `backup_server_host/port/user/path` primary keys), `backup_exclude`,
  `backup_keep_daily/weekly/monthly`, `backup_max_runtime` (seconds, default
  `21600`, `0` = no limit; a stopped run never blocks the update phase)
- Healthcheck: `backup`

---

## System

### Updates (`/settings/updates/`)
Daily unattended upgrades (OS, apps, SymbiOS itself) after the backup
phase of the maintenance window, plus manual runs at any time
(Debian/Docker/SymbiOS modules, up to 2 h exec-modal jobs).
- Playbooks: `base-services/autoupdate.yml`, `base-services/maintenance.yml`
- Scripts: `scripts/autoupdate.sh` + `autoupdate.d/`
- Optional reboot policy (`Settings -> Security`): a pending reboot (apt
  marker or newer installed kernel) warns immediately; `reboot_max_days`
  decides when `reboot_auto` schedules the reboot with a five minute delay in
  the maintenance window.

### Language & Timezone (`/settings/localization/`)
Timezone (from the host's `timedatectl` list), keyboard layout (from
`symbios-list-keyboards.sh`) and locale. Explicitly confirmed via the WebUI.
- Playbooks: `base-services/localization.yml`, `base-services/raspberry.yml`
- Vars: `timezone`, `keyboard`, `locale`, `localization_configured`

### AI (`/settings/ai/`)
Optional OpenAI-compatible endpoint (server URL + API key) consumed by the
`openwebui`/`opencode` service playbooks. Includes a `/models` connection
check that saves nothing.
- Vars: `ai_server`, `ai_apikey` (removed again when cleared)

### AI Speech (`/settings/ai-speech/`)
Speech-to-text (Whisper proxy) and text-to-speech endpoints for OpenWebUI
voice features, plus their models. Empty keys fall back to `ai_apikey`.
- Vars: `ai_stt_url`, `ai_stt_key`, `ai_stt_model`,
  `ai_tts_url`, `ai_tts_key`, `ai_tts_model` (removed again when cleared)

### AI Image (`/settings/ai-image/`)
ComfyUI server for OpenWebUI image generation and image editing, plus the
checkpoints to use. Empty edit fields fall back to the generation values.
- Vars: `ai_image_url`, `ai_image_model`,
  `ai_image_edit_url`, `ai_image_edit_model` (removed again when cleared)

### AI Search & RAG (`/settings/ai-search/`)
Retrieval backends for OpenWebUI: the Tika server URL used for document
text extraction and the SearXNG query URL (with `<query>` placeholder)
for web search.
- Vars: `ai_tika_url`, `ai_searxng_url` (removed again when cleared)

### Config Editor (`/settings/config/`)
Raw `inventory.yml` editor with YAML validation, automatic `.bak` backup
and full reapply. Escape hatch for everything the forms do not cover.

### Custom Playbooks (`/settings/playbooks/`)
Upload your own Ansible playbooks (`services/<name>.yml` shape with a
`# docs:` header) - they appear in the Services catalog like built-ins.
Format reference: `webui/main/docs/playbooks.md`.

---

## Management areas (main navigation)

- **Users & Groups** (`/users/`, `/groups/`) - LDAP users (`inetOrgPerson` +
  `posixAccount`), SSH keys per user (`sshPublicKey`), group membership incl.
  `<service>-users`/`-admins` access groups and the protected `media` group.
- **Services** (`/services/`) - Docker app catalog from playbook `# docs:`
  headers, with install/start/stop/logs/health per service.
  Format reference: `webui/main/docs/services.md`.
- **Health** (`/health/`) - `runchecks.sh` results (5-minute loop over
  `runchecks.d/*.check`), per-minute dashboard history (7 days, crash/leak
  forensics), trend sparklines, per-check re-runs.
- **Logs** (`/logs/`) - live host + container log streaming.
- **File Manager** (`/filemanager/`) - browse the data volume from
  `file_manager_root` (`/symbios`), with user-defined scripts
  (`file_manager_scripts`).
- **External Systems** (`/external-systems/`) - managed remote hosts (e.g.
  for offsite jobs) with connection tests.
- **Initial Setup** (`/setup/`) - guided assistant: connection type,
  localization, DNS, port forwarding, first users. State derived from
  inventory + LDAP, never duplicated (see `setup_status.py`).
