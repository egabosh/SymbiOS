# SymbiOS Scripts Handbook (SCRIPTS.md)

User and admin reference for the documented scripts in `scripts/`. These scripts are the
executable layer of SymbiOS: the WebUI calls them on the host via
`run_command()` -> `symbios-exec.sh`, and admins call them directly over SSH.
If a task can be done in the WebUI, the same script behind the button does it
on the CLI - same validation, same result. Companion: FEATURES.md describes
the same domains from the user side (settings pages); this file describes
the CLI side. Documentation index: DOCS.md.

> **Spelling**: the project name is always written `SymbiOS`.
> File contents, names and docs follow the English-only rule from AGENTS.md.

---

## 1. Running scripts

Scripts run **on the SymbiOS host**, never in the dev container (host paths
like `/symbios` do not exist there):

```bash
ssh -p44 root@symbios-dev.dedyn.io "symbios-settings-localization.sh get"
```

How name resolution works:

- On the host, `scripts/` is on `PATH` via `/etc/profile.d/symbios-path.sh`
  (login shells) **and** via `symbios-exec.sh`, which prepends its own
  directory to `PATH` for every WebUI-invoked command (SSH
  non-interactive shells do not read `/etc/profile.d`). So bare names work
  both interactively and from the WebUI.
- Scripts that call sibling scripts MUST NOT rely on `PATH` alone; the
  established pattern is the own-directory prefix (gaboshlib may sanitize
  `PATH`):
  ```bash
  g_symbios_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")" )" && pwd)"
  "$g_symbios_dir/symbios-inventory.py" --inventory "${g_inventory}" merge
  ```

Deploying script changes to the test host (from the dev checkout):

```bash
rsync -e "ssh -p44" scripts/<file> root@symbios-dev.dedyn.io:/symbios/git/SymbiOS/scripts/<file>
```

---

## 2. Conventions (all scripts)

- `--help` / `-h`: **every** script answers with purpose, subcommands,
  options, examples, output format and exit codes (AGENTS.md `--help`
  rule). Unknown options print usage to stderr and exit `2`.
  `symbios-set-hostname.sh` (`f_usage`) is the model. Libraries answer
  `--help` via the `BASH_SOURCE == $0` guard instead of executing.
- Exit codes: `0` = ok / nothing to do, `2` = usage or validation error,
  `1` = technical error.
- Argument handling: a script that takes no arguments rejects stray ones
  instead of running its default action - `f_no_args "$@"` (from
  `symbios-lib.sh`, after the `--help` block, before the first action and
  before `g_lockfile`) or the inline `if [[ $# -gt 0 ]]` guard with
  `f_usage >&2` and `exit 2`. `--help` stays exit `0`; the usage text says
  "No arguments." Scripts with options validate strictly: unknown option
  or a value-less flag (`--only` with no playbook) is usage + `exit 2`.
  `symbios-settings-check.sh --static` enforces the marker (usage text
  saying "no arguments" requires the guard).
- Idempotency: running twice with the same input changes nothing the
  second time and reports `unchanged`. State-changing scripts print a
  machine-readable token on the last line (`<domain>-changed` /
  `<domain>-unchanged`) for Ansible and the WebUI.
- `--check` (where offered): dry run, reports what would change, changes
  nothing.
- Output: human-readable status lines for the exec modal; `--json` (where
  offered) for machine consumption. Secret *values* are never printed -
  only whether one is configured (`ai_apikey_set: true`).
- Secrets NEVER travel as argv (visible in `ps`): they go via stdin JSON
  or stdin file content (pattern: `symbios-write-authorized-keys.sh` with
  `stdin_data=`). Scripts that own secrets reject them as flags with an
  explicit error pointing at `--json-stdin`.
- Bash style: `[[ ]]`, two-space indent, `g_echo` family, `f_` locals /
  `g_` globals, `if ... <newline> then`. Every script sources
  `gaboshlib.include` and `symbios-lib.sh` (except pre-mount scripts, see
  below) and uses `g_*` paths instead of hardcoded locations.

---

## 3. Settings CLI-first scripts

One script per WebUI page `/settings/<slug>/`:
`scripts/symbios-settings-<slug>.sh`. The WebUI view is a thin wrapper
(`run_command()` + exec-modal job); validation and the `inventory.yml`
write live here. Contract per script: `get [--json]`, `set ... [--check]`,
`schema`, `-h/--help`, plus domain extras (`test`, `remove`, ...).
`set` writes all keys in ONE transaction. Empty values delete the key
(WebUI "clear the field to remove" behavior).

### 3.1 `symbios-inventory.py` - the single YAML writer

The ONLY host-side writer of `inventory.yml` (domain scripts delegate to
it; it knows no domains). Atomic write (tmp + `fsync` + `os.replace`) with
`.bak` backup; all WebUI writes delegate to this writer.

```bash
symbios-inventory.py get timezone
symbios-inventory.py set timezone Europe/Berlin
echo '{"timezone":"Europe/Berlin","ai_server":null}' | symbios-inventory.py merge
symbios-inventory.py del ai_apikey
symbios-inventory.py --inventory /path/to/inventory.yml get timezone
```

| Subcommand | Purpose |
|------------|---------|
| `get <key>` | Print one `all.vars` value (`true`/`false` for bools, one item per line for lists; `--json` for any type as JSON); exit 1 when unset |
| `set <key> <value>` | Store one **string** value (non-string types: use `merge`) |
| `merge` | Merge a JSON object from stdin in one transaction; `null` deletes the key; preserves JSON types (bool/number/string, lists and string-keyed dicts of those) |
| `del <key>` | Delete one key (idempotent, missing keys report `unchanged`) |
| `dict-get <dict> <key>` | Print one dict entry as JSON; exit 1 when missing |
| `dict-set <dict> <key>` | Set one dict entry from a JSON value on stdin (creates the dict) |
| `dict-merge <dict> <key>` | Merge a JSON object from stdin into one dict entry (partial update, creates it) |
| `dict-del <dict> <key>` | Delete one dict entry (idempotent) |
| `dict-keys <dict>` | Print dict keys, one per line |
| `dict-show <dict>` | Print a string-valued dict as `k=v` lines |
| `list-add <key>` | Append a stdin JSON value to a list unless already present |
| `list-del <key>` | Remove stdin-JSON-equal entries from a list (idempotent) |
| `write` | Replace inventory.yml with a full YAML document from stdin (raw config editor only; must parse as a mapping) |

`set`/`merge`/`del` accept `--check` (dry run). Key names must match
`^[A-Za-z_][A-Za-z0-9_]*$` (exit 2 otherwise). Exit codes: 0 ok/unchanged,
2 usage/validation, 1 technical.

### 3.2 `symbios-settings-localization.sh` (pilot)

Timezone, keyboard layout, locale (`localization_configured` flag included).

```bash
symbios-settings-localization.sh get [--json]
symbios-settings-localization.sh set --timezone Europe/Berlin --keyboard de --locale de_DE.UTF-8 [--check]
echo '{"timezone":"Europe/Berlin"}' | symbios-settings-localization.sh set --json-stdin
symbios-settings-localization.sh keyboards   # wraps symbios-list-keyboards.sh
symbios-settings-localization.sh timezones   # from host timedatectl
symbios-settings-localization.sh schema
```

Validation: timezone must exist in `timedatectl list-timezones` (when
available), keyboard must exist in the XKB list (when available), locale
must match `language[_territory][.codeset][@modifier]`. Omitted options
keep their current value. Token: `localization-changed/-unchanged`.

### 3.3 `symbios-settings-ai.sh`

OpenAI-compatible server URL + API key.

```bash
symbios-settings-ai.sh get [--json]
symbios-settings-ai.sh set --ai-server https://ai.example.com/v1 [--check]
echo '{"ai_server":"https://...","ai_apikey":"sk-.."}' | symbios-settings-ai.sh set --json-stdin
```

