# runbooks

Operational scripts and procedures — copy, run, done.

| Runbook | What it does |
|---|---|
| [`backup/s3-dir-backup.sh`](backup/README.md) | Back up any directory to S3-compatible storage (Wasabi, R2, MinIO, AWS) and restore it on another server. Streams `tar → zstd → S3` with no temp disk. Config via env vars or prompts — nothing stored on disk. Background mode for long transfers. |

## Conventions

- Every script is standalone: `curl`/copy it onto a box and run it, no repo checkout required.
- `--help` on any script prints its full usage.
- Secrets are **never** committed. Scripts store credentials under
  `/etc/0xphuong/` (root) or `~/.config/0xphuong/` (user), mode `600`.
- Each subdirectory has a `README.md` with install steps and worked examples.
