# s3-dir-backup.sh

Back up **any directory** to S3-compatible storage and restore it on another server.
The archive never touches local disk: `tar` → `zstd -T0` → S3 upload run as one pipeline,
and the reverse on restore.

```
tar -C SRC -cf -  |  zstd -T0 -3  |  aws s3 cp -   s3://bucket/key.tar.zst
aws s3 cp KEY -   |  zstd -d -T0  |  tar -C DST -xpf -
```

Works with **Wasabi**, AWS S3, Cloudflare R2, Backblaze B2, MinIO — anything speaking the S3 API.

## Nothing is stored

There is no config file and no profile directory. Settings come from environment variables;
anything missing is asked for at the start of the run and lives only in that shell session.
Credentials are never written to disk — not even in background mode, where they reach the
detached child through its process environment.

The only file the script creates is a temporary `AWS_CONFIG_FILE` (mode `600`, holding
multipart tuning and the region, no keys) which is deleted by an `EXIT` trap.
Your `~/.aws/` is never touched.

## Install

Pull it down with `curl` and put it on `PATH` — it installs its own dependencies on first run:

```bash
curl -fsSL \
  https://raw.githubusercontent.com/0xphuong/runbooks/main/backup/s3-dir-backup.sh \
  -o /tmp/s3-dir-backup.sh
sudo install -m 755 /tmp/s3-dir-backup.sh /usr/local/bin/s3-dir-backup && rm /tmp/s3-dir-backup.sh

sudo s3-dir-backup
```

Or, if you already have the file next to you:

```bash
sudo install -m 755 s3-dir-backup.sh /usr/local/bin/s3-dir-backup
sudo s3-dir-backup
```

If `aws`, `zstd` or `tar` is missing it says so, asks once, and installs them:

```
[!] Missing dependencies: zstd aws
?? Install zstd aws now using apt-get? [y/N]: y
[15:04:22] Installing: zstd curl unzip
[15:04:31] Downloading AWS CLI v2 (linux-x86_64)
[ok] Dependencies ready: aws-cli/2.31.0 ..., zstd 1.5.5
```

- Package manager auto-detected: `apt-get` · `dnf` · `yum` · `zypper` · `apk` · `pacman` · `brew`.
- **AWS CLI v2 comes from the official bundle**, not the distro package — most repos ship v1,
  which lacks the streaming and checksum behaviour this script relies on. Architecture
  (`x86_64` / `aarch64`) is detected automatically.
- `-y` implies consent, so unattended runs install without asking.
- `--no-install` never touches the system: it just reports what is missing, prints the manual
  commands, and exits `1`.
- Installing needs root (except via `brew`). Without it the script stops and tells you to
  re-run with `sudo` instead of half-installing.

Nothing is installed when the tools are already present — the check is three `command -v` calls.

## Run straight from `curl`, without installing

Fetch the script and hand it to `bash` — nothing is written to the box:

```bash
export S3_ENDPOINT="https://s3.ap-southeast-1.wasabisys.com"
export AWS_DEFAULT_REGION="ap-southeast-1"
export S3_BUCKET="my-bucket" S3_PREFIX="backups"
export AWS_ACCESS_KEY_ID="..." AWS_SECRET_ACCESS_KEY="..."
export SOURCE_DIR="/var/www/app" ARCHIVE_LABEL="app-webroot" EXCLUDES=""

curl -fsSL https://raw.githubusercontent.com/0xphuong/runbooks/main/backup/s3-dir-backup.sh \
  | sudo -E bash -s -- backup -y
```

`-s --` is what passes arguments through to the script rather than to `bash`, and `sudo -E`
keeps the exported variables. `list` and `verify` work the same way:

```bash
curl -fsSL https://raw.githubusercontent.com/0xphuong/runbooks/main/backup/s3-dir-backup.sh \
  | sudo -E bash -s -- list

curl -fsSL https://raw.githubusercontent.com/0xphuong/runbooks/main/backup/s3-dir-backup.sh \
  | sudo -E bash -s -- verify -y -k backups/app-webroot-web01-20260903-0140.tar.zst
```

