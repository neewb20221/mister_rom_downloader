#!/usr/bin/env bash
# Stage 1: magnet/torrent URI ? .torrent metadata; import .torrent files
set -uo pipefail
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

_fetch_log() {
  printf '%s/fetch.log' "${META_DIR}"
}

# Full metadata refresh: drop old .torrent + catalog shards (keep dht.dat).
clear_meta_torrent_cache() {
  local f
  shopt -s nullglob
  for f in "${META_DIR}"/*.torrent; do
    rm -f "${f}"
  done
  for f in "${CATALOG_DIR}"/*.tsv "${CATALOG_DIR}"/*.cnt "${CATALOG_DIR}"/*.show.txt; do
    rm -f "${f}"
  done
  rm -f "${CATALOG_DIR}/all.tsv" "${CATALOG_DIR}/folders.idx"
}

write_empty_catalog() {
  ensure_dirs
  printf '%s\n' "${CATALOG_HEADER}" > "${CATALOG_DIR}/all.tsv.tmp" \
    && mv -f "${CATALOG_DIR}/all.tsv.tmp" "${CATALOG_DIR}/all.tsv"
}

# Full refresh is transactional: current meta/catalog are moved aside first,
# and restored if the refresh fails or is cancelled (power/network loss safe).
_meta_refresh_backup() {
  local bdir="${APP_DIR}/.refresh_backup" f
  rm -rf "${bdir}" 2>/dev/null || true
  mkdir -p "${bdir}/meta" "${bdir}/catalog" 2>/dev/null || return 1
  shopt -s nullglob
  for f in "${META_DIR}"/*.torrent "${META_DIR}"/.http_meta_*; do
    [[ -f "${f}" ]] && mv -f "${f}" "${bdir}/meta/" 2>/dev/null || true
  done
  for f in "${CATALOG_DIR}"/*.tsv "${CATALOG_DIR}"/*.cnt "${CATALOG_DIR}"/*.show.txt "${CATALOG_DIR}/folders.idx"; do
    [[ -f "${f}" ]] && mv -f "${f}" "${bdir}/catalog/" 2>/dev/null || true
  done
  printf '%s\n' "${bdir}"
}

_meta_refresh_restore() {
  local bdir="${1:-}" f
  [[ -n "${bdir}" && -d "${bdir}" ]] || return 0
  shopt -s nullglob
  for f in "${META_DIR}"/*.torrent "${META_DIR}"/.http_meta_*; do
    [[ -f "${f}" ]] && rm -f "${f}" 2>/dev/null || true
  done
  for f in "${CATALOG_DIR}"/*.tsv "${CATALOG_DIR}"/*.cnt "${CATALOG_DIR}"/*.show.txt "${CATALOG_DIR}/folders.idx"; do
    [[ -f "${f}" ]] && rm -f "${f}" 2>/dev/null || true
  done
  if [[ -d "${bdir}/meta" ]]; then
    for f in "${bdir}/meta"/*; do
      [[ -f "${f}" ]] && mv -f "${f}" "${META_DIR}/" 2>/dev/null || true
    done
  fi
  if [[ -d "${bdir}/catalog" ]]; then
    for f in "${bdir}/catalog"/*; do
      [[ -f "${f}" ]] && mv -f "${f}" "${CATALOG_DIR}/" 2>/dev/null || true
    done
  fi
  rm -rf "${bdir}" 2>/dev/null || true
}

_meta_refresh_commit() {
  local bdir="${1:-}"
  [[ -n "${bdir}" && -d "${bdir}" ]] || return 0
  rm -rf "${bdir}" 2>/dev/null || true
}

# Curated trackers only ? Minerva magnets ship ~38 dead/slow ones that burn the
# whole timeout before a working announce (common on MiSTer/NAT).
BT_TRACKERS=(
  "udp://open.stealth.si:80/announce"
  "udp://tracker.torrent.eu.org:451/announce"
  "udp://exodus.desync.com:6969/announce"
  "udp://open.demonii.com:1337/announce"
  "http://tracker.files.fm:6969/announce"
  "http://tracker.opentrackr.org:1337/announce"
  "https://tracker.nanoha.org:443/announce"
)

# HTTPS torrent caches only: a downloaded .torrent must be verified by infohash.
HTTP_META_CACHES=(
  "https://itorrents.org/torrent/%H%.torrent"
  "https://btcache.me/torrent/%h%"
)

bt_tracker_csv() {
  local IFS=','
  printf '%s' "${BT_TRACKERS[*]}"
}

# Build a clean magnet: infohash + URL-encoded dn + curated trackers only
clean_magnet_uri() {
  local hash="$1" dn="${2:-torrent}" t enc uri
  dn="$(urlencode "${dn}")"
  uri="magnet:?xt=urn:btih:${hash}&dn=${dn}"
  for t in "${BT_TRACKERS[@]}"; do
    enc="$(urlencode "${t}")"
    uri="${uri}&tr=${enc}"
  done
  printf '%s' "${uri}"
}

# Kill leftover aria2c started by THIS app only (PIDs from .aria2.pids,
# verified by command line so unrelated aria2 processes are never touched).
kill_aria2_orphans() {
  local pf pid alive pidfile_pids=() run_pids=() i
  pf="$(aria2_pid_file)"
  [[ -f "${pf}" ]] || return 0
  while IFS= read -r pid; do
    [[ "${pid}" =~ ^[0-9]+$ ]] || continue
    [[ "${pid}" == "$$" ]] && continue
    pidfile_pids+=("${pid}")
  done < <(sort -u "${pf}" 2>/dev/null || true)
  for pid in "${pidfile_pids[@]}"; do
    if aria2_pid_is_ours "${pid}"; then
      run_pids+=("${pid}")
    fi
  done
  if (( ${#run_pids[@]} == 0 )); then
    rm -f "${pf}" 2>/dev/null || true
    return 0
  fi
  for pid in "${run_pids[@]}"; do
    kill "${pid}" 2>/dev/null || true
  done
  for i in 1 2 3 4 5; do
    alive=0
    for pid in "${run_pids[@]}"; do
      kill -0 "${pid}" 2>/dev/null && alive=1
    done
    (( alive == 0 )) && break
    sleep 0.1
  done
  for pid in "${run_pids[@]}"; do
    kill -9 "${pid}" 2>/dev/null || true
  done
  rm -f "${pf}" 2>/dev/null || true
}

# Verify .torrent infohash matches expected hash (when hash is a 40-hex infohash).
# Non-infohash keys (user supplied .torrent basenames) are accepted as-is.
torrent_infohash_matches() {
  local f="$1" want="${2,,}" got
  [[ -f "${f}" ]] || return 1
  [[ "${want}" =~ ^[0-9a-f]{40}$ ]] || return 0
  got="$(torrent_infohash "${f}" 2>/dev/null || true)"
  [[ -n "${got}" && "${got}" == "${want}" ]]
}

# True if .torrent has usable info (not an aria2 incomplete "dynamic metainfo" stub).
torrent_meta_usable() {
  local f="$1" _head="" LC_ALL=C
  [[ -s "${f}" ]] || return 1
  # go.torrent / incomplete magnet stubs ? aria2 errorCode=25 Bencode decoding failed
  # (first 200 bytes read with bash builtin: saves head+grep pipeline per file)
  IFS= read -r -N 200 _head < "${f}" 2>/dev/null || true
  if [[ "${_head}" == *'dynamic metainfo'* ]]; then
    return 1
  fi
  # Real torrents have info dict + pieces; stubs often only have comment/created by.
  grep -aq '4:info' "${f}" 2>/dev/null || return 1
  grep -aq '6:pieces' "${f}" 2>/dev/null || return 1
  return 0
}

# Run aria2 (optionally under timeout) in background; poll UI cancel.
# Return 0=ok, 1=fail, 2=cancelled. Must NOT be called via $(...).
_fetch_aria2_bg() {
  local timeout_sec="$1"
  shift
  local pid wr=0 logf
  logf="$(_fetch_log)"
  if [[ "$(type -t rotate_log_if_big 2>/dev/null)" == "function" ]]; then
    rotate_log_if_big "${logf}" 1048576
  fi
  if (( timeout_sec > 0 )) && command -v timeout >/dev/null 2>&1; then
    timeout "${timeout_sec}" "${ARIA2}" "$@" >>"${logf}" 2>&1 &
  else
    "${ARIA2}" "$@" >>"${logf}" 2>&1 &
  fi
  pid=$!
  aria2_track_pid "${pid}"
  if [[ "${UI_ACTIVE:-0}" == "1" ]]; then
    ui_wait_pid_abortable "${pid}" aria2
    wr=$?
  else
    wait "${pid}" || wr=1
    (( wr != 0 )) && wr=1
  fi
  aria2_untrack_pid "${pid}"
  (( wr == 2 )) && return 2
  (( wr == 0 )) && return 0
  return 1
}

# Fast path: download .torrent by infohash from public caches
# Return 0=hit, 1=miss/fail, 2=cancelled
fetch_meta_http_cache() {
  local hash="$1" dest="$2"
  local hashu tmpl url tmp wr n="${#HTTP_META_CACHES[@]}" i=0 host
  hashu="$(printf '%s' "${hash}" | tr 'a-z' 'A-Z')"
  tmp="${META_DIR}/.http_meta_$$.torrent"
  mkdir -p "${META_DIR}"

  for tmpl in "${HTTP_META_CACHES[@]}"; do
    i=$((i + 1))
    url="${tmpl//%H%/${hashu}}"
    url="${url//%h%/${hash}}"
    rm -f "${tmp}"
    host="${url#*://}"; host="${host%%/*}"
    log "http cache: ${url}"
    if [[ "${UI_ACTIVE:-0}" == "1" && "${UI_PROGRESS_ACTIVE:-0}" == "1" ]]; then
      # Keep bar position; refresh label so UI does not look frozen between items
      printf '\e[%d;%dH%s%-*.*s%s' $((UI_PROGRESS_MY + 2)) $((UI_PROGRESS_MX + 3)) \
        "${UI_PANEL}" $((UI_PROGRESS_MW - 6)) $((UI_PROGRESS_MW - 6)) \
        "$(ui_fit $((UI_PROGRESS_MW - 6)) "HTTP ${i}/${n}: ${host}")" "${UI_RST}"
      ui_activity_tick
    fi
    # follow-torrent=false: otherwise aria2 treats the saved .torrent as a
    # download job and starts pulling game files into meta/
    _fetch_aria2_bg 25 \
      --allow-overwrite=true \
      --auto-file-renaming=false \
      --follow-torrent=false \
      --dir="${META_DIR}" \
      --out=".http_meta_$$.torrent" \
      --max-tries=1 \
      --timeout=12 \
      --connect-timeout=8 \
      --console-log-level=warn \
      --summary-interval=0 \
      --disable-ipv6=true \
      "${url}"
    wr=$?
    (( wr == 2 )) && { rm -f "${tmp}"; return 2; }
    if torrent_meta_usable "${tmp}" && torrent_infohash_matches "${tmp}" "${hash}"; then
      mv -f "${tmp}" "${dest}"
      log "http cache hit ? ${dest}"
      return 0
    fi
    if [[ -s "${tmp}" ]]; then
      warn "rejected torrent from ${host}: infohash mismatch or unusable"
    fi
    rm -f "${tmp}"
  done
  return 1
}

# Slow path: magnet metadata via peers/trackers/DHT
# Return 0=ok, 1=fail, 2=cancelled
fetch_meta_magnet() {
  local hash="$1" dest="$2" dn="${3:-torrent}"
  local uri wr=0
  uri="$(clean_magnet_uri "${hash}" "${dn}")"
  kill_aria2_orphans

  log "magnet metadata for ${hash} ..."
  if [[ "${UI_ACTIVE:-0}" == "1" && "${UI_PROGRESS_ACTIVE:-0}" == "1" ]]; then
    printf '\e[%d;%dH%s%-*.*s%s' $((UI_PROGRESS_MY + 2)) $((UI_PROGRESS_MX + 3)) \
      "${UI_PANEL}" $((UI_PROGRESS_MW - 6)) $((UI_PROGRESS_MW - 6)) \
      "$(ui_fit $((UI_PROGRESS_MW - 6)) "Magnet/DHT: ${dn}")" "${UI_RST}"
    ui_activity_tick
  fi
  _fetch_aria2_bg 120 \
    --conf-path="${ARIA2_CONF}" \
    --dir="${META_DIR}" \
    --dht-file-path="${META_DIR}/dht.dat" \
    --bt-metadata-only=true \
    --bt-save-metadata=true \
    --bt-load-saved-metadata=true \
    --seed-ratio=0.0 \
    --seed-time=0 \
    --max-upload-limit=0 \
    --bt-stop-timeout=90 \
    --bt-tracker="$(bt_tracker_csv)" \
    --disable-ipv6=true \
    --enable-dht=true \
    --enable-peer-exchange=true \
    --bt-enable-lpd=false \
    --dht-entry-point=router.bittorrent.com:6881 \
    --dht-entry-point=dht.transmissionbt.com:6881 \
    --dht-entry-point=router.utorrent.com:6881 \
    --listen-port=6881-6999 \
    --dht-listen-port=6881-6999 \
    --connect-timeout=10 \
    --timeout=15 \
    --max-tries=2 \
    --console-log-level=notice \
    --summary-interval=0 \
    "${uri}"
  wr=$?
  kill_aria2_orphans
  (( wr == 2 )) && return 2

  if [[ -f "${dest}" ]]; then
    if torrent_infohash_matches "${dest}" "${hash}"; then
      return 0
    fi
    warn "magnet metadata has wrong infohash: removing ${dest}"
    rm -f "${dest}"
  fi
  local found
  found="$(find "${META_DIR}" -maxdepth 1 -type f -iname "${hash}.torrent" 2>/dev/null | head -n1 || true)"
  if [[ -n "${found}" && "${found}" != "${dest}" ]]; then
    if torrent_infohash_matches "${found}" "${hash}"; then
      mv -f "${found}" "${dest}"
      return 0
    fi
    rm -f "${found}"
  fi
  return 1
}

# Return 0=ok, 1=fail, 2=cancelled
fetch_one() {
  local magnet_file="$1"
  local uri hash dest dn wr
  uri="$(read_magnet_uri "${magnet_file}" 2>/dev/null || true)"
  if [[ -z "${uri}" ]]; then
    warn "empty torrent source: ${magnet_file}"
    return 1
  fi
  if [[ "${uri}" != magnet:?* ]]; then
    warn "not a magnet URI in ${magnet_file}"
    return 1
  fi

  hash="$(magnet_hash "${uri}" || true)"
  if [[ -z "${hash}" ]]; then
    hash="$(magnet_basename "${magnet_file}")"
  fi
  hash="${hash,,}"
  dn="$(printf '%s' "${uri}" | sed -n 's/.*[&?]dn=\([^&]*\).*/\1/p' | urldecode)"
  [[ -z "${dn}" ]] && dn="torrent"

  dest="${META_DIR}/${hash}.torrent"
  if torrent_meta_usable "${dest}" && torrent_infohash_matches "${dest}" "${hash}"; then
    log "metadata exists: ${dest}"
    return 0
  fi
  # Drop incomplete stubs / wrong-infohash files so we actually re-fetch
  if [[ -f "${dest}" ]]; then
    warn "removing unusable/mismatched meta: ${dest}"
    rm -f "${dest}"
  fi

  mkdir -p "${META_DIR}"
  kill_aria2_orphans

  log "fetching metadata for ${magnet_file##*/} ..."
  fetch_meta_http_cache "${hash}" "${dest}"
  wr=$?
  (( wr == 0 )) && return 0
  (( wr == 2 )) && return 2
  fetch_meta_magnet "${hash}" "${dest}" "${dn}"
  wr=$?
  (( wr == 0 )) && { log "saved ${dest}"; return 0; }
  (( wr == 2 )) && return 2

  warn "metadata not saved for ${magnet_file##*/}"
  return 1
}

