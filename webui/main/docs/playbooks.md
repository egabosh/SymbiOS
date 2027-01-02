# Custom Playbooks

## How to build your own service playbook

### 1. Create the playbook

Create a file `services/<name>.yml` with two parts:
a `# docs:` header (WebUI metadata) and the Ansible tasks.

### 2. The `# docs:` block

The `# docs:` block at the top of the file tells the WebUI everything it needs
to know: title, description, available actions, status checks, and log streams.

```yaml
# docs:
#   short_description: Deploy the Nextcloud service
#   description: Deploys Nextcloud together with its database and storage.
#   url: "https://nextcloud.{{ base_domain }}"
#   author: Your Name
#   version: '1.0'
#   license: GPLv3
#   category: Service
#   service_control:
#     services:
#       - name: nextcloud
#         type: docker
#         compose_file: /symbios/services/nextcloud/docker-compose.yml
#         status: test -d /symbios/services/nextcloud || exit 2; docker compose -f /symbios/services/nextcloud/docker-compose.yml ps | grep -q "Up "
#     logs:
#       - name: nextcloud
#         command: docker compose -f /symbios/services/nextcloud/docker-compose.yml logs -f --tail=100
#   uninstall:
#     stop: docker compose -f /symbios/services/nextcloud/docker-compose.yml down
#     program_paths:
#       - /symbios/services/nextcloud/
#       - /symbios/base-services/traefik/providers/nextcloud.yml
#       - /usr/local/sbin/runchecks.d/symbios-healthcheck-nextcloud.check
#       - /usr/local/sbin/autoupdate.d/nextcloud.update
#       - /symbios/ldap-groups.d/nextcloud-admin-sync.hook
#   actions:
#     start:    docker compose -f /symbios/services/nextcloud/docker-compose.yml up -d
#     stop:     docker compose -f /symbios/services/nextcloud/docker-compose.yml down
#     restart:  docker compose -f /symbios/services/nextcloud/docker-compose.yml restart
```

#### Fields

- **`short_description` / `description`** - title and longer text shown in the WebUI.
- **`url`** - web interface URL for the service. Jinja variables like `{{ base_domain }}` are resolved automatically. Displayed as a clickable link on the service detail page and, for HTTP(S) URLs, on the user portal.
- **`access`** - LDAP groups that may use the service: `admin_group`, `user_group` (or a single `user_group`). Use `none:` with an explanatory text when the service manages its own users. The user portal at `portal.<base_domain>` uses these groups to filter tiles; keep them in sync with the playbook's Authelia ACL subjects.
- **`icon`** - optional Bootstrap icon class (e.g. `bi-cloud`) for the portal tile; defaults to `bi-box-seam`.
- **`author`, `version`, `license`, `copyright`, `min_ansible_version`, `platforms`, `category`** - informational metadata.
- **`install_mode`** - base-services only. Required when a base playbook is intentionally **not** listed in `install.sh`. Allowed values: `deferred` (applied later from the WebUI after prerequisites such as `base_domain`), `settings` (installed only when its settings or targets are configured), `optional` (explicit opt-in feature) and `repair` (re-asserts state created by another playbook). `symbios-settings-check.sh --static` fails on any `base-services/*.yml` that is neither in `install.sh` nor marked here.
- **`service_control.services[]`** - one entry per container:
  - **`name`** - container/service name
  - **`type: docker`** - service type
  - **`compose_file`** - path to the Docker Compose file
  - **`status`** - shell command; exit code tells the WebUI the state:
    - `0` = running
    - `2` or `4` = not installed
    - anything else = stopped/error
- **`service_control.logs[]`** - each item has a `name` and a `command` for live log following.
- **`uninstall`** - controls the 3-mode uninstall feature (Uninstall, Uninstall (keep data), Delete Userdata). The service dir is derived automatically for playbooks below `services/` as `$services_root/<name>/`; everything inside it (compose file, env, bind-mounted data) is treated as the service's data:
  - **`stop`** - whitelisted shell command to stop the service before deletion (`docker compose ...`, `systemctl ...` or `virsh ...`). In "full" and "program" mode a plain `docker compose ... down` is extended with `--rmi all` so the container images are removed as well (scoped to this compose project).
  - **`commands`** - optional list of whitelisted cleanup commands, executed in "full" mode only (e.g. `ufw delete allow ...`, `systemctl disable --now ...`, `userdel ...`). Allowed prefixes: `docker compose`, `systemctl`, `ufw`, `userdel`, `groupdel`, `smbpasswd`, `deluser`, `delgroup`, `virsh`, plus bare `symbios-*.sh` repo scripts (no path, reviewed + idempotent - use these instead of inline `rm`/`ip`). A failing command is logged but does not abort the uninstall.
  - **`ldap_groups`** - optional list of LDAP groups deleted via `symbios-ldap-groups.sh --delete` in "full" mode, even if they still have members. Defaults to the groups named in `docs.access` (`admin_group`/`user_group`). A failing deletion is logged but does not abort the uninstall.
  - **`authelia_blocks`** - optional list of Ansible managed block marker suffixes (e.g. `"OIDC nextcloud"`, `"dabo ACCESS CONTROL"`) removed from the Authelia configuration (`authelia-data/configuration.yml`) in "full" mode. The result is validated as YAML before it is accepted (a backup is kept next to the file); Authelia is restarted afterwards when something changed. If validation fails the uninstall is aborted before anything else gets deleted.
  - **`service_dir`** - optional explicit service dir path. Must live below the services root. Only needed if it cannot be derived from the playbook name.
  - **`program_paths`** - list of files/dirs installed OUTSIDE the service dir (Traefik provider snippet, healthcheck script, autoupdate module, systemd units, scripts). Deleted recursively in "full" and "program" mode.
  - **`userdata_paths`** - legacy: extra data dirs outside the service dir. Deleted recursively in "full" and "reset" mode. Normally not needed anymore since everything below the service dir counts as userdata.

  Mode behaviour:

  | | Uninstall (full) | Uninstall (keep data) | Delete Userdata (reset) |
  |---|---|---|---|
  | stop command | yes (+`--rmi all`) | yes (+`--rmi all`) | yes |
  | `commands` cleanup | yes | no | no |
  | `ldap_groups` | deleted | no | no |
  | `authelia_blocks` | removed + Authelia restart | no | no |
  | service dir | deleted completely | kept completely (incl. compose + data) | deleted completely |
  | `program_paths` | deleted | deleted | kept |
  | state entry | removed | removed | stays set |
  | playbook re-run | no | no | yes (fresh reprovisioning) |
- **`actions`** - mapping of action name to shell command. Every key becomes a button in the WebUI. Common names: `start`, `stop`, `restart`, `reload`.
- **`type`** - optional target/system type. Groups playbooks in the WebUI and selects which external systems they can run on (e.g. `OpenWrt`, `linux-mint`). The location decides local vs. remote: playbooks below `external-services/` are always executed on an external system, playbooks below `services/` and `base-services/` run locally on the SymbiOS host. Write it flat (`type:`); the legacy nested form (`target.type:`) is still accepted for backwards compatibility. The set of all distinct declared types feeds the "System Type" dropdown under Settings → External Systems, so a new type appears there automatically as soon as any playbook declares it.
- **`params`** - optional input fields rendered before a remote run. Each entry is a mapping with `name` (variable name passed as Ansible extra var), `label`, `type` (`text`, `number`, `password`, `select`), optional `required`, `default`, `placeholder` and `help` (a short explanation rendered below the field):
  ```yaml
  #   params:
  #     - name: cname
  #       label: CNAME name
  #       type: text
  #       required: true
  #     - name: proto
  #       label: Protocol
  #       type: text
  #       default: tcp
  #     - name: client_num
  #       label: Client number
  #       type: number
  #       required: false
  #       placeholder: next free
  #       help: Empty = next free number between 2 and 254.
  ```
  A parameter that is left empty arrives as an empty string. A playbook derives
  the effective value on the target and keeps it in a **separate variable**
  (`client_num_resolved` in the WireGuard playbooks): `set_fact` can never
  override an extra var, so the input variable itself stays empty.
  Standalone compatibility: parameters with a `default` are written into the
  playbook's `vars:` (extra vars from the WebUI take precedence), parameters
  without one are asserted in a `pre_tasks:` guard that names the missing
  value. A direct `ansible-playbook` run therefore never fails with a bare
  `undefined variable` message.
- **`requires`** - optional list of playbooks this one depends on. Shown on the detail page and checked per selected external target against the target's synced state (`config/external-systems/states/<target>.json`, filled from `/etc/symbios/managed.json`):
  ```yaml
  #   requires:
  #     - playbook: openwrt_master.yml
  #       reason: Needs the base setup
  #     - playbook: openwrt_wireguard_tor.yml
  # ```
  Dependencies are never global: the same playbook may be applied on one target and missing on another.

Base-service playbooks that are part of the platform baseline must be added to
`install.sh` in the right order. `symbios-update.sh` only installs newly added
base playbooks once when they appear in `install.sh`; a baseline playbook that
is missing there never reaches existing installations. Intentional exceptions
must carry `install_mode` in the `# docs:` block so the static check can tell
them apart from an oversight.

### 3. The Ansible tasks

