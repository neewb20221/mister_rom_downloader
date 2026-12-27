#!/usr/bin/env bash
# Build a clean, installable release archive:
#   - only tracked project files (no local meta/catalog/magnets/staging junk)
#   - LF line endings for all text files (SD card friendly)
#   - executable bits on scripts and bundled aria2c
#   - aria2c verified against the pinned SHA-256
#   - SHA256SUMS generated inside the archive
# Usage: bash tools/build_release.sh [output-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-${ROOT}/dist}"
APP_REL="Scripts/.config/mister_rom_downloader"
VERSION="$(tr -d '[:space:]' < "${ROOT}/${APP_REL}/VERSION")"
NAME="mister_rom_downloader-${VERSION}"
STAGE="${OUT_DIR}/${NAME}"

is_text_file() {
  case "$1" in
    *.gz|*.jpg|*.jpeg|*.png|*.zip|*.tar|*/aria2c) return 1 ;;
  esac
  return 0
}

cd "${ROOT}"
rm -rf "${STAGE}" "${OUT_DIR}/${NAME}.zip" "${OUT_DIR}/${NAME}.tar.gz" \
  "${OUT_DIR}/${NAME}.tar.gz.sha256" "${OUT_DIR}/${NAME}.zip.sha256"
mkdir -p "${STAGE}"

# 1) Collect tracked files (fall back to a whitelist outside git).
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  while IFS= read -r -d '' f; do
    mkdir -p "${STAGE}/$(dirname "${f}")"
    cp -p "${f}" "${STAGE}/${f}"
  done < <(git ls-files -z --cached --others --exclude-standard)
else
  cp -p README.md LICENSE THIRD_PARTY_NOTICES.md .editorconfig "${STAGE}/"
  mkdir -p "${STAGE}/Scripts"
  cp -pR Scripts/. "${STAGE}/Scripts/"
fi

# 2) Verify bundled aria2c checksum before shipping.
(
  cd "${STAGE}/${APP_REL}/bin"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c aria2c.sha256
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -c aria2c.sha256
  else
    echo "warning: no sha256 tool; skipped aria2c checksum verification" >&2
  fi
)

# 3) Normalize text files to LF.
while IFS= read -r -d '' f; do
  rel="${f#"${STAGE}/"}"
  is_text_file "${rel}" || continue
  if LC_ALL=C grep -q $'\r' "${f}" 2>/dev/null; then
    tr -d '\r' < "${f}" > "${f}.lf.tmp"
    mv -f "${f}.lf.tmp" "${f}"
  fi
done < <(find "${STAGE}" -type f -print0)

# 4) Executable bits: launcher + app entry + libs + tools + tests + aria2c.
chmod 0755 "${STAGE}/Scripts/MiSTer_ROM_downloader.sh"
chmod 0755 "${STAGE}/${APP_REL}/mister_rom_downloader.sh"
chmod 0755 "${STAGE}/${APP_REL}/lib/"*.sh
chmod 0755 "${STAGE}/tools/"*.sh "${STAGE}/tests/"*.sh 2>/dev/null || true
chmod 0755 "${STAGE}/${APP_REL}/bin/aria2c"
chmod 0644 "${STAGE}/README.md" "${STAGE}/LICENSE" "${STAGE}/THIRD_PARTY_NOTICES.md" \
  "${STAGE}/.editorconfig" "${STAGE}/.gitignore" "${STAGE}/.gitattributes" 2>/dev/null || true

# 5) Checksums manifest inside the archive.
(
  cd "${STAGE}"
  find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z \
    | xargs -0 sha256sum > SHA256SUMS
)

# 6) Pack.
if command -v zip >/dev/null 2>&1; then
  (cd "${OUT_DIR}" && zip -qr "${NAME}.zip" "${NAME}")
  ARTIFACT="${OUT_DIR}/${NAME}.zip"
else
  (cd "${OUT_DIR}" && tar -czf "${NAME}.tar.gz" "${NAME}")
  ARTIFACT="${OUT_DIR}/${NAME}.tar.gz"
fi
( cd "${OUT_DIR}" && sha256sum "$(basename "${ARTIFACT}")" > "$(basename "${ARTIFACT}").sha256" )

echo "Built: ${ARTIFACT}"
cat "${ARTIFACT}.sha256"