# Resolve meta key into SOURCE_META_KEY without a subshell per source.
SOURCE_META_KEY=""
_source_meta_key_into() {
  local f="$1" typ="${2:-}" uri="" hash="" base line
  if [[ -z "${typ}" ]]; then
    case "${f}" in
      *.torrent|*.TORRENT) typ="file" ;;
      *) typ=torrent ;;
    esac
  fi
  if [[ "${typ}" == "file" ]]; then
    base="${f##*/}"
    base="${base%.torrent}"
    base="${base%.TORRENT}"
    SOURCE_META_KEY="${base}"
    return 0
  fi
  if [[ -f "${f}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      [[ "${line}" =~ ^[[:space:]]*# ]] && continue
      [[ "${line}" =~ ^[[:space:]]*$ ]] && continue
      uri="${line}"
      break
    done < "${f}"
  fi
  if [[ "${uri}" =~ xt=urn:btih:([A-Za-z0-9]+) ]]; then
    hash="${BASH_REMATCH[1]}"
    if [[ "${#hash}" -eq 40 && "${hash}" =~ ^[0-9a-fA-F]{40}$ ]]; then
      SOURCE_META_KEY="${hash,,}"
      return 0
    elif [[ "${#hash}" -eq 32 ]]; then
      SOURCE_META_KEY="$(base32_to_hex "${hash}" 2>/dev/null || true)"
      [[ -n "${SOURCE_META_KEY}" ]] && return 0
    fi
  fi
  base="${f##*/}"
  base="${base%.magnet}"
  base="${base%.txt}"
  base="${base%.MAGNET}"
  base="${base%.TXT}"
  SOURCE_META_KEY="${base,,}"
  return 0
}

source_meta_key() {
  _source_meta_key_into "$1" "${2:-}"
  printf '%s' "${SOURCE_META_KEY}"
}

# Drop .torrent + catalog shards that are no longer enabled.
# Also fills _PRUNE_MAGS / _PRUNE_TORS so sync_enabled_metadata can reuse the
# same source list (no second glob+sort+parse pass).
_PRUNE_MAGS=()
_PRUNE_TORS=()
prune_disabled_meta() {
  local -A want=()
  local f key base tsv show i
  _PRUNE_MAGS=()
  _PRUNE_TORS=()
  if declare -F load_source_list >/dev/null 2>&1; then
    load_source_list
    for ((i=0; i<${#SRC_PATHS[@]}; i++)); do
      [[ "${SRC_FLAGS[i]}" == "1" ]] || continue
      case "${SRC_TYPES[i]}" in
        torrent) _PRUNE_MAGS+=("${SRC_PATHS[i]}") ;;
        file) _PRUNE_TORS+=("${SRC_PATHS[i]}") ;;
      esac
    done
  else
    while IFS= read -r f; do [[ -n "${f}" ]] && _PRUNE_MAGS+=("${f}"); done < <(enabled_magnet_files || true)
    while IFS= read -r f; do [[ -n "${f}" ]] && _PRUNE_TORS+=("${f}"); done < <(enabled_torrent_files || true)
  fi
  for f in "${_PRUNE_MAGS[@]}"; do
    _source_meta_key_into "${f}" torrent
    key="${SOURCE_META_KEY}"
    [[ -n "${key}" ]] && want["${key}"]=1
  done
  for f in "${_PRUNE_TORS[@]}"; do
    _source_meta_key_into "${f}" file
    key="${SOURCE_META_KEY}"
    [[ -n "${key}" ]] && want["${key}"]=1
  done

  shopt -s nullglob
  for f in "${META_DIR}"/*.torrent; do
    base="${f##*/}"
    base="${base%.torrent}"
    if [[ -z "${want[${base}]+x}" ]]; then
      log "prune disabled meta: ${base}"
      rm -f "${f}"
      tsv="${CATALOG_DIR}/${base}.tsv"
      show="${CATALOG_DIR}/${base}.show.txt"
      rm -f "${tsv}" "${show}" "${CATALOG_DIR}/${base}.cnt"
    fi
  done
  for tsv in "${CATALOG_DIR}"/*.tsv; do
    base="${tsv##*/}"
    [[ "${base}" == "all.tsv" ]] && continue
    base="${base%.tsv}"
    if [[ ! -f "${META_DIR}/${base}.torrent" ]]; then
      log "prune orphan catalog: ${base}"
      rm -f "${tsv}" "${CATALOG_DIR}/${base}.show.txt" "${CATALOG_DIR}/${base}.cnt"
    fi
  done
}

