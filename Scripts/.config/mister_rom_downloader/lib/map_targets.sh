#!/usr/bin/env bash
# Resolve ROM ? games/<platform>/... via DAT, then extension, else _Inbox
set -uo pipefail
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

# Extension ? MiSTer games/ folder (lowercase keys)
ext_to_core() {
  local ext="${1,,}"
  case "${ext}" in
    nes|fds|unf|unif) printf 'NES' ;;
    smc|sfc|fig|swc) printf 'SNES' ;;
    n64|z64|v64) printf 'N64' ;;
    gb|gbc) printf 'GAMEBOY' ;;
    gba) printf 'GBA' ;;
    md|gen|smd) printf 'Genesis' ;;
    sms|gg) printf 'SMS' ;;
    pce|sgx) printf 'TGFX16' ;;
    cue|chd|iso|pbp|mdf) printf 'PSX' ;;
    neo) printf 'NeoGeo' ;;
    a26) printf 'ATARI2600' ;;
    a78) printf 'ATARI7800' ;;
    a52) printf 'ATARI5200' ;;
    col) printf 'Coleco' ;;
    ws|wsc) printf 'WonderSwan' ;;
    lnk|lyx) printf 'Lynx' ;;
    vec) printf 'VEC' ;;
    int) printf 'Intellivision' ;;
    d64|t64|prg) printf 'C64' ;;
    adf|ipf) printf 'Amiga' ;;
    tap|tzx|z80|sna) printf 'Spectrum' ;;
    *) return 1 ;;
  esac
}

# Guess platform folder from DAT filename (MiSTer_Console.dat ? often multi)
dat_platform_hint() {
  local dat="$1" base
  base="${dat##*/}"
  base="${base%.*}"
  case "${base,,}" in
    *arcade*) printf 'ARCADE' ;;
    *console_cd*|*cd_chd*) printf 'PSX' ;;
    *computer*) printf 'AO486' ;;
    *) printf '' ;;
  esac
}

# From DAT line number of a rom hit ? nearest preceding game/machine name=
_dat_game_name_near_line() {
  local dat="$1" ln="$2" start
  [[ "${ln}" =~ ^[0-9]+$ ]] || return 1
  start=$((ln > 40 ? ln - 40 : 1))
  sed -n "${start},${ln}p" "${dat}" \
    | grep -i -E '<(game|machine)[^>]*name=' \
    | tail -n1 \
    | sed -E 's/.*name="([^"]+)".*/\1/'
}

# Match rom name= in DAT; supports exact name and archive-stem (zip inner name).
# Tries: exact basename, then stem.*, then stem (no ext) ? for Game.zip ? Game.nes in DAT.
_dat_find_game_for_rom_name() {
  local dat="$1" rom_name="$2"
  local name_esc ln suggest stem stem_esc ext
  name_esc="$(printf '%s' "${rom_name}" | sed 's/[.[\*^$()+?{|]/\\&/g')"

  ln="$(grep -i -n -E "rom[^>]*name=\"${name_esc}\"" "${dat}" 2>/dev/null | head -n1 | cut -d: -f1 || true)"
  if [[ -n "${ln}" ]]; then
    suggest="$(_dat_game_name_near_line "${dat}" "${ln}")"
    [[ -n "${suggest}" ]] && { printf '%s\n' "${suggest}"; return 0; }
  fi

  # Archive (or any file): match DAT rom by stem ignore extension
  # e.g. "Super Mario Bros. (USA).zip" ? rom name="Super Mario Bros. (USA).nes"
  ext="${rom_name##*.}"
  if [[ "${rom_name}" == *.* && "${ext}" != "${rom_name}" ]]; then
    case "${ext,,}" in
      zip|7z|rar|gz|xz|zst|tgz)
        stem="${rom_name%.*}"
        stem_esc="$(printf '%s' "${stem}" | sed 's/[.[\*^$()+?{|]/\\&/g')"
        ln="$(grep -i -n -E "rom[^>]*name=\"${stem_esc}\.[^\"]+\"" "${dat}" 2>/dev/null | head -n1 | cut -d: -f1 || true)"
        if [[ -z "${ln}" ]]; then
          ln="$(grep -i -n -E "rom[^>]*name=\"${stem_esc}\"" "${dat}" 2>/dev/null | head -n1 | cut -d: -f1 || true)"
        fi
        if [[ -n "${ln}" ]]; then
          suggest="$(_dat_game_name_near_line "${dat}" "${ln}")"
          [[ -n "${suggest}" ]] && { printf '%s\n' "${suggest}"; return 0; }
        fi
        ;;
    esac
  fi
  return 1
}

