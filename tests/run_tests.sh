#!/usr/bin/env bash
# Dependency-free test suite (bash + coreutils). Run: bash tests/run_tests.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${ROOT}/Scripts/.config/mister_rom_downloader"

# shellcheck source=/dev/null
source "${APP}/lib/common.sh"
# shellcheck source=/dev/null
source "${APP}/lib/fetch_meta.sh"
# shellcheck source=/dev/null
source "${APP}/lib/map_targets.sh"
# shellcheck source=/dev/null
source "${APP}/lib/build_catalog.sh"
# shellcheck source=/dev/null
source "${APP}/lib/dat_sources.sh"
# shellcheck source=/dev/null
source "${APP}/lib/download.sh"
# shellcheck source=/dev/null
source "${APP}/lib/ui.sh"
# shellcheck source=/dev/null
source "${APP}/lib/search_ui.sh"
# shellcheck source=/dev/null
source "${APP}/lib/space_ui.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# Keep every test away from the real app data.
APP_DIR="${TMP}/app"
APP_LOCK_DIR="${APP_DIR}/.lock"
MAGNETS_DIR="${TMP}/magnets"
META_DIR="${TMP}/meta"
CATALOG_DIR="${TMP}/catalog"
SELECTION_DIR="${TMP}/selection"
INBOX_DIR="${TMP}/inbox"
DATS_DIR="${TMP}/dats"
QUEUE_FILE="${SELECTION_DIR}/queue.tsv"
GAMES_ROOT="${TMP}/games"
DAT_SOURCES_CONF="${TMP}/dat_sources.conf"
mkdir -p "${APP_DIR}" "${MAGNETS_DIR}" "${META_DIR}" "${CATALOG_DIR}" \
  "${SELECTION_DIR}" "${INBOX_DIR}" "${DATS_DIR}" "${GAMES_ROOT}"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1" >&2; }

assert_eq() {
  local desc="$1" got="$2" want="$3"
  if [[ "${got}" == "${want}" ]]; then pass; else fail "${desc}: got '${got}', want '${want}'"; fi
}

assert_fails() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "${desc}: expected failure"; else pass; fi
}

assert_ok() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass; else fail "${desc}: expected success"; fi
}

# --- 1. Path safety ---------------------------------------------------------
assert_eq "safe_relpath normalizes ./" "$(safe_relpath './NES/Game (USA).zip')" "NES/Game (USA).zip"
assert_eq "safe_relpath collapses //" "$(safe_relpath 'NES//Game.zip')" "NES/Game.zip"
assert_fails "safe_relpath rejects parent traversal" safe_relpath '../evil'
assert_fails "safe_relpath rejects embedded traversal" safe_relpath 'NES/../../evil'
assert_fails "safe_relpath rejects absolute path" safe_relpath '/etc/passwd'
assert_fails "safe_relpath rejects backslash" safe_relpath 'NES\..\evil'
assert_fails "safe_relpath rejects empty" safe_relpath ''
assert_fails "safe_relpath rejects tab/newline" safe_relpath $'NES/evil\tname'
assert_eq "safe_under_root joins" "$(safe_under_root /games 'NES/x.zip')" "/games/NES/x.zip"
assert_fails "safe_under_root rejects traversal" safe_under_root /games '../x'

# --- 2. Magnet hashes -------------------------------------------------------
HEX_LOWER="0123456789abcdef0123456789abcdef01234567"
assert_eq "magnet_hash hex lower" "$(magnet_hash "magnet:?xt=urn:btih:${HEX_LOWER}&dn=x")" "${HEX_LOWER}"
assert_eq "magnet_hash hex upper lowercased" "$(magnet_hash "magnet:?xt=urn:btih:${HEX_LOWER^^}&dn=x")" "${HEX_LOWER}"
assert_eq "magnet_hash base32" "$(magnet_hash 'magnet:?xt=urn:btih:VGMT4NSHA2AWVOR6EVYXQUGCNSONBWE5&dn=x')" \
  "a9993e364706816aba3e25717850c26c9cd0d89d"