`ai_apikey` is secret: there is deliberately NO `--ai-apikey` flag
(passing one is a validation error). `get --json` reports
`ai_apikey_set` (bool), never the value.

### 3.4 `symbios-settings-ai-speech.sh`

STT/TTS URLs, keys, models (`ai_stt_url`, `ai_stt_key`, `ai_stt_model`,
`ai_tts_url`, `ai_tts_key`, `ai_tts_model`). Keys only via `--json-stdin`
(`--stt-key`/`--tts-key` flags are rejected); other fields as
`--stt-url`, `--stt-model`, `--tts-url`, `--tts-model` flags or stdin.

### 3.5 `symbios-settings-ai-image.sh`

`ai_image_url`, `ai_image_model`, `ai_image_edit_url`,
`ai_image_edit_model`. No secrets - plain flags
(`--image-url`, `--image-model`, `--image-edit-url`,
`--image-edit-model`).

### 3.6 `symbios-settings-ai-search.sh`

`ai_tika_url`, `ai_searxng_url` (`--tika-url`, `--searxng-url`). The
SearXNG URL may carry the `<query>` placeholder.

### 3.7 `symbios-settings-auth.sh`

Login/2FA settings (`twofa_enabled`, `twofa_lan_bypass`, stored as real YAML
booleans).

```bash
symbios-settings-auth.sh get [--json]
symbios-settings-auth.sh set --twofa true|false [--lan-bypass true|false] [--check]
```

Enabling requires `smtp_server` + `smtp_from` (Authelia mails the second
factor) - enforced here, exit 2 otherwise. At least one of `--twofa` /
`--lan-bypass` must be given (or a partial object via `--json-stdin`); unset
keys keep their current value in the single merge write.

With `twofa_lan_bypass` enabled, logins from the standard private ranges
(RFC1918 + ULA + loopback) are downgraded to one factor, so logins from the LAN
skip the second factor while remote logins keep it. This applies to both the
access control rule (forward-auth services) and the named OIDC client
authorization policy `default` (OIDC services such as Nextcloud or Open WebUI).

### 3.8 `symbios-settings-acme.sh`

Custom ACME CA server (`acme_server`).

```bash
symbios-settings-acme.sh get [--json]
symbios-settings-acme.sh set --server https://ca.example.com/acme/acme/directory [--check]
symbios-settings-acme.sh remove [--check]   # back to the default CA
```

`remove` deletes the key; the playbook default (`""`) and the
`{% if acme_server %}` guard in `traefik.yml` treat a missing key exactly
like the empty string the WebUI used to write.

### 3.9 `schema` subcommand (all settings scripts)

```bash
symbios-settings-localization.sh schema
```

Emits a JSON array of field descriptors (`name`, `type`
[`text`|`password`|`url`|`bool`|`select`], `label`, `required`,
`default`, `secret`, plus `pattern`/`placeholder`/`detect`/`needs` where
relevant) for future generic WebUI form rendering. Validate with
`... schema | python3 -c "import json,sys; json.load(sys.stdin)"`.

### 3.10 `symbios-settings-ssh-keys.sh`

Root `authorized_keys` user keys. Exception domain: manages a host FILE,
not `inventory.yml` (the documented SSH-key exception). The file write is
delegated to `symbios-write-authorized-keys.sh` (atomic, always preserves
the `symbios-base-webui` gateway key); this script adds strict validation
(key type + base64), index-based removal over user keys only, and JSON
list output. The gateway key can never be edited or removed here.

```bash
symbios-settings-ssh-keys.sh list [--json]
printf '%s\n' "ssh-ed25519 AAAA... user@host" | symbios-settings-ssh-keys.sh validate --stdin
symbios-settings-ssh-keys.sh add --key "ssh-ed25519 AAAA... user@host" [--check]
symbios-settings-ssh-keys.sh remove --index 0 [--check]
printf '%s\n' "ssh-ed25519 AAAA... user@host" | symbios-settings-ssh-keys.sh set --stdin [--check]
```

### 3.11 `symbios-settings-backup.sh`

Backup targets: server host/port/user/path plus the additional servers
list, restic retention (keep daily/weekly/monthly), exclude patterns
(YAML list; needs `merge` list support in `symbios-inventory.py` plus
`get --json` for reading the list back). The merge removes the retired
`backup_encryption` key (null-delete) - restic repositories are always
encrypted, there is no toggle anymore.

```bash
symbios-settings-backup.sh get [--json]
symbios-settings-backup.sh set --host backup.example.com --port 22 --user root --path /backups/symbios [--check]
printf '%s\n' '*.tmp' 'cache/' | symbios-settings-backup.sh set --exclude-stdin [--check]
```

Snapshot listing, repository password handling (`symbios-backup.sh
gen-restic-password|get-restic-password` - the password is NOT an
inventory var), restore and manual runs stay with their dedicated scripts
and thin endpoints.

The daily schedule is not part of the backup settings: it is the shared
maintenance window managed by `symbios-settings-maintenance.sh`
(`maintenance_time`, 24h `HH:MM`). One cron job runs the backup phase
first (when `backup_enabled`) and all update modules afterwards.

### 3.12 `symbios-settings-dns.sh`

deSEC DynDNS or self-managed domain (the host becomes `base_domain`).
Live deSEC API probes (availability, API-key test, registration, captcha,
host status) stay Python in the container.

```bash
symbios-settings-dns.sh get [--json]
echo '{"ddns_host":"myhost","ddns_apikey":"token..","ddns_ipv6":""}' | symbios-settings-dns.sh set --mode desec --json-stdin [--check]
symbios-settings-dns.sh set --mode self-managed --domain example.com [--check]
symbios-settings-dns.sh remove [--check]
```

Host normalization (lowercase, `.dedyn.io` suffix) and FQDN validation
live here; `ddns_apikey` only via `--json-stdin`. A real `set` also applies
`base_domain` as the system hostname via `symbios-set-hostname.sh`; `remove`
leaves the current hostname (the `symbios.local` placeholder is not a FQDN)
and `--check` never touches it.

### 3.13 `symbios-settings-security.sh`

Password policy (`none|low|medium|high|paranoid`) and WebUI public-access
flag (real boolean). Each field optional (two forms share the page);
whether traefik is reapplied after a public-access flip is decided by the
caller from old vs new values.

```bash
symbios-settings-security.sh set --policy high --public-access true [--check]
```

The WebUI public-access flag (`webui_public_access`) is deprecated: new
installations configure host exposure with `symbios-settings-access.sh` under
Settings -> Access. The flag stays as the WebUI-router fallback for upgrades.

### 3.14 `symbios-settings-media.sh`

The standard media paths (all required, all absolute) plus compression,
view-name, prefix and link-count settings. Schema entries carry
optional `group`/`help` metadata, so the generic WebUI renders the page in
collapsible sections with short descriptions. Flags mirror the keys
(`--media-root`, `--audio`, `--images`, `--videos`, `--movies`, `--series`,
`--books`, `--audiobooks`, `--documents`, `--inbox`, `--shared`); omitted options keep their
values.
Values are stored with `printf -v`/indirect expansion, never `eval`
(form values may hold quotes or `$()`).

#### Rename rules (`symbios-settings-rename.sh`)

Rename rules live in `<config_dir>/rename-rules.yml`, not in the git checkout.
`/settings/rename/` edits any number of named rule blocks; each has a purpose
(`audio`, `video`, `articles` or `custom`) and a block of Perl substitutions.
`symbios-file-rename.pl -R` resolves named lists through
`symbios-rename-rules.sh`; a selector without a matching name is treated as a
purpose, and all lists of one purpose are combined in stored order. The media
helpers select `music_`, `videos` and `the` directly by name. A fresh host starts with
the standard lists in `scripts/symbios-rename-defaults.json`: `asciilower`,
`a-zA-Z0-9._`, `nospecial`, `the`, `document_`, `music_`, `series_`, `movie_`
and a minimal `videos` helper. A stored config wins, including an intentionally
empty rules array. `set --json-stdin` takes
`{"rules":[{"name":"...","kind":"...","code":"..."}]}`; the CLI validates
names, uniqueness and purposes before writing. Legacy documents with the old
`audio`/`video`/`articles` string keys are read as one named list per purpose
until they are saved again.

