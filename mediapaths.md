# SymbiOS Standard Media Paths

Status: implemented and verified end-to-end on symbios-dev (sessions Oct
2026); this document is the design record. User-facing summary in README.md
("Shared media directories"), contributor rules in AGENTS.md
("Standard media paths").

## Problem

Every service invents its own media locations, so each new service
(Jellyfin, Nextcloud external storage, Paperless consume) re-threads
another host-specific path through per-service playbook vars. Central
media locations end that repetition: one source of truth, edited in the
WebUI, consumed by services instead of per-service vars.

## Decisions (locked)

- Predefined names and default directory names are **English, lowercase**:
  `audio`, `images`, `videos`, `books`, `documents`, `inbox` below `media_root`.
  The Jellyfin video libraries default to `videos/movies` and
  `videos/tvshows`, but have their own inventory keys so they can live on a
  different disk or use legacy directory names.
- Seventh variable `media_inbox` (`/symbios/media/inbox`): the only general
  shared writable ingest point (SFTP uploads, yt-dlp, Paperless consume
  source). Libraries stay read-only, except the Jellyfin movie/series dirs,
  which are group-writable because the Mediathek downloader stores finished
  recordings there.
- One shared filesystem GID `media_gid: 31000` (**fixed value**, never derived
  from the LDAP group hash). The LDAP `media` group is the access source of
  truth; the fixed GID owns the on-disk dirs (setgid + default ACLs).
- The `media` LDAP group has a fixed GID and is **protected against deletion**
  in the WebUI and in `symbios-ldap-groups.sh --delete`.
- `sftp-share` talks **directly against LDAP** (NSS/PAM via
  `symbios_base_services`, same as Authelia at
  `ldap://symbios-base-ldap:389`). No `br-ldap` network exists or is needed.
  The old `SFTPUSERS` materialization is removed. Chroot stays a single
  root-owned dir with `media_root` mounted below it; fine-grained rights come
  from filesystem permissions, not per-user chroots.
- SSH public keys are stored **in LDAP** (`sshPublicKey`, `openssh-lpk`
  schema) and managed in the WebUI user dialog. Password auth stays via
  PAM-LDAP; pubkey auth via `AuthorizedKeysCommand ldapsearch`.
- WebUI in two stages: (1) pubkey field in the user dialog now; (2) a
  dedicated Media settings page only once >= 2 consumers are migrated
  (until then the raw config editor is enough).

## Variables (inventory.yml, literal paths, no Jinja)

| Variable | Purpose | Default |
|----------|---------|---------|
| `media_root` | Base dir for all media below | `/symbios/media` |
| `media_audio` | Read-only audio library (music, podcasts) | `/symbios/media/audio` |
| `media_images` | Photo/image library | `/symbios/media/images` |
| `media_videos` | Video library (other consumers, downloads) | `/symbios/media/videos` |
| `media_movies` | Jellyfin movie library (group-writable) | `/symbios/media/videos/movies` |
| `media_series` | Jellyfin series library (group-writable) | `/symbios/media/videos/tvshows` |
| `media_books` | E-books | `/symbios/media/books` |
| `media_audiobooks` | Audiobooks and spoken word (own quota, not indexed by music players) | `/symbios/media/audiobooks` |
| `media_documents` | Document library / archive (e.g. Paperless) | `/symbios/media/documents` |
| `media_inbox` | Shared writable ingest | `/symbios/media/inbox` |
| `media_shared` | Group shares base (`shared/<name>`, one LDAP group each) | `/symbios/media/shared` |
| `media_gid` | Shared filesystem GID (fixed) | `31000` |

Defaults live under `data_root`. Per-host overrides may point anywhere,
including external volumes - which only exist after the volume is mounted,
so validate (or offer creation) before pointing a library at them. Custom
`media_movies`/`media_series` paths inherit the `media_videos` project quota
only while they stay below that tree; locations elsewhere are not covered by
the current fixed quota IDs. `media_audiobooks` has its own fixed quota ID
(`media_quota_audiobooks`) and is independent of both `media_audio` and
`media_books`.

## Media volume (optional second disk)