assert_fails "magnet_hash rejects garbage" magnet_hash 'magnet:?xt=urn:btih:zzzz&dn=x'
assert_fails "magnet_hash rejects missing xt" magnet_hash 'magnet:?dn=x'
assert_eq "base32_to_hex" "$(base32_to_hex 'MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U')" \
  "6162636465666768696a6b6c6d6e6f7071727374"

# --- 3. URL helpers ---------------------------------------------------------
assert_eq "urlencode" "$(urlencode 'a b&c/d')" "a%20b%26c%2Fd"
assert_eq "urldecode" "$(printf '%s' 'a%20b%26c%2Fd' | urldecode)" "a b&c/d"

# --- 4. Torrent infohash verification --------------------------------------
INFO='d6:lengthi3e4:name4:test12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaae'
TORRENT="${TMP}/t.torrent"
printf 'd8:announce13:http://t/a/xx4:info%se' "${INFO}" > "${TORRENT}"
EXPECTED="$(printf '%s' "${INFO}" | sha1sum | awk '{print $1}')"
assert_eq "torrent_infohash" "$(torrent_infohash "${TORRENT}")" "${EXPECTED}"
assert_ok "torrent_infohash_matches accepts right hash" torrent_infohash_matches "${TORRENT}" "${EXPECTED}"
assert_fails "torrent_infohash_matches rejects wrong hash" torrent_infohash_matches "${TORRENT}" "${HEX_LOWER}"
assert_ok "torrent_infohash_matches accepts non-infohash key" torrent_infohash_matches "${TORRENT}" "mypack"

# Pure-BusyBox fallback (od+awk+sha1sum), if tools exist.
if command -v od >/dev/null 2>&1 && command -v sha1sum >/dev/null 2>&1; then
  RANGE="$(_torrent_info_range_awk "${TORRENT}" 2>/dev/null || true)"
  if [[ -n "${RANGE}" ]]; then
    read -r ST LN <<< "${RANGE}"
    GOT_AWK="$(tail -c +$((ST + 1)) "${TORRENT}" | head -c "${LN}" | sha1sum | awk '{print $1}')"
    assert_eq "awk infohash range fallback" "${GOT_AWK}" "${EXPECTED}"
  fi
fi
assert_ok "torrent_meta_usable accepts real torrent" torrent_meta_usable "${TORRENT}"
printf 'd4:infod6:lengthi1eee' > "${TMP}/stub.torrent"
assert_fails "torrent_meta_usable rejects metadata without pieces" torrent_meta_usable "${TMP}/stub.torrent"
printf 'dynamic metainfo 4:info 6:pieces' > "${TMP}/dyn.torrent"
assert_fails "torrent_meta_usable rejects dynamic metainfo stub" torrent_meta_usable "${TMP}/dyn.torrent"

# --- 5. DAT index lookup ----------------------------------------------------
cat > "${DATS_DIR}/test.dat" <<'DAT'
<?xml version="1.0"?>
<datafile>
  <header><name>Test</name></header>
  <game name="Super Mario Bros. (USA)">
    <description>Test</description>
    <rom name="Super Mario Bros. (USA).nes" size="40976" crc="3337EC46"/>
  </game>
  <game name="Games/PSX/Final Fantasy VII (USA).chd">
    <rom name="Final Fantasy VII (USA).chd" size="1234" crc="abcdef12"/>
  </game>
  <machine name="MiSTer_Console">
    <rom name="games\Arcadia\1 Arcadia\1 USA\3D Bowling (USA, Europe).bin" size="4096" crc="f3c08e19"/>
  </machine>
</datafile>
DAT
cat > "${DAT_SOURCES_CONF}" <<'CONF'
[test]
enabled=1
local=test.dat
CONF
assert_eq "DAT name -> NES path" \
  "$(dat_suggest_for_basename 'Super Mario Bros. (USA).nes')" \
  "Super Mario Bros. (USA)/Super Mario Bros. (USA).nes"