#### Media audit lists (`symbios-settings-media-audit.sh`)

Audit ignore lists live in `<config_dir>/media-audit.yml` and are edited on
`/settings/media-audit/`. Any number of named lists can be defined; each has
a purpose (`tracks`, `duplicates` or `custom`) and a block of grep patterns.
All lists of one purpose are combined into the pattern file used by
`symbios-media-audit.sh`. No lists are shipped by default. `set --json-stdin`
takes `{"lists":[{"name":"...","kind":"...","patterns":"..."}]}`; the CLI
validates names, uniqueness and purposes before writing.

### 3.15 `symbios-settings-mailserver.sh`

SMTP relay (server/port/user/password/sender/TLS). Password only via
`--json-stdin`; `%EMAILADDRESS%`/`%EMAILLOCALPART%` expansion lives here.
The view runs `set --check` first, then its live smtplib probe, then the
real set. `remove` refuses while 2FA or mail notifications are enabled.

### 3.16 `symbios-settings-matrix.sh` / `symbios-settings-notifications.sh`

Matrix sender account (homeserver defaults to `https://`, full-ID and
room validation, secrets via stdin, empty secret deletes its key) and the
notification toggles (mail needs SMTP, matrix needs a complete account -
preconditions live in the scripts). Homeserver reachability and test
delivery stay Python probes.

### 3.17 `symbios-settings-openvpn.sh`

Tunnel metadata dict (`openvpn_clients`) via `dict-merge` (only given
fields update, stored fields are kept - so enable/disable is
`save --name N --enabled ...`), plus the `openvpn_configured` flag.
Cron (5 fields), ufw port list and fetch-mode rules are validated here.
Config upload, tunnel control and applying stay with
`symbios-write-openvpn-config.sh` / `symbios-openvpn-client.sh` /
`base-services/openvpn-client.yml`.

### 3.18 `symbios-settings-wireguard.sh`

Tunnel metadata dict (`wireguard_clients`) via `dict-merge` (only given
fields update, stored fields are kept - so enable/disable is
`save --name N --enabled ...`), plus the `wireguard_configured` flag. The
tunnel name is the interface name, so it is validated against
`^[a-zA-Z0-9_-]{1,15}$` (IFNAMSIZ); the ufw port list is validated here.
Config upload, the runtime sanitizer and tunnel control stay with
`symbios-write-wireguard-config.sh` / `symbios-wireguard-client.sh` /
`base-services/wireguard-client.yml`.

### 3.19 `symbios-settings-network-bridges.sh` / `symbios-settings-wlan-ap.sh`

Bridge assignments (whole-dict replace from stdin JSON; names must match
the assign script's `[A-Za-z0-9_.@-]` charset since they reach
`ip link set`) and WLAN AP settings (passphrase via stdin, 8+ chars,
country uppercased to 2 letters). Discovery scans and playbooks stay
where they are.

### 3.20 `symbios-settings-port-forwarding.sh`

Port-forwarding inventory state (router control stays with
`symbios-router-upnp.sh`): `set --method auto|manual|""` (manual marks
both configured flags done), `set --configured/--static-ip-configured`,
and `ufw-add/ufw-remove --port --proto` (canonicalized entries via
`list-add`/`list-del`; leading-zero ports compare decimally with `10#`).

### 3.21 `symbios-settings-filemanager.sh` / `symbios-settings-setup.sh`

Companion CLIs for non-`/settings/` endpoints that still own inventory
state: file manager custom scripts (validated name/command list) and the
setup wizard connection type (`home|root|airgapped`).

### 3.22 `symbios-settings-access.sh`

Traefik host access for Settings -> Access: the global default and the
per-service overrides (`traefik_default_access`, `traefik_service_access`).
Both keys are written in one `inventory.yml` merge; a real change triggers
one `apply` run resolved from `uses_vars`.

```bash
symbios-settings-access.sh get [--json] [--service NAME]
symbios-settings-access.sh set --default internal|internet [--check] [--no-apply]
symbios-settings-access.sh set --service NAME --mode default|internal|internet [--check] [--no-apply]
echo '{"traefik_default_access":"internet"}' | symbios-settings-access.sh set --json-stdin
symbios-settings-access.sh schema
symbios-settings-access.sh apply [--dry-run]
```

`get --service NAME --json` reports the effective mode and whether it comes
from the global default or a service override. `default` (or a missing map
entry) follows `traefik_default_access`, which defaults to `internet`. There are no secrets; the WebUI starts one `set`
job and adds no explicit apply call.

A changed global default re-runs the full consumer chain, because every
router follows it. A changed per-service override only re-renders the owning
playbook restricted to the `traefik-route` tag (seconds instead of minutes).
Provider playbooks therefore tag their render path with `traefik-route`: the
`traefik-provider.yml` / `traefik-access.yml` include, inline
`blockinfile`/`template` renders, and every task that computes an input for
them (instance list loads, auth facts). A playbook without the tag is run
completely as a fallback.

### 3.23 `symbios-settings-resolver.sh`

System resolver mode (`resolver_dot`, bool): which DNS servers
systemd-resolved uses. `true` (default) keeps the Digitalcourage
DNS-over-TLS drop-in (basics.yml task 21); `false` removes it so only
the DHCP-assigned link DNS (e.g. the router) is used - LAN names such
as `compute.lan` only resolve this way, because `DNSOverTLS=yes` would
otherwise force DoT on the link server too.

```bash
symbios-settings-resolver.sh get [--json]
symbios-settings-resolver.sh set --dot | --no-dot [--check]
echo '{"resolver_dot":false}' | symbios-settings-resolver.sh set --json-stdin
symbios-settings-resolver.sh schema
symbios-settings-resolver.sh apply [--dry-run]
```

Token: `resolver-changed/-unchanged`. Consumer: `basics.yml` (declared
in its `uses_vars`).

## 3b. Config-file engine (Phase 4: beyond settings)

`scripts/symbios-config.py` is the sibling of `symbios-inventory.py` for
every OTHER writable YAML file below the config dir (path-jailed:
`--file` must stay relative and below `--config-dir`):

```bash
symbios-config.py --file services/wp/instances.yml get --json
symbios-config.py --file services/wp/instances.yml write < rows.yml
echo '{"feat": {"enabled": true}}' | symbios-config.py --file services/openwrt-vm/features-state.yml merge
```

| Subcommand | Purpose |
|------------|---------|
| `get [--json]` | Print the document (raw YAML or JSON); missing file is an error (exit 1) |
| `write [--check]` | Replace the document with YAML from stdin (must parse); atomic + `.bak` |
| `merge [--check]` | Deep-merge a stdin JSON object into a mapping (missing file starts `{}`) |