_dat_format_target() {
  local base="$1" suggest="$2" plat="$3" dir out
  # MiSTer Organize DATs often use games\\Core\\... paths
  suggest="${suggest//\\//}"
  suggest="${suggest#./}"
  case "${suggest}" in
    [Gg]ames/*) suggest="${suggest#*/}" ;;
  esac
  if [[ "${suggest}" == */* ]]; then
    dir="${suggest%/*}"
    out="${dir}/${base}"
  elif [[ -n "${suggest}" ]]; then
    if [[ -n "${plat}" ]]; then
      out="${plat}/${suggest}/${base}"
    else
      out="${suggest}/${base}"
    fi
  else
    return 1
  fi
  # DAT names are untrusted input: reject absolute paths, "..", etc.
  safe_relpath "${out}" || return 1
}

# ---------------------------------------------------------------------------
# Prebuilt DAT index (name -> game path, crc -> game path).
# Parsing huge DAT XML with grep per candidate is O(files x DAT size); instead
# scan each DAT once with awk, cache bucketed TSV indexes under dats/.idx_*,
# and grep one small bucket per lookup. Cache is invalidated by DAT size/mtime.
# ---------------------------------------------------------------------------
_dat_index_paths() {
  local dat="$1" base safe
  base="${dat##*/}"
  safe="${base//[^A-Za-z0-9._-]/_}"
  DAT_IDX_PREFIX="${DATS_DIR}/.idx_${safe}"
  DAT_IDX_STAMP="${DAT_IDX_PREFIX}.stamp"
  DAT_IDX_OK="${DAT_IDX_PREFIX}.ok"
}

# In-process readiness cache for this shell (subshell lookups start empty, so
# a DAT changed between top-level calls is still detected via the stamp file).
# -g keeps the array global when the lib is lazy-loaded via require_lib.
declare -gA _DAT_IDX_CACHE=()
_dat_index_invalidate() {
  _DAT_IDX_CACHE=()
}

_dat_index_stamp_of() {
  file_stamp_of "$1"
}

# Build all bucket files in a temp dir, then swap them in atomically enough:
# the .ok marker is removed before switching and written only after success.
_dat_index_build() {
  local dat="$1" prefix="$2" tmpdir f base have=0
  tmpdir="${DATS_DIR}/.idx_build.$$"
  rm -rf "${tmpdir}" 2>/dev/null || true
  mkdir -p "${tmpdir}" || return 1
  LC_ALL=C awk -v tmpdir="${tmpdir}" '
    function bucket(key) {
      b = substr(key, 1, 1)
      if (b !~ /^[a-z0-9]$/) b = "_"
      return b
    }
    BEGIN { RS="<"; game="" }
    /^game[ \t]/ || /^machine[ \t]/ {
      if (match($0, /name="[^"]*"/)) {
        g = substr($0, RSTART + 6, RLENGTH - 7)
        gsub(/\\/, "/", g)
        game = g
      }
      next
    }
    /^rom[ \t]/ {
      if (game == "") next
      if (!match($0, /name="[^"]*"/)) next
      rom = substr($0, RSTART + 6, RLENGTH - 7)
      if (rom == "") next
      crc = ""
      if (match($0, /crc="[^"]*"/)) {
        crc = substr($0, RSTART + 5, RLENGTH - 6)
        crc = tolower(crc)
      }
      rsz = ""
      if (match($0, /size="[^"]*"/)) {
        rsz = substr($0, RSTART + 6, RLENGTH - 7)
        if (rsz !~ /^[0-9]+$/) rsz = ""
      }
      rl = tolower(rom)
      romc = rom
      g = game
      gsub(/[\t\r\n]/, " ", rl)
      gsub(/[\t\r\n]/, " ", romc)
      gsub(/[\t\r\n]/, " ", g)
      # MiSTer Organize DATs use <machine name="MiSTer_Console"> with full
      # path in <rom name="games\Core\...\file">: index those by basename so
      # lookups by actual file name work (keep one row per rom).
      rlb = rl
      sub(/^.*[\/\\]/, "", rlb)
      key = (rlb != "" && rlb != rl) ? rlb : rl
      print "\t" key "\t" crc "\t" romc "\t" rsz "\t" g >> (tmpdir "/name." bucket(key) ".tsv")
      if (crc != "") print "\t" crc "\t" romc "\t" g >> (tmpdir "/crc." bucket(crc) ".tsv")
      next
    }
  ' "${dat}" || { rm -rf "${tmpdir}" 2>/dev/null || true; return 1; }
  for f in "${tmpdir}"/name.*.tsv; do
    [[ -s "${f}" ]] && { have=1; break; }
  done
  (( have )) || { rm -rf "${tmpdir}" 2>/dev/null || true; return 1; }

  rm -f "${DAT_IDX_OK}" "${prefix}".name.*.tsv "${prefix}".crc.*.tsv "${DAT_IDX_STAMP}" 2>/dev/null || true
  for f in "${tmpdir}"/*.tsv; do
    [[ -f "${f}" ]] || continue
    base="${f##*/}"
    mv -f "${f}" "${prefix}.${base}" || { rm -rf "${tmpdir}" 2>/dev/null || true; return 1; }
  done
  rm -rf "${tmpdir}" 2>/dev/null || true
  return 0
}