Large hosts keep the media libraries on their own disk instead of the data
disk: filesystem label `SYMBIOS_MEDIA`, LUKS label
`CRYPT_LUKS_SYMBIOS_MEDIA` (both exact match, never guessed), mounted at
`media_root` (default `/symbios/media`) with no `fstab` entry. The boot
mount (`scripts/symbios-media-mount.sh`, called from `rc.local` after
`/symbios` is up) opens the LUKS volume with the keyfile
`/symbios/.keys/media-volume.key` (host-only, `0600`, backup-excluded) and
is never boot-blocking; containers use `bind.create_host_path: false` so a
missing volume fails closed instead of scanning void. Management via the
Data Disk WebUI page (volume toggle) and
`scripts/symbios-media-partition.sh` (`setup`/`adopt`/`rollback`, no reboot
- only the media consumers are recreated). Host-specific legacy paths stay
reachable via the compat bind `media_compat_bind` (default empty, e.g.
`/data-crypt/share` on migrated hosts with old client paths). Per-host
legacy library names (e.g. `media_audio` pointing at `Musik/Uploaddatum`)
stay ordinary inventory overrides.

### Multi-device (RAID1) media volume and disk replacement

A multi-device media volume is one LUKS container per disk, each opened as
`symbios-media-N` and combined into one btrfs filesystem (data + metadata
`raid1`). Per disk: `cryptsetup luksFormat --label
CRYPT_LUKS_SYMBIOS_MEDIA --key-file /symbios/.keys/media-volume.key`, then
`btrfs device add` + balance. Physically identical disks are told apart by
serial on the RAID page - the WebUI resolves each member (mapper) down to
its physical disk.

Replacing a failing member is a `btrfs replace`, never a
`btrfs device remove`: a `raid1` filesystem with two members refuses to
shrink ("unable to go below two devices") because the profile needs a
second copy at all times. `remove` is only for shrinking a volume that has
three or more members and enough free space elsewhere.

1. Clear leftovers of the replacement disk (a disk from an earlier life is
   usually still formatted - and often auto-mounted by udisks):
   `symbios-data-partition.sh wipe /dev/sdX quick --unmount`, or in the
   WebUI on the Data Disk page, "Wipe a Disk": pick the disk, tick
   "Unmount it first" (only offered when the disk is mounted). A quick
   wipe is enough - it removes signatures and the partition table, so the
   disk shows up as unused.
2. Prepare the new disk (>= the size of the member it replaces):
   `symbios-media-partition.sh prepare-member /dev/sdX --force` (WebUI: RAID
   (btrfs) page, "Prepare a replacement disk"). It wipes the disk, creates
   the LUKS container with the media label and the boot keyfile as its only
   keyslot, and opens it as the next free `symbios-media-N`. It stays
   empty, so it shows up as a replace target.
3. Replace: `symbios-raid-btrfs.sh replace /symbios/media /dev/mapper/symbios-media-<old> /dev/mapper/symbios-media-<new>`.
   If the old disk is already gone (pulled from the bay, one bay per disk),
   the recorded member path or its devid is enough: the script uses
   `btrfs replace start -r` and rebuilds the data from the surviving
   mirror. Never both members absent. `btrfs filesystem show` reports a
   pulled disk as `devid N ... path MISSING`; `status` passes that on as
   `devices[].missing`, and the WebUI lists it as
   `devid N (missing - disk already gone)` in "Failing device".
4. Verify: `btrfs replace status /symbios/media` (script waits for it),
   then `btrfs device stats /symbios/media` and `btrfs scrub start
   /symbios/media`. Balance is not needed after a replace - btrfs moved
   the extents itself.

Do not scrub a volume whose member already reports read failures: the
scrub reads that disk and turns unreadable sectors into load. Replace
first, then scrub the result.

## Access model (implemented)

Three tiers below `media_root`:

1. **Private** (`home/<uid>`, `0700` owner-only): only the user itself
   (root bypasses for backups). Created automatically for every SFTP-
   eligible user by `symbios-sftp-share-homes.sh` (playbook + entrypoint +
   ldap-groups hook on `member-added` for `media` and `shared-*`).
   Pitfall: `mkdir` inherits parent setgid and a lone `chmod 0700` skips
   the syscall when 0777 already matches (coreutils "retained") - always
   clear explicitly (`chmod 0700` + `chmod g-s`). The `home/` base itself
   is `0711` (traverse-only, no listing).
2. **Group shares** (`shared/<name>`, `2770`): exactly the members of one
   LDAP group (default auto-created `shared-<name>`). Managed by
   `symbios-media-share.sh` (`--list/--create/--delete`; delete refuses
   non-empty dirs and only removes auto-created groups) and the Shares
   WebUI page (`shares.html`, membership via the Groups page).
3. **Libraries** (audio/images/videos/books/documents): every `media`
   member reads, nobody writes except the owner app (plus `:ro` mounts and
   `2750` as second and third lock).