# Incremental: keep meta/catalog for torrents that stay enabled; fetch/index only diffs.
# Returns 0 ok, 1 fail, 2 cancelled.
sync_enabled_metadata() {
  ensure_dirs
  kill_aria2_orphans
  [[ "$(type -t enabled_magnet_files 2>/dev/null)" == "function" ]] \
    || source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/torrent_sources.sh"
  [[ "$(type -t catalog_one 2>/dev/null)" == "function" ]] \
    || source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/build_catalog.sh"

  prune_disabled_meta

  local -a mags=("${_PRUNE_MAGS[@]}") tors=("${_PRUNE_TORS[@]}") need_catalog=()
  local f total cur label use_ui=0 failed=0 key dest rc name cat_failed=0

  total=$(( ${#mags[@]} + ${#tors[@]} ))
  if (( total == 0 )); then
    write_empty_catalog
    rebuild_folders_idx 2>/dev/null || true
    log "no enabled torrent sources ? metadata/catalog cleared"
    return 0
  fi

  need_aria2 || return 1

  [[ "${UI_ACTIVE:-0}" == "1" ]] && use_ui=1
  cur=0
  : >"$(_fetch_log)"

  for f in "${mags[@]}"; do
    if (( use_ui )); then ui_activity_tick; fi
    if (( use_ui )) && ui_user_wants_abort; then
      kill_aria2_orphans
      ui_progress_done
      UI_QUIET=0
      return 2
    fi
    cur=$((cur + 1))
    name="${f##*/}"
    _source_meta_key_into "${f}" torrent
    key="${SOURCE_META_KEY}"
    dest="${META_DIR}/${key}.torrent"
    if torrent_meta_usable "${dest}" && torrent_infohash_matches "${dest}" "${key}"; then
      log "skip unchanged: ${name}"
      if [[ ! -s "${CATALOG_DIR}/${key}.tsv" ]]; then
        need_catalog+=("${dest}")
      fi
      if (( use_ui )); then
        ui_progress_paint "Sync Metadata" "${cur}" "${total}" "Keep: ${name}"
      fi
      continue
    fi
    # Broken stub from a previous incomplete fetch ? remove and re-download
    [[ -f "${dest}" ]] && rm -f "${dest}"
    label="Torrent: ${name}"
    if (( use_ui )); then
      ui_progress_paint "Sync Metadata" "${cur}" "${total}" "${label}"
    else
      log "[${cur}/${total}] ${label}"
    fi
    fetch_one "${f}"
    rc=$?
    if (( rc == 2 )); then
      kill_aria2_orphans
      ui_progress_done
      UI_QUIET=0
      return 2
    fi
    if (( rc == 0 )); then
      need_catalog+=("${META_DIR}/${key}.torrent")
    else
      failed=$((failed + 1))
    fi
  done

  for f in "${tors[@]}"; do
    if (( use_ui )); then ui_activity_tick; fi
    if (( use_ui )) && ui_user_wants_abort; then
      kill_aria2_orphans
      ui_progress_done
      UI_QUIET=0
      return 2
    fi
    cur=$((cur + 1))
    name="${f##*/}"
    _source_meta_key_into "${f}" file
    key="${SOURCE_META_KEY}"
    dest="${META_DIR}/${key}.torrent"
    if [[ -f "${dest}" ]] && cmp -s "${f}" "${dest}" 2>/dev/null; then
      log "skip unchanged: ${name}"
      if [[ ! -s "${CATALOG_DIR}/${key}.tsv" ]]; then
        need_catalog+=("${dest}")
      fi
      if (( use_ui )); then
        ui_progress_paint "Sync Metadata" "${cur}" "${total}" "Keep: ${name}"
      fi
      continue
    fi
    label="Torrent file: ${name}"
    if (( use_ui )); then
      ui_progress_paint "Sync Metadata" "${cur}" "${total}" "${label}"
    else
      log "[${cur}/${total}] ${label}"
    fi
    if import_torrent_to_meta "${f}"; then
      need_catalog+=("${dest}")
    else
      failed=$((failed + 1))
    fi
  done

  kill_aria2_orphans
  log "sync: kept/fetched ${total}, new/changed=${#need_catalog[@]}, failed=${failed}"

  # Index only torrents that need a catalog shard; leave unchanged alone.
  CATALOG_SKIP_EXISTING=1
  CATALOG_NO_ALL_APPEND=1
  cur=0
  total=${#need_catalog[@]}
  for f in "${need_catalog[@]}"; do
    [[ -f "${f}" ]] || continue
    if (( use_ui )); then ui_activity_tick; fi
    if (( use_ui )) && ui_user_wants_abort; then
      unset CATALOG_SKIP_EXISTING CATALOG_NO_ALL_APPEND
      ui_progress_done
      UI_QUIET=0
      return 2
    fi
    cur=$((cur + 1))
    name="${f##*/}"
    if (( use_ui )) && (( total > 0 )); then
      ui_progress_paint "Sync Catalog" "${cur}" "${total}" "Indexing ${name}"
    fi
    catalog_one "${f}"
    rc=$?
    if (( rc == 2 )); then
      unset CATALOG_SKIP_EXISTING CATALOG_NO_ALL_APPEND
      (( use_ui )) && ui_progress_done
      UI_QUIET=0
      return 2
    fi
    (( rc != 0 )) && cat_failed=$((cat_failed + 1))
  done
  unset CATALOG_SKIP_EXISTING CATALOG_NO_ALL_APPEND

  if (( use_ui )); then
    ui_progress_paint "Sync Catalog" 0 1 "Merging catalog shards..."
  fi
  rebuild_all_tsv_from_shards
  rc=$?
  if (( rc == 2 )); then
    (( use_ui )) && ui_progress_done
    UI_QUIET=0
    return 2
  fi
  if (( rc != 0 )); then
    (( use_ui )) && ui_progress_done
    UI_QUIET=0
    return 1
  fi
  if (( use_ui )); then
    ui_progress_paint "Sync Catalog" 1 1 "Building folder index..."
  fi
  rebuild_folders_idx
  rc=$?
  if (( rc == 2 )); then
    (( use_ui )) && ui_progress_done
    UI_QUIET=0
    return 2
  fi

  if (( use_ui )); then
    ui_progress_done
    ui_drain_keys
  fi
  local src_total=$(( ${#mags[@]} + ${#tors[@]} ))
  # All sources failed and nothing kept usable
  if (( src_total > 0 && failed == src_total )); then
    shopt -s nullglob
    local left=( "${META_DIR}"/*.torrent )
    (( ${#left[@]} == 0 )) && return 1
  fi
  (( cat_failed > 0 && ${#need_catalog[@]} > 0 && cat_failed == ${#need_catalog[@]} )) && return 1
  return 0
}

# Full refresh (clears meta/catalog) unless mode=incremental.
fetch_all() {
  local mode="${1:-full}"
  if [[ "${mode}" == "incremental" ]]; then
    sync_enabled_metadata
    return $?
  fi

  ensure_dirs
  [[ "$(type -t enabled_magnet_files 2>/dev/null)" == "function" ]] \
    || source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/torrent_sources.sh"

  local -a mags=() tors=()
  local f total cur label use_ui=0 failed=0 rc bdir
  while IFS= read -r f; do [[ -n "${f}" ]] && mags+=("${f}"); done < <(enabled_magnet_files || true)
  while IFS= read -r f; do [[ -n "${f}" ]] && tors+=("${f}"); done < <(enabled_torrent_files || true)

  # Move previous metadata/catalog aside; restored on failure/cancel.
  bdir="$(_meta_refresh_backup || true)"
  META_REFRESH_BACKUP="${bdir}"
  kill_aria2_orphans

  total=$(( ${#mags[@]} + ${#tors[@]} ))
  if (( total == 0 )); then
    _meta_refresh_commit "${bdir}"
    META_REFRESH_BACKUP=""
    write_empty_catalog
    log "no enabled torrent sources ? metadata/catalog cleared"
    return 0
  fi

  if ! need_aria2; then
    _meta_refresh_restore "${bdir}"
    META_REFRESH_BACKUP=""
    return 1
  fi

  [[ "${UI_ACTIVE:-0}" == "1" ]] && use_ui=1
  cur=0
  : >"$(_fetch_log)"

  for f in "${mags[@]}"; do
    if (( use_ui )); then ui_activity_tick; fi
    if (( use_ui )) && ui_user_wants_abort; then
      kill_aria2_orphans
      _meta_refresh_restore "${bdir}"
      META_REFRESH_BACKUP=""
      ui_progress_done
      UI_QUIET=0
      return 2
    fi
    cur=$((cur + 1))
    label="Torrent: ${f##*/}"
    if (( use_ui )); then
      ui_progress_paint "Update Metadata" "${cur}" "${total}" "${label}"
    else
      log "[${cur}/${total}] ${label}"
    fi
    fetch_one "${f}"
    rc=$?
    if (( rc == 2 )); then
      kill_aria2_orphans
      _meta_refresh_restore "${bdir}"
      META_REFRESH_BACKUP=""
      ui_progress_done
      UI_QUIET=0
      return 2
    fi
    (( rc != 0 )) && failed=$((failed + 1))
  done

  for f in "${tors[@]}"; do
    if (( use_ui )); then ui_activity_tick; fi
    if (( use_ui )) && ui_user_wants_abort; then
      kill_aria2_orphans
      _meta_refresh_restore "${bdir}"
      META_REFRESH_BACKUP=""
      ui_progress_done
      UI_QUIET=0
      return 2
    fi
    cur=$((cur + 1))
    label="Torrent file: ${f##*/}"
    if (( use_ui )); then
      ui_progress_paint "Update Metadata" "${cur}" "${total}" "${label}"
    else
      log "[${cur}/${total}] ${label}"
    fi
    import_torrent_to_meta "${f}" || failed=$((failed + 1))
  done

  kill_aria2_orphans
  log "done: ${#mags[@]} magnet URI(s), ${#tors[@]} .torrent file(s), failed=${failed}"
  if (( use_ui )); then
    ui_progress_done
    ui_drain_keys
  fi
  if (( failed == total )); then
    # Nothing fetched: keep the previous catalog intact.
    _meta_refresh_restore "${bdir}"
    META_REFRESH_BACKUP=""
    return 1
  fi
  if [[ "${META_REFRESH_DEFER_COMMIT:-0}" != "1" ]]; then
    _meta_refresh_commit "${bdir}"
    META_REFRESH_BACKUP=""
  fi
  return 0
}

# Mode: full (default, Update Metadata) | incremental (Edit Files flags)
update_metadata_and_catalog() {
  local mode="${1:-full}" rc=0 fr
  local -a tors=()
  UI_QUIET=1

  if [[ "${mode}" == "incremental" ]]; then
    sync_enabled_metadata
    fr=$?
    if (( fr == 2 )); then
      UI_QUIET=0
      [[ "${UI_ACTIVE:-0}" == "1" ]] && ui_msgbox "Sync Metadata" "Cancelled."
      return 2
    fi
    if (( fr != 0 )); then
      UI_QUIET=0
      if [[ "${UI_ACTIVE:-0}" == "1" ]]; then
        ui_msgbox "Sync Metadata" "Some new sources failed. Unchanged torrents were kept."
      fi
    fi
    shopt -s nullglob
    tors=( "${META_DIR}"/*.torrent )
    if (( ${#tors[@]} == 0 )); then
      write_empty_catalog
      UI_QUIET=0
      return 0
    fi
    # User-owned magnet/torrent filenames in magnets/ are left untouched.
    UI_QUIET=0
    return "${fr}"
  fi

  META_REFRESH_DEFER_COMMIT=1
  fetch_all full
  fr=$?
  unset META_REFRESH_DEFER_COMMIT
  if (( fr == 2 )); then
    # fetch_all already restored the previous metadata/catalog.
    UI_QUIET=0
    [[ "${UI_ACTIVE:-0}" == "1" ]] && ui_msgbox "Update Metadata" "Cancelled. Previous catalog kept."
    return 2
  fi
  if (( fr != 0 )); then
    # fetch_all already restored the previous metadata/catalog.
    if [[ ! -s "${CATALOG_DIR}/all.tsv" ]]; then
      write_empty_catalog
    fi
    UI_QUIET=0
    if [[ "${UI_ACTIVE:-0}" == "1" ]]; then
      ui_msgbox "Update Metadata" "No metadata downloaded. Previous catalog kept (if any)."$'\n'"Check network/trackers or enabled sources."
    fi
    return 1
  fi

  shopt -s nullglob
  tors=( "${META_DIR}"/*.torrent )
  if (( ${#tors[@]} == 0 )); then
    _meta_refresh_commit "${META_REFRESH_BACKUP:-}"
    META_REFRESH_BACKUP=""
    write_empty_catalog
    UI_QUIET=0
    return 0
  fi

  [[ "$(type -t build_all 2>/dev/null)" == "function" ]] \
    || source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/build_catalog.sh"

  build_all
  fr=$?
  if (( fr == 2 )); then
    _meta_refresh_restore "${META_REFRESH_BACKUP:-}"
    META_REFRESH_BACKUP=""
    UI_QUIET=0
    [[ "${UI_ACTIVE:-0}" == "1" ]] && ui_msgbox "Build Catalog" "Cancelled. Previous catalog kept."
    return 2
  fi
  if (( fr != 0 )); then
    _meta_refresh_restore "${META_REFRESH_BACKUP:-}"
    META_REFRESH_BACKUP=""
    rc=1
    if [[ ! -s "${CATALOG_DIR}/all.tsv" ]]; then
      write_empty_catalog
    fi
    if [[ "${UI_ACTIVE:-0}" == "1" ]]; then
      ui_progress_done
      ui_msgbox "Build Catalog" "Catalog build failed. Previous catalog kept (if any)."
      return 1
    fi
  else
    _meta_refresh_commit "${META_REFRESH_BACKUP:-}"
    META_REFRESH_BACKUP=""
  fi
  # User-owned magnet/torrent filenames in magnets/ are left untouched.
  UI_QUIET=0
  return "${rc}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  fetch_all
fi