# 0 when index is present and matches current DAT; builds it otherwise.
# The .ok marker is removed during rebuild and written last, so its presence
# plus a matching stamp guarantees a complete bucket set.
_dat_index_ensure() {
  local dat="$1" cur stamp=""
  _dat_index_paths "${dat}"
  if [[ -n "${_DAT_IDX_CACHE[${dat}]+x}" && -f "${DAT_IDX_OK}" ]]; then
    return 0
  fi
  cur="$(_dat_index_stamp_of "${dat}")"
  if [[ -n "${cur}" && -f "${DAT_IDX_OK}" && -f "${DAT_IDX_STAMP}" ]] \
    && IFS= read -r stamp < "${DAT_IDX_STAMP}" 2>/dev/null \
    && [[ "${stamp}" == "${cur}" ]]; then
    _DAT_IDX_CACHE["${dat}"]=1
    return 0
  fi
  _dat_index_build "${dat}" "${DAT_IDX_PREFIX}" || return 1
  printf '%s\n' "${cur}" > "${DAT_IDX_STAMP}.tmp.$$" \
    && mv -f "${DAT_IDX_STAMP}.tmp.$$" "${DAT_IDX_STAMP}" 2>/dev/null || return 1
  : > "${DAT_IDX_OK}.tmp.$$" \
    && mv -f "${DAT_IDX_OK}.tmp.$$" "${DAT_IDX_OK}" 2>/dev/null || return 1
  _DAT_IDX_CACHE["${dat}"]=1
  return 0
}

# Fill DATS_LIST with enabled DATs (or all *.dat fallback) without subshells.
DATS_LIST=()
_dat_collect_enabled_dats() {
  DATS_LIST=()
  if declare -F dat_enabled_files_fill >/dev/null 2>&1; then
    dat_enabled_files_fill
    DATS_LIST=("${DAT_ENABLED_FILES[@]}")
  elif declare -F enabled_dat_files >/dev/null 2>&1; then
    local dat
    while IFS= read -r dat; do
      [[ -n "${dat}" ]] && DATS_LIST+=("${dat}")
    done < <(enabled_dat_files || true)
  fi
  if [[ ${#DATS_LIST[@]} -eq 0 ]]; then
    shopt -s nullglob
    DATS_LIST=("${DATS_DIR}"/*.dat "${DATS_DIR}"/*.DAT)
  fi
}

# Look up raw name-index line into DAT_FOUND_LINE (no subshell for stdout).
# Line format: "" <lower-name> <crc> <rom-name> <size> <game-path>
DAT_FOUND_LINE=""
_dat_index_lookup_name() {
  local dat="$1" rom_name="$2" base low stem lowstem line ext bf b
  DAT_FOUND_LINE=""
  _dat_index_ensure "${dat}" || return 1
  base="${rom_name##*/}"
  low="${base,,}"

  b="${low:0:1}"
  case "${b}" in [a-z0-9]) ;; *) b="_" ;; esac
  bf="${DAT_IDX_PREFIX}.name.${b}.tsv"
  line="$(grep -m1 -F -- $'\t'"${low}"$'\t' "${bf}" 2>/dev/null || true)"
  if [[ -z "${line}" ]]; then
    ext="${low##*.}"
    if [[ "${low}" == *.* && "${ext}" != "${low}" ]]; then
      case "${ext}" in
        zip|7z|rar|gz|xz|zst|tgz)
          lowstem="${low%.*}"
          b="${lowstem:0:1}"
          case "${b}" in [a-z0-9]) ;; *) b="_" ;; esac
          bf="${DAT_IDX_PREFIX}.name.${b}.tsv"
          line="$(grep -m1 -F -- $'\t'"${lowstem}." "${bf}" 2>/dev/null || true)"
          [[ -z "${line}" ]] && line="$(grep -m1 -F -- $'\t'"${lowstem}"$'\t' "${bf}" 2>/dev/null || true)"
          ;;
      esac
    fi
  fi
  [[ -n "${line}" ]] || return 1
  DAT_FOUND_LINE="${line}"
  return 0
}

_dat_index_find_name_line() {
  _dat_index_lookup_name "$1" "$2" || return 1
  printf '%s\n' "${DAT_FOUND_LINE}"
}

