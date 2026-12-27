# MiSTer ROM downloader

<p>
  <a href="assets/1.jpg"><img src="assets/1.jpg" alt="Setup Menu" width="180"></a>
  <a href="assets/2.jpg"><img src="assets/2.jpg" alt="Search and filter" width="180"></a>
  <a href="assets/3.jpg"><img src="assets/3.jpg" alt="Download progress" width="180"></a>
  <a href="assets/4.jpg"><img src="assets/4.jpg" alt="Space Analyzer" width="180"></a>
</p>

MiSTer script: drop magnet / `.torrent` files → searchable ROM list → download into `/games` (DAT or manual mapping). Download-only (no seeding).

Version: see `Scripts/.config/mister_rom_downloader/VERSION`

## Install

### Release archive (recommended)

1. Download `mister_rom_downloader-<version>.zip` and its `.sha256` from Releases
   (or build one locally: `bash tools/build_release.sh`).
2. Verify the archive: `sha256sum -c mister_rom_downloader-<version>.zip.sha256`.
3. Extract it on your computer and verify the files inside:
   `cd mister_rom_downloader-<version> && sha256sum -c SHA256SUMS`.
4. Copy the `Scripts/` folder from the archive to the SD card root (`/media/fat/`):

```
/media/fat/Scripts/MiSTer_ROM_downloader.sh
/media/fat/Scripts/.config/mister_rom_downloader/
```

### From the git checkout

Copy `Scripts/` to the SD root. Keep files in LF line endings (see
`.editorconfig`); `tools/build_release.sh` normalizes LF and executable bits
automatically. The launcher also runs `chmod +x` on the main script, libs and
bundled `aria2c` as a fallback.

Menu: **Scripts → MiSTer_ROM_downloader** (same `MiSTer_*` naming style as other scripts).

### Requirements

- Linux/BusyBox environment of MiSTer (bash 4+, standard coreutils/BusyBox applets).
- `unzip` for CD/VHD archive extraction (optional, but extraction is skipped without it).
- `python3` optional: faster torrent infohash verification and streaming CRC32
  lookup. Without it, infohash verification falls back to `od` + `awk` + `sha1sum`.
- Network access over HTTPS to DAT sources and torrent caches; plain `http://`
  DAT URLs are refused unless `MISTER_ALLOW_HTTP=1` is set explicitly.

## First run

1. Put your own `*.magnet` / `*.torrent` files into `magnets/` (see that folder’s README).
2. **Torrent Files → Update metadata** to fetch torrent file lists.
3. Optionally **DAT Files → Update** (defaults point at [MiSTer Organize](https://github.com/MiSTerOrganize/MiSTer_Organize) DatRoot).
4. **Search** to find and download into `/media/fat/games`.

Bundled `bin/aria2c` is a static armv7 build for MiSTer (see `bin/README.md`).

## Layout

```
Scripts/
  MiSTer_ROM_downloader.sh          # launcher
  .config/mister_rom_downloader/
    VERSION
    mister_rom_downloader.sh
    lib/                            # TUI + logic
    bin/aria2c
    fonts/
    config.env
    aria2.conf
    dat_sources.defaults.conf       # shipped DAT source list
    magnets/                        # you add magnets/torrents here
    meta/                           # local metadata cache
    catalog/                        # local search index
    dats/                           # local DAT cache
    inbox/  selection/              # runtime
```

## Support

If the tool helps you, donations are welcome:

- [DonatePay](https://donatepay.ru/don/neewb20221)

<img src="assets/donate_qr.png" alt="Donate QR" width="120">

## Safety, privacy and troubleshooting

- Downloaded `.torrent` files are verified against the requested infohash
  (SHA-1 of the bencoded `info` dict, including base32 magnets). Metadata from
  public caches is fetched over HTTPS only.
- Catalog/metadata paths from torrents or DAT files are validated; `..` and
  absolute paths are rejected. Existing different ROMs are never silently
  overwritten (kept as `<file>.bak`).
- A full metadata refresh is transactional: old metadata/catalog are restored
  if the refresh fails or is cancelled. Only one app instance can run at a time.
- Interrupted downloads keep their partial files and `*.aria2` control file in
  `inbox/` and resume on the next attempt. Use **Options → Clear Temp Files** to
  discard them.
- BitTorrent peers and public trackers can see your IP address; the app does
  not seed (`--seed-time=0`) and limits upload.
- If something fails, check `inbox/download.log`, `dats/download.log`,
  `meta/fetch.log` and `ui_stderr.log` in the app folder.

## License / content

Code is licensed under the MIT license (see `LICENSE`). Bundled third-party
components (aria2c, Terminus fonts) keep their own licenses — see
`THIRD_PARTY_NOTICES.md` and `Scripts/.config/mister_rom_downloader/bin/aria2c.sha256`.

This project ships **code and tooling only**. You are responsible for the legality of any torrents, magnets, and ROM files you add or download.
