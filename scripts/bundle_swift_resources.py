#!/usr/bin/env python3
"""Include SwiftPM privacy resources and dependency licenses in app bundles."""
from pathlib import Path
import shutil
import sys

binary_dir, checkouts, app = map(Path, sys.argv[1:])
resources = app / "Contents/Resources" if (app / "Contents").is_dir() else app
resources.mkdir(parents=True, exist_ok=True)
for bundle in binary_dir.glob("*.bundle"):
    if bundle.is_dir():
        destination = resources / bundle.name
        if destination.resolve() == bundle.resolve():
            continue
        if destination.exists():
            shutil.rmtree(destination)
        shutil.copytree(bundle, destination)
notices = resources / "ThirdPartyLicenses"
for dependency in ("swift-srp", "big-num", "swift-crypto", "swift-asn1"):
    source = checkouts / dependency
    for name in ("LICENSE", "LICENSE.txt", "NOTICE", "NOTICE.txt", "Sources/CBigNumBoringSSL/LICENSE", "Sources/CCryptoBoringSSL/LICENSE"):
        license_file = source / name
        if license_file.is_file():
            notices.mkdir(parents=True, exist_ok=True)
            destination = notices / (dependency + "-" + name.replace("/", "-"))
            if destination.exists():
                destination.unlink()
            shutil.copyfile(license_file, destination)