`scripts/symbios-external-params.sh` uses that engine for saved variables of
external-system playbook runs. Values go to `external-systems/host_vars/<target>.yml`
or `external-systems/playbook_vars/<target>/<playbook>.yml` and are merged by
`symbios-run-remote-playbook.sh` before runtime stdin values. The CLI accepts
JSON on stdin only, so secrets never appear in argv or audit logs. Both the
save path and `symbios-run-remote-playbook.sh` pipe the values through
`symbios-external-params-validate.sh --json-stdin` before using them: it rejects
shell metacharacters (`$(`, `${`, backticks, `;`, `|`, `&`, `\`, CR/LF/NUL) that
would otherwise be dangerous in the `raw` shell tasks on Python-less routers.
For a generic bundle/profile playbook it also reads the legacy playbook names
declared in `external-services/_playbook-compat.json`:

```bash
symbios-external-params.sh get openwrt-vm openwrt_master.yml
echo '{"upstream_dns":"172.23.0.220"}' | symbios-external-params.sh set openwrt-vm --json-stdin
```

After a successful remote run, the runner records
`external-services/<playbook> @ <target>` in
`external-systems/installed-playbooks.yml`. The WebUI uses it to list remote
playbooks as installed in the sidebar and to show per target which playbooks
are installed (playbook detail page "Installed on" section and the Installed
column under Settings -> External Systems); the local reapply deliberately
ignores this separate state file. From the CLI,
`scripts/symbios-external-list.sh list [--target <id>] [--playbook <pb>]
[--json]` prints the same data as a table or JSON.

`scripts/symbios-external-system-cleanup.sh <target>` removes the whole local
footprint of a target: its `external-systems.yml` entry, install markers ending
in ` @ <target>`, saved host/playbook vars and the remote-sync state file. The
remote system is not contacted. The External Systems delete view and
`symbios-openwrt-cleanup.sh` (OpenWrt VM uninstall) call it, so a deleted VM no
longer leaves its external target or bundle install markers behind.

`scripts/symbios-instances.py` is schema-aware on top of it: it parses
the service playbook's `# docs:` config block (same source the WebUI
catalog reads), coerces stdin JSON rows (bool/number/list/text + patterns,
same rules as the retired WebUI helper), and delegates the write. A block
marked `single: true` (options of one service, e.g. Kodi) takes exactly one
row - a second one is refused with exit 2:

```bash
symbios-instances.py --playbook services/wordpress.yml get
symbios-instances.py --playbook services/wordpress.yml schema
echo '[{"name": "blog"}]' | symbios-instances.py --playbook services/wordpress.yml save [--check]
```

Migrated: service instance lists, feature `features-state.yml`
(toggle/save/apply-status via `merge`), external systems (`write`).
Reads stay container-local; pure functions without host state (password
policy, key format checks) stay Python by design. Note the inherited
checkbox quirk: an absent/empty bool coerces to True, so round-trips can
add a missing bool key (playbooks default missing bools to false).

### 3.x Central secret store

`scripts/symbios-secret.sh` is the generic place for credentials that must be
kept out of `inventory.yml` and hand-edited env files. It uses `age`
(hybrid ML-KEM-768 + X25519 with age >= 1.4.0, X25519 + ChaCha20-Poly1305
otherwise): the identity is
`<data_root>/.keys/symbios-secret.age.key` (0600, outside the WebUI container
mounts), the recipient is next to it, and ciphertext lives in
`<config_dir>/secrets/<name>.age` (0600, directory 0700).

Contract:

- `put <name>` reads the value from **stdin** (trailing newlines stripped),
  `get <name> [--path <file>]` decrypts into a 0600 file and prints only the
  path. Values never appear in argv or on stdout.
- `list` prints names only. `rotate <name>` generates a new 64-hex value and
  prints the path of a 0600 file holding it. `delete <name>` shreds a value.
- Rotation control: `rotate <name> --plan` prints the intended action and
  metadata without changing anything. `rotate <name> --apply` keeps one
  previous ciphertext (`<name>.age.prev`), runs the optional hook
  `scripts/secret-rotation.d/<name-with-slashes-as-__>.sh` with
  `<name> <new-file> <old-file>` (both 0600), and restores the previous
  ciphertext if the hook fails. `status <name>` shows type, policy, consumers,
  last rotation and hook; `rollback <name>` restores the previous ciphertext.
  A failed hook consumes the rollback copy because the store is already back
  to the old value. Application-owned secrets must be changed in the
  application first and written back with `put`.
- `import-env <file> --prefix <prefix>` stores every `KEY=value` as
  `<prefix>/<KEY>`, verifies the roundtrip, then replaces the env file with a
  generated one carrying a `# secret-prefix:` header. `export-env <file>`
  regenerates it from the store. Only comments, blank lines and `KEY=value`
  are accepted; anything else aborts before the file is touched.
- `cleanup <file>` shreds a transient file below `<config_dir>`; callers that
  source `symbios-lib.sh` can use `f_secret_get_to_file <name>`, which sets
  `g_secret_file_path` and registers shred-on-exit in the **calling** process.
- `migrate-pq` re-encrypts a legacy X25519 store to the hybrid post-quantum
  recipient. `basics.yml` installs the upstream `age` >= 1.4.0 into
  `/usr/local/bin` when the distro build is older (its `age-keygen` defaults to
  a hybrid identity), then calls `migrate-pq` on every run. Every ciphertext,
  including `.age.prev`, is staged and verified before anything is replaced;
  the old identity is kept as `<identity>.legacy` so old copies stay readable.
  An already migrated store prints `secret-pq-unchanged`, a non-PQ `age`
  prints `secret-pq-unavailable`; both are no-ops with exit code 0.
- Every mutation and every read writes one audit event with the secret **name**
  only (`f_audit_event secret <action> <name>`).

`symbios-secrets-list.sh` exposes the store to the WebUI as JSON. It reads
names and rotation metadata only, never values, and returns
`{"initialized":bool,"secrets":[...]}` even when the store is not set up yet.
It backs the admin-only page under Settings -> Security -> Secrets, whose
rotate, rollback and delete actions call `symbios-secret.sh` through the exec
gateway. The on-demand reveal uses `symbios-secret.sh show --actor <user>`
synchronously so the value never enters a job stream; the host audit records the
requesting user and secret name, never the value.

Generated env files remain plaintext because Docker Compose `env_file:` needs
it - they are derived artifacts, not the source of truth. See `SECURITY.md`
("Central Secret Store") for the threat model and residual risks.

### 3.21 Media import tools

The generic media importers preserve the legacy `clear*.sh` hard-link and
sorting structure but read every base path from `inventory.yml` through
`symbios-lib.sh`. Entry points live in `scripts/` and are on PATH:

- `symbios-media-clear.sh` - manual audio + video import
- `symbios-media-clear-audio.sh` - music and audiobook import
- `symbios-media-clear-video.sh` - video import
- `symbios-media-compress.sh` - compress one staged file
- `symbios-media-audit.sh` - read-only, cron-safe compliance report
- `symbios-media-env.sh` - shared library, sourced by the scripts above

Paths, view names, prefixes, link counts and compression switches are inventory
keys, editable in **Settings -> Media**. The schema carries
`group`/`help` metadata for collapsible sections with short descriptions;
missing keys use the English defaults from `symbios-settings-media.sh`.
Rename rules and audit ignore lists are no longer versioned files: they live
in the config directory and are editable in **Settings -> Rename** and
**Settings -> Media Audit**. `symbios-settings-rename.sh` manages any number
of named Perl rule lists in `rename-rules.yml`; `symbios-file-rename.pl -R`
resolves names and purposes through `symbios-rename-rules.sh` into a temporary
rule file for its legacy engine. The media helpers request `music_`, `videos`
and `the` by name; purposes remain selectable as well. A fresh host starts with
the standard lists from `scripts/symbios-rename-defaults.json`.
`symbios-settings-media-audit.sh` manages any number of named
grep-pattern lists in `media-audit.yml`; all lists with purpose `tracks` or
`duplicates` are combined for the corresponding audit check.

Imports move uploads from `media_inbox/<audio|audiobooks|video>` into `_work`,
normalise names, compress there, then hard-link into the sorted libraries.
Video compression runs remotely via the gaboshlib helper and SSH; audio
compression is optional. Prefixes are stored as single words because the
inventory reader trims trailing spaces; the importer adds the separator at
runtime. Imports stay manual until trial approval; only the audit script is
scheduled from cron.

The legacy helpers are standalone scripts now: `symbios-file-rename.pl`
(rule-based renaming with undo log) and `symbios-file-sort-az.sh` (a-z/0-9
sorting), both with `--help`. The `g_*` helpers come from the host's gaboshlib
and are not copied into the repo. Compatibility symlinks in `/usr/local/bin`
(`clear.sh`, `clearaudio.sh`, `clearvideo.sh`) point at the new entry points;
the archived originals under `/symbios/media/_preshare/` are untouched.