assert_eq "DAT archive stem -> path keeps archive name" \
  "$(dat_suggest_for_basename 'Super Mario Bros. (USA).zip')" \
  "Super Mario Bros. (USA)/Super Mario Bros. (USA).zip"
assert_eq "DAT CRC -> path (case-insensitive)" \
  "$(dat_suggest_by_crc '3337ec46' 'out.nes')" \
  "Super Mario Bros. (USA)/out.nes"
assert_ok "DAT name bucket indexes were created" \
  bash -c 'find "$1" -maxdepth 1 -name ".idx_test.dat.name.*.tsv" -size +0c | grep -q .' _ "${DATS_DIR}"
assert_ok "DAT CRC bucket indexes were created" \
  bash -c 'find "$1" -maxdepth 1 -name ".idx_test.dat.crc.*.tsv" -size +0c | grep -q .' _ "${DATS_DIR}"
assert_eq "DAT slash game name -> nested path" \
  "$(dat_suggest_for_basename 'Final Fantasy VII (USA).chd')" \
  "PSX/Final Fantasy VII (USA).chd"
assert_eq "DAT CRC -> path for slash game" \
  "$(dat_suggest_by_crc 'abcdef12' 'x.chd')" \
  "PSX/x.chd"
assert_fails "DAT target rejects traversal" _dat_format_target base '../../etc/passwd' ''
assert_fails "DAT target rejects absolute" _dat_format_target base '/etc/passwd' ''
assert_eq "DAT path-in-rom-name (MiSTer Organize) -> basename lookup" \
  "$(dat_suggest_for_basename '3D Bowling (USA, Europe).bin')" \
  "Arcadia/1 Arcadia/1 USA/3D Bowling (USA, Europe).bin"
assert_eq "DAT expected meta for path-in-rom-name" \
  "$(dat_expected_meta_for_basename '3D Bowling (USA, Europe).bin')" \
  $'f3c08e19\t4096\tMiSTer_Console'
# Change the DAT (size changes, so the stamp changes) and ensure index rebuilds.
cat >> "${DATS_DIR}/test.dat" <<'DAT'
<game name="Newly Added Game">
  <rom name="Newly Added Game.gb" size="1" crc="0000beef"/>
</game>
DAT
assert_eq "DAT index rebuilt after DAT change" \
  "$(dat_suggest_for_basename 'Newly Added Game.gb')" \
  "Newly Added Game/Newly Added Game.gb"

# --- 6. Archive safety (zip-slip) ------------------------------------------
if command -v python3 >/dev/null 2>&1; then
  python3 - "${TMP}" <<'PY'
import sys, zipfile, os
tmp = sys.argv[1]
with zipfile.ZipFile(os.path.join(tmp, "bad.zip"), "w") as z:
    z.writestr("../evil.txt", "x")
with zipfile.ZipFile(os.path.join(tmp, "abs.zip"), "w") as z:
    z.writestr("/evil.txt", "x")
with zipfile.ZipFile(os.path.join(tmp, "good.zip"), "w") as z:
    z.writestr("dir/file.bin", "ok")
PY
  if command -v unzip >/dev/null 2>&1; then
    assert_fails "zip-slip ../ rejected" _archive_zip_entries_safe "${TMP}/bad.zip"
    assert_fails "zip-slip absolute rejected" _archive_zip_entries_safe "${TMP}/abs.zip"
    assert_ok "safe zip accepted" _archive_zip_entries_safe "${TMP}/good.zip"
  fi
fi

