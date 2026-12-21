#!/usr/bin/env bash
set -uo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

DIR="$(cd "$(dirname "$0")" && pwd)" || exit 1
source "$DIR/.env" || exit 1

HOST="$(hostname -s)" || exit 1
STAMP="$(date +%Y%m%d-%H%M%S)-$$" || exit 1
LOCAL_DIR="${LOCAL_DIR:-/var/backups/db}"
RETENTION_DAYS="${RETENTION_DAYS:-30}"
DUMP_TIMEOUT="${DUMP_TIMEOUT:-7200}"
UPLOAD_TIMEOUT="${UPLOAD_TIMEOUT:-14400}"
ERR="$(mktemp)" || exit 1
REPORT=""
current_part=""
failed=0
completed=0

if [[ ${COMPRESS:-true} != true ]]; then
  EXT=sql; PACK=(cat); UNPACK=(cat)
elif command -v zstd >/dev/null; then
  EXT=sql.zst; PACK=(zstd -q -T1 -3); UNPACK=(zstd -dcq)
else
  EXT=sql.gz; PACK=(gzip -6); UNPACK=(gzip -dc)
fi

log() { echo "$(date '+%F %T') $*"; }

notify() {
  [[ -n ${TELEGRAM_BOT_TOKEN:-} && -n ${TELEGRAM_CHAT_ID:-} ]] || return 0
  curl -fsS --max-time 10 -o /dev/null -K - \
    --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
    --data-urlencode "text=${1:0:4000}" \
    <<< "url = \"https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage\"" \
    || log "gagal kirim notifikasi telegram"
}

fail() {
  failed=1
  log "GAGAL $1"
  sed 's/^/    /' "$ERR"
  REPORT+="❌ $1"$'\n'
  notify "❌ Backup error [$HOST]
$1

$(tail -n 5 "$ERR")"
}