TMP cleanup, Nextcloud backup cleanup, games, Docker and Jellyfin blocks from
the old `clear.sh` are deliberately out of scope.

---

## 4. Script catalog

One line per script: purpose + arguments. Details always via
`<script> --help` on the host (new settings scripts and recent helpers
comply with the `--help` rule; older scripts predate it and gain usage
texts opportunistically).

### 4.0 Settings CLI scripts (full reference in section 3)

| Script | WebUI page |
|--------|------------|
| `symbios-inventory.py` | (shared writer, no page) |
| `symbios-settings-localization.sh` | `/settings/localization/` |
| `symbios-settings-ai.sh`, `-ai-speech.sh`, `-ai-image.sh`, `-ai-search.sh` | `/settings/ai*/` |
| `symbios-settings-auth.sh` | `/settings/auth/` |
| `symbios-settings-acme.sh` | `/settings/acme/` |
| `symbios-settings-access.sh` | `/settings/access/` |
| `symbios-settings-ssh-keys.sh` | `/settings/ssh-keys/` |
| `symbios-settings-backup.sh` | `/settings/backup/` |
| `symbios-settings-maintenance.sh` | `/settings/maintenance/` |
| `symbios-settings-dns.sh` | `/settings/dns/` |
| `symbios-settings-resolver.sh` | `/settings/resolver/` |
| `symbios-settings-security.sh` | `/settings/security/` |
| `symbios-settings-media.sh` | `/settings/media/` |
| `symbios-settings-rename.sh` | `/settings/rename/` |
| `symbios-settings-media-audit.sh` | `/settings/media-audit/` |
| `symbios-settings-mailserver.sh` | `/settings/mailserver/` |
| `symbios-settings-matrix.sh` | `/settings/matrix/` |
| `symbios-settings-notifications.sh` | `/settings/notifications/` |
| `symbios-settings-openvpn.sh` | `/settings/openvpn/` |
| `symbios-settings-wireguard.sh` | `/settings/wireguard/` |
| `symbios-settings-network-bridges.sh` | `/settings/network-bridges/` |
| `symbios-settings-wlan-ap.sh` | `/settings/wlan-accesspoint/` |
| `symbios-settings-port-forwarding.sh` | `/settings/port-forwarding/` |
| `symbios-settings-filemanager.sh` | `/filemanager/api/` (save-scripts) |
| `symbios-settings-setup.sh` | `/setup/` (network type) |

### 4.1 Execution, jobs, playbooks, state

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-exec.sh` | SSH exec gateway: audit-logs and runs WebUI host commands | `<command>` |
| `symbios-cron-run.sh` | Cron wrapper: captures output and stays silent on success, prints it on failure (no mail for successful jobs) | `<command> [args...]` |
| `symbios-run-playbook.sh` | Run one Ansible playbook (local connection, host inventory) | `<playbook_path>` (`--tags <tags>` narrows to tagged tasks) |
| `symbios-run-remote-playbook.sh` | Run one playbook from `external-services/` on an external system (target resolved from `external-systems.yml`, throwaway inventory, saved vars merged, shell-unsafe values rejected) | `<target_id> <playbook> [--vars-stdin]` |
| `symbios-external-params-validate.sh` | Reject shell-unsafe parameter values (JSON on stdin) before saving or running external playbooks | `--json-stdin` |
| `symbios-external-list.sh` | List the external-services playbooks installed on the external systems (read-only view of `external-systems/installed-playbooks.yml`) | `list [--target <id>] [--playbook <pb>] [--json]` |
| `symbios-reapply.sh` | Re-run installed playbooks in background (from state file); skips `services/sftp-share.yml` while a backup writes into this host and defers it to the next update | `[--only [--force] <playbook> ...]` |
| `symbios-run-detached.sh` | Detached host jobs pollable by the WebUI | `start\|poll\|... <job-id> <command>` |
| `symbios-state.sh` | `installed-playbooks.yml` state file manager | `set\|unset\|list\|is-installed <path>` |
| `symbios-uninstall.sh` | Uninstall a service (full wipe or program-only, per `# docs:` block) | `<playbook> full\|program` |
| `symbios-update.sh` | Git pull + run changed installed playbooks and base playbooks newly added to `install.sh` (once); retries playbooks deferred because a backup was running | no args |
| `symbios-settings-new.sh` | Scaffold a new settings CLI script + registry snippet | `<slug>` |
| `symbios-settings-check.sh` | Convention checks (static repo greps incl. base-service `install.sh` coverage / live contract) | `[--static [ROOT] \| [slug]]` |
| `symbios-playbooks-for-vars.sh` | Resolve consuming playbooks for inventory keys (reads `uses_vars`, filters by install status, orders base-services then services) | `<VAR ...> \| --all` |
| `symbios-playbook-refs.py` | Mechanical audit: which inventory keys playbooks actually use (tasks/templates/`when:`) | `[--map]` |

### 4.2 System and host

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-set-hostname.sh` | Hostname from `base_domain`, idempotent, `--check` mode (template model) | `[--check]` |
| `symbios-secret.sh` | Central encrypted secret store: age identity in `<data_root>/.keys`, ciphertext in `<config_dir>/secrets`, env-file import/export and event-driven rotation | `init\|migrate-pq\|put\|get\|show\|list\|status\|rotate\|rollback\|delete\|import-env\|export-env\|cleanup` |
| `symbios-secrets-list.sh` | JSON store inventory (names and rotation metadata only) for the WebUI | `[--json]` |
| `symbios-power.sh` | Reboot / shutdown the host (WebUI, exec-modal notice) | `reboot\|shutdown` |
| `symbios-data-partition.sh` | `/symbios` data partition incl. LUKS setup/mount/rollback and `wipe` (erase a disk for reuse; `--unmount` releases leftover mounts). Label-based explicit mounts (no fstab), exact label match only | `list\|status\|setup\|wipe\|rollback` |
| `symbios-media-partition.sh` | Optional `SYMBIOS_MEDIA` volume (labels `SYMBIOS_MEDIA` / `CRYPT_LUKS_SYMBIOS_MEDIA`) incl. setup/adopt/rollback, no reboot; `prepare-member` turns a replacement disk into an encrypted member (LUKS + boot keyfile, opened) for a btrfs replace (`--force` overwrites foreign signatures, `--unmount` releases leftover mounts) | `status\|setup\|adopt\|prepare-member\|rollback` |
| `symbios-media-mount.sh` | Boot mount of the media volume (keyfile on `/symbios`, compat bind, never boot-blocking) | no args |
| `symbios-boot-mount.sh` | Pre-mount boot helper (rootfs): waits without timeout for every label in `/etc/symbios/mount`, unlocks/mounts the SymbiOS data and media volumes; empty manifest falls back to the legacy one-shot mounts | `[-h\|--help]`, `boot`, `register <data\|media> <device>`, `unregister <data\|media>` |
| `symbios-after-mount.sh` | Post-mount dispatcher (rootfs): fixes stale media bind mounts, then starts all `/symbios`-dependent units in order (boot policy, AGENTS.md) | `[-h\|--help]`, no args |
| `symbios-hd-idle.sh` | Start hd-idle only for udev-detected rotating disks (skips SSDs/USB bridges and the root disk), 900s idle time; transient systemd unit via the after-mount dispatcher | `[-h\|--help\|--dry-run]`, no args |
| `symbios-detect-network-type.sh` | Connection type (`home`/`root`/`airgapped`) as JSON | no args |
| `symbios-get-local-ip.sh` | Local RFC1918 IPv4 (`.host-ip` file, `hostname -I` fallback) | no args |
| `symbios-get-local-ips.sh` | Hostname + LAN IPv4 + global IPv6 as JSON | no args |
| `symbios-list-keyboards.sh` | XKB keyboard layouts (wrapped by settings-localization) | no args |
| `symbios-ssl-check.sh` | Traefik domain certificate validity as JSON | `[-d\|--domain <domain>]` |
| `symbios-container-index.sh` | Docker container index + ACL logs for the WebUI | no args |
| `symbios-test-ssh.sh` | SSH connectivity test with the backup identity | `<host> <port> <user> [path]` |
| `update_host_ip.sh` | Snapshot host LAN IP to `.host-ip` | no args |
| `symbios-crowdsec-bouncer.sh` | CrowdSec decision bouncer (replaces fail2ban blocking): polls ban decisions and reconciles UFW deny rules plus DOCKER-USER drops, unbans expired ones; state file `/var/lib/symbios/crowdsec-bans.txt` | `[poll \| status]` |
| `symbios-crowdsec-allowlist.sh` | CrowdSec allowlist reconciler: keeps the `local-lan` LAPI allowlist in sync with RFC1918, fc00::/7 and the RA-announced delegated IPv6 prefixes so hairpinned LAN traffic is never banned | `[reconcile \| status]` |
| `symbios-firewall-docker-user.sh` | Enforces the LAN-only source restriction for Docker published ports (8010, 8080) in DOCKER-USER (iptables + ip6tables): published ports bypass UFW via DNAT+FORWARD, so RETURN-per-private-range plus a final DROP keeps them private; re-applied by a firewall.yml cron after reboots | `[apply \| status]` |

### 4.3 LDAP, users, groups, SSH keys

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-ldap.sh` | LDAP wrapper (search/add/modify/delete/list/next-uid, container-internal) | `<command> [options]` |
| `symbios-ldap-user.sh` | LDAP users create/delete/modify incl. SSH keys | `--create\|--delete\|--modify --uid ...` |
| `symbios-ldap-groups.sh` | LDAP groups create/delete/add/remove/list; fires `ldap-groups.d/*.hook` | `--create\|--delete\|--add-user\|--remove-user\|--list-members` |
| `symbios-ldap-list.sh` | LDAP users/groups as JSON for the WebUI | `--users\|--groups` |
| `symbios-write-authorized-keys.sh` | Root `authorized_keys` from stdin (keeps the gateway key) | stdin, no args |
| `symbios-sftp-share-homes.sh` | SFTP chroot home dirs for `media` / `shared-*` members | `[uid]` |
| `symbios-sftp-backup-users.sh` | Provision one LDAP backup user, group, private home, password and SSH key per registered Linux Mint system (sftp-share.yml) | no args |