# --- 7. Atomic catalog rebuild ---------------------------------------------
printf '%s\n' "${CATALOG_HEADER}" > "${CATALOG_DIR}/aaa.tsv"
printf 'h1\t1\t10\tNES/A.nes\n' >> "${CATALOG_DIR}/aaa.tsv"
printf '%s\n' "${CATALOG_HEADER}" > "${CATALOG_DIR}/bbb.tsv"
printf 'h2\t2\t20\tSNES/B.sfc\n' >> "${CATALOG_DIR}/bbb.tsv"
printf '%s\n' "${CATALOG_HEADER}" > "${CATALOG_DIR}/all.tsv"
UI_ACTIVE=0
assert_ok "rebuild_all_tsv_from_shards" rebuild_all_tsv_from_shards
assert_eq "all.tsv row count" "$(wc -l < "${CATALOG_DIR}/all.tsv" | tr -d '[:space:]')" "3"
assert_ok "all.tsv contains shard row" grep -q $'^h2\t2\t20\tSNES/B.sfc$' "${CATALOG_DIR}/all.tsv"
assert_eq "no temp all.tsv left" "$(find "${CATALOG_DIR}" -maxdepth 1 -name '.all.tsv.tmp.*' | wc -l | tr -d '[:space:]')" "0"

# --- 8. Single-instance lock ------------------------------------------------
assert_ok "lock acquired" app_lock_acquire
assert_fails "second instance cannot acquire lock" bash -c \
  "source '${APP}/lib/common.sh'; APP_LOCK_DIR='${APP_LOCK_DIR}'; app_lock_acquire"
app_lock_release
assert_ok "lock reacquired after release" app_lock_acquire
app_lock_release

# --- 9. Download path validation -------------------------------------------
assert_fails "download_one_rom rejects ../ path" \
  download_one_rom "${HEX_LOWER}" 1 10 '../evil' ''
assert_fails "download_one_rom rejects ../ target" \
  download_one_rom "${HEX_LOWER}" 1 10 'NES/a.nes' '../evil'

# --- 10. DAT verification and log rotation ---------------------------------
cat >> "${DATS_DIR}/test.dat" <<'DAT'
<game name="CRC Test">
  <rom name="crc_test.bin" size="9" crc="cbf43926"/>
</game>
DAT
printf '123456789' > "${TMP}/crc_test.bin"
assert_eq "DAT expected meta exposes crc+size" \
  "$(dat_expected_meta_for_basename 'crc_test.bin')" \
  $'cbf43926\t9\tCRC Test'
assert_ok "DAT verify accepts matching file" verify_placed_file_against_dat "${TMP}/crc_test.bin"
if command -v python3 >/dev/null 2>&1; then
  # Same basename as DAT entry, same size, different content -> CRC mismatch.
  mkdir -p "${TMP}/badname"
  printf '123456780' > "${TMP}/badname/crc_test.bin"
  assert_fails "DAT verify rejects CRC mismatch" \
    verify_placed_file_against_dat "${TMP}/badname/crc_test.bin"
fi
mkdir -p "${TMP}/badname2"
printf '1234' > "${TMP}/badname2/crc_test.bin"
assert_fails "DAT verify rejects size mismatch" \
  verify_placed_file_against_dat "${TMP}/badname2/crc_test.bin"
printf 'unknown' > "${TMP}/no_such_dat_entry.bin"
assert_ok "DAT verify skips unknown file" \
  verify_placed_file_against_dat "${TMP}/no_such_dat_entry.bin"

# --- 10b. Performance helpers (caches / single-pass indexes / log parse) ----
# DAT enabled-list cache must pick up dat_set toggles immediately.
dat_set test enabled 0
dat_enabled_files_fill
assert_eq "disabled DAT source cache invalidated" "${#DAT_ENABLED_FILES[@]}" "0"
dat_set test enabled 1
dat_enabled_files_fill
assert_eq "re-enabled DAT source cache invalidated" "${#DAT_ENABLED_FILES[@]}" "1"
assert_eq "re-enabled DAT source works" \
  "$(dat_suggest_for_basename 'Super Mario Bros. (USA).nes')" \
  "Super Mario Bros. (USA)/Super Mario Bros. (USA).nes"