finish() {
  local code=$?
  [[ -z $current_part ]] || rm -f -- "$current_part"
  rm -f "$ERR"
  local status="✅ Backup selesai"
  ((code)) && status="⚠️ Backup selesai dengan error"
  log "$status (exit $code)"
  notify "$status [$HOST]
Durasi: $((SECONDS / 60))m $((SECONDS % 60))s

$REPORT"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [[ ! ${COMPRESS:-true} =~ ^(true|false)$ || ! $RETENTION_DAYS =~ ^[1-9][0-9]*$ \
    || ! $DUMP_TIMEOUT =~ ^[1-9][0-9]*$ || ! $UPLOAD_TIMEOUT =~ ^[1-9][0-9]*$ \
    || ! ${RCLONE_REMOTE:-} =~ ^[[:alnum:]_.-]+:.+ \
    || $LOCAL_DIR != /* || $LOCAL_DIR == / || -L $LOCAL_DIR ]]; then
  fail "konfigurasi compression, retensi, timeout, remote, atau folder tidak valid"
  exit 1
fi

for tool in flock nice ionice timeout rclone "${PACK[0]}" "${UNPACK[0]}"; do
  if ! command -v "$tool" >/dev/null; then
    fail "dependency tidak tersedia: $tool"
    exit 1
  fi
done

total=0
declare -A seen=()
while IFS='|' read -r engine mode target user pass db; do
  [[ -z $engine || $engine == \#* ]] && continue
  if [[ ! $engine =~ ^(mysql|postgres)$ || ! $mode =~ ^(host|docker)$ \
      || -z $target || -z $user || -z $db || $db == *[/$'\r\n|']* \
      || $target == *[/$'\r\n']* ]]; then
    fail "format target tidak valid (engine|mode|target|user|password|database)"
    exit 1
  fi
  if [[ $mode == docker ]]; then
    if [[ ! $target =~ ^[[:alnum:]][[:alnum:]_.-]*$ ]] || ! command -v docker >/dev/null; then
      fail "nama container atau dependency docker tidak valid"
      exit 1
    fi
  elif [[ $target != *:* || -z ${target%:*} || ! ${target##*:} =~ ^[0-9]{1,5}$ ]] \
      || (( 10#${target##*:} < 1 || 10#${target##*:} > 65535 )); then
    fail "target host harus host:port dengan port 1-65535"
    exit 1
  fi
  key="${engine}_${target//[:\/]/-}_${db}"
  if [[ -n ${seen[$key]:-} ]]; then
    fail "target duplikat: $engine $target/$db"
    exit 1
  fi
  seen[$key]=1
  total=$((total + 1))
done <<< "${BACKUP_TARGETS:-}"
if (( total == 0 )); then
  fail "BACKUP_TARGETS tidak boleh kosong"
  exit 1
fi

exec 9<"$0"
if ! flock -n 9; then
  REPORT="Run sebelumnya masih berjalan, run ini dilewati"
  exit 1
fi

if ! { mkdir -p "$LOCAL_DIR" && [[ -O $LOCAL_DIR && ! -L $LOCAL_DIR ]] \
    && chmod 700 "$LOCAL_DIR"; } 2>"$ERR"; then
  fail "siapkan folder backup lokal"
  exit 1
fi

run() {
  local mode=$1 target=$2; shift 2
  if [[ $mode == docker ]]; then
    docker exec -e MYSQL_PWD -e PGPASSWORD "$target" \
      timeout --kill-after=30s "${DUMP_TIMEOUT:-7200}s" nice -n 19 "$@"
  else
    timeout --kill-after=30s "${DUMP_TIMEOUT:-7200}s" nice -n 19 ionice -c3 "$@"
  fi
}

dump() {
  local engine=$1 mode=$2 target=$3 user=$4 pass=$5 db=$6
  local conn=()

  case $engine in
    mysql)
      [[ $mode == host ]] && conn=(-h "${target%:*}" -P "${target##*:}")
      local scope=(--databases -- "$db")
      [[ $db == all ]] && scope=(--all-databases)
      MYSQL_PWD=$pass run "$mode" "$target" mysqldump "${conn[@]}" -u "$user" \
        --single-transaction --quick --routines --triggers --events --no-tablespaces \
        "${scope[@]}"
      ;;
    postgres)
      [[ $mode == host ]] && conn=(-h "${target%:*}" -p "${target##*:}")
      if [[ $db == all ]]; then
        PGPASSWORD=$pass run "$mode" "$target" pg_dumpall "${conn[@]}" -U "$user"
      else
        PGPASSWORD=$pass run "$mode" "$target" pg_dump "${conn[@]}" -U "$user" -- "$db"
      fi
      ;;
    *)
      echo "engine tidak dikenal: $engine" >&2; return 1
      ;;
  esac
}

verify() {
  nice -n 19 ionice -c3 "${UNPACK[@]}" < "$1" \
    | tail -n 20 | grep -qE '^-- (Dump completed|PostgreSQL database (cluster )?dump complete)'
}
log "mulai backup $total target"
notify "🚀 Backup mulai [$HOST]
Target: $total database
Tujuan: $RCLONE_REMOTE/$HOST"

while IFS='|' read -r -u 3 engine mode target user pass db; do
  [[ -z $engine || $engine == \#* ]] && continue

  label="$engine $target/$db"
  file="$LOCAL_DIR/${HOST}_${engine}_${target//[:\/]/-}_${db}_${STAMP}.${EXT}"
  log "dump $label ($mode)"
  current_part="$file.part"

  if ! { dump "$engine" "$mode" "$target" "$user" "$pass" "$db" \
      | nice -n 19 ionice -c3 "${PACK[@]}" > "$file.part"; } 2>"$ERR"; then
    rm -f "$file.part"; fail "dump $label"; continue
  fi

  if ! verify "$file.part" 2>"$ERR"; then
    rm -f "$file.part"; fail "verifikasi $label (file korup / dump tidak lengkap)"; continue
  fi

  if ! mv -- "$file.part" "$file" 2>"$ERR"; then
    rm -f -- "$file.part"; fail "finalisasi dump $label"; continue
  fi
  current_part=""
  completed=$((completed + 1))
  size=$(du -h "$file" | cut -f1)
  log "ok $label $size"
  REPORT+="✅ $label ($size)"$'\n'
done 3<<< "$BACKUP_TARGETS"

upload_size=$(du -sh "$LOCAL_DIR" | cut -f1)
log "upload $upload_size ke $RCLONE_REMOTE/$HOST"

if timeout --kill-after=30s "${UPLOAD_TIMEOUT}s" \
    nice -n 19 ionice -c3 rclone move "$LOCAL_DIR" "$RCLONE_REMOTE/$HOST" \
    --include "${HOST}_*.sql" --include "${HOST}_*.sql.gz" --include "${HOST}_*.sql.zst" \
    --max-depth 1 --bwlimit "${RCLONE_BWLIMIT:-0}" \
    --transfers 1 --checkers 2 --log-level NOTICE 2>"$ERR"; then
  REPORT+="☁️ Upload $upload_size ke Google Drive OK"$'\n'

  if (( failed != 0 || completed != total )); then
    REPORT+="Retensi dilewati: tidak semua backup baru berhasil"$'\n'
  elif timeout --kill-after=30s "${UPLOAD_TIMEOUT}s" \
      rclone delete "$RCLONE_REMOTE/$HOST" --min-age "${RETENTION_DAYS}d" \
      --include "${HOST}_*.sql" --include "${HOST}_*.sql.gz" --include "${HOST}_*.sql.zst" \
      --max-depth 1 --drive-use-trash=true 2>"$ERR"; then
    REPORT+="Backup > ${RETENTION_DAYS} hari dipindahkan ke Trash"$'\n'
  else
    fail "hapus backup lama di Google Drive"
  fi
else
  fail "upload ke Google Drive (dump yang belum terupload tetap di $LOCAL_DIR, dicoba lagi run berikutnya)"
fi

exit $failed

