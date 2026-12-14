#!/usr/bin/env python3
"""Fail closed and configure a verified, unsigned device app before IPA packaging."""
import argparse
import os
from pathlib import Path
import plistlib
import re
from urllib.parse import urlsplit


IDS = {
    "iOS": ("com.jo32.yingxia.ios", "com.jo32.yingxia.ios.widgets"),
    "tvOS": ("com.jo32.yingxia.tv", "com.jo32.yingxia.tv.shelf"),
}


def settings():
    server = os.environ.get("SYNC_SERVER", "")
    token = os.environ.get("SYNC_TOKEN", "")
    try:
        url = urlsplit(server)
        valid_server = (url.scheme == "https" and url.hostname and not url.hostname.endswith(".invalid")
                        and url.username is None and url.password is None and not url.query and not url.fragment
                        and not any(c.isspace() or ord(c) < 32 for c in server))
    except ValueError:
        valid_server = False
    if not valid_server:
        raise SystemExit("SYNC_SERVER must be a real HTTPS base URL without embedded credentials.")
    if not re.fullmatch(r"[A-Za-z0-9._~+/\-]+=*", token) or token == "unsigned-artifact-placeholder":
        raise SystemExit("SYNC_TOKEN must contain a real bearer token.")
    return {"YingxiaSyncServer": server, "YingxiaSyncToken": token}


def configure(app, platform, config):
    info_path = app / "Info.plist"
    data = info_path.read_bytes()
    info = plistlib.loads(data)
    app_id, extension_id = IDS[platform]
    if (info.get("CFBundleIdentifier"), info.get("CFBundleShortVersionString"), info.get("CFBundleVersion")) != (app_id, "1.8.51", "90"):
        raise SystemExit("Unexpected app ID or version; expected Yingxia 1.8.51 (90) for the selected platform.")
    extension_plists = list(app.glob("PlugIns/*.appex/Info.plist"))
    if not any(plistlib.loads(p.read_bytes()).get("CFBundleIdentifier") == extension_id for p in extension_plists):
        raise SystemExit("Expected widget or Top Shelf extension is missing or has the wrong ID.")
    required = ("JavaHost/host.jar", "lib/lib/modules", "Frameworks/NodeMobile.framework/NodeMobile",
                "Frameworks/Python.framework/Python")
    if not all((app / name).is_file() for name in required):
        raise SystemExit("App is missing a Java, Node or Python runtime component.")
    if (app / "_CodeSignature").exists() or (app / "embedded.mobileprovision").exists():
        raise SystemExit("Expected an unsigned app; changing a signed plist would invalidate the signature.")
    info.update(config)
    info_path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML))
    result = plistlib.loads(info_path.read_bytes())
    if any(result.get(key) != value for key, value in config.items()):
        raise SystemExit("Sync settings did not survive plist serialization.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-config", action="store_true")
    parser.add_argument("--app", type=Path)
    parser.add_argument("--platform", choices=IDS)
    args = parser.parse_args()
    if not args.check_config and (args.app is None or args.platform is None):
        parser.error("--app and --platform are required unless using --check-config")
    config = settings()
    if not args.check_config:
        configure(args.app, args.platform, config)
        print("Verified unsigned app identity, release, runtimes and private sync configuration.")


if __name__ == "__main__":
    main()