# _source_meta_key_into (subshell-free) agrees with source_meta_key.
MAG="${TMP}/m1.magnet"
printf '# comment\n\nmagnet:?xt=urn:btih:%s&dn=x\n' "${HEX_LOWER^^}" > "${MAG}"
assert_eq "source_meta_key magnet" "$(source_meta_key "${MAG}" torrent)" "${HEX_LOWER}"
_source_meta_key_into "${MAG}" torrent
assert_eq "source_meta_key_into magnet" "${SOURCE_META_KEY}" "${HEX_LOWER}"
MAG_PLAIN="${TMP}/Plain.Name.MAGNET"
printf 'not a magnet\n' > "${MAG_PLAIN}"
assert_eq "source_meta_key basename fallback" "$(source_meta_key "${MAG_PLAIN}" torrent)" "plain.name"
assert_eq "read_magnet_uri skips comments" "$(read_magnet_uri "${MAG}")" \
  "magnet:?xt=urn:btih:${HEX_LOWER^^}&dn=x"

# Torrent meta check handles NUL bytes in real piece data and stubs.
printf 'd4:info6:pieces\0\0binary' > "${TMP}/nul.torrent"
assert_ok "torrent_meta_usable accepts binary torrent" torrent_meta_usable "${TMP}/nul.torrent"

# aria2 log parser: CR-separated lines, last progress line wins.
ARLOG="${TMP}/aria.log"
printf 'noise\r[#abc 10MiB/20MiB(50%%) CN:4 SD:2 DL:1.5MiB ETA:1m2s]\r[#abc 11MiB/20MiB(55%%) CN:5 SD:3 DL:2MiB ETA:45s]\n' > "${ARLOG}"
DL_GOT=0 DL_TOTAL=0
_dl_parse_aria_log "${ARLOG}" 0 0
assert_eq "aria parse got bytes" "${DL_GOT}" "11534336"
assert_eq "aria parse total bytes" "${DL_TOTAL}" "20971520"
assert_eq "aria parse speed" "${DL_SPEED}" "2097152"
assert_eq "aria parse seeds" "${DL_SEEDS}" "3"
assert_eq "aria parse peers" "${DL_PEERS}" "5"
assert_eq "aria parse eta" "${DL_ETA}" "45"
assert_eq "aria parse status" "${DL_STATUS}" "downloading"
: > "${TMP}/empty.log"
_dl_parse_aria_log "${TMP}/empty.log" 123 456
assert_eq "aria parse fallback got" "${DL_GOT}" "123"
assert_eq "aria parse fallback status" "${DL_STATUS}" "connecting"

# Single-pass folder index rebuild: labels sorted, counts from .cnt or counted.
IDX_CAT="${TMP}/cat_idx"
mkdir -p "${IDX_CAT}"
printf '%s\n' "${CATALOG_HEADER}" > "${IDX_CAT}/ddd.tsv"
printf 'ddd\t1\t10\tNo-Intro/NES/A.nes\nddd\t2\t11\tNo-Intro/NES/B.nes\n' >> "${IDX_CAT}/ddd.tsv"
printf '%s\n' "${CATALOG_HEADER}" > "${IDX_CAT}/eee.tsv"
printf 'eee\t1\t20\tPSX/C.chd\n' >> "${IDX_CAT}/eee.tsv"
printf '1\n' > "${IDX_CAT}/eee.cnt"
CATALOG_DIR_SAVE="${CATALOG_DIR}"
CATALOG_DIR="${IDX_CAT}"
assert_ok "rebuild_folders_idx single pass" rebuild_folders_idx
assert_eq "folders.idx rows sorted by label" \
  "$(cat "${IDX_CAT}/folders.idx")" \
  $'ddd\tNES\t2\neee\tPSX\t1'
assert_eq "folders.idx fills missing .cnt" "$(cat "${IDX_CAT}/ddd.cnt" 2>/dev/null)" "2"
CATALOG_DIR="${CATALOG_DIR_SAVE}"

