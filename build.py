#!/usr/bin/env python3
"""Build the PlayHLS plugin zip and an LMS repository XML.

Usage:
    python build.py [--base-url URL]

Output in dist/:
    PlayHLS-v<version>.zip   plugin, with a top-level PlayHLS/ folder like bpa's zips
    repo.xml                 LMS "Additional Repositories" file pointing at the zip

The version is read from install.xml. The zip is reproducible: fixed timestamps,
sorted entries, LF line endings, so the same sources always give the same SHA1.
"""

import argparse
import hashlib
import re
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
DIST = ROOT / "dist"

# Everything in the repo that is not part of the plugin itself.
EXCLUDE_DIRS = {".git", "dist", "t", "__pycache__"}
EXCLUDE_FILES = {"build.py", "README.md", ".gitattributes", ".gitignore"}

DEFAULT_BASE_URL = "https://github.com/ryssel/PlayHLS/releases/download/v{version}"
FIXED_DATE = (2026, 1, 1, 0, 0, 0)


def plugin_version() -> str:
    text = (ROOT / "install.xml").read_text(encoding="utf-8")
    m = re.search(r"<version>\s*([^<\s]+)\s*</version>", text)
    if not m:
        sys.exit("install.xml has no <version>")
    return m.group(1)


def plugin_files() -> list[Path]:
    files = []
    for p in ROOT.rglob("*"):
        rel = p.relative_to(ROOT)
        if p.is_dir() or rel.parts[0] in EXCLUDE_DIRS or rel.name in EXCLUDE_FILES:
            continue
        files.append(rel)
    return sorted(files, key=lambda r: r.as_posix())


def build_zip(version: str) -> Path:
    DIST.mkdir(exist_ok=True)
    zip_path = DIST / f"PlayHLS-v{version}.zip"
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        for rel in plugin_files():
            data = (ROOT / rel).read_bytes().replace(b"\r\n", b"\n")
            info = zipfile.ZipInfo(f"PlayHLS/{rel.as_posix()}", FIXED_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            zf.writestr(info, data)
    return zip_path


def write_repo_xml(version: str, url: str, sha: str) -> Path:
    xml = f"""<?xml version="1.0"?>
<extensions>
	<details>
		<title lang="EN">PlayHLS (ryssel live-retry and backup-stream patch)</title>
	</details>
	<plugins>
		<plugin name="PlayHLS" version="{version}" minTarget="7.7" maxTarget="*">
			<title lang="EN">PlayHLS V2.x (live retry and backup stream patch)</title>
			<desc lang="EN">PlayHLS {version} - bpa's PlayHLS 2.12 with retry instead of stopping on transient HTTP errors in live streams, and the backup stream filling in missing live segments or a failed live playlist</desc>
			<creator>bpa (live stream patches: ryssel)</creator>
			<url>{url}</url>
			<sha>{sha}</sha>
		</plugin>
	</plugins>
</extensions>
"""
    path = DIST / "repo.xml"
    path.write_text(xml, encoding="utf-8", newline="\n")
    return path


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base-url", default=DEFAULT_BASE_URL,
                    help="URL folder the zip is served from; {version} is replaced (default: GitHub release)")
    args = ap.parse_args()

    version = plugin_version()
    zip_path = build_zip(version)
    sha = hashlib.sha1(zip_path.read_bytes()).hexdigest()
    url = f"{args.base_url.format(version=version).rstrip('/')}/{zip_path.name}"
    repo = write_repo_xml(version, url, sha)

    print(f"version : {version}")
    print(f"zip     : {zip_path.relative_to(ROOT)} ({len(plugin_files())} files)")
    print(f"sha1    : {sha}")
    print(f"url     : {url}")
    print(f"repo xml: {repo.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