**A pipe rules out the prompts, so `-y` is mandatory.** The script itself is what is sitting on
`bash`'s stdin, so there is no terminal left to read answers from: every prompt comes back empty
and the menu exits without asking. Two flags need the script to re-read its own file and cannot
work from a pipe either — `--background` re-execs `$0`, and `--help` prints its own header
comment.

| | `curl … \| bash -s --` | installed on disk |
|---|---|---|
| prompts, menu, `restore` picker | ✗ — `-y` + environment only | ✓ |
| `-y` fully from the environment | ✓ | ✓ |
| `-e, --env-file FILE`  | ✓ | ✓ |
| `-b, --background` | ✗ | ✓ |
| `-h, --help` | ✗ | ✓ |

So: pipe it for a one-shot or a cron line where every setting is already in the environment, and
`install` it (above) for anything interactive or long enough to need `--background`. When you want
the prompts but not a permanent install, `curl` it to a temp file and run that — a real file on
disk restores every flag:

```bash
curl -fsSL https://raw.githubusercontent.com/0xphuong/runbooks/main/backup/s3-dir-backup.sh \
  -o /tmp/s3-dir-backup.sh
sudo -E bash /tmp/s3-dir-backup.sh          # menu, prompts, --background, --help all work
rm /tmp/s3-dir-backup.sh
```

Piping a URL into a root shell runs whatever that URL happens to serve at that moment. Read it
first (`curl -fsSL <url> | less`), or pin a tag instead of `main` so the content cannot move under
you — replace `/main/` in the URL with `/v1.0.0/`.

## Use

Fully interactive — it asks for everything:

```bash
sudo s3-dir-backup              # menu: backup / restore / list / verify
sudo s3-dir-backup backup
sudo s3-dir-backup restore
```

Or export what you already know and it only asks for the rest:

```bash
export S3_ENDPOINT="https://s3.ap-southeast-1.wasabisys.com"
export AWS_DEFAULT_REGION="ap-southeast-1"
export S3_BUCKET="my-bucket"
export AWS_ACCESS_KEY_ID="..."
export AWS_SECRET_ACCESS_KEY="..."

sudo -E s3-dir-backup backup    # note -E, so sudo keeps the exported vars
```

Fully non-interactive (cron, CI) — `-y` takes everything from the environment and fails
loudly if something is missing:

```bash
sudo -E s3-dir-backup backup -y
```

## Options

| Flag | Meaning |
|---|---|
| `-b, --background`   | detach — keeps running after the terminal/SSH closes |
| `-y, --yes`          | non-interactive: read the environment, no prompts, no confirmations |
| `-k, --key KEY`      | S3 object key, skips the picker |
| `-t, --target DIR`   | restore into DIR |
| `-e, --env-file F`   | `source` a file you manage yourself first (handy for cron) |
| `--no-install`       | never install anything — report what is missing and exit |

## Environment variables

All optional — you are prompted for whatever is missing.

| Variable | Meaning |
|---|---|
| `S3_ENDPOINT` | e.g. `https://s3.ap-southeast-1.wasabisys.com` |
| `AWS_DEFAULT_REGION` | e.g. `ap-southeast-1` |
| `S3_BUCKET` / `S3_PREFIX` | where the archive lands |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | credentials |
| `SOURCE_DIR` | directory to archive |
| `ARCHIVE_LABEL` | goes into the object name: `<label>-<host>-<timestamp>.tar.zst` |
| `EXCLUDES` | space-separated patterns; **empty = archive everything** |
| `PRE_CMD` / `POST_CMD` | shell run before/after the transfer. `POST_CMD` runs even when the transfer fails, so it is safe for restarting a service |
| `ZSTD_LEVEL` | `1` fastest · `3` balanced (default) · `8` smallest |
| `S3_CONCURRENCY` / `S3_CHUNKSIZE` | multipart tuning; `256MB` chunks allow archives up to ~2.5 TB |

Setting an optional variable to the empty string (`EXCLUDES=`) counts as an answer and
suppresses its prompt.

## Restore requires a clean target

The target must be **an empty directory, or one that does not exist yet**. The script never
deletes, moves or re-permissions anything on your behalf. If the directory has data in it,
the restore stops before touching anything — hooks included — and tells you what is there:

