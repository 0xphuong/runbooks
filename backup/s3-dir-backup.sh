#!/usr/bin/env bash
#
# s3-dir-backup.sh - back up ANY directory to S3-compatible storage, and restore it elsewhere.
#
#   backup : SOURCE_DIR --tar--> zstd (multi-threaded) --stream--> S3   (no temp disk used)
#   restore: S3 --stream--> zstd -d --> tar -x --> TARGET_DIR
#
# Works with Wasabi, AWS S3, Cloudflare R2, Backblaze B2, MinIO - anything with an S3 API.
#
# NOTHING IS SAVED TO DISK. Settings come from environment variables; anything missing is
# asked for interactively and lives only in that session. No config file, no stored secret.
#
# Usage:
#   ./s3-dir-backup.sh                interactive menu
#   ./s3-dir-backup.sh backup         archive SOURCE_DIR to S3
#   ./s3-dir-backup.sh restore        pick an archive from S3 and extract it
#   ./s3-dir-backup.sh list           list archives in the bucket
#   ./s3-dir-backup.sh verify         stream an archive through zstd -t (integrity only)
#
# Options:
#   -b, --background      detach; keeps running after the terminal is closed
#   -y, --yes             non-interactive: take everything from the environment, no prompts
#   -k, --key KEY         S3 object key, skips the picker
#   -t, --target DIR      restore into DIR instead of SOURCE_DIR
#   -e, --env-file FILE   source FILE first (a file you manage yourself, for cron)
#       --no-install      never install anything; just report what is missing and exit
#   -h, --help / -v, --version
#
# Environment variables (all optional - you are prompted for whatever is missing):
#   S3_ENDPOINT           https://s3.ap-southeast-1.wasabisys.com
#   AWS_DEFAULT_REGION    ap-southeast-1
#   S3_BUCKET             my-bucket
#   S3_PREFIX             backups
#   AWS_ACCESS_KEY_ID     ...
#   AWS_SECRET_ACCESS_KEY ...
#   SOURCE_DIR            /var/lib/postgresql/data
#   ARCHIVE_LABEL         pgdata            (goes into the object name)
#   EXCLUDES              ""                (space-separated patterns; empty = archive all)
#   PRE_CMD / POST_CMD    ""                (shell run before/after the transfer)
#   ZSTD_LEVEL            3                 (1 fastest / 3 balanced / 8 smallest)
#   S3_CONCURRENCY        32
#   S3_CHUNKSIZE          256MB
#
# Requires aws-cli v2, zstd and tar. Anything missing is offered for installation on first
# run (apt-get/dnf/yum/zypper/apk/pacman/brew, AWS CLI v2 from the official bundle).
#
set -euo pipefail

VERSION="2.0.0"
TOOL="s3-dir-backup"
if [[ $EUID -eq 0 ]]; then LOG_DIR="${S3DB_LOG_DIR:-/var/log/0xphuong}"
else                       LOG_DIR="${S3DB_LOG_DIR:-$HOME/.local/state/0xphuong}"; fi