# Print game path for a rom/archive basename using the cached index.
# When the DAT rom name itself is a relative path (MiSTer Organize style,
# e.g. games\Arcadia\...\file.bin), that path is used instead of machine name.
_dat_index_find_name() {
  local dat="$1" rom_name="$2" line key crc rom rsz game
  line="$(_dat_index_find_name_line "${dat}" "${rom_name}")" || return 1
  line="${line#$'\t'}"
  IFS=$'\t' read -r key crc rom rsz game <<< "${line}" || return 1
  if [[ "${rom}" == *[\\/]* ]]; then
    [[ -n "${rom}" ]] || return 1
    printf '%s\n' "${rom}"
    return 0
  fi
  [[ -n "${game}" ]] || return 1
  printf '%s\n' "${game}"
}

# Print "<crc>\t<size>\t<game>" for a basename from the first enabled DAT hit.
dat_expected_meta_for_basename() {
  local base="$1" dat line
  local key crc rom rsz game
  _dat_collect_enabled_dats
  [[ ${#DATS_LIST[@]} -gt 0 ]] || return 1
  for dat in "${DATS_LIST[@]}"; do
    [[ -f "${dat}" ]] || continue
    line=""
    if _dat_index_ensure "${dat}" 2>/dev/null; then
      if _dat_index_lookup_name "${dat}" "${base}" 2>/dev/null; then
        line="${DAT_FOUND_LINE}"
      fi
    fi
    [[ -n "${line}" ]] || continue
    line="${line#$'\t'}"
    IFS=$'\t' read -r key crc rom rsz game <<< "${line}" || return 1
    printf '%s\t%s\t%s\n' "${crc}" "${rsz}" "${game}"
    return 0
  done
  return 1
}

# Verify a placed ROM/archive against DAT metadata (CRC and size when known).
# Returns 0 when matched or unverifiable, 1 on mismatch.
# Large non-archive images are size-checked only (CRC of multi-GB CHD is slow).
verify_placed_file_against_dat() {
  local file="$1" base meta exp_crc exp_size exp_game got_crc="" got_size="" max_crc=$((512 * 1024 * 1024))
  [[ -f "${file}" ]] || return 0
  _safe_basename_set "${file}"
  base="${SAFE_BASENAME_RESULT}"
  meta="$(dat_expected_meta_for_basename "${base}" 2>/dev/null || true)"
  [[ -n "${meta}" ]] || return 0
  IFS=$'\t' read -r exp_crc exp_size exp_game <<< "${meta}"
  [[ -n "${exp_crc}" || -n "${exp_size}" ]] || return 0

  case "${base,,}" in
    *.zip)
      got_crc="$(archive_inner_crc "${file}" 2>/dev/null || true)"
      got_crc="${got_crc,,}"
      ;;
    *)
      got_size="$(wc -c < "${file}" 2>/dev/null || true)"
      got_size="${got_size//[[:space:]]/}"
      if [[ "${got_size}" =~ ^[0-9]+$ ]] && (( got_size <= max_crc )); then
        got_crc="$(file_crc32_stream "${file}" 2>/dev/null || true)"
      fi
      ;;
  esac

  if [[ -n "${exp_size}" && "${exp_size}" =~ ^[0-9]+$ && "${exp_size}" != "0" \
    && -n "${got_size}" && "${got_size}" != "${exp_size}" ]]; then
    warn "DAT verify failed (size ${got_size} != ${exp_size}): ${file}"
    return 1
  fi
  if [[ -n "${exp_crc}" && "${exp_crc}" =~ ^[0-9a-f]{8}$ && -n "${got_crc}" \
    && "${got_crc}" != "${exp_crc}" ]]; then
    warn "DAT verify failed (crc ${got_crc} != ${exp_crc}): ${file}"
    return 1
  fi
  return 0
}

# Look up crc-index row into DAT_FOUND_CRC_LINE (no subshell).
DAT_FOUND_CRC_LINE=""
_dat_index_lookup_crc() {
  local dat="$1" crc="$2" line bf b
  DAT_FOUND_CRC_LINE=""
  _dat_index_ensure "${dat}" || return 1
  crc="${crc,,}"
  b="${crc:0:1}"
  case "${b}" in [a-z0-9]) ;; *) b="_" ;; esac
  bf="${DAT_IDX_PREFIX}.crc.${b}.tsv"
  line="$(grep -m1 -F -- $'\t'"${crc}"$'\t' "${bf}" 2>/dev/null || true)"
  [[ -n "${line}" ]] || return 1
  DAT_FOUND_CRC_LINE="${line#?}"
  return 0
}