### 4.4 Network, router, VPN, bridges, DynDNS

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-network-scan.sh` | Default-route uplink (IPv4/IPv6 + gateways), LAN devices + WiFi stations as JSON (5 min cached) | `[--fresh]` |
| `symbios-router-detect.sh` | Router detection via UPnP IGD (`fritzbox`/`generic_upnp`) | no args |
| `symbios-router-upnp.sh` | Port-forwarding dispatcher (FRITZ!Box vs generic UPnP) | `config\|add\|delete\|list\|...` |
| `symbios-router-fritz.py` | FRITZ!Box `data.lua` API backend (env credentials) | called via router-upnp |
| `symbios-openvpn-client.sh` | OpenVPN client tunnels (status + lifecycle; `enable`/`disable` and `delete` also own the inventory entry) | `list\|status\|up\|down\|enable\|disable\|delete\|fetch\|log` |
| `symbios-write-openvpn-config.sh` | OpenVPN client config from stdin to the data volume | `<name>`, stdin |
| `symbios-wireguard-client.sh` | WireGuard client tunnels (status + lifecycle incl. inventory flag and host artifacts; `boot-start` from rc.local) | `list\|status\|up\|down\|enable\|disable\|delete\|log\|boot-start` |
| `symbios-write-wireguard-config.sh` | WireGuard client config from stdin to the data volume, sanitized runtime copy for `/etc/wireguard` | `<name>`, stdin; `--render <name>` |
| `symbios-bridge-list.sh` | Linux bridges + physical interfaces as JSON | no args |
| `symbios-bridge-assign.sh` | Interface-to-bridge assignments (JSON dict via stdin, persisted) | stdin JSON |
| `symbios-ow-bridge-dhcp.sh` | DHCP lease maintenance on OpenWrt host bridges (timer) | no args |
| `dedyn.sh` | deSEC DynDNS updater (DNS records <- public IP) | no args |
| `symbios-dedyn-monitor.sh` | Daemon: runs `dedyn.sh` when the stable IPv6 GUA changes (prefix rotation), fallback cron covers the rest | no args |
| `dedyn-register.sh` | deSEC account registration, API token, domain setup | `captcha\|register\|login\|create-token\|create-domain\|setup\|activate` |

### 4.5 Backup, restore, updates

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-maintenance.sh` | Maintenance dispatcher: backup first (bounded by `backup_max_runtime`, restic stopped with SIGTERM when it expires), then updates (single cron entry) | no args |
| `backup.sh` | Backup dispatcher (runs `backup.d/*.backup`) | no args |
| `backup.d/` | 3 backup modules (docker DBs, LDAP, OpenWrt configs) | via `backup.sh` |
| `symbios-backup.sh` | Backup engine: restic snapshot, local or SFTP targets; writes the run status, handles HUP/TERM | `backup` (default, cron), `status`, `get-restic-password`, `gen-restic-password` |
| `symbios-backup-list.sh` | Backup snapshots as JSON (WebUI backup page) | no args |
| `symbios-backup-delete.sh` | Delete snapshots in the local and all remote repositories (JSON plan without `--yes`) | `delete <YYYY-MM-DD> [--yes]`, `all [--yes]` |
| `symbios-restore.sh` | Per-service or full restore with `plan` dry-run | `plan\|restore <date> [service\|--full] [--yes]` |
| `autoupdate.sh` | Update dispatcher (runs `autoupdate.d/*.update`) | `[module ...]` |
| `autoupdate.d/` | 6 update modules (debian, docker, reboot-threshold, symbios, ...) | via `autoupdate.sh` |
| `autoupdate.d/reboot-threshold.update` | Schedules a reboot after the maximum uptime only when a reboot is actually pending (opt-in) | via `autoupdate.sh`, `SYMBIOS_REBOOT_DRY_RUN=1` for a test |
| `mint-home-backup.sh` | Installed by `external-services/mint_home_backup.yml` **on the Mint target**, not on the SymbiOS host: backs up interactive users' homes with restic over SFTP into the private repo of the target's LDAP backup user | `--dry-run`, `--config <file>`, `--help` |

### 4.6 Monitoring and health

| Script | Purpose | Usage |
|--------|---------|-------|
| `runchecks.sh` | Health daemon: `runchecks.d/*.check` every 5 min -> JSON; repeats unchanged alerts every 6 h for checks with `CHECK_REMIND=1` | no args |
| `runchecks.d/` | 46 check scripts (basic + per-service healthchecks) | via `runchecks.sh` |
| `runchecks.d/symbios-healthcheck-ssl-labs.check` | Reports daily Qualys TLS grades from the snapshot | via `runchecks.sh` |
| `runchecks.d/symbios-healthcheck-hsts-preload.check` | Reports the opted-in domain's HSTS preload status from the snapshot | via `runchecks.sh` |
| `runchecks.d/reboot-uptime.check` | Warns as soon as a reboot is pending and reports the uptime policy | via `runchecks.sh` |
| `symbios-matter-node-check.sh` | Queries the Matter server API; `--json` prints all nodes for the `ha_pingcheck` Matter field, default mode is a manual ping diagnostic | `[--json]` |
| `runchecks-watchdog.sh` | Restarts `runchecks.service` when results JSON goes stale | no args |
| `symbios-run-check.sh` | Single health check on demand (JSON result) | `<check-name>` |
| `symbios-system-stats.sh` | CPU/load/mem/swap/uptime/IO as JSON (`/proc` based) | no args |
| `symbios-top-procs.sh` | Top processes by CPU/mem/IO as JSON (delta-based I/O) | `[top_n]` |
| `symbios-docker-stats.sh` | `docker stats` snapshot JSON (normalized units) | `[timeout]` |
| `symbios-dashboard-snapshot.sh` | Minutely dashboard snapshot + 7-day history (cron) | no args |
| `symbios-traefik-stats.sh` | Build hourly GoAccess reports and WebUI summaries per installed host from the Traefik access log | no args |
| `traefik-qualys-ssl-labs-check.sh` | Writes daily Qualys TLS grades to `<log>/ssl-labs.json` via API v3 | no args |
| `symbios-hsts-preload.sh` | Preflight, opt-in submission and daily status snapshot for hstspreload.org | `status\|preflight\|submit\|configure\|run` |