# ================================================================= ui helpers
if [[ -t 1 ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_BLU=$'\033[36m'; C_DIM=$'\033[2m';  C_B=$'\033[1m';  C_0=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_DIM=""; C_B=""; C_0=""
fi

log()  { printf '%s[%s]%s %s\n' "$C_DIM" "$(date +'%H:%M:%S')" "$C_0" "$*"; }
info() { printf '%s==>%s %s\n'  "$C_BLU" "$C_0" "$*"; }
ok()   { printf '%s[ok]%s %s\n' "$C_GRN" "$C_0" "$*"; }
warn() { printf '%s[!]%s %s\n'  "$C_YEL" "$C_0" "$*" >&2; }
die()  { printf '%s[x]%s %s\n'  "$C_RED" "$C_0" "$*" >&2; exit 1; }
hr()   { printf '%s%s%s\n' "$C_DIM" "--------------------------------------------------------------" "$C_0"; }

now()  { date +%Y-%m-%dT%H:%M:%S%z; }

human() {
  local b=${1:-0}
  numfmt --to=iec --suffix=B "$b" 2>/dev/null && return
  awk -v b="$b" 'BEGIN{ s="B KB MB GB TB PB"; split(s,u," "); i=1;
    while (b>=1024 && i<6) { b/=1024; i++ } printf "%.1f%s", b, u[i] }'
}

# is_set VAR    - true if VAR holds a non-empty value
is_set()     { local n=$1; [[ -n "${!n:-}" ]]; }
# is_defined VAR - true if VAR exists at all, even set to the empty string
is_defined() { declare -p "$1" >/dev/null 2>&1; }

# ask_req VAR "prompt" [default]  - required: keeps asking until non-empty
ask_req() {
  local __var=$1 prompt=$2 default=${3:-}
  local reply=""
  is_set "$__var" && return 0                    # already provided via the environment
  if [[ $ASSUME_YES -eq 1 ]]; then
    [[ -n "$default" ]] || die "$__var is required (non-interactive: export it, or drop -y)"
    printf -v "$__var" '%s' "$default"; return 0
  fi
  while [[ -z "$reply" ]]; do
    if [[ -n "$default" ]]; then
      read -r -p "$(printf '%s?%s %s [%s%s%s]: ' "$C_BLU" "$C_0" "$prompt" "$C_B" "$default" "$C_0")" reply || true
      reply="${reply:-$default}"
    else
      read -r -p "$(printf '%s?%s %s: ' "$C_BLU" "$C_0" "$prompt")" reply || true
    fi
  done
  printf -v "$__var" '%s' "$reply"
}

# ask_opt VAR "prompt" [default]  - optional: skipped when VAR is defined at all,
#                                   including VAR="" (an explicit "none")
ask_opt() {
  local __var=$1 prompt=$2 default=${3:-}
  local reply=""
  is_defined "$__var" && return 0
  if [[ $ASSUME_YES -eq 1 ]]; then printf -v "$__var" '%s' "$default"; return 0; fi
  if [[ -n "$default" ]]; then
    read -r -p "$(printf '%s?%s %s [%s%s%s]: ' "$C_BLU" "$C_0" "$prompt" "$C_B" "$default" "$C_0")" reply || true
    reply="${reply:-$default}"
  else
    read -r -p "$(printf '%s?%s %s: ' "$C_BLU" "$C_0" "$prompt")" reply || true
  fi
  printf -v "$__var" '%s' "$reply"
}

ask_secret() {
  local __var=$1 prompt=$2
  local reply=""
  is_set "$__var" && return 0
  [[ $ASSUME_YES -eq 1 ]] && die "$__var is required (non-interactive: export it, or drop -y)"
  while [[ -z "$reply" ]]; do
    read -r -s -p "$(printf '%s?%s %s: ' "$C_BLU" "$C_0" "$prompt")" reply || true
    echo
  done
  printf -v "$__var" '%s' "$reply"
}

confirm() {
  [[ $ASSUME_YES -eq 1 ]] && return 0
  local reply=""
  read -r -p "$(printf '%s??%s %s [y/N]: ' "$C_YEL" "$C_0" "$1")" reply || true
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ================================================================= dependencies
detect_pkg_mgr() {
  local m
  for m in apt-get dnf yum zypper apk pacman brew; do
    command -v "$m" >/dev/null 2>&1 && { echo "$m"; return 0; }
  done
  echo ""
}

pkg_install() {   # pkg_install <mgr> <pkg>...
  local mgr=$1; shift
  log "Installing: $*"
  case "$mgr" in
    apt-get) DEBIAN_FRONTEND=noninteractive apt-get update -qq \
             && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
    dnf)     dnf install -y -q "$@" ;;
    yum)     yum install -y -q "$@" ;;
    zypper)  zypper --non-interactive install "$@" ;;
    apk)     apk add --no-cache "$@" ;;
    pacman)  pacman -Sy --noconfirm "$@" ;;
    brew)    brew install "$@" ;;
    *)       return 1 ;;
  esac
}