# Print crc + rom name + game path for a CRC using the cached index.
_dat_index_find_crc() {
  _dat_index_lookup_crc "$1" "$2" || return 1
  printf '%s\n' "${DAT_FOUND_CRC_LINE}"
}

# Look up basename in enabled DAT files. Prints relative path under games/.
# For .zip/.7z/? matches DAT by the name inside (stem), not the archive extension.
dat_suggest_for_basename() {
  local base="$1"
  local dat suggest="" plat="" line _key crc rom rsz game
  _dat_collect_enabled_dats
  [[ ${#DATS_LIST[@]} -gt 0 ]] || return 1

  for dat in "${DATS_LIST[@]}"; do
    [[ -f "${dat}" ]] || continue
    suggest=""
    if _dat_index_ensure "${dat}" 2>/dev/null; then
      if _dat_index_lookup_name "${dat}" "${base}" 2>/dev/null; then
        line="${DAT_FOUND_LINE#$'\t'}"
        if IFS=$'\t' read -r _key crc rom rsz game <<< "${line}"; then
          if [[ "${rom}" == *[\\/]* ]]; then
            [[ -n "${rom}" ]] && suggest="${rom}"
          elif [[ -n "${game}" ]]; then
            suggest="${game}"
          fi
        fi
      fi
    else
      suggest="$(_dat_find_game_for_rom_name "${dat}" "${base}" || true)"
    fi
    [[ -n "${suggest}" ]] || continue
    plat="$(dat_platform_hint "${dat}")"
    _dat_format_target "${base}" "${suggest}" "${plat}" && return 0
  done
  return 1
}


# First CRC-32 of a file inside a zip (No-Intro: usually one ROM per zip).
archive_inner_crc() {
  local f="$1" crc=""
  [[ -f "${f}" ]] || return 1
  case "${f,,}" in
    *.zip)
      if command -v python3 >/dev/null 2>&1; then
        crc="$(python3 - "${f}" <<'PY'
import sys, zipfile
try:
    z = zipfile.ZipFile(sys.argv[1])
    for i in z.infolist():
        if i.is_dir():
            continue
        print("%08x" % (i.CRC & 0xffffffff))
        break
except Exception:
    pass
PY
)"
      fi
      if [[ -z "${crc}" ]] && command -v unzip >/dev/null 2>&1; then
        crc="$(unzip -Z -v "${f}" 2>/dev/null | awk '/CRC32/{c=$2} END{if(c) print tolower(c)}' || true)"
      fi
      ;;
    *) return 1 ;;
  esac
  [[ "${crc}" =~ ^[0-9a-fA-F]{8}$ ]] || return 1
  printf '%s\n' "${crc,,}"
}