### 4.7 Service admin sync and maintenance

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-nextcloud-admin-sync.sh` | Nextcloud admins from LDAP `nextcloud-admins` | no args |
| `symbios-nextcloud-ai.sh` | Nextcloud AI providers (app `integration_openai`) from the inventory `ai_*` values | `[--check]` |
| `symbios-nextcloud-media-scan.sh` | Index new files on Nextcloud external media mounts | `[mount ...]` |
| `symbios-youtube-dl.sh` | Run the yt-dlp one-shot container and refresh the Nextcloud index after a download (youtube-dl.yml) | `<URL\|yt-dlp option> ...` |
| `symbios-openwebui-admin-sync.sh` | OpenWebUI admin roles from LDAP `openwebui-admins` | no args |
| `symbios-home-assistant-admin-sync.sh` | Home Assistant admins from LDAP group | no args |
| `symbios-paperless-admin-sync.sh` | Paperless superuser flags from LDAP `paperless-admins` | no args |
| `symbios-navidrome-password-sync.sh` | Navidrome API passwords from LDAP changes (group hook) | `<event> <uid> [pwfile]` |
| `symbios-s3-user-sync.sh` | rest-server S3 htpasswd users from LDAP `s3-users` | `<event> <uid> [pwfile]` |
| `symbios-matrix-admin-sync.sh` | Matrix (MAS) admin flags from LDAP `matrix-admins` (group hook) | no args |
| `symbios-matrix-password-sync.sh` | Matrix (MAS) passwords of technical accounts from LDAP `matrix-bots` (password hook) | `<event> <uid> [pwfile]` |
| `symbios-matrix-recreate-room.sh` | Recreate a broken Matrix room under the same alias (E2EE default) | `<ALIAS> [userid ...]` |
| `symbios-mastodon-secrets.sh` | Generate persistent per-instance DB, Redis, Rails and VAPID secrets (Mastodon) | `<instance> [...]` |
| `symbios-mastodon-admin-sync.sh` | Reconcile Mastodon Admin roles from LDAP `mastodon-<instance>-admins` (group hook) | `<instance> <add\|remove\|reconcile> [uid]` |
| `symbios-mastodon-cleanup.sh` | Remove Mastodon LDAP groups and Authelia client/policy blocks (uninstall command) | `[all\|groups\|authelia]` |
| `symbios-synapse-purge.sh` | Synapse DB cleanup (vacuum/purge; destructive modes manual only) | `daily\|weekly\|monthly\|purge\|...\|vacuum*` |
| `symbios-wordpress-db.sh` | Per-instance DBs/users on the shared MariaDB | `<instance> [...]` |
| `symbios-wordpress-env.sh` | Shared-db `.env` with root + per-instance passwords | `<instance> [...]` |
| `symbios-wordpress-fix-perms.sh` | Docroot ownership + SFTP ACL repair | `<name> ...` |
| `symbios-media-share.sh` | Group share dirs below `media_root/shared` | `--list\|--create\|--delete --name ...` |
| `symbios-traefik-proxy-apply.sh` | Validate/apply reverse-proxy forwards (Traefik provider); per-forward `retry` flag renders a Traefik retry middleware (120 attempts, 5s-10s backoff, 10 min cap) for backends that wake up on demand; retry forwards additionally get a probe router (`GET /` -> real backend behind an `ipAllowList` guard derived from the target's /16, so health-check polls never cause false wakes) | `[--apply\|--list\|--import <dir>]` |
| `symbios-swapfile.sh` | 8G swapfile on the data disk (basics.yml) | `create\|activate\|cleanup-legacy [data_root]` |
| `symbios-media-quota.sh` | Project quotas on media libraries/homes/shares (media.yml) | no args |
| `symbios-media-clear.sh` | Manual audio + video import from the single media inbox | no args |
| `symbios-media-clear-audio.sh` | Import music and audiobooks into the inventory-driven views | no args |
| `symbios-media-clear-video.sh` | Import videos into the inventory-driven views (hardlinks to `Uploaddatum`) | no args |
| `symbios-media-compress.sh` | Compress one staged file via the gaboshlib ffmpeg helpers | `<audio\|video> <file>` |
| `symbios-media-audit.sh` | Read-only hard-link, extension, cover and typo audit | no args |
| `symbios-rename-rules.sh` | Read WebUI-managed rename rules, combine one purpose into a file, or resolve selectors for `symbios-file-rename.pl -R` | `list\|get <name>\|file <kind> <path>\|resolve <selector>...` |
| `symbios-settings-media-audit.sh` | Manage named audit ignore lists and materialise patterns per purpose | `get\|set --json-stdin\|list\|file <kind> <path>` |
| `symbios-seed-known-hosts.sh` | Pinned SSH known_hosts for the WebUI exec gateway (symbios-ui.yml) | `[config_dir]` |
| `symbios-reactivate-swap.sh` | Reactivate encrypted swap without reboot (hardening.yml) | no args |
| `symbios-home-assistant-http.sh` | HA .storage/http reverse-proxy settings (home-assistant.yml) | `<traefik_ip>` |
| `symbios-nextcloud-external-storage.sh` | Nextcloud external media mounts via occ (nextcloud.yml) | `[--no-previews]` |
| `symbios-openwebui-db.sh` | OpenWebUI webui.db maintenance: api-key, workflows, backend syncs, model defaults, outlet filter | `<api-key\|patch-comfyui\|workflows\|sync-openai\|sync-speech\|sync-image\|sync-retrieval\|sync-model-defaults\|sync-global-defaults\|sync-outlet-filter\|sync-terminal>` |
| `symbios-openwrt-cleanup.sh` | Remove OpenWrt host bridges + helper units (uninstall command) | no args |
| `symbios-openwrt-image.sh` | Build OpenWrt image (patch) + define libvirt domain | `<patch\|define> --root ...` |
| `symbios-ldap-offline-acl.sh` | LDAP offline sftp-reader ACL import + bind account | `<rewrite\|add-reader> --ldif/--basedn ...` |
| `symbios-mailcow-autoconfig-sync.sh` | Autoconfig/autodiscover Traefik routes from the mailcow domains (mailcow.yml, daily cron) | `[--dry-run\|-v]` |
| `symbios-mailcow-tls.sh` | Write the managed TLS policy into Mailcow's Dovecot/Postfix override files: TLS 1.2 floor, AEAD-only TLS 1.2 suites, hybrid post-quantum group for Postfix when the image supports it (mailcow.yml) | `[--check]` |
| `symbios-kodi-language.sh` | Kodi UI language over the JSON-RPC web server (services/kodi.yml) | `get\|set <resource.language.xx_yy>` |
| `symbios-kodi-setting.sh` | Read/set a Kodi setting of the running session (services/kodi.yml) | `get\|set <setting-id> [value]` |
| `symbios-kodi-restart.sh` | Restart the Kodi session to register new addons/sources/skin, skipped while a player is active (services/kodi.yml) | no arguments |
| `symbios-jellyfin-provision.sh` | Complete the Jellyfin first-user setup, configure the SSO-Auth plugin, login branding, split Movies/TV Shows libraries, Mediathek Downloader paths and the one-time local artwork refresh over the local API (services/jellyfin.yml) | `--config-dir ... --public-url ... --oidc-endpoint ... --media-movies ... --media-tvshows ... --media-downloads ... --media-audio ... --media-images ...`, or `--config-dir ... --refresh-artwork` |
| `symbios-kodi-game-addon.sh` | Generate a Kodi game addon for an installed or built libretro core | `install <addon> <core-so> <package\|core-path> [extensions]\|list` |
| `symbios-fbneo-repack.py` | Repack a chip dump into one zip per FBNeo set (CRC32 matched) | `--roms <dir> --out <dir> [--sets a,b] [--force] [--dry-run]` |
| `symbios-dosbox-repack.py` | Prepare DOS games for DOSBox Pure: one DOSZ archive per game folder, plus the start marker that skips the core's menu (a marker that names a packer or one of two entries sharing a short name is dropped) | `pack --roms <dir> --archive <dir>` / `autostart --roms <dir>` (both dry runs, add `--apply`) |
| `symbios-roms-variant-prune.py` | Move redundant ROM variants (`[o1]`, `[b1]`, ...) out of a Kodi ROM tree | `--roms <dir> --archive <dir> [--classes ob] [--force] [--apply]` |

### 4.8 Power management (WoL / idle suspend)

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-wol-suspend-apply.sh` | Apply WoL + idle-suspend power targets; `--status` JSON includes `last_request` (seconds since the last effective request) | `--list\|--apply\|--wake\|--check\|--status` |
| `symbios-wol-watch-idle.sh` | Suspend a target over SSH after idle timeout; the log-idle check counts only effective requests (no scanner probe paths, no 4xx/5xx responses) | `<target> [--check]` |
| `symbios-wol-watch-tail.sh` | Tail access log, send WoL magic packet on demand; scanner probe paths do not wake the target. Second trigger: SYN-SENT sockets in the Traefik netns wake the target seconds after a request arrives, even while the retry middleware holds it | `<target>` |