SFTP side: chroot is `media_root` (`2751`: group lists, everyone
traverses), `AllowGroups media shared-*`, default landing is the chroot
root, `Match Group media` lands in `/inbox` instead. `%u` is NOT expanded
in `internal-sftp -d` args, so per-user start dirs are impossible; Match
blocks must stay last in `sftp-share.conf`. Port 28 is covered by CrowdSec
(syslog pipeline on the container auth log, ban via the decision bouncer);
the daemon still rate-limits early (`MaxAuthTries 3`, `LoginGraceTime 60`,
`MaxStartups 3:50:10`).

## Consumers

- **Navidrome** (pilot): read-only `/music` from `media_audio`.
  Migrated from `navidrome_music_path` / `navidrome_music_gid` to the global
  `media_audio` (+ `media_gid`), old vars kept as deprecated fallback
  (`navidrome_music_path` keeps its name: `/music` is Navidrome terminology).
- **Jellyfin**: Movies from `media_movies`, TV Shows from `media_series`,
  Music from `media_audio`, Images from `media_images`. The movie/series dirs
  and `media_videos/downloads` are mounted writable for Mediathek downloads;
  audio/images stay `:ro`. The container runs as a non-root user with
  supplementary `media_gid`.
- **sftp-share**: `sftp_share_datadir = media_root` (Chroot), read/write
  enforced by LDAP group membership (`AllowGroups media shared-*`) +
  on-disk perms.
- **youtube-dl**: downloads land in
  `media_videos/downloads` so Jellyfin picks them up directly.
- **Nextcloud**: `media_audio` / `media_videos` /
  `media_images` / `media_documents` mounted `:ro` plus registered as
  global external storage (`occ files_external:create`, idempotent).
  Nextcloud can never modify the libraries (read-only mounts).
- **Paperless**: `media_documents` as document archive (paperless owns and
  writes it via `USERMAP_GID=media` plus a dedicated ACL, the media group
  only reads). Ingest moved to `media_inbox/paperless` (uploads via SFTP
  by media members). `./data` and `./export` stay service-local.
- **Home Assistant**: libraries mounted `:ro` below HA's own
  `/media` and exposed in the Media Browser via `media_dirs`
  (`audio`/`videos`/`images`); `./media` stays app-owned (TTS, camera clips).
- **WordPress** (opt-in per instance via `sftp: true`): `sftp-share.yml`
  auto-mounts the live `<name>-data` at `/sftp-share/wordpress/<name>`
  (container-only, no host bind). Gate is the instance LDAP group
  `wordpress-<name>` via access + default ACL; ownership stays `33:33`
  so `direct` updates keep working. Parent `wordpress/` is `2710`
  (traverse, no listing). Repair: `symbios-wordpress-fix-perms.sh`.
- **static-web**: per-site `docroot:` (e.g. a media share); external
  docroots are mounted as-is and never created or modified.

## Open follow-ups (not started)

- Backup strategy for `/symbios/media`: libraries likely belong into
  `backup_exclude`, documents/inbox likely not - undecided.
- SFTP bind account is now dedicated (`cn=sftp-reader`, scoped ACLs);
  the same treatment was not applied to other consumers (shared
  `readuser`).
- Quota enforcement needs a `prjquota` filesystem (new data partitions
  get it); existing root filesystems only get warnings.

## Three semantics (do not conflate)

1. **Read-only library** (Navidrome, Jellyfin audio/images): container needs
   read access only. Solved via supplementary `media_gid` (fixed 31000) plus
   `:ro` mounts.
2. **Ingest directory** (Paperless consume, SFTP uploads, yt-dlp): container
   writes, moves and deletes. Destructive. Must never point at a read-only
   library dir - use `media_inbox` (or a subdir of it). The Jellyfin
   movie/series dirs are a separate, app-managed writable case: they are
   `root:media` `2770` so the Mediathek plugin can store finished recordings
   next to the library content.
3. **App-owned data** (Nextcloud data, thumbs, caches): belongs to the app
   alone, stays under `/symbios/services/<name>/`.

## Permission model

Containers run as different UIDs (navidrome 33, nextcloud www-data,
paperless 998, ...). One shared `media` group; every media-consuming
container user joins it via supplementary `media_gid`; `g+s` and default
ACLs on the media root so new files inherit the group. Read-only mounts
additionally get `:ro`. SFTP umask is `0007` so uploads stay group-readable.
LDAP users resolve to their real `uidNumber` (20000+) inside the SFTP
container via NSS - no materialized local accounts.

GID allocation: infrastructure groups use the fixed range 31xxx
(`media` = 31000). Playbook-created service groups keep the hash range
20000-29999 from `symbios-ldap-groups.sh`; system groups stay at
30000/30001 (`ldap-admins`/`ldap-users`).

## Non-goals

- No per-service media vars for new services - use the globals from day one.
- Host-specific migration paths live in `migrations/<host>/`, never here.