# Look up crc="XXXXXXXX" in DATs. $2 = basename to keep as filename in target.
dat_suggest_by_crc() {
  local crc="$1" base="${2:-}"
  local dat ln suggest plat rom_name hit
  crc="${crc,,}"
  crc="${crc#0x}"
  [[ "${crc}" =~ ^[0-9a-f]{8}$ ]] || return 1

  _dat_collect_enabled_dats
  [[ ${#DATS_LIST[@]} -gt 0 ]] || return 1

  for dat in "${DATS_LIST[@]}"; do
    [[ -f "${dat}" ]] || continue
    rom_name=""
    suggest=""
    if _dat_index_ensure "${dat}" 2>/dev/null; then
      if _dat_index_lookup_crc "${dat}" "${crc}" 2>/dev/null; then
        hit="${DAT_FOUND_CRC_LINE}"
        IFS=$'\t' read -r _crc rom_name suggest <<< "${hit}" || true
      fi
    else
      # Fallback for environments where the awk index cannot be built.
      ln="$(grep -i -n -m1 -E "crc=\"${crc}\"" "${dat}" 2>/dev/null | cut -d: -f1 || true)"
      [[ -n "${ln}" ]] || continue
      rom_name="$(sed -n "${ln}p" "${dat}" | sed -nE 's/.*name="([^"]+)".*/\1/p' | head -n1)"
      suggest="$(_dat_game_name_near_line "${dat}" "${ln}" || true)"
    fi
    if [[ "${rom_name}" == *[\\/]* ]]; then
      suggest="${rom_name}"
    fi
    [[ -n "${suggest}" ]] || continue
    [[ -n "${base}" ]] || base="$(safe_basename "${rom_name}")"
    plat="$(dat_platform_hint "${dat}")"
    _dat_format_target "${base}" "${suggest}" "${plat}" && return 0
  done
  return 1
}

# After zip is on disk: rematch DAT by inner file CRC.
dat_rematch_archive_file() {
  local file="$1" base crc suggested
  base="$(basename "${file}")"
  crc="$(archive_inner_crc "${file}" 2>/dev/null || true)"
  [[ -n "${crc}" ]] || return 1
  suggested="$(dat_suggest_by_crc "${crc}" "${base}" 2>/dev/null || true)"
  [[ -n "${suggested}" ]] || return 1
  printf '%s\n' "${suggested}"
}

# Games/ folders where CD/VHD content must not stay inside zip (MiSTer docs).
_mister_cd_vhd_core_folder() {
  local core="$1"
  case "${core,,}" in
    psx|megacd|saturn|neogeo-cd|cdi|pcecd|tgfx16-cd|pcenginecd|ao486) return 0 ;;
    *) return 1 ;;
  esac
}

# True if zip listing looks like CD/VHD payload (cue/bin/iso/chd/vhd/...).
_archive_zip_has_cd_vhd_payload() {
  local file="$1" listing
  [[ -f "${file}" ]] || return 1
  listing="$(unzip -Z -1 "${file}" 2>/dev/null || unzip -l "${file}" 2>/dev/null || true)"
  [[ -n "${listing}" ]] || return 1
  printf '%s\n' "${listing}" | grep -qiE '\.(cue|bin|iso|img|toc|gdi|chd|vhd|vdi|vmdk)(/|$|\s)'
}

# Return 0 if this placed zip should get an extract offer.
archive_needs_extract_for_mister() {
  local file="$1" core rel
  [[ -f "${file}" ]] || return 1
  case "${file,,}" in
    *.zip) ;;
    *) return 1 ;;
  esac
  # Prefer content inspection (works even if placed under _Inbox)
  if _archive_zip_has_cd_vhd_payload "${file}"; then
    return 0
  fi
  # Fallback: destination under a known CD/VHD core folder
  if [[ "${file}" == "${GAMES_ROOT}/"* ]]; then
    rel="${file#"${GAMES_ROOT}/"}"
    core="${rel%%/*}"
    _mister_cd_vhd_core_folder "${core}" && return 0
  fi
  return 1
}

# Uncompressed payload size from zip listing (last summary line of unzip -l).
_archive_zip_uncompressed_bytes() {
  local file="$1" n
  n="$(unzip -l "${file}" 2>/dev/null | tail -n1 | awk '{print $1}')"
  [[ "${n}" =~ ^[0-9]+$ ]] || n=0
  if (( n < 1 )); then
    n="$(wc -c < "${file}" 2>/dev/null || true)"
    n="${n//[[:space:]]/}"
    [[ "${n}" =~ ^[0-9]+$ ]] || n=0
  fi
  printf '%s' "${n}"
}

# Approx bytes written under dir (KiB * 1024; BusyBox-friendly).
_archive_dir_bytes() {
  local dir="$1" n
  [[ -d "${dir}" ]] || { printf '0'; return 0; }
  n="$(du -sk "${dir}" 2>/dev/null | awk '{print $1}')"
  [[ "${n}" =~ ^[0-9]+$ ]] || n=0
  printf '%s' "$((n * 1024))"
}