BIGLOG="${TMP}/big.log"
head -c 2000 /dev/zero 2>/dev/null | tr '\0' 'x' > "${BIGLOG}" || printf '%02000d' 0 > "${BIGLOG}"
rotate_log_if_big "${BIGLOG}" 1000
assert_ok "oversized log rotated to .1" test -s "${BIGLOG}.1"
assert_ok "old log replaced by fresh file" test ! -s "${BIGLOG}"

# --- 11. UI helpers / empty states -----------------------------------------
UI_INPUT_MODE="keyboard"
assert_eq "search empty message: filter (keyboard)" \
  "$(search_empty_message 'mario' 10 keyboard)" \
  'No matches for "mario".  Press F=Filter, D=Discard.'
assert_eq "search empty message: filter (pad)" \
  "$(search_empty_message 'mario' 10 pad)" \
  'No matches for "mario".  Use Filter / Discard buttons.'
assert_eq "search empty message: empty catalog" \
  "$(search_empty_message '' 0 keyboard)" \
  'No torrents in catalog.  Use Torrent Files - Update Metadata.'

BROWSE_SHORT="$(search_browse_row_text 'A.nes' 512 30)"
assert_eq "browse row fits width (short)" "${#BROWSE_SHORT}" "30"
assert_eq "browse row name column" "${BROWSE_SHORT:0:6}" " A.nes"
assert_eq "browse row size column" "${BROWSE_SHORT: -5}" "512 B"
BROWSE_LONG="$(search_browse_row_text 'A Very Long ROM File Name That Overflows (USA) (Rev 1).zip' 1048576 40)"
assert_eq "browse row fits width (long)" "${#BROWSE_LONG}" "40"
assert_eq "browse row keeps tail+extension" "${BROWSE_LONG:0:3}" "..."
assert_eq "browse row long keeps .zip before size" "${BROWSE_LONG: -14:4}" ".zip"
assert_eq "browse row long size" "${BROWSE_LONG: -8}" "1.00 MiB"
BROWSE_MARQ="$(search_browse_row_text 'A Very Long ROM File Name That Overflows (USA) (Rev 1).zip' 1048576 40 4)"
assert_eq "browse marquee fits width" "${#BROWSE_MARQ}" "40"
assert_eq "browse marquee scrolls left" "${BROWSE_MARQ:0:4}" "ery "
assert_eq "browse marquee keeps size" "${BROWSE_MARQ: -8}" "1.00 MiB"

SP_NAME=("Super Long Directory Name (USA) (Rev 1).zip")
SP_BYTES=(1048576)
SP_ISDIR=(0)
SP_TOTAL=2097152
SPACE_ROW="$(space_row_text 0 50)"
assert_eq "space row fits width" "${#SPACE_ROW}" "50"
assert_eq "space row keeps name tail" "${SPACE_ROW: -4}" ".zip"
assert_eq "space row truncated with ellipsis" "${SPACE_ROW:37:3}" "..."
SP_NAME=("file.bin")
SP_BYTES=(524288)
SP_ISDIR=(0)
SP_TOTAL=1048576
SPACE_SMALL_ROW="$(space_row_text 0 50)"
if [[ "${SPACE_SMALL_ROW}" == *"512K"* ]]; then pass; else fail "space row shows KiB for <1M entries"; fi

