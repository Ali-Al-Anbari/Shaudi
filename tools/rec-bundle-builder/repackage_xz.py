#!/usr/bin/env python3
"""Repackage a built bundle as tar.xz for the iOS app.

Apple's Compression framework decodes xz (COMPRESSION_LZMA) but has no zstd, so the app cannot
unpack the pipeline's .tar.zst on its own. This repackages the *same verified files* (nothing is
retrained or rebuilt) as a deterministic tar.xz, and writes a release manifest whose `archive`
entry describes it. The per-file sizes and SHA-256 values are unchanged.

    python3 repackage_xz.py [--dist dist] [--out dist/release]
"""
import argparse, hashlib, io, json, lzma, pathlib, tarfile


def sha256(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dist", default="dist")
    ap.add_argument("--out", default="dist/release")
    args = ap.parse_args()
    dist, out = pathlib.Path(args.dist), pathlib.Path(args.out)
    manifest = json.loads((dist / "manifest.json").read_text())
    name, version = manifest["bundle_name"], manifest["version"]
    folder = dist / name
    for file, meta in manifest["files"].items():
        assert sha256(folder / file) == meta["sha256"], f"{file} does not match the manifest"

    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for file in manifest["files"]:
            info = tarfile.TarInfo(f"{name}/{file}")
            info.size = (folder / file).stat().st_size
            info.mtime, info.uid, info.gid, info.mode = 0, 0, 0, 0o644
            with (folder / file).open("rb") as f:
                tar.addfile(info, f)
    out.mkdir(parents=True, exist_ok=True)
    archive = out / f"{name}-{version}.tar.xz"
    archive.write_bytes(lzma.compress(raw.getvalue(), format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64,
                                      preset=9 | lzma.PRESET_EXTREME))
    manifest["archive"] = {
        "filename": archive.name, "bytes": archive.stat().st_size,
        "sha256": sha256(archive), "compression": "tar.xz (LZMA2, Apple Compression compatible)",
    }
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"wrote {archive} ({archive.stat().st_size:,} bytes) and manifest.json")


if __name__ == "__main__":
    main()
