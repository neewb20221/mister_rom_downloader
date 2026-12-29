#!/usr/bin/env bash
# no set -e: callers (TUI) rely on false ((arith)) / cancel paths
set -uo pipefail

# Include guard: every lib sources common.sh at the top; without this each
# lib re-ran config.env + subshells, adding ~100ms per lib on MiSTer.
if [[ -n "${MRD_COMMON_LOADED:-}" ]]; then
  return 0
fi
MRD_COMMON_LOADED=1

_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "${_lib_dir}/.." && pwd)"
# shellcheck source=/dev/null
source "${APP_DIR}/config.env"

# Ensure APP_DIR/ARIA2 point at this install even if config was sourced oddly
APP_DIR="$(cd "${_lib_dir}/.." && pwd)"
APP_ID="mister_rom_downloader"
APP_TITLE="MiSTer ROM downloader"
APP_VERSION="1.0.0"
if [[ -f "${APP_DIR}/VERSION" ]]; then
  APP_VERSION="$(tr -d '[:space:]' < "${APP_DIR}/VERSION" 2>/dev/null || true)"
  [[ -n "${APP_VERSION}" ]] || APP_VERSION="1.0.0"
fi
ARIA2="${APP_DIR}/bin/aria2c"
ARIA2_CONF="${APP_DIR}/aria2.conf"
CORES_FILE="${APP_DIR}/cores.txt"
MAGNETS_DIR="${APP_DIR}/magnets"
META_DIR="${APP_DIR}/meta"
CATALOG_DIR="${APP_DIR}/catalog"
SELECTION_DIR="${APP_DIR}/selection"
INBOX_DIR="${APP_DIR}/inbox"
DATS_DIR="${APP_DIR}/dats"
QUEUE_FILE="${SELECTION_DIR}/queue.tsv"
GAMES_ROOT="${MISTER_ROOT:-/media/fat}/games"

# Header / chrome title with version (e.g. "MiSTer ROM DOWNLOADER  v1.0.0")
app_title_ver() {
  printf '%s  v%s' "${APP_TITLE}" "${APP_VERSION}"
}

# UI_QUIET=1 hides log/warn noise so TUI progress is not overwritten
log()  { [[ "${UI_QUIET:-0}" == "1" ]] && return 0; printf '[*] %s\n' "$*"; }
warn() { [[ "${UI_QUIET:-0}" == "1" ]] && return 0; printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

need_aria2() {
  if [[ -f "${ARIA2}" && ! -x "${ARIA2}" ]]; then
    chmod +x "${ARIA2}" 2>/dev/null || true
  fi
  if [[ ! -x "${ARIA2}" ]]; then
    warn "aria2c not found/executable: ${ARIA2}"
    return 1
  fi
  return 0
}

# Lazy-load feature libs on first use (saves ~1s of bash parsing at startup).
_MRD_LIBS_LOADED=" common"
require_lib() {
  local name="$1" file
  case " ${_MRD_LIBS_LOADED} " in
    *" ${name} "*) return 0 ;;
  esac
  file="${APP_DIR}/lib/${name}.sh"
  [[ -f "${file}" ]] || return 1
  # shellcheck source=/dev/null
  source "${file}" || return 1
  _MRD_LIBS_LOADED="${_MRD_LIBS_LOADED} ${name}"
  return 0
}

ensure_dirs() {
  local d
  for d in \
    "${MAGNETS_DIR}" \
    "${META_DIR}" \
    "${CATALOG_DIR}" \
    "${SELECTION_DIR}" \
    "${INBOX_DIR}" \
    "${DATS_DIR}" \
    "${GAMES_ROOT}"; do
    [[ -d "${d}" ]] || mkdir -p "${d}"
  done
}

read_magnet_uri() {
  local f="$1" line
  [[ -f "${f}" ]] || return 0
  # Pure bash: called once per source during sync (hundreds of files).
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" =~ ^[[:space:]]*$ ]] && continue
    printf '%s\n' "${line}"
    return 0
  done < "${f}"
  return 0
}

magnet_basename() {
  local b="${1##*/}"
  b="${b%.magnet}"
  b="${b%.txt}"
  b="${b%.MAGNET}"
  b="${b%.TXT}"
  printf '%s' "${b}"
}