assert_eq "browse hint fits 80 cols (keyboard)" \
  "$(UI_INPUT_MODE=keyboard; H="$(ui_hint_browse)"; (( ${#H} <= 72 )) && printf ok || printf '%s' "${#H}")" "ok"
assert_eq "browse hint fits 80 cols (pad)" \
  "$(UI_INPUT_MODE=pad; H="$(ui_hint_browse)"; (( ${#H} <= 72 )) && printf ok || printf '%s' "${#H}")" "ok"
assert_eq "space hint fits 80 cols (keyboard)" \
  "$(UI_INPUT_MODE=keyboard; H="$(space_hint_footer)"; (( ${#H} <= 72 )) && printf ok || printf '%s' "${#H}")" "ok"
assert_eq "space hint fits 80 cols (pad)" \
  "$(UI_INPUT_MODE=pad; H="$(space_hint_footer)"; (( ${#H} <= 72 )) && printf ok || printf '%s' "${#H}")" "ok"

# --- 12. Repaint / no-fork UI helpers ---------------------------------------
ui_fit_var FIT_OUT 5 "abcdef"
assert_eq "ui_fit_var truncates with ellipsis" "${FIT_OUT}" "ab..."
ui_fit_var FIT_OUT 5 "abc"
assert_eq "ui_fit_var keeps short string" "${FIT_OUT}" "abc"
ui_spaces_var SP_OUT 4
assert_eq "ui_spaces_var pads" "${SP_OUT}" "    "
HL_OUT="$(UI_H='#'; ui_hline_var H_OUT 3; printf '%s' "${H_OUT}")"
assert_eq "ui_hline_var repeats glyph" "${HL_OUT}" "###"

ui_fmt_bytes_var FMT_OUT 0
assert_eq "ui_fmt_bytes_var bytes" "${FMT_OUT}" "0 B"
ui_fmt_bytes_var FMT_OUT 1536
assert_eq "ui_fmt_bytes_var KiB rounding" "${FMT_OUT}" "1.5 KiB"
ui_fmt_bytes_var FMT_OUT 1048576
assert_eq "ui_fmt_bytes_var MiB rounding" "${FMT_OUT}" "1.00 MiB"
ui_fmt_speed_var FMT_OUT 1048576
assert_eq "ui_fmt_speed_var MiB" "${FMT_OUT}" "1.00 MiB/s"
assert_eq "ui_fmt_speed wrapper" "$(ui_fmt_speed 1048576)" "1.00 MiB/s"
ui_latin_key_var LAT_OUT "A"
assert_eq "ui_latin_key_var lowers ASCII" "${LAT_OUT}" "a"
CYR_A=$'\320\260'
ui_latin_key_var LAT_OUT "${CYR_A}"
assert_eq "ui_latin_key_var maps RU layout hotkey" "${LAT_OUT}" "f"
UI_KEY_PUSHBACK="DOWN"; UI_POLL_KEY=""
if ui_poll_key && [[ "${UI_POLL_KEY}" == "DOWN" && -z "${UI_KEY_PUSHBACK}" ]]; then
  pass
else
  fail "ui_poll_key consumes one-slot pushback"
fi
SP_ROOT="/media/fat"
SP_PARENT="/media/fat/games/NES"
space_breadcrumb_var BC_OUT
assert_eq "space breadcrumb no-fork" "${BC_OUT}" "fat / games / NES"
SP_PARENT="/media/fat"
space_breadcrumb_var BC_OUT
assert_eq "space breadcrumb root" "${BC_OUT}" "fat"

# Entering a menu over an existing desktop must still request a full paint
# (soft-drawing leaves remnants when panel geometry differs).
MENU_PAINT="$(
  (
    UI_DESKTOP_READY=1; UI_NEED_DESKTOP=0; UI_NEED_REPAINT=0
    UI_COLS=80; UI_ROWS=24; UI_INPUT_MODE=keyboard; UI_BUF=""
    ui_paint_desktop() { printf 'P'; }
    ui_chrome() { :; }
    ui_box() { :; }
    ui_draw_item_row() { :; }
    ui_buf_reset() { :; }
    ui_buf_flush() { :; }
    ui_check_resize() { return 1; }
    ui_read_key() { printf 'ESC'; }
    ui_hints_need_refresh() { return 1; }
    ui_hints_ack() { :; }
    ui_hint_nav() { printf 'nav'; }
    ui_fit_var() { printf -v "$1" '%s' "${3:-}"; }
    ui_setup_menu "H" "F" "T" "A|Alpha|x"
  )
)"
assert_eq "menu entry forces full repaint" "${MENU_PAINT}" "P"

# --- Summary ----------------------------------------------------------------
printf 'tests: %d passed, %d failed\n' "${PASS}" "${FAIL}"
(( FAIL == 0 ))
