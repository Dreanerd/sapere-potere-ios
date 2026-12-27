#!/usr/bin/env python3
"""Linux-runnable structural checks for the uncompiled Xcode prototype."""

from pathlib import Path
import json
import plistlib
import re
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
errors: list[str] = []


def check(condition: bool, message: str) -> None:
    if not condition:
        errors.append(message)


required = [
    "README.md",
    "NOTICE.md",
    "LICENSE",
    "SaperePotere.xcodeproj/project.pbxproj",
    "SaperePotere.xcodeproj/xcshareddata/xcschemes/SaperePotere.xcscheme",
    "SaperePotere/AppDelegate.swift",
    "SaperePotere/SceneDelegate.swift",
    "SaperePotere/ViewController.swift",
    "SaperePotere/NativeBridge.swift",
    "SaperePotere/ConsoleSession.swift",
    "SaperePotere/ConsoleDiscovery.swift",
    "SaperePotere/ProtocolCodec.swift",
    "SaperePotere/UDPSocket.swift",
    "SaperePotere/Info.plist",
    "SaperePotere/Web/index.html",
    "SaperePotere/Web/native-net.js",
    "SaperePotere/Assets.xcassets/AppIcon.appiconset/icon-1024.png",
    "scripts/prepare-web.mjs",
    "scripts/build-ipa-unsigned.sh",
]
for relative in required:
    check((ROOT / relative).is_file(), f"missing {relative}")

# Plist and asset catalogs parse.
try:
    with (ROOT / "SaperePotere/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    for key in (
        "NSLocalNetworkUsageDescription",
        "NSCameraUsageDescription",
        "NSPhotoLibraryUsageDescription",
        "UIApplicationSceneManifest",
    ):
        check(key in info, f"Info.plist missing {key}")
    orientations = info.get("UISupportedInterfaceOrientations", [])
    check(all("Landscape" in value for value in orientations), "orientations must be landscape-only")
except Exception as exc:  # noqa: BLE001 - report as a test failure
    errors.append(f"Info.plist does not parse: {exc}")

for contents in (ROOT / "SaperePotere/Assets.xcassets").rglob("Contents.json"):
    try:
        json.loads(contents.read_text())
    except Exception as exc:  # noqa: BLE001
        errors.append(f"{contents.relative_to(ROOT)} does not parse: {exc}")

try:
    ET.parse(ROOT / "SaperePotere.xcodeproj/xcshareddata/xcschemes/SaperePotere.xcscheme")
except Exception as exc:  # noqa: BLE001
    errors.append(f"scheme XML does not parse: {exc}")

# Every pbxproj file reference that should exist in the app folder does.
pbx = (ROOT / "SaperePotere.xcodeproj/project.pbxproj").read_text()
for name in [
    "AppDelegate.swift", "SceneDelegate.swift", "ViewController.swift",
    "NativeBridge.swift", "ConsoleSession.swift", "ConsoleDiscovery.swift",
    "ProtocolCodec.swift", "UDPSocket.swift", "index.html", "native-net.js",
    "Assets.xcassets", "Info.plist",
]:
    check(name in pbx, f"project.pbxproj does not reference {name}")
check("CODE_SIGN_STYLE = Automatic" in pbx, "automatic signing setting missing")
check("LICENSE in Resources" in pbx, "LICENSE resource missing")
check("NOTICE.md in Resources" in pbx, "NOTICE resource missing")
check("IPHONEOS_DEPLOYMENT_TARGET = 15.0" in pbx, "deployment target missing")

# Generated web bundle uses native transport, not the relay WebSocket.
html = (ROOT / "SaperePotere/Web/index.html").read_text(errors="replace")
check("kipNative" in html, "generated HTML missing native bridge")
check("new WebSocket" not in html, "generated HTML still contains WebSocket transport")
check("manifest.webmanifest" not in html, "generated HTML still references web manifest")
check("Install = { init() {} }" in html, "browser install prompt was not disabled")

# Protocol constants/ports match the upstream relay.
relay = (ROOT.parent / "reverse-of-power-web-version/src/relay.mjs").read_text()
codec = (ROOT / "SaperePotere/ProtocolCodec.swift").read_text()
for token in ("9066", "9060", "-7503", "-297_790_844", "-520_103_681", "1002"):
    check(token in codec, f"Swift codec missing {token}")
for token in ("SERVER_PORT = 9066", "CLIENT_PORT = 9060", "TYPE_JSON = -7503", "FRAGMENT_SIZE = 1002"):
    check(token in relay, f"upstream relay missing expected {token}")

# Very small Swift sanity checks; this is not a substitute for xcodebuild.
for swift_file in (ROOT / "SaperePotere").glob("*.swift"):
    text = swift_file.read_text()
    check(text.count("{") == text.count("}"), f"unbalanced braces in {swift_file.name}")
    check("TODO" not in text and "FIXME" not in text, f"unfinished marker in {swift_file.name}")

build_script = (ROOT / "scripts/build-ipa-unsigned.sh").read_text()
for token in ("CODE_SIGNING_ALLOWED=NO", "Payload/SaperePotere.app", "SaperePotere-unsigned.ipa", "rm -f \"${IPA_PATH}\"", "KIP_NATIVE_NET_VERSION"):
    check(token in build_script, f"build script missing {token}")

if errors:
    print("static checks FAILED:")
    for error in errors:
        print(f"- {error}")
    sys.exit(1)

print("static checks: OK")