magnet_hash() {
  local uri="$1" h
  if [[ "${uri}" =~ xt=urn:btih:([A-Za-z0-9]+) ]]; then
    h="${BASH_REMATCH[1]}"
    if [[ "${#h}" -eq 40 && "${h}" =~ ^[0-9a-fA-F]{40}$ ]]; then
      printf '%s\n' "${h,,}"
      return 0
    fi
    # Base32 (32 chars) is valid per BEP 9 and must be converted to hex.
    if [[ "${#h}" -eq 32 ]]; then
      base32_to_hex "${h}"
      return $?
    fi
  fi
  return 1
}

# Decode %XX escapes from stdin (percent-encoded magnet dn= etc.).
urldecode() {
  local s
  s="$(cat)"
  s="${s//+/ }"
  printf '%b' "${s//%/\\x}"
}

# ---------------------------------------------------------------------------
# Track aria2c PIDs started by this app so cleanup never kills unrelated aria2.
# ---------------------------------------------------------------------------
aria2_pid_file() { printf '%s/.aria2.pids' "${APP_DIR}"; }

aria2_track_pid() {
  local pid="${1-}" f
  [[ "${pid}" =~ ^[0-9]+$ ]] || return 0
  f="$(aria2_pid_file)"
  printf '%s\n' "${pid}" >> "${f}" 2>/dev/null || true
}

aria2_untrack_pid() {
  local pid="${1-}" f tmp
  [[ "${pid}" =~ ^[0-9]+$ ]] || return 0
  f="$(aria2_pid_file)"
  [[ -f "${f}" ]] || return 0
  tmp="${f}.tmp"
  grep -vx "${pid}" "${f}" > "${tmp}" 2>/dev/null || true
  mv -f "${tmp}" "${f}" 2>/dev/null || rm -f "${tmp}" 2>/dev/null || true
}

# True only if PID is alive and its command line is our aria2 binary.
aria2_pid_is_ours() {
  local pid="${1-}" line
  [[ "${pid}" =~ ^[0-9]+$ ]] || return 1
  kill -0 "${pid}" 2>/dev/null || return 1
  line="$(ps 2>/dev/null | awk -v p="${pid}" '$1==p {print; exit}' || true)"
  [[ -n "${line}" ]] || return 1
  [[ "${line}" == *"${ARIA2}"* || "${line}" == *"${APP_DIR}/bin/aria2c"* ]]
}

pause() {
  read -r -p "Press Enter..." _
}

# ---------------------------------------------------------------------------
# Path safety helpers
# ---------------------------------------------------------------------------

# Normalize a path that must stay relative to a base directory.
# Prints cleaned relative path (no leading ./, no empty components).
# Returns 1 for absolute paths, backslashes, "..", control chars, empty paths.
# _safe_relpath_set is the no-subshell variant (result in SAFE_RELPATH_RESULT).
SAFE_RELPATH_RESULT=""
_safe_relpath_set() {
  local p="${1-}" part out="" IFS='/'
  local -a parts=()
  SAFE_RELPATH_RESULT=""
  [[ -n "${p}" ]] || return 1
  p="${p//$'\r'/}"
  # Reject backslashes, NUL/newline/tab (break TSV/queue) and absolute paths.
  case "${p}" in
    /*|*\\*|*$'\t'*|*$'\n'*) return 1 ;;
  esac
  read -r -a parts <<< "${p}"
  for part in "${parts[@]}"; do
    case "${part}" in
      ''|.) continue ;;
      ..) return 1 ;;
    esac
    out="${out:+${out}/}${part}"
  done
  [[ -n "${out}" ]] || return 1
  SAFE_RELPATH_RESULT="${out}"
  return 0
}

safe_relpath() {
  _safe_relpath_set "${1-}" || return 1
  printf '%s\n' "${SAFE_RELPATH_RESULT}"
}

# Keep append-only logs bounded: rotate to <file>.1 when larger than max_bytes.
rotate_log_if_big() {
  local f="${1-}" max="${2:-1048576}" sz
  [[ -n "${f}" && -f "${f}" ]] || return 0
  sz="$(wc -c < "${f}" 2>/dev/null || true)"
  sz="${sz//[[:space:]]/}"
  [[ "${sz}" =~ ^[0-9]+$ ]] && (( sz > max )) || return 0
  mv -f "${f}" "${f}.1" 2>/dev/null || true
}

# File size + mtime stamp without forcing an extra awk on BusyBox.
# GNU/busybox stat -c works on most hosts; ls -ln parsed in bash is fallback.
file_stamp_of() {
  local f="$1" out
  out="$(stat -c '%s %Y' -- "${f}" 2>/dev/null || true)"
  if [[ -z "${out}" ]]; then
    out="$(ls -ln -- "${f}" 2>/dev/null || true)"
    if [[ -n "${out}" ]]; then
      local sz m d t
      read -r _ _ _ _ sz m d t _ <<< "${out}"
      out="${sz} ${m} ${d} ${t}"
    fi
  fi
  printf '%s' "${out}"
}

# Streaming CRC-32 (zlib polynomial) in 1 MiB chunks; prints 8 lowercase hex
# digits. Returns 1 when python3 is unavailable (BusyBox has no crc32 applet).
file_crc32_stream() {
  local f="${1-}"
  [[ -f "${f}" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "${f}" <<'PY' 2>/dev/null || return 1
import sys, zlib
try:
    z = 0
    with open(sys.argv[1], "rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            z = zlib.crc32(chunk, z)
    print("%08x" % (z & 0xffffffff))
except Exception:
    sys.exit(1)
PY
}

# Basename that is always a single safe filename component.
SAFE_BASENAME_RESULT=""
_safe_basename_set() {
  local b="${1-}"
  # Pure bash basename (no fork): resolve, download and verify call this a lot.
  b="${b//$'\r'/}"
  while [[ "${b}" == */ && "${b}" != "/" ]]; do
    b="${b%/}"
  done
  b="${b##*/}"
  case "${b}" in
    ''|.|..) b="file.bin" ;;
  esac
  SAFE_BASENAME_RESULT="${b//\//_}"
  return 0
}