# Distro packages ship AWS CLI v1 (or nothing), so install v2 from the official bundle.
install_awscli() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    command -v brew >/dev/null 2>&1 || die "Install Homebrew or the AWS CLI pkg manually."
    brew install awscli; return
  fi
  local arch
  case "$(uname -m)" in
    x86_64|amd64)  arch="x86_64"  ;;
    aarch64|arm64) arch="aarch64" ;;
    *) die "No official AWS CLI v2 build for $(uname -m) - install it manually." ;;
  esac
  local tmp; tmp="$(mktemp -d)"
  log "Downloading AWS CLI v2 (linux-$arch)"
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${arch}.zip" -o "$tmp/awscliv2.zip" \
    || { rm -rf "$tmp"; die "Download failed - check network/proxy."; }
  unzip -q -o "$tmp/awscliv2.zip" -d "$tmp"
  "$tmp/aws/install" --update >/dev/null
  rm -rf "$tmp"
  hash -r
}

manual_hint() {
  cat >&2 <<'EOF'

  Install them manually, then re-run:

    # Debian / Ubuntu
    sudo apt-get update && sudo apt-get install -y zstd tar curl unzip
    # RHEL / Rocky / Alma
    sudo dnf install -y zstd tar curl unzip
    # Alpine
    sudo apk add --no-cache zstd tar curl unzip

    # AWS CLI v2  (x86_64; use awscli-exe-linux-aarch64.zip on ARM)
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip
    unzip -q -o /tmp/awscliv2.zip -d /tmp && sudo /tmp/aws/install --update

EOF
}