```yaml
---
- name: myapp
  hosts: all
  vars:
    service_name: "myapp"
    service_domain: "{{ base_domain }}"
  tasks:
    # Create the service directory
    - name: Create service directory
      ansible.builtin.file:
        path: {{ services_root }}/{{ service_name }}
        owner: root
        group: docker
        state: directory
        mode: '0550'

    # Write the Docker Compose file
    - name: {{ services_root }}/{{ service_name }}/docker-compose.yml
      ansible.builtin.blockinfile:
        path: {{ services_root }}/{{ service_name }}/docker-compose.yml
        create: yes
        mode: "0440"
        owner: root
        group: docker
        marker: "# {mark} ANSIBLE MANAGED BLOCK"
        block: |
          services:
            {{ service_name }}:
              image: myregistry/myapp:latest
              restart: unless-stopped
              networks:
                - traefik
          networks:
            traefik:
              external: true
        backup: yes
      notify: Restart {{ service_name }}

    # Traefik routing via the FILE PROVIDER
    - name: Traefik provider snippet for {{ service_name }}
      ansible.builtin.blockinfile:
        path: /symbios/base-services/traefik/providers/{{ service_name }}.yml
        create: yes
        mode: "0444"
        owner: root
        group: docker
        marker: "# {mark} ANSIBLE MANAGED BLOCK"
        block: |
          http:
            routers:
              {{ service_name }}:
                rule: "Host(`{{ service_name }}.{{ service_domain }}`)"
                entryPoints: ["https"]
                middlewares: ["secHeaders@file", "authelia@file"]
                service: {{ service_name }}
                tls:
                  certResolver: "{{ acme_resolver }}"
            services:
              {{ service_name }}:
                loadBalancer:
                  servers:
                    - url: "http://{{ service_name }}:8080"
        backup: yes

  handlers:
    - name: Restart {{ service_name }}
      ansible.builtin.shell: docker compose up -d
      args:
        chdir: {{ services_root }}/{{ service_name }}
```

---

## External services (remote playbooks)

Playbooks under `external-services/` target remote systems instead of the
SymbiOS host. Runnable playbooks stay flat and are prefixed by target type
(`openwrt_*.yml`); their reusable implementation may live in a subdirectory
that the catalog does not scan (`external-services/tasks/<type>/`). They run
over SSH from the WebUI.

| Rule | Detail |
|------|--------|
| Location | `external-services/<name>.yml` (runnable), `external-services/tasks/<type>/` (shared components) |
| Naming | `<type>_<topic>.yml` (e.g. `openwrt_dns.yml`) |
| Target type | `docs.type` (`OpenWrt`, `Linux`, ...) selects the matching external systems |
| Execution | `scripts/symbios-run-remote-playbook.sh <target_id> <playbook> [--vars-stdin]` |
| Inventory | Built on the fly from `config/external-systems.yml` (`host`, `port`, `user`) |
| Facts | `gather_facts: no`; most targets are minimal images without Python |
| Saved vars | `scripts/symbios-external-params.sh`, merged by the runner as host_vars, then playbook_vars, then runtime stdin |
| Value validation | `scripts/symbios-external-params-validate.sh --json-stdin` runs on save and on every remote run; shell metacharacters are rejected |
| Installed state | A successful run records `external-services/<playbook> @ <target>` in `config/external-systems/installed-playbooks.yml`; listed per target in the WebUI and via `scripts/symbios-external-list.sh list` |

Standalone compatibility is mandatory: a playbook must keep working when run
directly with `ansible-playbook -i <inventory> <playbook>.yml`, without the
WebUI. Parameters with a default are baked into `vars:`, the rest is asserted
by a `pre_tasks:` guard, so a missing value produces one clear message instead
of an `undefined variable` error.

Foundation pattern: each target type has one foundation playbook that bundles
everything a fresh device needs to work. For OpenWrt, `openwrt_master.yml`
bundles the resolver foundation (packages, system, LAN addressing, SSH,
DHCP/DNS, mDNS, base firewall), IoT and Tor segments, remote logging and
autoupdate. `openwrt_slave.yml` bundles the same components and then converts a
secondary access point (gateway, DNS, no WAN, no local DHCP/DNS), matching
`openwrt-ab`. All reusable components live in `external-services/tasks/openwrt/`,
so the managed-state ids and UCI behaviour stay identical and physical routers
can keep running the old playbooks untouched. The two bundles are the primary
WebUI entries; their forms carry the options of the components they import,
while the per-item tools remain available as separate tiles.

The optional system services of the master (`asterisk`, `smtp`, `netboot`,
`dnscrypt`, OpenVPN/WireGuard servers, Telekom uplinks, FRITZ!Box) are selected
by the comma separated `services` parameter; the matching fields are part of
the master form, and a skipped service never runs its parameter asserts. The
per-item tools (`openwrt_dns.yml`, `openwrt_firewall_allow.yml`,
`openwrt_firewall_forwarding.yml`, `openwrt_ddns.yml`, `openwrt_wireless.yml`,
`openwrt_dhcp-hosts.yml`, WireGuard clients) remain separate WebUI tiles and
CLI playbooks. Values saved under the old playbook names are still merged via
`_playbook-compat.json`.
When changing a bundle, check the UCI keys (or equivalent settings) for
conflicts first - the merged result must stay idempotent.

For Linux Mint, `mint_master.yml` is the same foundation pattern: the
components under `external-services/tasks/mint/` (basics packages, system
setup - mirror pin, apt cleanup, dist-upgrade, fonts, hostname, user groups -
host config - profile, logging, firewall, gaboshlib - the vnet0 guest network
- bridge, dnsmasq DNS/DHCP, NAT, pipewire audio - desktop settings, x11vnc
over SSH and browser policies) are imported as whole plays, so they keep
their own guards and managed-state ids and stay runnable standalone.
Fresh-install flow: bootstrap the SSH key with
`scripts/symbios-remote-install-key.sh`, register the system as
`type: linux-mint`, then run `mint_master.yml` once - the `domain` parameter
builds the `<host>.mint.<domain>` hostname (empty falls back to
`/etc/mydomain` on the target). The individual apps (`mint_signal.yml`, `mint_element.yml`,
`mint_hibiscus.yml`) and the KVM stack (`mint_kvm.yml`: guest components or
host qemu/libvirt, detected via the virtualization facts) are not part of
the bundle - install them individually when needed. The AI-stack and
tooling playbooks (`mint_llamacpp_*`, `mint_strata_*`,
`mint_whisper_stt_cpu.yml`, `mint_android_toolchain.yml`, ...) remain
separate WebUI tiles.

There is no standalone OpenVPN client playbook. The server playbooks on the
master generate one inline `.ovpn` file per host named in `<segment>_clients`
(`lan_clients`, `iot_clients`, `tor_clients`), copy it to that host over SSH and
set its `openvpn.<segment>vpn` UCI section. Each tunnel runs with a static
`tls-crypt` key (generated once, embedded in the client config) that protects
the control channel; the daily PKI cron renews certificates only within the
30-day expiry window and pushes a client config only when its content changed,
so steady-state runs do not restart tunnels. The physical slaves therefore become
IoT/Tor clients simply by being listed in `iot_clients` / `tor_clients` on the
master; `openwrt_slave.yml` needs no client import. The LAN server currently
pushes only to end devices, not to the slaves. To reproduce the client side on
a fresh target, enable the matching server service in `services` and fill in
the corresponding `*_clients` field of the master form.

### Saved variables for external targets

Repeated runs should not require typing the same values again. The host-side
CLI `symbios-external-params.sh` stores Ansible extra vars in the config dir:

```
external-systems/host_vars/<target>.yml
external-systems/playbook_vars/<target>/<playbook>.yml
```

`host_vars` apply to every playbook on the target, `playbook_vars` only to one
playbook. `symbios-run-remote-playbook.sh` merges them in that order; values
submitted on stdin with `--vars-stdin` override both. Secrets must stay on
stdin - the save CLI reads JSON from stdin and no value ever appears in argv or
in the exec audit log.

Before saving or running, both CLIs pipe the merged values through
`symbios-external-params-validate.sh`. It rejects values containing command
substitutions, backticks, shell operators or control characters, because the
target playbooks use `raw` shell tasks (no Python on the routers). New shared
setters should use `external-services/tasks/openwrt/uci-set.yml`, which quotes
values with `| quote` and includes the reusable validation task. Because of
that quoting, playbook values must never contain a literal `$(uci get ...)`:
it would be written verbatim and break the consuming daemon. Playbooks that
need the LAN address in a UCI value include
`external-services/tasks/openwrt/resolve-lan-ip.yml` and use
`{{ resolved_lan_ip }}`.