safe_basename() {
  _safe_basename_set "${1-}"
  printf '%s\n' "${SAFE_BASENAME_RESULT}"
}

# Resolve a relative path under a base directory; fails on traversal.
safe_under_root() {
  local root="${1%/}" rel
  rel="$(safe_relpath "${2-}")" || return 1
  printf '%s/%s\n' "${root}" "${rel}"
}

# Return 0 if two regular files exist and have identical contents.
files_identical() {
  local a="$1" b="$2" sa sb
  [[ -f "${a}" && -f "${b}" ]] || return 1
  sa="$(wc -c < "${a}" 2>/dev/null || true)"
  sb="$(wc -c < "${b}" 2>/dev/null || true)"
  sa="${sa//[[:space:]]/}"
  sb="${sb//[[:space:]]/}"
  [[ -n "${sa}" && "${sa}" == "${sb}" ]] || return 1
  cmp -s "${a}" "${b}" 2>/dev/null
}

# Free bytes available on filesystem containing path (best effort).
free_bytes_for() {
  local path="$1" dir avail
  dir="${path}"
  while [[ ! -d "${dir}" && "${dir}" != "/" && -n "${dir}" ]]; do
    dir="$(dirname "${dir}")"
  done
  avail="$(df -Pk "${dir}" 2>/dev/null | awk 'NR==2 {print $4; exit}')"
  [[ "${avail}" =~ ^[0-9]+$ ]] || { printf '0\n'; return 0; }
  printf '%s\n' "$((avail * 1024))"
}

# Require at least need bytes free for destination path. Optional reserve.
# Prints a warning and returns 1 when space is insufficient.
# Sets SPACE_NEED / SPACE_HAVE for callers that want to show details.
require_free_space() {
  local path="$1" need="${2:-0}" reserve="${3:-67108864}"
  local have total
  SPACE_NEED=0
  SPACE_HAVE=0
  [[ "${need}" =~ ^[0-9]+$ ]] || return 0
  (( need > 0 )) || return 0
  have="$(free_bytes_for "${path}")"
  total=$((need + reserve))
  SPACE_NEED="${need}"
  SPACE_HAVE="${have}"
  if (( have < total )); then
    warn "not enough free space: need $((need / 1048576)) MiB (+$((reserve / 1048576)) MiB reserve), have $((have / 1048576)) MiB"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Single-instance lock (mkdir is atomic; stale PID lock is reclaimed)
# ---------------------------------------------------------------------------
APP_LOCK_DIR="${APP_DIR}/.lock"

app_lock_acquire() {
  local pidfile="${APP_LOCK_DIR}/pid" owner old i
  for i in 1 2 3; do
    if mkdir "${APP_LOCK_DIR}" 2>/dev/null; then
      printf '%s\n' "$$" > "${pidfile}"
      APP_LOCK_HELD=1
      return 0
    fi
    owner="$(cat "${pidfile}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${owner}" =~ ^[0-9]+$ ]] && kill -0 "${owner}" 2>/dev/null; then
      return 1
    fi
    # Stale lock from a dead process (or crashed before writing pid).
    if [[ -z "${owner}" ]]; then
      # Give a concurrent starter a moment to write its PID.
      sleep 0.2
      owner="$(cat "${pidfile}" 2>/dev/null | tr -d '[:space:]' || true)"
      [[ -n "${owner}" ]] && continue
    fi
    rm -rf "${APP_LOCK_DIR}" 2>/dev/null || true
  done
  return 1
}

app_lock_release() {
  if [[ "${APP_LOCK_HELD:-0}" == "1" ]]; then
    local owner
    owner="$(cat "${APP_LOCK_DIR}/pid" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ "${owner}" == "$$" ]] && rm -rf "${APP_LOCK_DIR}" 2>/dev/null || true
    APP_LOCK_HELD=0
  fi
}

# ---------------------------------------------------------------------------
# URL-encode a string for magnet dn= / query values (byte-safe, ASCII only)
# ---------------------------------------------------------------------------
urlencode() {
  local s="${1-}" out="" ch i hex
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    ch="${s:i:1}"
    case "${ch}" in
      [a-zA-Z0-9.~_-]) out+="${ch}" ;;
      *)
        printf -v hex '%%%02X' "'${ch}"
        out+="${hex}"
        ;;
    esac
  done
  printf '%s' "${out}"
}