```
[!] Target directory is NOT empty - refusing to restore into it.
  Directory    /var/lib/postgresql/data
  Contains     29 entries, 4.2G
  Top level    base global pg_wal postgresql.conf PG_VERSION ...

  A restore needs a clean directory. Deal with the existing data yourself, then re-run:

    mv "/var/lib/postgresql/data" "/var/lib/postgresql/data.old-20260828"   # keep it
    rm -rf "/var/lib/postgresql/data"                                       # or discard it
```

Ownership and permissions come from the archive — `tar -xp` restores them as they were on the
source host.

## Long-running jobs

`--background` uses `setsid nohup` (plain `nohup` where `setsid` is absent), so the job
survives an SSH disconnect. Everything is confirmed **before** detaching, so errors appear on
your terminal rather than only in the log.

```bash
sudo -E s3-dir-backup backup -b
# ==> Detaching. Log -> /var/log/0xphuong/s3-dir-backup-backup-....log
tail -f /var/log/0xphuong/s3-dir-backup-*.log
pgrep -af s3-dir-backup
```

## Endpoints (Wasabi)

| Region | Endpoint |
|---|---|
| us-east-1 | `https://s3.wasabisys.com` |
| us-west-1 | `https://s3.us-west-1.wasabisys.com` |
| eu-central-1 | `https://s3.eu-central-1.wasabisys.com` |
| ap-southeast-1 | `https://s3.ap-southeast-1.wasabisys.com` |
| ap-northeast-1 | `https://s3.ap-northeast-1.wasabisys.com` |

---

## Recipe: PostgreSQL data directory

A physical copy of `PGDATA` is only consistent when the server is **stopped** — use the hooks:

```bash
export SOURCE_DIR="/var/lib/postgresql/data"
export ARCHIVE_LABEL="pgdata-pg16-x86_64"     # major version + arch, visible in `list`
export PRE_CMD="systemctl stop postgresql"
export POST_CMD="systemctl start postgresql"
export EXCLUDES="postmaster.pid postmaster.opts pgsql_tmp/* pg_replslot/* log/*"

sudo -E s3-dir-backup backup -b
```

Docker instead of systemd: `PRE_CMD="docker stop pg"` / `POST_CMD="docker start pg"`.

On the target server, empty `PGDATA` first, then restore:

```bash
sudo systemctl stop postgresql
sudo mv /var/lib/postgresql/data /var/lib/postgresql/data.old
sudo -E s3-dir-backup restore --target /var/lib/postgresql/data
```

`tar -xp` as root restores the original owner and the `700` mode, so PostgreSQL starts as-is.
If the `postgres` UID differs between the two hosts, fix it afterwards:

```bash
sudo chown -R postgres:postgres /var/lib/postgresql/data
sudo chmod 700 /var/lib/postgresql/data
```

Restoring a `PGDATA` archive requires the **same PostgreSQL major version and the same CPU
architecture** on the target host. For a **zero-downtime** alternative, use `pg_basebackup`
instead of a file-level copy:

```bash
pg_basebackup -h 127.0.0.1 -U replicator -D - -Ft -X stream -c fast --progress \
  | zstd -T0 -3 \
  | aws s3 cp - "s3://$S3_BUCKET/pgdata/base-$(date +%F).tar.zst" \
      --endpoint-url "$S3_ENDPOINT" --expected-size 500000000000
```

## Other recipes

```bash
# Web root - no downtime needed, skip caches
export SOURCE_DIR="/var/www/app" ARCHIVE_LABEL="app-webroot"
export EXCLUDES="var/cache/* node_modules storage/logs/*"

# Docker named volume
export SOURCE_DIR="/var/lib/docker/volumes/app_data/_data" ARCHIVE_LABEL="app-volume"
export PRE_CMD="docker compose -f /srv/app/compose.yml stop"
export POST_CMD="docker compose -f /srv/app/compose.yml start"
```

## Notes

- Archives are plain `tar.zst` — `zstd -d < file.tar.zst | tar -tvf -` works without this script.
- `--expected-size` is derived from `du` plus 20% headroom; the AWS CLI needs it to size
  multipart parts correctly when reading from stdin.
- The script only ever *writes* into an empty target and *reads* from the source. It runs no
  `rm`, no `mv`, no `chown` of its own.
- Encryption at rest is whatever the bucket provides. For client-side encryption, insert `age`
  or `gpg` into the pipeline.