ensure_deps() {
  local c missing=()
  for c in tar zstd aws; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  [[ ${#missing[@]} -eq 0 ]] && return 0

  warn "Missing dependencies: ${missing[*]}"
  if [[ $NO_INSTALL -eq 1 ]]; then
    manual_hint; die "Aborted (--no-install)."
  fi

  local mgr; mgr="$(detect_pkg_mgr)"
  if [[ -z "$mgr" ]]; then
    warn "No supported package manager found (apt-get/dnf/yum/zypper/apk/pacman/brew)."
    manual_hint; die "Cannot install automatically."
  fi

  confirm "Install ${missing[*]} now using $mgr?" || { manual_hint; die "Aborted."; }

  if [[ "$mgr" != "brew" && $EUID -ne 0 ]]; then
    die "Installing packages needs root - re-run with sudo, or install manually (--help)."
  fi

  # curl + unzip are needed by the AWS CLI bundle installer
  local pkgs=()
  for c in "${missing[@]}"; do [[ "$c" != "aws" ]] && pkgs+=("$c"); done
  if printf '%s\n' "${missing[@]}" | grep -qx aws && [[ "$mgr" != "brew" ]]; then
    command -v curl  >/dev/null 2>&1 || pkgs+=(curl)
    command -v unzip >/dev/null 2>&1 || pkgs+=(unzip)
  fi
  [[ ${#pkgs[@]} -gt 0 ]] && { pkg_install "$mgr" "${pkgs[@]}" || { manual_hint; die "Package install failed."; }; }

  if printf '%s\n' "${missing[@]}" | grep -qx aws; then
    install_awscli
  fi

  hash -r
  local still=()
  for c in tar zstd aws; do command -v "$c" >/dev/null 2>&1 || still+=("$c"); done
  [[ ${#still[@]} -gt 0 ]] && { manual_hint; die "Still missing after install: ${still[*]}"; }
  ok "Dependencies ready: $(aws --version 2>&1 | head -1), $(zstd --version 2>&1 | head -1 | sed 's/.*v\([0-9.]*\).*/zstd \1/')"
}

# ================================================================= config (session only)

collect_s3() {
  ask_req S3_ENDPOINT        "S3 endpoint URL" "https://s3.ap-southeast-1.wasabisys.com"
  ask_req AWS_DEFAULT_REGION "Region"          "ap-southeast-1"
  ask_req S3_BUCKET          "Bucket name"
  ask_req S3_PREFIX          "Key prefix (folder inside the bucket)" "backups"
  ask_req AWS_ACCESS_KEY_ID  "Access key ID"
  ask_secret AWS_SECRET_ACCESS_KEY "Secret access key"
  S3_CONCURRENCY="${S3_CONCURRENCY:-32}"
  S3_CHUNKSIZE="${S3_CHUNKSIZE:-256MB}"

  # Isolated aws config, so the user's ~/.aws is never touched. Removed on exit.
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION
  export AWS_REQUEST_CHECKSUM_CALCULATION=when_required
  export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
  export AWS_MAX_ATTEMPTS=5 AWS_RETRY_MODE=standard
  AWS_CFG="$(mktemp)"; chmod 600 "$AWS_CFG"
  cat > "$AWS_CFG" <<EOF
[default]
region = $AWS_DEFAULT_REGION
s3 =
  max_concurrent_requests = $S3_CONCURRENCY
  multipart_chunksize = $S3_CHUNKSIZE
  multipart_threshold = $S3_CHUNKSIZE
EOF
  export AWS_CONFIG_FILE="$AWS_CFG"
  trap 'rm -f "${AWS_CFG:-}"' EXIT
}

collect_backup_opts() {
  ask_req SOURCE_DIR "Directory to back up (absolute path)"
  SOURCE_DIR="${SOURCE_DIR%/}"
  ask_req ARCHIVE_LABEL "Short label used in the object name" "$(basename "$SOURCE_DIR")"
  ask_opt EXCLUDES "Exclude patterns, space-separated (blank = archive everything)"
  ask_opt PRE_CMD  "Command to run BEFORE the transfer (blank = none)"
  ask_opt POST_CMD "Command to run AFTER the transfer  (blank = none)"
  ask_opt ZSTD_LEVEL "zstd level, 1 fastest / 3 balanced / 8 smallest" "3"
}

collect_restore_opts() {
  if [[ -z "${TARGET_DIR:-}" ]]; then
    ask_req TARGET_DIR "Directory to restore into (must be empty or not exist)" "${SOURCE_DIR:-}"
  fi
  TARGET_DIR="${TARGET_DIR%/}"
  ask_opt PRE_CMD  "Command to run BEFORE the transfer (blank = none)"
  ask_opt POST_CMD "Command to run AFTER the transfer  (blank = none)"
}

s3()    { aws s3    "$@" --endpoint-url "$S3_ENDPOINT"; }
s3api() { aws s3api "$@" --endpoint-url "$S3_ENDPOINT"; }

run_hook() {   # run_hook "$PRE_CMD" pre
  local cmd="${1:-}" what="$2"
  [[ -z "$cmd" ]] && return 0
  log "$what hook: $cmd"
  bash -c "$cmd" || die "$what hook failed - aborting."
}

# ================================================================= listing
# Emits "<key>\t<size>\t<lastModified>", oldest first
enumerate_archives() {
  s3api list-objects-v2 --bucket "$S3_BUCKET" --prefix "${S3_PREFIX%/}/" \
    --query 'sort_by(Contents || `[]`, &LastModified)[].[Key,Size,LastModified]' \
    --output text 2>/dev/null | grep -v '^None' || true
}

list_archives() {
  local key size mod n=0
  while IFS=$'\t' read -r key size mod; do
    [[ -z "$key" ]] && continue
    n=$((n+1))
    printf '  %-58s %10s  %s\n' "$key" "$(human "$size")" "${mod%%.*}"
  done < <(enumerate_archives)
  [[ $n -eq 0 ]] && warn "No archives under s3://$S3_BUCKET/${S3_PREFIX%/}/"
  return 0
}

pick_archive() {   # chosen key -> stdout; menu -> stderr
  local keys=() key size mod
  {
    hr; printf '  Archives in s3://%s/%s  (oldest first)\n\n' "$S3_BUCKET" "${S3_PREFIX%/}"
    while IFS=$'\t' read -r key size mod; do
      [[ -z "$key" ]] && continue
      keys+=("$key")
      printf '  %s%3d%s) %-46s %s%10s  %s%s\n' \
        "$C_B" "${#keys[@]}" "$C_0" "${key##*/}" "$C_DIM" "$(human "$size")" "${mod%%.*}" "$C_0"
    done < <(enumerate_archives)
    hr
  } >&2
  [[ ${#keys[@]} -gt 0 ]] || die "No archives found under s3://$S3_BUCKET/${S3_PREFIX%/}/"
  [[ $ASSUME_YES -eq 1 ]] && { echo "${keys[${#keys[@]}-1]}"; return; }

  local n=""
  while true; do
    read -r -p "$(printf '%s?%s Select [1-%d, enter = %d newest]: ' \
      "$C_BLU" "$C_0" "${#keys[@]}" "${#keys[@]}")" n >&2 || true
    n="${n:-${#keys[@]}}"
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#keys[@]} )) && break
    echo "  invalid selection" >&2
  done
  echo "${keys[$((n-1))]}"
}

# ================================================================= backup
do_backup() {
  collect_s3
  collect_backup_opts

  [[ -d "$SOURCE_DIR" ]] || die "SOURCE_DIR does not exist: $SOURCE_DIR"
  [[ -r "$SOURCE_DIR" ]] || die "Cannot read $SOURCE_DIR - run with sudo?"

  # excludes are matched against './...' paths inside the archive
  local tar_excl=() pat
  for pat in ${EXCLUDES:-}; do
    [[ -z "$pat" ]] && continue
    [[ "$pat" == ./* ]] || pat="./${pat#/}"
    tar_excl+=( "--exclude=$pat" )
  done

  local raw
  raw="$(du -sb "$SOURCE_DIR" 2>/dev/null | cut -f1)" \
    || raw=$(( $(du -sk "$SOURCE_DIR" | cut -f1) * 1024 ))
  local expected=$(( raw + raw / 5 + 1073741824 ))     # +20% +1GB headroom for --expected-size
  local key="${S3_PREFIX%/}/${ARCHIVE_LABEL}-$(hostname -s)-$(date +%Y%m%d-%H%M%S).tar.zst"

  hr
  printf '  %-12s %s\n' "Source"   "$SOURCE_DIR"
  printf '  %-12s %s (uncompressed)\n' "Size" "$(human "$raw")"
  printf '  %-12s %s\n' "Target"   "s3://$S3_BUCKET/$key"
  printf '  %-12s %s\n' "Compress" "zstd -T0 -${ZSTD_LEVEL}"
  [[ ${#tar_excl[@]} -gt 0 ]] && printf '  %-12s %s\n' "Excludes" "$EXCLUDES"
  [[ -n "${PRE_CMD:-}"  ]] && printf '  %-12s %s\n' "Pre-cmd"  "$PRE_CMD"
  [[ -n "${POST_CMD:-}" ]] && printf '  %-12s %s\n' "Post-cmd" "$POST_CMD"
  hr
  confirm "Start backup?" || die "Aborted."

  [[ $BACKGROUND -eq 1 ]] && relaunch_background backup

  # POST_CMD must run even if the transfer fails - it usually restarts a service
  trap 'run_hook "${POST_CMD:-}" "post"; rm -f "${AWS_CFG:-}"' EXIT
  run_hook "${PRE_CMD:-}" "pre"

  info "tar | zstd -T0 -$ZSTD_LEVEL | aws s3 cp -   started $(now)"
  local t0=$SECONDS
  tar -C "$SOURCE_DIR" "${tar_excl[@]}" -cf - . \
    | zstd -T0 "-${ZSTD_LEVEL}" \
    | s3 cp - "s3://$S3_BUCKET/$key" --expected-size "$expected"
  local dt=$(( SECONDS - t0 ))

  run_hook "${POST_CMD:-}" "post"
  trap 'rm -f "${AWS_CFG:-}"' EXIT

  local stored
  stored="$(s3api head-object --bucket "$S3_BUCKET" --key "$key" \
              --query 'ContentLength' --output text 2>/dev/null || echo 0)"
  hr
  ok "Backup finished in $((dt/60))m $((dt%60))s"
  printf '  %-12s %s\n' "Key"      "$key"
  printf '  %-12s %s  %s\n' "Uploaded" "$(human "$stored")" \
    "$(awk -v r="$raw" -v c="$stored" 'BEGIN{ if (c>0) printf "(%.1fx smaller)", r/c }')"
  [[ $dt -gt 0 && $stored -gt 0 ]] && \
    printf '  %-12s %s/s\n' "Throughput" "$(human $(( stored / dt )))"
  hr
  echo "ARCHIVE_KEY=$key"
}

# ================================================================= verify
do_verify() {
  collect_s3
  local key="${ARCHIVE_KEY:-}"
  [[ -z "$key" ]] && key="$(pick_archive)"
  info "Streaming s3://$S3_BUCKET/$key through 'zstd -t' - nothing is written to disk"
  s3 cp "s3://$S3_BUCKET/$key" - | zstd -t -
  ok "Archive is intact: $key"
}

# ================================================================= restore
# The target must be an empty directory, or not exist yet. This script never deletes,
# moves or re-permissions anything - clearing the target is the operator's decision.
require_clean_target() {
  local target=$1
  [[ -e "$target" ]] || return 0
  [[ -d "$target" ]] || die "Target exists but is not a directory: $target"
  [[ -z "$(ls -A "$target" 2>/dev/null)" ]] && return 0

  local n size
  n="$(find "$target" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
  size="$(du -sh "$target" 2>/dev/null | cut -f1)"
  hr
  warn "Target directory is NOT empty - refusing to restore into it."
  printf '  %-12s %s\n' "Directory" "$target"
  printf '  %-12s %s entries, %s\n' "Contains" "$n" "$size"
  printf '  %-12s ' "Top level"
  ls -A "$target" | head -8 | tr '\n' ' '
  [[ "$n" -gt 8 ]] && printf '...'
  printf '\n'
  hr
  cat >&2 <<EOF

  A restore needs a clean directory. Deal with the existing data yourself, then re-run:

    ${C_B}# keep it (recommended)${C_0}
    mv "$target" "$target.old-\$(date +%Y%m%d)"

    ${C_B}# or discard it - read the path twice before pressing enter${C_0}
    rm -rf "$target"

  If that data still matters, archive it first with:  $0 backup

EOF
  die "Aborted: target not empty."
}

do_restore() {
  collect_s3
  local key="${ARCHIVE_KEY:-}"
  [[ -z "$key" ]] && key="$(pick_archive)"
  collect_restore_opts

  local target="$TARGET_DIR"
  [[ -n "$target"     ]] || die "No restore target - pass --target or export SOURCE_DIR"
  [[ "$target" == "/" ]] && die "Refusing to restore into /"
  require_clean_target "$target"

  hr
  printf '  %-12s %s\n' "Archive" "s3://$S3_BUCKET/$key"
  printf '  %-12s %s%s\n' "Target" "$target" \
    "$([[ -d "$target" ]] && echo "  (empty)" || echo "  (will be created)")"
  [[ -n "${PRE_CMD:-}"  ]] && printf '  %-12s %s\n' "Pre-cmd"  "$PRE_CMD"
  [[ -n "${POST_CMD:-}" ]] && printf '  %-12s %s\n' "Post-cmd" "$POST_CMD"
  hr
  confirm "Start restore?" || die "Aborted."

  [[ $BACKGROUND -eq 1 ]] && relaunch_background restore

  trap 'run_hook "${POST_CMD:-}" "post"; rm -f "${AWS_CFG:-}"' EXIT
  run_hook "${PRE_CMD:-}" "pre"

  mkdir -p "$target"

  info "aws s3 cp - | zstd -d -T0 | tar -x   started $(now)"
  local t0=$SECONDS
  s3 cp "s3://$S3_BUCKET/$key" - | zstd -d -T0 | tar -C "$target" -xpf -
  local dt=$(( SECONDS - t0 ))

  run_hook "${POST_CMD:-}" "post"
  trap 'rm -f "${AWS_CFG:-}"' EXIT

  hr
  ok "Restore finished in $((dt/60))m $((dt%60))s -> $target"
  printf '  %-12s %s\n' "Restored" "$(du -sh "$target" 2>/dev/null | cut -f1)"
  hr
}

# ================================================================= background
# Everything answered so far is already exported, so the detached child inherits it
# through its process environment - still nothing written to disk.
relaunch_background() {
  local mode=$1
  local logfile="$LOG_DIR/${TOOL}-${mode}-$(date +%Y%m%d-%H%M%S).log"
  mkdir -p "$LOG_DIR"

  export S3_ENDPOINT AWS_DEFAULT_REGION S3_BUCKET S3_PREFIX \
         AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
         SOURCE_DIR ARCHIVE_LABEL EXCLUDES PRE_CMD POST_CMD \
         ZSTD_LEVEL S3_CONCURRENCY S3_CHUNKSIZE
  [[ -n "${TARGET_DIR:-}"  ]] && export TARGET_DIR
  [[ -n "${ARCHIVE_KEY:-}" ]] && export ARCHIVE_KEY
  unset AWS_CONFIG_FILE                       # the child builds its own

  info "Detaching. Log -> $logfile"
  # setsid detaches from the controlling terminal entirely; nohup alone still survives
  # the SIGHUP an SSH disconnect sends, which is what matters on hosts without util-linux.
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup "$0" "$mode" --yes >"$logfile" 2>&1 </dev/null &
  else
    nohup "$0" "$mode" --yes >"$logfile" 2>&1 </dev/null &
  fi
  local pid=$!
  disown "$pid" 2>/dev/null || true
  sleep 1
  ok "Running in background, pid $pid. You can close this terminal."
  echo
  echo "  Follow : tail -f $logfile"
  echo "  Check  : pgrep -af $(basename "$0")"
  echo "  Stop   : kill $pid"
  exit 0
}

# ================================================================= menu
menu() {
  cat <<EOF

  ${C_B}$TOOL${C_0} v$VERSION  ${C_DIM}- any directory <-> S3, streamed through zstd${C_0}
  ${C_DIM}Settings are asked for each run and kept in this session only.${C_0}

    ${C_B}1${C_0}) Backup    directory -> S3
    ${C_B}2${C_0}) Restore   S3 -> directory
    ${C_B}3${C_0}) List      archives in the bucket
    ${C_B}4${C_0}) Verify    archive integrity (nothing written to disk)
    ${C_B}q${C_0}) Quit

EOF
  local c=""
  read -r -p "$(printf '%s?%s Choice: ' "$C_BLU" "$C_0")" c || true
  case "$c" in
    1) MODE=backup ;; 2) MODE=restore ;; 3) MODE=list ;; 4) MODE=verify ;;
    q|Q|"") exit 0 ;;
    *) die "Invalid choice: $c" ;;
  esac
}

# ================================================================= main
MODE=""; ASSUME_YES=0; BACKGROUND=0; NO_INSTALL=0
ARCHIVE_KEY="${ARCHIVE_KEY:-}"; TARGET_DIR="${TARGET_DIR:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    backup|restore|list|verify) MODE="$1"; shift ;;
    -k|--key)        ARCHIVE_KEY="${2:?--key needs a value}"; shift 2 ;;
    -t|--target)     TARGET_DIR="${2:?--target needs a path}"; shift 2 ;;
    -e|--env-file)   f="${2:?--env-file needs a path}"
                     [[ -r "$f" ]] || die "Cannot read env file: $f"
                     set -a; . "$f"; set +a; shift 2 ;;
    -y|--yes)        ASSUME_YES=1; shift ;;
    -b|--background) BACKGROUND=1; shift ;;
    --no-install)    NO_INSTALL=1; shift ;;
    -h|--help)       awk 'NR>1{ if ($0 !~ /^#/) exit; sub(/^# ?/,""); print }' "$0"; exit 0 ;;
    -v|--version)    echo "$TOOL $VERSION"; exit 0 ;;
    *) die "Unknown argument: $1   (try --help)" ;;
  esac
done

ensure_deps
[[ -z "$MODE" ]] && menu

case "$MODE" in
  list)    collect_s3; info "s3://$S3_BUCKET/${S3_PREFIX%/}/"; list_archives ;;
  verify)  do_verify ;;
  backup)  do_backup ;;
  restore) do_restore ;;
esac