# ---------------------------------------------------------------------------
# Base32 (RFC 4648, no padding) -> lowercase hex, used by magnet btih hashes
# ---------------------------------------------------------------------------
base32_to_hex() {
  local s="${1^^}" ch i v bits=0 val=0 hex="" out=""
  [[ "${#s}" -eq 32 ]] || return 1
  for ((i = 0; i < ${#s}; i++)); do
    ch="${s:i:1}"
    case "${ch}" in
      [A-Z]) v=$(( $(printf '%d' "'${ch}") - 65 )) ;;
      [2-7]) v=$(( $(printf '%d' "'${ch}") - 50 + 26 )) ;;
      *) return 1 ;;
    esac
    val=$(( (val << 5) | v ))
    bits=$((bits + 5))
    while (( bits >= 4 )); do
      bits=$((bits - 4))
      printf -v hex '%x' $(( (val >> bits) & 15 ))
      out+="${hex}"
    done
    # Keep only remaining low bits to avoid bash integer growth.
    if (( bits > 0 )); then
      val=$(( val & ((1 << bits) - 1) ))
    else
      val=0
    fi
  done
  [[ "${#out}" -eq 40 ]] || return 1
  printf '%s\n' "${out,,}"
}

# ---------------------------------------------------------------------------
# Compute the BitTorrent v1 info-hash (SHA1 of the bencoded "info" dict).
# Prints lowercase 40-char hex. Returns 1 if it cannot be computed.
# Prefers python3 when present; otherwise uses od + awk + sha1sum (BusyBox).
# ---------------------------------------------------------------------------
_torrent_infohash_py() {
  local f="$1"
  python3 - "${f}" <<'PY'
import hashlib, sys

def skip(data, i, end):
    c = data[i:i+1]
    if c == b'i':
        j = data.index(b'e', i)
        return j + 1
    if c in (b'l', b'd'):
        i += 1
        while i < end and data[i:i+1] != b'e':
            i = skip(data, i, end)
        return i + 1
    if c.isdigit():
        j = data.index(b':', i)
        n = int(data[i:j])
        return j + 1 + n
    raise ValueError('bencode')

def main(path):
    with open(path, 'rb') as fh:
        data = fh.read()
    if not data.startswith(b'd'):
        return 1
    i = 1
    info = None
    while i < len(data) and data[i:i+1] != b'e':
        kstart = i
        i = skip(data, i, len(data))
        key = data[kstart:i]
        vstart = i
        i = skip(data, i, len(data))
        if key.split(b':', 1)[1] == b'info' and data[vstart:vstart+1] == b'd':
            info = (vstart, i)
            break
    if info is None:
        return 1
    print(hashlib.sha1(data[info[0]:info[1]]).hexdigest())
    return 0

sys.exit(main(sys.argv[1]))
PY
}

