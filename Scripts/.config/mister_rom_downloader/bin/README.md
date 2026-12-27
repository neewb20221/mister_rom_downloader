# aria2c (bundled)

Static **armv7-linux-musleabihf** build of aria2 1.37.0 for MiSTer.

Source release:  
https://github.com/abcfy2/aria2-static-build/releases/tag/1.37.0  
Asset: `aria2-armv7-linux-musleabihf_static.zip`

Upstream aria2: https://aria2.github.io/

License: GPL-2.0-or-later (see `THIRD_PARTY_NOTICES.md` at the repo root).

SHA-256 is pinned in `aria2c.sha256`; verify with:

```
sha256sum -c aria2c.sha256
```

Release archives are built with `tools/build_release.sh` (LF normalization,
`0755` on scripts/aria2c, checksum verification, SHA256SUMS manifest).