Host-side credentials for external systems can be kept in the central store
(`symbios-secret.sh`); use `f_secret_get_to_file <name>` from `symbios-lib.sh`
to pass them to clients without argv or stdout exposure. Saved remote-run
parameters themselves stay in `external-systems/` (see `SECURITY.md` for the
store's threat model and residual risks).

When standalone playbooks were folded into a bundle or a profile playbook,
`external-services/_playbook-compat.json` lists the old playbook names. The
params CLI also reads those saved `playbook_vars` entries, so an existing target
keeps its values after switching to the generic playbook. Precedence is
host_vars, legacy playbook vars, current playbook vars, runtime stdin.

The WebUI exposes the same storage through the **Vars** button on Settings ->
External Systems (host vars) and the **Save** button on the playbook detail
page (playbook vars). Password inputs are never submitted or saved.

When a saved host var uses a namespaced key because a generic name is already
used by per-record playbooks, declare it as `alias` on the matching
`docs.params` entry. The detail page then maps it onto the form field when
loading saved values, while an explicitly saved playbook var keeps precedence.
`openwrt_master.yml` uses this for `ip`/`lan_ip`, `mask`/`lan_mask` and
`ip6`/`lan_ip6`; `openwrt_slave.yml` uses it for `ip`/`lan_ip`.

A successful remote run registers the playbook in
`external-systems/installed-playbooks.yml` as
`external-services/<playbook> @ <target>`. The WebUI shows such playbooks as
installed in the sidebar, lists them per target under Settings -> External
Systems (Installed column) and on the playbook detail page ("Installed on"
section, with the last run timestamp per target). From the CLI,
`scripts/symbios-external-list.sh list [--target <id>] [--playbook <pb>]
[--json]` prints the same data. This state is deliberately separate from
`installed-playbooks.yml`, so a full reapply never tries to run remote
playbooks locally. Deleting an external system (or fully uninstalling the
OpenWrt VM service) removes its markers together with the target entry via
`symbios-external-system-cleanup.sh`.

### OpenWrt segment parameters

The reusable component playbooks under `external-services/tasks/openwrt/` keep the
physical routers' values as playbook defaults so standalone runs stay backward
compatible. The generic `openwrt_master.yml` exposes the combined parameter set
in the WebUI. Targets with different addressing (for example the OpenWrt VM)
override them via saved host vars:

| Playbook | Parameters (default) |
|----------|----------------------|
| `openwrt_master.yml` | `lan_device` (`br-lan`), `ipv6_uplink` (`true`); `lan_ip`/`lan_mask`/`lan_ip6`/`upstream_dns` are required and supplied by the target's saved host vars (or runtime params) |
| `openwrt_master.yml` (IoT part) | `iot_device` (`br-iot`), `iot_ip` (`192.168.143.1`), `iot_netmask` (`255.255.255.0`), `iot_subnet` (`192.168.143.0/24`), `iot_v6` (`fd12:3456:143::1`), `iot_ip6` (`fd12:3456:143::1/64`), `iot_prefix` (`fd12:3456:143::/64`), `iot_upstream_dns` (`127.0.0.56`), `ipv6_uplink` (`true`) |
| `openwrt_master.yml` (Tor part) | `tor_device` (`br-tor`), `tor_ip` (`192.168.142.1`), `tor_netmask` (`255.255.255.0`), `tor_subnet` (`192.168.142.0/24`), `tor_v6` (`fd12:3456:142::1`), `tor_ip6` (`fd12:3456:142::1/64`), `tor_prefix` (`fd12:3456:142::/64`), `tor_dns` (`127.0.0.56`), `tor_upstream_dns` (`127.0.0.56`), `tor_printer_ip` (`192.168.143.10`), `ipv6_uplink` (`true`) |
| `openwrt_dhcp-hosts.yml` | `iot_net_prefix` (`192.168.143.`), `tor_net_prefix` (`192.168.142.`) for the dnsmasq instance inference |

`openwrt_dhcp-hosts.yml` only needs the two prefixes when a target uses
different segments; the runtime `ip` is otherwise unchanged. The defaults above
are also documented in each playbook's `vars:` block.

Adding a new external playbook:

1. Drop the playbook in `external-services/<type>_<topic>.yml`.
2. Add a `# docs:` block with `type:` (and `params:`/`requires:` if needed).
3. Give every parameter either a `default` in `vars:` or an entry in the
   required list, so the guard and the WebUI form agree.
4. Include `_managed-state.yml` at the end of the tasks and set
   `managed_id`/`managed_playbook`/`managed_resource_type`/`managed_ref`.
5. `ansible-playbook --syntax-check` with a throwaway inventory.

### Managed state on the target (`/etc/symbios/managed.json`)

Every playbook that creates or changes a resource on an external target
records it in `/etc/symbios/managed.json` (generic, not OpenWrt-specific).
One entry per resource - a playbook that creates two DNS records produces two
entries with different ids:

```json
{
  "schema": 1,
  "entries": [
    {
      "id": "openwrt_dns_cname.yml/example.lan",
      "playbook": "openwrt_dns_cname.yml",
      "resource_type": "dns_cname",
      "ref": "cname=example.lan target=server.lan",
      "applied_at": "2026-10-27T12:34:56Z"
    }
  ]
}
```

- `id` = `<playbook>/<key>` where `<key>` is the identity of the resource
  (hostname, rule name, client name); playbooks that change one global setting
  use the bare playbook name. Re-applying the same values updates the entry in
  place instead of duplicating it.
- `ref` is a short human readable summary of the applied values. Secret
  parameters (`type: password`) are never written to the target.
- The write happens in the shared snippet `external-services/_managed-state.yml`
  (copied to `external-services/tasks/openwrt/_managed-state.yml` for imported
  components). It uses `raw` shell only, no Python on the target, and is best
  effort: a missing or read-only `/etc/symbios` never aborts the playbook run.
- A playbook that deletes resources sets `managed_remove_ids` (list of ids) and
  an empty `managed_id` for that run. The snippet then drops those entries
  instead of adding one:

  ```yaml
  - name: Record managed state
    ansible.builtin.include_tasks: _managed-state.yml
    vars:
      managed_id: ""
      managed_remove_ids:
        - "openwrt_wireguard-tor-client.yml/{{ client_name }}"
  ```

The WebUI pulls the file with `scripts/symbios-remote-sync.sh <target_id>` into
`config/external-systems/states/<target_id>.json`; the External Systems page
shows it per target ("Inventory") and `docs.requires` is checked against it.
Entries that no playbook recorded are not listed at all - the file only ever
contains what SymbiOS applied.

### Configuration backup of the target

`scripts/backup.d/openwrt.backup` (nightly, before the restic snapshot) calls
`scripts/symbios-openwrt-backup.sh`, which archives every system registered as
`type: OpenWrt` with the target's own `sysupgrade -b` into
`${data_root}/backups/openwrt/<id>/`. That archive contains exactly the keep
list of the device: `/etc/sysupgrade.conf` plus `/lib/upgrade/keep.d/*`.

Consequence for new playbooks: a file SymbiOS writes below `/etc` that is not
listed in `/etc/sysupgrade.conf` (written by the basics component at
`external-services/tasks/openwrt/basics.yml`)
is missing from the firmware upgrade **and** from the backup. Add it there.

### Home backup of Linux Mint systems

`external-services/mint_home_backup.yml` installs `restic` and
`scripts/mint-home-backup.sh` as `/usr/local/sbin/mint-home-backup.sh` on every
system registered as `type: linux-mint`. There is deliberately no cron job and
no central trigger: the user runs the script on the Mint machine when it is on
(`--dry-run` first, then the real run). It selects interactive users (UID
1000..65533, home below `/home`, bash/zsh/fish shell), excludes caches and
Trash, and writes an encrypted restic repository over SFTP on port 28 into the
private home of the target's own LDAP backup user. Seven daily snapshots are
kept. The next central restic snapshot picks the repository up with `/symbios`.

Setup is per target and intentionally split in two steps:

1. On the Mint system, install the client with `symbios_host` and a per-system
   `restic_password`. The playbook generates an ed25519 key at
   `/etc/symbios/home-backup/id_ed25519` and prints the public half.
2. On the SymbiOS host, add that public key under the target id to
   `<config>/services/sftp-share/backup-clients.yml` and run
   `services/sftp-share.yml`. The helper `symbios-sftp-backup-users.sh` then
   creates the LDAP user `backup-<id>`, its group `shared-backup-<id>`, the
   0700 home below `${media_root}/home/`, and the matching password file
   `<config>/services/sftp-share/backup-passwords/<id>`.

Each system therefore has its own restic password and its own private SFTP
directory: one Mint client cannot read or delete another system's repository.
The client sets a timestamped `/tmp/no-suspend` while it reads the homes so an
idle-suspend watchdog cannot suspend the machine mid-transfer.

### Package updates on the target

The autoupdate component at
`external-services/tasks/openwrt/autoupdate.yml` (imported by
`openwrt_master.yml`) installs `/etc/scripts/package-upgrade.sh` plus a daily
cron job (03:30 on the device).
The script upgrades the userspace packages with `apk` and reports a pending
release upgrade with `owut check`: one summary line per run goes to syslog
(and therefore to the log server), the full output to
`/var/log/package-upgrade.log` on the device.

The kernel is never touched by that job. The kmods feed path carries the
running kernel version, so a kernel change only arrives with a complete
release image - and that stays a manual `owut upgrade`/sysupgrade. An
unattended A/B flash of a router that serves DNS, DHCP and the VPN
concentrator is not worth the risk.

### rpcd fd-leak watchdog

The component at `external-services/tasks/openwrt/rpcd-watchdog.yml`
(imported unconditionally by both `openwrt_master.yml` and
`openwrt_slave.yml`, since rpcd runs on every router) installs
`/etc/scripts/rpcd-fd-watchdog.sh` plus a cron job (every 15 minutes).

rpcd - the ubus RPC backend behind LuCI and `ubus call` - leaks one file
descriptor per loaded ucode module over time. Near its 1024 fd soft limit
every session/login ubus call blocks until the ubus timeout, so each LuCI
page load takes ~30s (observed on openwrt-og after 19 days uptime: 1014 of
1024 fds were deleted ucode library inodes). The watchdog restarts rpcd only
when its open fd count crosses a threshold (default 800, one restart per hour
at most); procd respawns rpcd within a second and only active LuCI sessions
are dropped, so a healthy router is never touched. Log:
`/var/log/rpcd-fd-watchdog.log` on the device.

### Inventory and row actions (`docs.inventory`)

`/etc/symbios/managed.json` only knows what SymbiOS applied. Resources that
already existed (created by hand or by another tool) are therefore listed
**live from the target**: the playbook declares how, and the WebUI renders the
result. Columns and row actions come from the same block, so a new target type
needs no WebUI change.

```yaml
# docs:
#   inventory:
#     title: "Existing WireGuard Tor clients"
#     description: "Read live from the target."
#     command: |
#       ... shell snippet, run on the target, one record per line ...
#       ... fields separated by tabs, in the order of the columns ...
#     columns:
#       - key: "name"
#         label: "Client"
#     actions:
#       - name: "remove"
#         label: "Remove"
#         class: "danger"            # bootstrap color suffix
#         confirm: "Delete this client?"
#         playbook: "openwrt_wireguard-tor-client.yml"
#         vars:
#           client_name: "name"      # variable name -> column key
#         extra:
#           state: "absent"          # fixed values, always added
#       - name: "download"
#         label: "Download"
#         download:                  # fetches a file instead of running a playbook
#           filename: "{{ client_name }}.conf"
#           mime: "text/plain"
#           command: |
#             cat "/etc/wg_tor/{{ client_name }}.conf"
#         vars:
#           client_name: "name"
```

| Element | Meaning |
|---------|---------|
| `command` | Shell snippet piped to `sh -s` on the target over SSH. Prints one record per line, fields tab separated, in column order. Use plain POSIX shell (targets often have no Python). |
| `columns` | `key` is the JSON field name, `label` the table header. |
| `actions` | One button per row. `playbook` is the playbook to run (defaults to none, so it must be set), `vars` maps variable names onto column keys, `extra` adds fixed values. |
| `download` | Instead of a playbook run the action fetches a file: `command` (shell snippet, printed to stdout on the target), `filename` and `mime` for the browser. The command and the file name may use `{{ <var> }}` placeholders, which are filled from the action's `vars`. `display: inline` shows the file in an in-page preview modal instead of downloading it. `qr: true` renders the fetched text as an SVG QR code on the SymbiOS host; the target needs no QR package. Meant for small text files such as a client `.conf`. |
| `class` | Bootstrap button color (`secondary` when omitted). |

One action runs through the generic helper, which executes exactly what the
block declares:

```
scripts/symbios-remote-inventory.sh list <target_id> <playbook>
scripts/symbios-remote-inventory.sh action <target_id> <playbook> <action>   # row JSON on stdin
scripts/symbios-remote-inventory.sh download <target_id> <playbook> <action> # row JSON on stdin, file on stdout
```

The row travels as JSON on stdin (a mapped column may hold a secret), and the
helper calls `symbios-run-remote-playbook.sh` with the mapped values. For a
download the helper substitutes every declared variable shell-quoted into the
download command (an unknown placeholder is an error) and streams the file
content. The WebUI view holds no knowledge about the target's operating
system, the command language or the resource itself.

The WireGuard client playbooks add a second download action with `qr: true`:
the target sends only the filtered client `.conf`, and the WebUI renders it to
SVG through `symbios-text-qr.sh` on the SymbiOS host (`qrencode`, installed by
`basics.yml`). Routers therefore need no additional package. The Linux-only
`PostUp`/`PreDown` hooks are filtered out because mobile clients ignore them and
they make the code needlessly dense. OpenVPN profiles embed CA, certificate and
key (roughly 4-6 KB), which exceeds the capacity of a single QR code (~2.9 KB),
so those playbooks deliberately offer no QR action.

Removal is therefore a normal playbook run with `state: absent`: the playbook
itself deletes the resource (`uci delete` for OpenWrt) and records the removal
in `managed.json` via `managed_remove_ids`. A playbook that supports this
declares the parameter in its `vars:` (`state: "present"`) and asserts the
allowed values.


## Rules of thumb

- **Always join the `symbios_services` external network** - otherwise Traefik cannot reach the container.
- **Never use `traefik.*` Docker labels** - the Docker provider is disabled. Use a file-provider snippet instead.
- Pick a unique subdomain: `{{ service_name }}.{{ base_domain }}`
- Protect the route with `authelia@file` unless it must be public. Public routes still get `secHeaders@file`.
- Use `{{ acme_resolver }}` to select the Let's Encrypt resolver.
- For non-HTTP services (SFTP, TCP/UDP relays), just publish the port in Compose and open it with `ufw`.

---

## Playbook conventions

Layout, sharing and syntax rules for every playbook in `services/` and
`base-services/` (mirrors the Ansible section of `AGENTS.md`):

- **New base services must be listed in `install.sh`**: it is the single
  source of truth for the default set. `symbios-update.sh` compares the old
  and new revision and installs playbooks newly added there once, even on
  hosts that never registered them. A playbook that exists only on disk
  never reaches existing installations: updates otherwise run only
  registered playbooks whose own files changed.
- **Layout**: one play per file, `# docs:` header, `hosts: all`,
  `vars: service_name/service_domain`. Tasks in standard order:
  Guard -> Packages -> Directories -> Config -> LDAP -> Authelia -> Traefik
  -> Compose -> Healthcheck -> Autoupdate -> State. No service-local
  `tasks/` splits; complex services may use `<name>/templates/*.j2` and
  `<name>/features/*`.
- **Declared variables (`uses_vars:`)**: every `# docs:` header lists the
  inventory keys the playbook bakes into state (templates, env files, DB
  writes, `when:` gates) - everything EXCEPT path infra (`data_root`,
  `git_root`, `*_root`, ...) and derived play vars (`service_name`,
  `service_domain`). Scripts reading inventory live at runtime (cron,
  dispatchers) need NO entry; scripts running ONLY as playbook tasks
  (their values take effect on reapply) belong to the calling playbook.
  After a settings save, `<script> apply` re-runs declaring
  base-services always and declaring services when installed
  (`scripts/symbios-playbooks-for-vars.sh` resolves from these blocks -
  no curated chains anywhere). `symbios-check-uses-vars.py` verifies
  coverage (used-but-undeclared fails).
- **Platform gate (`applies_when:`)**: a hardware-conditional playbook
  declares `applies_when: raspberry_pi` next to `uses_vars:`; the
  resolver skips it on hosts that do not match (same
  `/proc/device-tree/model` test as `install.sh`), reported as
  `skip: ... (not applicable here: raspberry_pi)`. Without the key such
  a playbook lands in EVERY `apply` chain that touches one of its vars -
  `uses_vars: keyboard` once pulled the Pi desktop stack onto an x86
  server. Manual runs are still caught by the playbook's own Guard task.
- **Sharing**: only via top-level `shared-tasks/*.yml` with relative
  `include_tasks: ../shared-tasks/<file>.yml` (from both `services/` and
  `base-services/`). New shared tasks only with 3+ callers. Catalog below
  in [Shared tasks](#shared-tasks).
- **Shell**: `>10 lines shell => scripts/symbios-<service>-*.sh` (with
  `-h/--help`, `bash -n` clean). Every `shell/command` needs
  `changed_when`/`failed_when` (plus `creates:`/`removes:` where possible).
  Secrets never travel as argv (stdin JSON or env + `no_log: true`).
- **Cron jobs**: a cron entry with an hourly or rarer schedule runs its
  command through `symbios-cron-run.sh` (`scripts/`, on PATH via
  `git_root/scripts`). The wrapper captures stdout/stderr, stays completely
  silent on success (so cron sends no mail) and prints the captured output
  plus the exit code on failure (so the failure still reaches the inbox).
  Never append `>/dev/null 2>&1` to such a job - that hides failures as
  well. Jobs that run every few minutes (`*/5`, every minute) keep
  `>/dev/null 2>&1`: a persistent failure would mail on every tick, so they
  are covered by a healthcheck instead. Keep the `[[ -x <script> ]] &&`
  guard for jobs below `/symbios` (pre-mount ticks).
- **File modules**: default `blockinfile` (marker
  `# {mark} ANSIBLE MANAGED BLOCK <name>`); `copy` only for 1:1 static
  files; `template` + `.j2` only where loops/multi-line conditions are
  unavoidable. No multi-line `{% for/if %}` inside `block:`/`content:`
  (indent drift) - use single-line `{{ ... if ... else ... }}` or a
  `set_fact` above the task.
- **Style rules never touch literal blocks**: consistent quoting,
  boolean/number formatting and task numbering apply ONLY to YAML scalars
  that Ansible parses - never to the text inside `content: |`, `block: |`
  or `raw: |`. Those blocks are rendered verbatim into JSON, Python,
  shell scripts, LDIF, nsswitch.conf and other config files, where quotes
  are literal characters and corrupt the payload (the 2026-12 quote pass
  broke nine playbooks this way: quoted JSON numbers, YAML lists instead
  of inline arrays, task numbering leaking into rendered config names).
  Inside a literal block only change quoting when the target format needs
  it. Same for embedded `- name:` lines: task numbering belongs to the
  playbook tasks, not to rendered files.
- **Traefik routing**: `shared-tasks/traefik-provider.yml` for the standard
  single-router case; inline `blockinfile` only for multi-router/special
  setups. Every playbook rendering a provider snippet must also resolve the
  host's network access mode via `shared-tasks/traefik-access.yml` and declare
  `uses_vars: traefik_default_access traefik_service_access` (alongside its
  other Traefik keys) so an Access settings change re-runs it. The
  reverse-proxy WebUI (`symbios-traefik-proxy-apply.sh`) is independent of
  this task.
- **Healthcheck + state**: every service deploys `runcheck.yml` (HTTP) or
  `runcheck-docker.yml` and ends with `state-register.yml` via include.
- **Comments**: WHY not WHAT. Temporary migrations carry
  `# REMOVE-AFTER: YYYY-MM`; no history essays (belong in commit messages).
- **Validate on config writes**: every `copy`/`template`/`blockinfile` task
  that writes a text file carries a format-appropriate `validate:` (plus
  `backup: yes` where the file is live config), so a corrupted render fails
  the task instead of landing on disk. Validators by file type: shell
  scripts, `.check` healthchecks and `*.hook` use `/bin/bash -n %s`; Python
  uses `python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' %s`;
  JSON uses `python3 -c 'import json,sys; json.load(open(sys.argv[1]))' %s`;
  YAML uses `/usr/local/bin/yq e '.' %s` (yq is deployed to the host by
  `basics.yml`; validate runs on the target host, so only reference tools
  that exist there). Formats without a simple local validator (systemd
  units, cron.d, logrotate, sshd/nginx fragments) stay without one. For
  `blockinfile` the validator sees the merged file - only add it when the
  base file is valid on its own and the managed block keeps it valid.
  Caveat: `validate:` only executes when the module actually writes, so an
  idempotent run does not prove the validator passes.
- **Check before commit**: `ansible-playbook --syntax-check`,
  `ansible-playbook --check` on symbios-dev,
  `runchecks-results.json` green.

---

## Migrations (one-time transitions)

Service playbooks stay declarative - one-time transitions (data moves,
orphan cleanup, renames) live as dated files OUTSIDE the playbooks:

- **Location**: `services/migrations/YYYY-MM-<service>-<slug>.yml` and
  `base-services/migrations/YYYY-MM-<service>-<slug>.yml` (flat, one
  directory each - a single `ls` shows everything pending; both are
  subdirectories so the WebUI catalog never picks them up).
- **Form**: plain playbook (`hosts: all`) with a header comment carrying
  `reason:`, `applies-when:` (guard description) and
  `remove-after: YYYY-MM`. Tasks must be idempotent (`stat`/`creates`
  guards) so re-runs are no-ops. No state tracking, no auto-include.
- **Lifecycle**: run once manually on affected hosts
  (`ansible-playbook --connection=local --limit localhost --inventory ...`),
  delete the file at `remove-after` (or once verified on all hosts).
  Trivial single-host leftovers stay manual work (SSH), no file needed.
- Not to be confused with top-level `migrations/` (per-host runbooks
  like `defiant/`, `jarvis/` - a different axis).

---

## Naming conventions

Follow these naming rules so containers, networks, and services are consistent
across the system.

### Container names

- **User services**: `symbios-<service>` (e.g. `symbios-jellyfin`, `symbios-nextcloud`)
- **Sub-containers**: `symbios-<service>-<role>` (e.g. `symbios-nextcloud-db`, `symbios-matrix-synapse`)
- **Base services** (do not touch): `symbios-base-*` (e.g. `symbios-base-traefik`, `symbios-base-ldap`)

### Docker networks

- **Always join** `symbios_services` (external, created by `docker.yml`).
- **Multi-container stacks** create an internal network named `symbios-<service>`
  (e.g. `symbios-matrix`, `symbios-nextcloud`). Set `com.docker.network.bridge.name`
  to match.
- **Single-container services** only join `symbios_services` - no extra network needed.

`docker.yml` always points the daemon DNS at the host stub: `docker0`'s gateway
(first address of the configured pool) plus `127.0.0.2` for user-defined
networks. `systemd-resolved` gets matching `DNSStubListenerExtra` entries and
`firewall.yml` opens 53/tcp+udp only for the Docker pools. This is platform
behaviour, not an opt-in: build and default-bridge containers have no embedded
DNS and cannot use the host's loopback-only stub otherwise.

### Service names (Docker Compose)

Keep the service name short (for DNS resolution) and set `container_name` to the
full prefixed name:

```yaml
services:
  myapp:
    image: myapp:latest
    container_name: symbios-myapp
    networks:
      - symbios_services

networks:
  symbios_services:
    external: true
```

### Example pattern

```yaml
name: ""

services:
  symbios-myapp:
    image: myapp:latest
    container_name: symbios-myapp
    restart: unless-stopped
    networks:
      symbios-internal: {}
      symbios_services: null

networks:
  symbios-internal:
    driver: bridge
    driver_opts:
      com.docker.network.bridge.name: symbios-myapp
  symbios_services:
    external: true
```

---

## Healthcheck scripts

Every service should deploy a healthcheck script to
`/symbios/runchecks.d/symbios-healthcheck-<name>.check` (where `<name>`
is the playbook filename without `.yml`). The `runchecks.sh` daemon iterates
over all `*.check` files every 5 minutes. The name mapping matters: the WebUI
sidebar derives its health icon from the playbook basename.

### Web-facing services (HTTP)

For HTTP services include the shared task file `shared-tasks/runcheck.yml`
(same pattern as `oidc-groups.yml`; the path is relative to the
playbook's directory):

```yaml
    # Required vars in the playbook: service_name, service_domain
    # Optional var: healthcheck_url (default: https://{{ service_domain }})
    - name: Deploy runcheck
      include_tasks: ../shared-tasks/runcheck.yml

    # Variant with a custom probe URL (e.g. openwebui on ai.<base_domain>):
    - name: Deploy runcheck
      include_tasks: ../shared-tasks/runcheck.yml
      vars:
        healthcheck_url: "https://ai.{{ base_domain }}"
```

The shared task deploys this check (5-minute cooldown, HTTP `>= 500` = error).
The CHECK_* variables feed the /health/ overview page:

```yaml
    - name: "{{ data_root }}/runchecks.d/symbios-healthcheck-{{ service_name }}.check"
      ansible.builtin.blockinfile:
        path: "{{ data_root }}/runchecks.d/symbios-healthcheck-{{ service_name }}.check"
        mode: "0400"
        owner: root
        group: root
        create: yes
        marker: "# {mark} ANSIBLE MANAGED BLOCK"
        block: |
          CHECK_CATEGORY="services"
          CHECK_TITLE="{{ service_name }}"
          CHECK_DESC="Healthcheck for the {{ service_name }} service."
          CHECK_DETAIL="Probes https://{{ service_domain }} every 5 minutes.|HTTP status >= 500 or connection failure marks the check as failed."
          g_svc_url="https://{{ service_domain }}"
          g_check_file="${g_tmp}/symbios-healthcheck-{{ service_name }}"
          if [ -f "$g_check_file" ] && find "$g_check_file" -mmin -5 | grep -q "$g_check_file"
          then
            return 2>/dev/null || true
          fi
          date > "$g_check_file"
          g_http_code=$(wget -q -O /dev/null --server-response --timeout=10 "$g_svc_url" 2>&1 | grep -oE "HTTP/[0-9.]+" | tail -1 | grep -oE "[0-9]+$")
          if [ -z "$g_http_code" ] || [ "$g_http_code" -ge 500 ]
          then
            g_echo_error "Healthcheck failed for {{ service_name }}: HTTP $g_http_code from $g_svc_url"
          fi
        backup: yes
        validate: /bin/bash -n %s
```

### Platform checks (not tied to a service)

Some checks belong to the platform instead of a service and live directly in
the Git tree (`scripts/runchecks.d/`), so they are active on every host
without a playbook:

- `eeprom-update.check` - reports a Raspberry Pi bootloader EEPROM update that
  upstream considers necessary. It calls `rpi-eeprom-update` without `-a`
  (read-only) **once per day** and caches the status in
  `/run/symbios-eeprom-status.json`, so the read-only call is cheap; every
  runchecks cycle re-evaluates the cache so a warning stays visible. It warns
  only when `CURRENT` is older than `LATEST` **and** below
  `BOOTLOADER_AUTO_UPDATE_MIN_VERSION`, the threshold up to which the
  distribution installs automatically. Newer releases that upstream does not
  consider necessary stay unreported. Installation remains a manual decision.
  The check stays quiet on non-Pi hosts and without the `rpi-eeprom` package.
- `symbios-healthcheck-network-watchdog.check` - the uplink watchdog. It
  probes the default gateway and, when the uplink is stuck (RX still works,
  but the TX path is dead - the `NETDEV WATCHDOG: transmit queue 0 timed
  out` case of the macb driver on the Raspberry Pi 5), it bounces the
  interface and reports the recovery. A dead peer (router down) is never
  bounced.
- `symbios-healthcheck-ssl-labs.check` - reads the daily Qualys SSL Labs
  snapshot in `<log>/ssl-labs.json`, written by
  `traefik-qualys-ssl-labs-check.sh`. `A+` and `A` are green: without an
  HSTS preload list entry (an external, opt-in step per domain) SSL Labs caps
  a SymbiOS host at `A` even with TLS 1.3 and a one-year HSTS header. `A-` and
  below, `T`, `M` and ungraded endpoints fail. Every endpoint (IPv4 and IPv6)
  is graded separately. This exception is documented as T1 in `SECURITY.md`.
  The check never calls the external API from the 5-minute runcheck loop;
  the rate-limited scan runs once per day from cron.
- `symbios-healthcheck-hsts-preload.check` - reads the daily snapshot in
  `<log>/hsts-preload.json`, written by `symbios-hsts-preload.sh`. It stays
  quiet while the DNS setting `hsts_preload` is disabled; once enabled,
  `preloaded` is green, `pending` warns until the browser rollout finishes,
  and preflight errors, `rejected` or `removed` fail. The check itself never
  calls hstspreload.org.
- `reboot-required.check` - reports an error while a reboot is pending. It
  reads the Debian marker `/run/reboot-required` (with the package list that
  asked for the reboot) and, because Debian trixie dropped
  `update-notifier-common`, additionally compares the running kernel
  (`uname -r`) with the installed `linux-image-*` packages of the same
  flavour. This check only reports; any reboot comes from the opt-in policy
  below or an explicit WebUI action. The notification is repeated every six
  hours while the error persists, like any other unchanged check state.
- `reboot-uptime.check` - warns as soon as a reboot is pending, even below the
  configured `reboot_max_days`; the message states when the automatic reboot
  would happen. It uses the same detector as `reboot-required.check` (Debian
  apt marker plus running-vs-installed kernel comparison) and stays silent
  while the policy is disabled or no reboot is needed. With
  `reboot_auto: true`, `scripts/autoupdate.d/reboot-threshold.update` schedules
  the reboot with a five minute delay during the daily maintenance window
  (backup first, then updates), but only once the uptime limit is reached. A
  non-empty `/run/symbios-no-auto-reboot` suppresses it. See `SECURITY.md`.

## Shared tasks

Service playbooks can reuse shared task files from `shared-tasks/` via
`include_tasks`. This avoids duplicating common patterns (LDAP groups,
Authelia config, healthchecks) across 13+ playbooks.

> **No Jinja control flow inside `blockinfile`.** `{% for %}` / `{% if %}`
> lines inside a `block:` scalar render with drifted indentation (verified
> Oct 2026: loop body gained extra indent, compose refused to parse).
> Single-line `{% if x %}...{% endif %}` is safe; multi-line loops belong
> in real `.j2` template files rendered with the `template` module
> (precedent: `wordpress/templates/`, `sftp-share/templates/`).

### `shared-tasks/oidc-groups.yml` - dual-group LDAP setup

Creates `<service>-users` and `<service>-admins` LDAP groups and adds
the `admin` user to the admins group. Use for services with OIDC admin/user
distinction.

```yaml
    # Required vars: service_name, git_root
    - name: Create OIDC groups
      include_tasks: ../shared-tasks/oidc-groups.yml
```

### `shared-tasks/ldap-single-group.yml` - single-group LDAP setup

Creates a single LDAP group (e.g. `dabo`) and adds the admin user. Use for
forward-auth services without OIDC admin/user distinction.

```yaml
    # Required vars: service_name, git_root
    # Optional vars: ldap_admin_uid (default: admin)
    - name: Create LDAP group
      include_tasks: ../shared-tasks/ldap-single-group.yml
```

### `shared-tasks/docker-networks.yml` - platform Docker networks

Creates `symbios_base_services` and `symbios_services` idempotently
(create-if-missing, no vars). Every compose stack declaring them external
must include this before `compose up`: the nightly `docker system prune`
removes them whenever no container is attached.

```yaml
    - name: Ensure platform networks exist
      include_tasks: ../shared-tasks/docker-networks.yml
```

### `shared-tasks/authelia-acl.yml` - Authelia access control

Writes an Authelia `access_control` block for a service domain. Supports
single-group (forward-auth) and dual-group (OIDC) subject patterns.

```yaml
    # Required vars: service_name, service_domain, authelia_subjects
    # Optional vars: authelia_policy (default: two_factor), authelia_deny_fallback (default: true)

    # Single-group forward-auth (dabo, kodidb):
    - name: Write Authelia access_control
      include_tasks: ../shared-tasks/authelia-acl.yml
      vars:
        authelia_subjects:
          - "group:dabo"

    # Dual-group OIDC (home-assistant):
    - name: Write Authelia access_control
      include_tasks: ../shared-tasks/authelia-acl.yml
      vars:
        authelia_policy: one_factor
        authelia_subjects:
          - - "group:home-assistant-users"
          - - "group:home-assistant-admins"
```

### `shared-tasks/authelia-oidc.yml` - Authelia OIDC client config

Writes an OIDC client configuration block in Authelia's `configuration.yml`.

```yaml
    # Required vars: service_name, service_domain
    # Optional vars: oidc_client_name, oidc_redirect_uris (list), oidc_consent_mode,
    #                oidc_require_pkce, oidc_pkce_challenge_method, oidc_scopes (list),
    #                oidc_token_endpoint_auth_method, oidc_public_client,
    #                oidc_authorization_policy (default: "default")

    - name: Write OIDC config
      include_tasks: ../shared-tasks/authelia-oidc.yml
      vars:
        oidc_client_name: "Nextcloud"
        oidc_consent_mode: "implicit"
        oidc_redirect_uris:
          - "https://nextcloud.{{ base_domain }}/apps/user_oidc/code"
```

Clients use the named Authelia authorization policy `default` by default. A
service that needs a client-specific group gate can deploy its own policy block
and reference it with `oidc_authorization_policy`; `services/mastodon.yml` is
the reference implementation.

### `shared-tasks/runcheck.yml` - HTTP healthcheck probe

Deploys a wget-based healthcheck for HTTP services (documented in detail in
the [Healthcheck scripts](#healthcheck-scripts) section above).

### `shared-tasks/runcheck-docker.yml` - Docker container healthcheck

Deploys a `docker ps` based healthcheck for non-HTTP services (TCP/UDP
relays, SSH tunnels, etc.).

```yaml
    # Required vars: service_name
    # Optional vars: check_command, check_desc, check_error
    # (check_error overrides the default "container not running" message -
    # needed for one-shot jobs that are never running idle)
    - name: Deploy healthcheck
      include_tasks: ../shared-tasks/runcheck-docker.yml
```

### `shared-tasks/autoupdate.yml` - autoupdate script deployment

Deploys an autoupdate module to `/symbios/autoupdate.d/`. The caller provides
the full script content via `autoupdate_content`.

```yaml
    # Required vars: service_name, autoupdate_content (full script text)
    # Optional vars: autoupdate_name (default: service_name), autoupdate_mode (default: "0400")
    - name: Deploy autoupdate module
      include_tasks: ../shared-tasks/autoupdate.yml
      vars:
        autoupdate_content: |
          #!/bin/bash
          source /etc/bash/gaboshlib.include
          source symbios-lib.sh
          # ... update logic ...
```

### `shared-tasks/docker-start.yml` - start Docker Compose stack

Starts the service's Docker Compose stack.

```yaml
    # Required vars: service_name
    # Optional vars: docker_compose_args (extra args, e.g. --force-recreate)
    - name: Ensure service is running
      include_tasks: ../shared-tasks/docker-start.yml
```

### `shared-tasks/state-register.yml` - register playbook in state file

Registers the playbook as installed via `symbios-state.sh set`.

```yaml
    # Required vars: service_name
    # Optional vars: state_playbook (default: services/<name>.yml;
    #   base playbooks pass state_playbook: "base-services/<name>.yml")
    - name: Register playbook as installed
      include_tasks: ../shared-tasks/state-register.yml
```

### `shared-tasks/traefik-provider.yml` - single-router Traefik snippet

Deploys a standard single-router file-provider snippet (HTTPS + ACME).
Multi-router/special setups (matrix, nextcloud, mailcow, home-assistant)
still write `blockinfile` directly in the playbook.

```yaml
    # Required vars: service_name, service_domain, traefik_backend_url
    # Optional vars: traefik_middlewares (default: ["secHeaders@file", "authelia@file"])
    - name: Traefik provider snippet for dabo
      include_tasks: ../shared-tasks/traefik-provider.yml
      vars:
        service_domain: "{{ service_domain }}"
        traefik_backend_url: "http://symbios-dabo-django:80"
```

### `shared-tasks/traefik-access.yml` - per-host network access mode

Resolves whether a service host accepts internal traffic only or also internet
traffic. It reads `traefik_default_access` and `traefik_service_access` from
`inventory.yml` (a missing entry or `default` follows the global default,
which is `internet`) and outputs:

- `traefik_access_mode`: effective mode, `internal` or `internet`
- `traefik_access_middlewares`: list for the HTTPS router
  (`allowlocalipsonly@file` for `internal`, empty for `internet`)

The firewall still opens ports 80/443 globally: the mode is a layer-7 decision
on the hostname router and is independent of Authelia. Routers that must stay
local (Home Assistant Matter) or public (Matrix federation, ACME/TURN,
Authelia) keep their deliberate exposure.

```yaml
    # Required vars: service_name
    # Reads inventory: traefik_default_access, traefik_service_access
    # Outputs: traefik_access_mode, traefik_access_middlewares
    - name: Resolve Traefik host access
      include_tasks: ../shared-tasks/traefik-access.yml
```

Any playbook that renders a Traefik provider snippet must declare both
`traefik_default_access` and `traefik_service_access` in its `# docs:`
`uses_vars:` (together with its existing Traefik keys). Otherwise a save in
Settings -> Access will not re-run the playbook and its router snippet keeps
the old middleware set.

### The `traefik-route` tag

Settings -> Access re-renders a single service in seconds instead of running
the whole consumer chain (the kodi playbook alone takes minutes). That is
only safe when every task needed to render the router carries
`tags: [traefik-route]`:

- the include of `traefik-provider.yml` / `traefik-access.yml`,
- an inline `blockinfile`/`template` that writes the provider snippet,
- every task that computes an input for it and is not a play var (instance
  list loads, phpMyAdmin/auth facts, architecture facts).

`ansible-playbook --tags` runs nothing else, so the tagged subset must be
self-sufficient. Handlers still fire (they are not filtered by tags). The
tasks inside the two shared task files carry the tag themselves, because a
tag on `include_tasks` does not propagate into the included tasks.

```yaml
    - name: Traefik provider snippet for example
      include_tasks: ../shared-tasks/traefik-provider.yml
      tags: [traefik-route]
      vars:
        traefik_backend_url: "http://example:8080"
```

### `shared-tasks/base-domain-guard.yml` - fail without base_domain

Fail early when no public domain is configured. No vars required.

```yaml
    - name: Fail if base_domain is not configured
      include_tasks: ../shared-tasks/base-domain-guard.yml
```

### `shared-tasks/genpw-run.yml` - run genpw.sh once

Executes the service `genpw.sh` idempotently (via `creates:`).
The playbook owns the `genpw.sh` content; this task only runs it.

```yaml
    # Required vars: service_name
    # Optional vars: genpw_creates (default: /symbios/services/<name>/env)
    - name: Gen initial passwords if not exists
      include_tasks: ../shared-tasks/genpw-run.yml
      vars:
        service_name: paperless
```

### `shared-tasks/authelia-restart.yml` - restart Authelia

Restarts Authelia after `access_control`/OIDC changes. Usable as a
regular task and from `handlers:` via `include_tasks`. No vars required.

```yaml
    - name: Restart authelia
      include_tasks: ../shared-tasks/authelia-restart.yml
```

### `shared-tasks/ufw-allow.yml` - open a UFW port

Opens a single UFW port. Replaces ~20 inline `community.general.ufw`
blocks (mailcow, turn, rustdesk, ...). Interface- or policy-only rules
(traefik interface ingress, firewall deny policy) stay inline.

```yaml
    # Required vars: ufw_port (ranges like '21115:21119' work)
    # Optional vars: ufw_proto (default: tcp), ufw_rule, ufw_direction,
    #   ufw_interface (default: omit = global), ufw_src (loop for CIDRs)
    - name: Allow port 3478/tcp (STUN/TURN)
      include_tasks: ../shared-tasks/ufw-allow.yml
      vars:
        ufw_port: '3478'
```

### `shared-tasks/strata-data.yml` - Strata data preparation

Repo checkout, venv, the AtomicChat Qwen4 GGUF downloads, the conversion
artifacts (trunk split, expert pack, PLE Q8_0, expert profile), the MTP
draft pack, the shared API key and the image-generation models. Callers:
`external-services/mint_strata_radeon_rocm.yml` (native) and
`external-services/mint_strata_docker.yml` (container). The engine/vision
builds and the service wiring stay in the calling playbook.

```yaml
    # Required vars: strata_dir, strata_repo, strata_rev, strata_venv,
    #   models_dir + model_file/model_url (+ _2, mmproj), conv_dir,
    #   pack_dir, mtp_dir, strata_images, strata_image_quant,
    #   strata_image_models_dir + dit/vae/llm url+sha256 pairs
    - name: Include shared Strata data preparation
      include_tasks: ../shared-tasks/strata-data.yml
```

### `shared-tasks/amdgpu-stability.yml` - AMD Radeon compute host stability

Host-level mitigations for SMU hangs and total host freezes under ROCm/HIP
inference with host-resident expert offload (KFD SVM userptr, not mlocked) and
queue churn. Applies a GRUB drop-in
(`/etc/default/grub.d/90-amdgpu-compute-stability.cfg`, runs `update-grub` on
change) setting `amdgpu.ppfeaturemask=0xfff73fff` (disables `PP_GFXOFF_MASK`
GFXOFF `0x8000`, keeps `PP_OVERDRIVE_MASK` `0x4000` off), `amdgpu.runpm=0`
(no BACO runtime suspend), `amdgpu.aspm=0` (NBIO chip-internal ASPM off),
`iommu=pt` (IOMMU passthrough default domain instead of `DMA-FQ`) and
`pcie_aspm=off` (kernel PCIe ASPM policy engine off; L1 enable bits already
programmed by firmware stay set by design). Also applies and
persists `vm.compaction_proactiveness=0`, `kernel.numa_balancing=0`,
`transparent_hugepage/defrag=never` and `khugepaged/defrag=0` (via
`/etc/sysctl.d/90-amdgpu-compute-stability.conf` and
`/etc/tmpfiles.d/90-amdgpu-compute-stability.conf`) so THP/page migration does
not trigger KFD queue eviction storms; THP `madvise` and `cwsr_enable=1` stay
untouched. Sysctl and THP values apply immediately on change; kernel command
line values require a reboot (never auto-reboots). No-ops on hosts without an
AMD GPU display/3D PCI function. No required vars. Callers:
`external-services/mint_radeon_rocm.yml`, `mint_llamacpp_radeon_rocm.yml`,
`mint_ollama_radeon_rocm.yml`, `mint_strata_radeon_rocm.yml` and
`mint_strata_docker.yml`.

```yaml
    - name: Apply shared AMD GPU compute stability settings
      ansible.builtin.include_tasks: ../shared-tasks/amdgpu-stability.yml
```

### `shared-tasks/compose-recreate.yml` - recreate compose stack

Recreates a service compose stack (`up -d --force-recreate` in
`/symbios/services/<name>`). Replaces ~15 identical restart handlers.
Specials (opencode build-first, wordpress `--remove-orphans` via
`compose_args`, unbound `docker restart`, systemd units) stay inline.

```yaml
    # Required vars: service_name (inherited from the play, no vars needed)
    # Optional vars: compose_args (default: up -d --force-recreate)
    - name: Restart dabo
      include_tasks: ../shared-tasks/compose-recreate.yml
```

### `shared-tasks/crowdsec-source.yml` - register CrowdSec log sources

Registers a service's log streams with the CrowdSec engine (opt-in base
service), same managed-block pattern as the Authelia access_control blocks.
Each registration writes one block into the engine's `acquis.yaml` (marker
`CROWDSEC SOURCE <name>`, one YAML document per source) and, when logs live on
the host, read-only bind mounts into `docker-compose.override.yml` (marker
`CROWDSEC MOUNT <name>`; the shared `CROWDSEC MOUNTS` skeleton is created
automatically). The files stay inert until the CrowdSec stack exists, so a
service can register before `base-services/crowdsec.yml` has run. On
uninstall, `symbios-uninstall.sh` removes both blocks again via
`docs.uninstall.crowdsec_sources`.

```yaml
    # Required vars: crowdsec_source_name (marker suffix, e.g. mailcow),
    #   crowdsec_sources (list of acquisition docs with engine-internal paths)
    # Optional vars: crowdsec_mounts (list of full read-only bind mount mappings)
    - name: Register CrowdSec log sources for mailcow
      include_tasks: ../shared-tasks/crowdsec-source.yml
      vars:
        crowdsec_source_name: mailcow
        crowdsec_sources:
          - filenames: [/logs/mailcow/postfix.log]
            labels: {type: syslog}
        crowdsec_mounts:
          - source: /symbios/services/mailcow/log
            target: /logs/mailcow
            type: bind
            read_only: true
            bind: {create_host_path: false}
```

The include notifies `Restart CrowdSec stack`, so the caller must define that
handler (see below) - it fires only when a registration actually changes.

### `shared-tasks/crowdsec-restart.yml` - restart the CrowdSec engine

Recreates the CrowdSec engine after an acquisition or mount change (the engine
reads `acquis.yaml` only at start and does not hot-reload). Usable as a regular
task and from `handlers:` via `include_tasks`. Skipped silently when the stack
is not installed. No vars required.

```yaml
    - name: Restart CrowdSec stack
      include_tasks: ../shared-tasks/crowdsec-restart.yml
```

---

## LDAP group-change hooks

When a service needs to react to LDAP group or membership changes (e.g. syncing
Nextcloud admin rights when users are added to/removed from `nextcloud-admins`),
drop a `*.hook` file into `/symbios/ldap-groups.d/`. The shared dispatcher
`f_ldap_groups_hooks` in `scripts/symbios-lib.sh` runs all hooks from that
directory after every successful mutation in `symbios-ldap-groups.sh` (CLI and
WebUI group management pages).

Each hook receives three positional arguments:

| Arg | Content |
|-----|---------|
| `$1` | Event: `group-created`, `group-deleted`, `member-added`, or `member-removed` |
| `$2` | Group name (e.g. `nextcloud-admins`) |
| `$3` | User ID (empty string for group create/delete events) |

Hook errors are logged but never abort the calling mutation or other hooks.

### Deploying a hook from a service playbook

```yaml
    - name: "{{ data_root }}/ldap-groups.d/{{ service_name }}-admin-sync.hook"
      ansible.builtin.copy:
        dest: "{{ data_root }}/ldap-groups.d/{{ service_name }}-admin-sync.hook"
        content: |
          #!/bin/bash
          # React only to changes of our own group
          [[ "${2:-}" == "{{ service_name }}-admins" ]] || exit 0
          exec "{{ git_root }}/scripts/{{ service_name }}-admin-sync.sh"
        mode: '0755'
        owner: root
        group: root
```

The `program_paths` section in the docs block should include the hook file so it
is removed on uninstall:

```yaml
#     program_paths:
#       - /symbios/ldap-groups.d/nextcloud-admin-sync.hook
```

The directory `/symbios/ldap-groups.d/` is created by `base-services/ldap.yml`.

### Non-web services (Docker containers)

Services without a web UI deploy a `docker ps` based healthcheck. Use the
shared task `shared-tasks/runcheck-docker.yml`:

```yaml
    - name: Deploy healthcheck
      include_tasks: ../shared-tasks/runcheck-docker.yml
```

For custom check commands (e.g. `openwrt-vm` with virsh), write the check
inline with the same 5-minute cooldown wrapper and CHECK_* metadata:

```yaml
    - name: "{{ data_root }}/runchecks.d/symbios-healthcheck-{{ service_name }}.check"
      ansible.builtin.blockinfile:
        path: "{{ data_root }}/runchecks.d/symbios-healthcheck-{{ service_name }}.check"
        mode: "0400"
        owner: root
        group: root
        create: yes
        marker: "# {mark} ANSIBLE MANAGED BLOCK"
        block: |
          CHECK_CATEGORY="services"
          CHECK_TITLE="{{ service_name }}"
          CHECK_DESC="Healthcheck for the {{ service_name }} service."
          CHECK_DETAIL="Verifies that the container is listed in docker ps."
          g_check_file="${g_tmp}/symbios-healthcheck-{{ service_name }}"
          if [ -f "$g_check_file" ] && find "$g_check_file" -mmin -5 | grep -q "$g_check_file"
          then
            return 2>/dev/null || true
          fi
          date > "$g_check_file"
          if ! docker ps | grep -q "{{ service_name }}"
          then
            g_echo_error "Healthcheck failed for {{ service_name }}: container not running"
          fi
        backup: yes
        validate: /bin/bash -n %s
```

### Conventions

- File name: `symbios-healthcheck-<name>.check` (`<name>` must match the
  playbook filename without `.yml`, or the sidebar icon will not appear)
- Set `CHECK_CATEGORY`, `CHECK_TITLE`, `CHECK_DESC` and `CHECK_DETAIL` so the
  check shows up categorized on the /health/ page (see `load.check`)
- Add `CHECK_REMIND=1` only for issues that must stay visible until they are
  fixed (for example a pending kernel reboot): runchecks.sh then repeats an
  unchanged FAILED/WARNING mail every six hours. Without the marker a check
  notifies on state changes only.
- Mode `0400` (checks are sourced by runchecks.sh as root, never executed)
- **Never call `exit` in a `.check` script** - runchecks.sh sources every
  check, so an `exit` kills the whole health daemon mid-loop
- Uses `g_echo_error` from gaboshlib for error reporting (logged to syslog)
- Uses `g_tmp` for 5-minute cooldown file to avoid redundant checks
- HTTP status `>= 500` or connection failure = error; `200`-`499` = healthy
- The `runchecks.sh` daemon picks up new/changed `.check` files automatically

---

## User-uploaded playbooks

Besides built-in playbooks, you can upload custom Ansible playbooks through the
WebUI. Uploaded playbooks are stored on the host at
`/symbios/base-services/symbios-ui/config/user-playbooks/` and appear in the Services
section under **Custom Playbooks**.

### How it works

- **Upload**: Select one or more `.yml` files above. Filenames are sanitized to `[a-z0-9_-]` and must end in `.yml`.
- **Discovery**: The catalog scanner reads the `user-playbooks/` directory. Playbooks without a `# docs:` block are ignored.
- **Execution**: Uploaded playbooks are run exactly like built-in ones.
- **Delete**: Remove them from the table above.

### Minimum format

```yaml
# docs:
#   short_description: My custom backup job
#   description: Runs a backup to an external mount.
#   url: "https://mybackup.{{ base_domain }}"
#   actions:
#     run:
#       command: /usr/local/sbin/my-backup.sh
#
---
- name: My custom backup
  hosts: localhost
  tasks:
    - name: Run backup
      ansible.builtin.command: /usr/local/sbin/my-backup.sh
```

> User-uploaded playbooks are stored on the host (not in the git repository)
> and survive container restarts. They are **not** backed up automatically.

---

## State-file install tracking

Use the shared task `tasks/state-register.yml` to register a playbook at the
end of its task list (requires `service_name` and `git_root` vars):

```yaml
    - name: Register playbook as installed
      include_tasks: ../shared-tasks/state-register.yml
```

SymbiOS keeps a persistent record of which playbooks are currently installed in
`/symbios/base-services/symbios-ui/config/installed-playbooks.yml`. Each line contains a
playbook path and an ISO timestamp:

```yaml
# Auto-maintained by playbooks via symbios-state.sh
base-services/traefik.yml: "2025-07-21T12:30:00Z"
base-services/authelia.yml: "2025-07-21T12:30:05Z"
```

### How it works

- **`symbios-state.sh`** (`<git_root>/scripts/symbios-state.sh`) manages the state file.
  Commands: `set <path>` (register), `unset <path>` (remove), `list` (print paths),
  `is-installed <path>` (exit 0/1).

- **Automatic registration** - every time the WebUI runs (Re)Install successfully,
  it calls `symbios-state.sh set <playbook>` on the host. Uninstall calls `symbios-state.sh unset <playbook>`.

- **`symbios-reapply.sh`** (`<git_root>/scripts/symbios-reapply.sh`) reads the state file
  and re-runs all registered playbooks in dependency order. Runs in the background.

### When reapply runs

- After any settings save, only the relevant playbooks are re-run (e.g. localization
  only re-runs `localization.yml` and `raspberry.yml`).
- The WebUI can trigger a reapply via `symbios-reapply.sh [--only <playbook> ...]`.
- The WebUI runs the reapply as a tracked job and streams its output into the
  exec modal. For a run started outside the WebUI (or after a page reload) the
  progress marker lives in `/run/symbios-reapply.status` (`running:<n>/<total>
  <playbook>` while running, `done:<exit code>` afterwards) and the per-playbook
  history in `<log>/reapply.log`. The same state is mirrored to
  `<log>/reapply-status.json`; the Services page shows it as a banner (running,
  interrupted or last result) on page load, without polling.

### Manual equivalents

```bash
symbios-state.sh list                        # list installed playbooks
symbios-state.sh is-installed base-services/traefik.yml  # check if installed
symbios-reapply.sh                           # full reapply
symbios-reapply.sh --only base-services/localization.yml base-services/raspberry.yml  # specific playbooks
cat /symbios/base-services/symbios-ui/log/reapply.log  # view reapply log
```

---

## Discovery and lifecycle

- Service lifecycle (`playbook`, `start` = `docker compose up -d`, `stop` =
  `docker compose down`) is driven by the WebUI. The WebUI container has the
  playbooks mounted read-only at `/repo`; `webui/main/playbook_catalog.py`
  parses each playbook's `# docs:` block to build the catalog (services,
  actions, status and log commands) entirely on the WebUI side.
- For a **manual** run on the host:
  ```bash
  ansible-playbook --connection=local \
    --inventory /symbios/base-services/symbios-ui/config/inventory.yml \
    --limit localhost \
    -e ansible_python_interpreter=/usr/bin/python3 \
    /home/SymbiOS/services/<name>.yml
  ```
  Or manage the container directly with `docker compose` in `/symbios/services/<name>/`.

> **Secrets**: only runtime-generated placeholders (`!...!`) ever appear in a
> playbook. Real credentials live in `/symbios/services/<name>/env` and are never
> part of the repo or the `# docs:` block.

---

## Feature plugin system

Complex services can expose configurable features through the WebUI. A feature
is an Ansible playbook that can be toggled on/off and configured with parameters
via the service's Features tab.

### Structure

```
services/<name>/
  plugin.yml              # Feature manifest (groups, features, params, param_mapping)
  features-state.yml      # Current state (auto-generated by WebUI, writable)
  features/               # Feature playbooks + detect scripts
    dhcp-hosts.yml
    detect-wifi.sh        # example detect script (if any feature uses one)
    dns_a.yml
```

### plugin.yml format

```yaml
groups:
  - id: network
    name: Network
    icon: bi-ethernet
features:
  - id: wireless
    name: WiFi AP
    icon: bi-wifi
    description: Enable WiFi access point
    group: network
    target: vm                    # vm = SSH into target, host = runs locally
    playbook: wireless.yml        # Relative to features/
    params:
      - name: ssid
        label: SSID
        type: text
        required: true
      - name: radio
        label: Radio
        type: select
        detect: detect-radios.sh  # Populates dropdown dynamically
    param_mapping:
      ssid: wifi_ssid             # WebUI param -> Ansible extra-var
      radio: wifi_radio
```

### Param types

- `text` - Simple text input
- `password` - Masked input
- `number` - Numeric input
- `select` - Dropdown (populated by detect script)
- `multi-select` - Multi-select dropdown

### Detect scripts

Must output JSON array: `[{"value": "...", "label": "..."}, ...]`
Run via `symbios-feature-detect.sh <service> <feature> <param>`.

### Exec overlay

Feature apply follows the WebUI standard exec overlay pattern:
- Overlay stays open after job completes
- Page reloads when user closes the overlay (handled by `exec-modal.js`)
- Feature views must NOT implement custom poll/reload logic

### Path resolution

- `plugin.yml` + `features/` live in the **git repo** (read-only source)
- `features-state.yml` lives in the **config dir** (writable)
- Feature playbooks run via `symbios-feature-apply.sh` which resolves paths from
  `g_git_root` (playbooks) and `g_config_dir` (state)

### Currently implemented

- **openwrt-vm**: 8 features in 3 groups (network, wifi, dns) - VM-side network
  features (iot, wireguard, dnscrypt, ssh, logserver, smtp) are now baked into
  the `openwrt-vm.yml` build-time preconfig and no longer exposed as features.