# Streaming od+awk bencode scanner: prints "<info_start_offset> <info_len>".
_torrent_info_range_awk() {
  local f="$1"
  LC_ALL=C od -An -v -tx1 -- "${f}" 2>/dev/null | awk '
    function hexval(h,   hi, lo) {
      hi = index("0123456789abcdef", substr(h, 1, 1)) - 1
      lo = index("0123456789abcdef", substr(h, 2, 1)) - 1
      if (hi < 0 || lo < 0) return -1
      return hi * 16 + lo
    }
    function load_line(line,   n, i) {
      sub(/^[ \t]+/, "", line)
      sub(/[ \t\r]+$/, "", line)
      n = split(line, tokens, /[ \t]+/)
      cnt = 0
      for (i = 1; i <= n; i++) if (tokens[i] != "") buf[cnt++] = tokens[i]
      pos = 0
    }
    function fill(   line) {
      if (eof) return
      if (getline line <= 0) { eof = 1; cnt = 0; pos = 0; return }
      load_line(line)
    }
    function peekb(   v) {
      if (pos >= cnt) { fill(); if (eof || pos >= cnt) return -1 }
      v = hexval(buf[pos])
      if (v < 0) { bad = 1; return -1 }
      return v
    }
    function getb(   v) {
      v = peekb()
      if (v >= 0) { pos++; off++ }
      return v
    }
    function skip_bytes(n,   avail, take) {
      while (n > 0) {
        if (pos >= cnt) {
          fill()
          if (eof || pos >= cnt) { bad = 1; return }
        }
        avail = cnt - pos
        take = (n < avail) ? n : avail
        pos += take
        off += take
        n -= take
      }
    }
    function parse_str(collect,   c, len, i, h) {
      len = 0
      while ((c = peekb()) >= 48 && c <= 57) { getb(); len = len * 10 + (c - 48) }
      if (bad || peekb() != 58) { bad = 1; return }
      getb()
      STR_START = off
      STR_END = off + len
      STR_HEAD = ""
      if (collect) {
        for (i = 0; i < len && i < 4; i++) { h = getb(); if (bad) return; STR_HEAD = STR_HEAD h "," }
        if (len > 4) skip_bytes(len - 4)
      } else {
        skip_bytes(len)
      }
    }
    function parse_value(depth,   c, ks, ke, kh) {
      if (bad) return
      c = peekb()
      if (c == 105) {                      # i<num>e
        getb()
        while ((c = getb()) >= 0 && c != 101) {}
        if (c != 101) bad = 1
      } else if (c == 108) {               # l...e
        getb()
        while (!bad && peekb() != 101) {
          if (peekb() < 0) { bad = 1; break }
          parse_value(depth + 1)
        }
        if (peekb() == 101) getb(); else bad = 1
      } else if (c == 100) {               # d...e
        getb()
        while (!bad && peekb() != 101) {
          if (peekb() < 0) { bad = 1; break }
          parse_str(1)
          if (bad) break
          ks = STR_START; ke = STR_END; kh = STR_HEAD
          if (depth == 0 && (ke - ks) == 4 && kh == "105,110,102,111,") {
            info_start = off
            parse_value(depth + 1)
            info_end = off
          } else {
            parse_value(depth + 1)
          }
        }
        if (peekb() == 101) getb(); else bad = 1
      } else if (c >= 48 && c <= 57) {
        parse_str(0)
      } else {
        bad = 1
      }
    }
    BEGIN {
      eof = 0; bad = 0; cnt = 0; pos = 0; off = 0; info_start = -1; info_end = -1
      if (getline line <= 0) exit 1
      load_line(line)
      parse_value(0)
      exit
    }
    END {
      if (bad || info_start < 0 || info_end <= info_start) exit 1
      print info_start, info_end - info_start
    }
  '
}

torrent_infohash() {
  local f="${1-}" out range start len hash
  [[ -f "${f}" && -s "${f}" ]] || return 1
  if command -v python3 >/dev/null 2>&1; then
    out="$(_torrent_infohash_py "${f}" 2>/dev/null || true)"
    if [[ "${out}" =~ ^[0-9a-f]{40}$ ]]; then
      printf '%s\n' "${out}"
      return 0
    fi
  fi
  command -v od >/dev/null 2>&1 || return 1
  command -v sha1sum >/dev/null 2>&1 || return 1
  range="$(_torrent_info_range_awk "${f}" 2>/dev/null || true)"
  read -r start len <<< "${range}"
  [[ "${start}" =~ ^[0-9]+$ && "${len}" =~ ^[0-9]+$ && "${len}" -gt 0 ]] || return 1
  hash="$(tail -c +$((start + 1)) "${f}" 2>/dev/null | head -c "${len}" | sha1sum 2>/dev/null | awk '{print $1}')"
  [[ "${hash}" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '%s\n' "${hash}"
}