# Reject zip entries that would escape dest_dir on extract (zip-slip) or use
# absolute paths / backslashes. Returns 1 if unsafe, 0 if ok/unknown.
_archive_zip_entries_safe() {
  local file="$1" listing e
  listing="$(unzip -Z -1 "${file}" 2>/dev/null || true)"
  [[ -n "${listing}" ]] || return 0
  while IFS= read -r e; do
    [[ -n "${e}" ]] || continue
    e="${e#./}"
    case "${e}" in
      /*|*\\*) return 1 ;;
    esac
    case "/${e}/" in
      */../*) return 1 ;;
    esac
  done <<< "${listing}"
  return 0
}

# Run unzip with download-style byte progress (size / speed / ETA). Cancel = Esc/B.
# Returns 0 ok, 1 fail, 2 cancelled.
_archive_unzip_with_progress() {
  local file="$1" dest_dir="$2" label="$3"
  local total got prev_got=0 speed_ema=0 eta=0 poll_n=0 pid rc=0 instant
  local use_ui=0 created_dest=0 msg

  if ! _archive_zip_entries_safe "${file}"; then
    ui_msgbox "Extract" "Refusing archive with unsafe paths (absolute or ..):"$'\n'"${label}"
    return 1
  fi

  total="$(_archive_zip_uncompressed_bytes "${file}")"
  (( total < 1 )) && total=1

  if [[ "$(type -t ui_dl_progress_paint 2>/dev/null)" == "function" ]]; then
    use_ui=1
  fi

  if [[ ! -d "${dest_dir}" ]]; then
    if ! mkdir -p "${dest_dir}" 2>/dev/null; then
      ui_msgbox "Extract" "Cannot create directory:"$'\n'"${dest_dir}"
      return 1
    fi
    created_dest=1
  fi

  unzip -o "${file}" -d "${dest_dir}" >/dev/null 2>&1 &
  pid=$!

  while kill -0 "${pid}" 2>/dev/null; do
    if (( use_ui )) && ui_user_wants_abort 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
      # Clean up half-extracted output when we created the directory.
      if (( created_dest )); then
        rm -rf "${dest_dir}" 2>/dev/null || true
      fi
      (( use_ui )) && ui_progress_done
      return 2
    fi
    got="$(_archive_dir_bytes "${dest_dir}")"
    [[ "${got}" =~ ^[0-9]+$ ]] || got=0
    (( got > total )) && total="${got}"

    poll_n=$((poll_n + 1))
    if (( poll_n % 2 == 0 )); then
      instant=$((got - prev_got))
      (( instant < 0 )) && instant=0
      if (( speed_ema <= 0 )); then
        speed_ema="${instant}"
      else
        speed_ema=$(( (speed_ema * 3 + instant) / 4 ))
      fi
      prev_got="${got}"
    fi
    if (( speed_ema > 0 && total > got )); then
      eta=$(( (total - got) / speed_ema ))
    else
      eta=0
    fi

    if (( use_ui )); then
      # seeds="-" hides torrent seed/peer line in ui_dl_progress_paint
      ui_dl_progress_paint "Extract" "${got}" "${total}" "${label}" \
        "${speed_ema}" "-" "-" "${eta}" "extracting"
    fi
    sleep 0.5
  done
  wait "${pid}" || rc=$?

  if (( rc != 0 )); then
    if (( created_dest )); then
      rm -rf "${dest_dir}" 2>/dev/null || true
    fi
    if (( use_ui )); then
      ui_progress_done
    fi
    return 1
  fi
  got="$(_archive_dir_bytes "${dest_dir}")"
  [[ "${got}" =~ ^[0-9]+$ ]] || got=0
  (( got > total )) && total="${got}"
  if (( use_ui )); then
    ui_dl_progress_paint "Extract" "${total}" "${total}" "${label}" \
      0 "-" "-" 0 "done"
    ui_progress_done
    ui_drain_keys 2>/dev/null || true
  fi
  return 0
}

# After Place: offer extract for CD/VHD zips into games/<core>/<stem>/, then delete zip.
# Returns 0 if handled (asked / extracted / skipped with message), 1 if not applicable.
offer_extract_placed_archive() {
  local file="$1" base stem dest_dir msg rc unf_bytes
  [[ -f "${file}" ]] || return 1
  archive_needs_extract_for_mister "${file}" || return 1

  if ! command -v unzip >/dev/null 2>&1; then
    ui_msgbox "Extract" \
      "Saved:"$'\n'"${file}"$'\n\n'"CD/VHD zip should be extracted, but unzip is not available."
    return 0
  fi

  base="$(basename "${file}")"
  stem="${base%.*}"
  [[ -n "${stem}" ]] || stem="${base}"
  dest_dir="$(dirname "${file}")/${stem}"

  msg="CD/VHD images must not stay zipped on MiSTer."
  msg+=$'\n\n'"Archive: ${base}"
  msg+=$'\n'"Extract to: ${dest_dir}/"
  msg+=$'\n\n'"Extract and delete the zip?"
  if ! ui_okcancel "Extract" "${msg}"; then
    ui_msgbox "Download" "Saved (zip kept):"$'\n'"${file}"
    return 0
  fi

  unf_bytes="$(_archive_zip_uncompressed_bytes "${file}")"
  if ! require_free_space "$(dirname "${file}")" "${unf_bytes}"; then
    ui_msgbox "Extract" \
      "Not enough free space to extract."$'\n'"Need ~$((unf_bytes / 1048576)) MiB, have $((SPACE_HAVE / 1048576)) MiB."$'\n\n'"Zip kept:"$'\n'"${file}"
    return 0
  fi

  _archive_unzip_with_progress "${file}" "${dest_dir}" "${base}"
  rc=$?
  case "${rc}" in
    0)
      local vfail=0 ef
      if [[ "$(type -t verify_placed_file_against_dat 2>/dev/null)" == "function" ]]; then
        while IFS= read -r ef; do
          [[ -n "${ef}" ]] || continue
          verify_placed_file_against_dat "${ef}" || vfail=1
        done < <(find "${dest_dir}" -type f 2>/dev/null || true)
      fi
      rm -f "${file}" 2>/dev/null || true
      if (( vfail )); then
        ui_msgbox "Extract" \
          "Extracted to:"$'\n'"${dest_dir}/"$'\n\n'"Zip removed, but DAT CRC/size check FAILED for some file(s)."
      else
        ui_msgbox "Extract" \
          "Extracted to:"$'\n'"${dest_dir}/"$'\n\n'"Zip removed."
      fi
      ;;
    2)
      ui_msgbox "Extract" \
        "Cancelled - zip kept."$'\n'"${file}"
      ;;
    *)
      ui_msgbox "Extract" \
        "Extract failed (zip kept)."$'\n'"${file}"$'\n'"Tried: ${dest_dir}/"
      ;;
  esac
  return 0
}

# Resolve full relative target under GAMES_ROOT for a torrent file path.
# Sets: RESOLVE_TARGET (rel), RESOLVE_SOURCE (dat|ext|inbox), RESOLVE_ABS
resolve_download_target() {
  local path="$1"
  local base ext core suggested
  _safe_basename_set "${path}"
  base="${SAFE_BASENAME_RESULT}"
  RESOLVE_TARGET=""
  RESOLVE_SOURCE=""
  RESOLVE_ABS=""

  suggested="$(dat_suggest_for_basename "${base}" 2>/dev/null || true)"
  if [[ -n "${suggested}" ]]; then
    RESOLVE_TARGET="${suggested}"
    RESOLVE_SOURCE="dat"
  else
    ext="${base##*.}"
    if [[ "${base}" == *.* ]] && core="$(ext_to_core "${ext}")"; then
      RESOLVE_TARGET="${core}/${base}"
      RESOLVE_SOURCE="ext"
    else
      RESOLVE_TARGET="_Inbox/${base}"
      RESOLVE_SOURCE="inbox"
    fi
  fi
  if _safe_relpath_set "${RESOLVE_TARGET}"; then
    RESOLVE_TARGET="${SAFE_RELPATH_RESULT}"
  else
    RESOLVE_TARGET="_Inbox/${base}"
    RESOLVE_SOURCE="inbox"
  fi
  RESOLVE_ABS="${GAMES_ROOT}/${RESOLVE_TARGET}"
  printf '%s\n' "${RESOLVE_TARGET}"
}

manual_core_for() {
  local path="$1"
  local base core
  _safe_basename_set "${path}"
  base="${SAFE_BASENAME_RESULT}"
  echo
  log "File: ${path}"
  if [[ -f "${CORES_FILE}" ]]; then
    log "Common cores (or type any folder under games/):"
    head -n 40 "${CORES_FILE}" | paste - - - - 2>/dev/null || cat "${CORES_FILE}"
  fi
  read -r -p "Core folder [NES]: " core
  core="${core:-NES}"
  printf '%s/%s\n' "${core}" "${base}"
}

map_queue() {
  ensure_dirs
  [[ -f "${QUEUE_FILE}" ]] || die "queue empty"
  local tmp
  tmp="$(mktemp)"
  local header
  header="$(head -n1 "${QUEUE_FILE}")"
  printf '%s\n' "${header}" > "${tmp}"

  local hash idx size path target base suggested ans
  while IFS=$'\t' read -r hash idx size path target; do
    [[ "${hash}" == "hash" ]] && continue
    [[ -n "${hash}" ]] || continue
    if [[ -n "${target}" ]]; then
      printf '%s\t%s\t%s\t%s\t%s\n' "${hash}" "${idx}" "${size}" "${path}" "${target}" >> "${tmp}"
      continue
    fi
    _safe_basename_set "${path}"
    base="${SAFE_BASENAME_RESULT}"
    suggested="$(dat_suggest_for_basename "${base}" || true)"
    if [[ -z "${suggested}" ]]; then
      resolve_download_target "${path}" >/dev/null || true
      suggested="${RESOLVE_TARGET}"
    fi
    if [[ -n "${suggested}" ]]; then
      log "suggest: ${base} ? ${suggested}"
      read -r -p "Accept? [Y/n/edit]: " ans || true
      ans="${ans:-Y}"
      case "${ans}" in
        n|N) target="$(manual_core_for "${path}")" ;;
        e|E|edit|EDIT)
          read -r -p "target relative to games/: " target
          ;;
        *) target="${suggested}" ;;
      esac
    else
      warn "no DAT/ext hit for ${base}"
      target="$(manual_core_for "${path}")"
    fi
    if ! target="$(safe_relpath "${target}" 2>/dev/null)"; then
      warn "unsafe target for ${path}: ${target}"
      target=""
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "${hash}" "${idx}" "${size}" "${path}" "${target}" >> "${tmp}"
  done < "${QUEUE_FILE}"

  mv "${tmp}" "${QUEUE_FILE}"
  log "targets saved in ${QUEUE_FILE}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  map_queue
fi