### 4.9 Logs, files, notifications, features

| Script | Purpose | Usage |
|--------|---------|-------|
| `symbios-fetch-log.sh` | System log slice + line count in one SSH round-trip | `<path> [offset] [limit]` |
| `symbios-fetch-docker-log.sh` | Container log slice + total count in one round-trip | `<container_id> [offset] [limit]` |
| `symbios-file-manager.sh` | Web file manager host ops (list/stat/read/write/...) | verb subcommands |
| `symbios-file-rename.pl` | Apply Perl substitution rules to files and dirs, with undo log | `-p <path> -r <regex-file> [-v] [-s]` / `-p <path> -R <name[,name...]> [-v] [-s]` / `-u <undo-file>` / `--help` |
| `symbios-file-sort-az.sh` | Sort directory entries into a-z/0-9 buckets, preserving hardlinked directory contents | `<directory> [-i]` / `--help` |
| `symbios-notify.sh` | Notification dispatcher (mail + Matrix), stdin pipe; without `-s` the subject is derived from severity, source script and first message line | `[-s subject] [-m mail] ...`, stdin |
| `symbios-auth-report.sh` | Central auth-failure reporter for the auth healthchecks; audit plus 15-minute deduplicated notification, no firewall action (CrowdSec bans) | `[--audit-only] <source> <ip> <failures> [user [domain [path]]]` |
| `symbios-ssh-log-forward.sh` | Mirrors sshd journal entries as classic syslog lines into a log file on the encrypted data volume (CrowdSec input, replaces the fail2ban journal jail); runs with `LC_ALL=C`, self-rotates at 10 MiB | `[log-file]` |
| `symbios-mailcow-log-forward.sh` | Mirrors the stdout of Mailcow's postfix and dovecot containers as classic syslog lines into log files on the encrypted data volume (CrowdSec input, registered via shared-tasks/crowdsec-source.yml); resumes at the persisted per-container offset after restarts, self-rotates each file at 10 MiB | `[log-dir]` |
| `symbios-feature-apply.sh` | Feature executor (plugin.yml params -> playbook) | `<service> <feature>` |
| `symbios-feature-detect.sh` | Feature param detect script (`{value,label}` JSON) | `<service> <feature> <param>` |
| `symbios-boot-unlock/` | Pre-mount boot-unlock helpers (3 files; hardcode paths by design) | boot-time only |
| `symbios-dev-check-all.sh` | **DESTRUCTIVE - `symbios-dev` ONLY.** Per service it uninstalls, wipes the service dir including userdata, and removes Traefik providers, healthchecks, LDAP groups and Authelia blocks. `--service <name>` is NOT a safe partial test. Only `--help` and `--list-services` are read-only and allowed on other hosts (see `AGENTS.md`). | `[--service <name>] [--list-services]` - destructive phases dev host only |

### 4.10 Libraries (sourced, never executed)

| File | Purpose |
|------|---------|
| `symbios-lib.sh` | Central config: `g_*` paths from `inventory.yml`, `f_symbios_var` (read), `f_symbios_var_set` (write via `symbios-inventory.py`), `f_no_args` (reject stray arguments, exit 2), JSON/LDAP/Traefik helpers. `f_write_secret_file` writes a transient 0600 secret file (no trailing newline) and registers it for shredding on exit; `f_symbios_ldap_init` uses it for host-side `ldap* -y` binds. Call `f_write_secret_file` directly, never inside `$(...)`. `f_backup_incoming` detects a restic client writing into this host, `f_backup_receiver_playbook` names the SFTP receiver playbook, `f_defer_playbook`/`f_deferred_playbooks`/`f_clear_deferred_playbooks` keep skipped playbooks for the next update. |
| `symbios-settings-lib.sh` | Shared settings plumbing: `f_ss_fail_*` (exit 0/2/1), `f_ss_parse_bool`, `f_ss_require_url/single_line`, `f_ss_merge_add`, `f_ss_merge`, `f_ss_result` (merge + state token), `f_ss_playbooks_for_vars` / `f_ss_apply` / `f_ss_apply_cmd` (`apply` subcommand from `f_managed_vars`). Sourced by every `symbios-settings-*.sh` after `symbios-lib.sh` |
| `symbios-backup-lib.sh` | Shared backup/restore helpers (sourced by `backup.sh`, `restore.sh`, ...) |
| `symbios-media-env.sh` | Shared media-tool environment: sources `symbios-lib.sh`, verifies required gaboshlib helpers, derives library roots and log helpers | sourced by `symbios-media-*.sh` |
| `symbios-wol-common.sh` | Shared WoL watcher helpers, incl. `WOL_PROBE_RE` (scanner probe paths), `f_wol_last_effective_epoch` (last non-probe, 2xx/3xx request) and `f_wol_backend_peers` (wake patterns -> backend `IP:port` from the rendered Traefik provider snippets) |

---

## 5. Adding a settings domain (checklist)

1. Scaffold: `symbios-settings-new.sh <slug>` (contract: `get`/`set`/
   `schema`/`apply`, `--check`, exit 0/2/1, state token; sources
   `symbios-settings-lib.sh` for fail/bool/URL/merge helpers).
   Prefer a generic registry row (`settings_registry.py`) over a
   hand-written view + template.
2. Validate in the script, write via `symbios-inventory.py merge` (one
   transaction, values via stdin JSON when secrets are involved).
   Declare `f_managed_vars` (only keys playbooks bake into state - see
   AGENTS.md Applying) so `apply` resolves consumers from `uses_vars`.
3. Thin the WebUI view: `run_command('symbios-settings-<slug>.sh ...')` +
   `create_job('<script> apply')`, exec-modal dual-mode AJAX/fallback. No
   `_save_inventory_config` in migrated views, no playbook chains
   (`--only` lists) anywhere. Probes (external HTTP),
   rendering and job orchestration stay Python.
4. Verify on the host: `--help`, `get`, `schema` (JSON parses),
   `set` round-trip, `--check` changes nothing, invalid input exits `2`,
   `apply --dry-run` lists the expected consumers,
   inventory byte-identical afterwards when testing with current values.
5. Add the script to the catalog in section 4 above and register secrets
   (if any) in the AGENTS.md secret inventory + `symbios-exec.sh` masking.
