#!/usr/bin/env python3
"""Stage a signed Sparkle feed from a published stable Toolbar release.

Run on a release Mac with the dedicated Sparkle key in its login Keychain.
Only writes updates/appcast.xml after every verification succeeds.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import fcntl
import json
import os
import plistlib
import re
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET
from urllib.request import Request, urlopen
from urllib.error import HTTPError
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPO = "pipecat-ai/pipecat-service-toolbar"
RELEASES = f"https://github.com/{REPO}/releases"
FEED_URL = "https://pipecat-ai.github.io/pipecat-service-toolbar/appcast.xml"
BUNDLE_ID = "ai.pipecat.ServiceToolbar"
ACCOUNT = BUNDLE_ID
TOOLS = ROOT / ".build/artifacts/sparkle/Sparkle/bin"
FEED = ROOT / "updates/appcast.xml"
NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def run(*args: str | Path) -> str:
    return subprocess.check_output(args, text=True).strip()


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def release_asset(release: dict, tag: str) -> tuple[str, int]:
    require(re.fullmatch(r"v\d+\.\d+\.\d+", tag) is not None, "Expected a stable vX.Y.Z tag")
    require(
        release.get("tag_name") == tag
        and release.get("draft") is False
        and release.get("prerelease") is False,
        "Release must be published and stable",
    )
    require(release.get("immutable") is True, "Release must be immutable")
    pattern = re.compile(rf"Pipecat-Service-Toolbar-{re.escape(tag[1:])}-b([1-9]\d*)\.dmg")
    uploaded = {a["name"]: a for a in release["assets"] if a.get("state") == "uploaded"}
    matches = [(name, pattern.fullmatch(name)) for name in uploaded if pattern.fullmatch(name)]
    require(len(matches) == 1, "Expected exactly one canonical release DMG")
    name, match = matches[0]
    require(name + ".sha256" in uploaded, "Release is missing the DMG checksum")
    return name, int(match[1])


def verify_checksum(dmg: Path) -> None:
    checksum = Path(str(dmg) + ".sha256").read_text().strip()
    with dmg.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    require(checksum == f"{digest}  {dmg.name}", "Downloaded DMG checksum mismatch")


def detach_volume(mount: Path) -> None:
    # Gatekeeper and Spotlight can briefly hold an assessed read-only image busy.
    # Match the bounded retry and forced-detach policy in package_dmg.sh.
    for attempt in range(3):
        try:
            run("hdiutil", "detach", "-quiet", mount)
            return
        except subprocess.CalledProcessError:
            if attempt < 2:
                time.sleep(2)
    run("hdiutil", "detach", "-force", "-quiet", mount)


def verify_volume_layout(mount: Path) -> None:
    app = mount / "Pipecat Service Toolbar.app"
    require(app.is_dir() and not app.is_symlink(), "Unexpected DMG payload")
    for path in mount.iterdir():
        if path == app:
            continue
        require(
            path.name == "Applications"
            and path.is_symlink()
            and path.readlink() == Path("/Applications"),
            f"Unexpected DMG payload: {path.name}",
        )


def verify_dmg_signature(dmg: Path, team: str) -> None:
    run("codesign", "--verify", "--strict", dmg)
    run(
        "codesign",
        "--verify",
        "--strict",
        "-R",
        f'anchor apple generic and certificate leaf[subject.OU] = "{team}" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists',
        dmg,
    )


def verify_app(dmg: Path, mount: Path, tag: str, build: int, key: str, team: str) -> None:
    verify_dmg_signature(dmg, team)
    run("xcrun", "stapler", "validate", dmg)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg)
    mount.mkdir()
    run("hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, dmg)
    try:
        verify_volume_layout(mount)
        app = mount / "Pipecat Service Toolbar.app"
        run(ROOT / "scripts/verify_release_signature.sh", app, team)
        run("spctl", "--assess", "--type", "execute", app)
        run("xcrun", "stapler", "validate", app)
        with (app / "Contents/Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        expected = {
            "CFBundleIdentifier": BUNDLE_ID,
            "CFBundleShortVersionString": tag[1:],
            "CFBundleVersion": str(build),
            "SUFeedURL": FEED_URL,
            "SUPublicEDKey": key,
            "SURequireSignedFeed": True,
            "SURequireFeedBundleIdentifier": True,
            "SUVerifyUpdateBeforeExtraction": True,
            "SUAllowsPackageUpdates": False,
            "SUAllowsKeyRotationBeforeExtraction": False,
        }
        for setting, value in expected.items():
            actual = info.get(setting)
            require(
                type(actual) is type(value) and actual == value,
                f"Release bundle has unexpected {setting}",
            )
        expiration = info.get("SUSignedFeedFailureExpirationInterval")
        require(
            type(expiration) in (int, float) and expiration == 0,
            "Release bundle must set SUSignedFeedFailureExpirationInterval to numeric zero",
        )
    finally:
        detach_volume(mount)


def feed_builds(feed: Path) -> list[int]:
    return parse_builds(feed.read_bytes())


def parse_builds(data: bytes) -> list[int]:
    builds = [int(item.text) for item in ET.fromstring(data).findall(f"./channel/item/{NS}version")]
    require(len(builds) == 1 and builds[0] > 0, "Expected one positive appcast build")
    return builds


def require_newer_build(build: int, feed: Path) -> None:
    require(build > max(feed_builds(feed)), "New release build must exceed the published feed")


def live_feed() -> bytes | None:
    request = Request(f"{FEED_URL}?check={time.time_ns()}", headers={"Cache-Control": "no-cache"})
    try:
        with urlopen(request, timeout=30) as response:
            return response.read()
    except HTTPError as exc:
        if exc.code == 404:
            return None
        raise


def require_deployable(candidate: bytes, previous: bytes) -> None:
    build = parse_builds(candidate)[0]
    old = parse_builds(previous)[0]
    require(
        build > old or candidate == previous,
        "Deployment would roll back or replace an existing build",
    )


def validate_deployment() -> None:
    candidate = FEED.read_bytes()
    parse_builds(candidate)
    # Never let an old workflow or an eventually consistent CDN erase a build
    # previously accepted into main. Each merge contributes its first-parent tree.
    history = run("git", "log", "--first-parent", "--format=%H", "--", "updates/appcast.xml")
    for revision in history.splitlines():
        entry = run("git", "ls-tree", revision, "--", "updates/appcast.xml")
        if entry:
            previous = subprocess.check_output(["git", "show", f"{revision}:updates/appcast.xml"])
            require_deployable(candidate, previous)
    published = live_feed()
    if published is not None:
        require_deployable(candidate, published)


def verify_feed(feed: Path, dmg: Path, tag: str, build: int) -> None:
    run(TOOLS / "sign_update", "--account", ACCOUNT, "--verify", feed)
    channel = ET.parse(feed).find("channel")
    require(channel is not None, "Appcast has no channel")
    require(channel.findtext(f"{NS}bundleIdentifier") == BUNDLE_ID, "Wrong appcast bundle ID")
    require(feed_builds(feed) == [build], "Unexpected appcast build number")
    items = channel.findall("item")
    require(len(items) == 1, "Expected exactly one stable update")
    item = items[0]
    require(item.findtext(f"{NS}shortVersionString") == tag[1:], "Wrong appcast version")
    enclosures = item.findall("enclosure")
    require(len(enclosures) == 1, "Expected one full update enclosure")
    enclosure = enclosures[0]
    require(enclosure.get("url") == f"{RELEASES}/download/{tag}/{dmg.name}", "Wrong update URL")
    require(enclosure.get("length") == str(dmg.stat().st_size), "Wrong update length")
    signature = enclosure.get(f"{NS}edSignature")
    require(bool(signature), "Missing archive signature")
    run(TOOLS / "sign_update", "--account", ACCOUNT, "--verify", dmg, signature)


def publish(tag: str) -> None:
    require(re.fullmatch(r"v\d+\.\d+\.\d+", tag) is not None, "Expected a stable vX.Y.Z tag")
    team = os.environ.get("APPLE_TEAM_ID", "")
    require(re.fullmatch(r"[A-Z0-9]{10}", team) is not None, "Missing release APPLE_TEAM_ID")
    key = (ROOT / "updates/public-key.txt").read_text().strip()
    require(len(base64.b64decode(key, validate=True)) == 32, "Invalid embedded update public key")
    require(
        run(TOOLS / "generate_keys", "--account", ACCOUNT, "-p") == key,
        "Keychain public key differs from the committed update key",
    )
    release = json.loads(run("gh", "api", f"repos/{REPO}/releases/tags/{tag}"))
    name, build = release_asset(release, tag)
    if FEED.exists():
        run(TOOLS / "sign_update", "--account", ACCOUNT, "--verify", FEED)
        require_newer_build(build, FEED)
    with tempfile.TemporaryDirectory(prefix="appcast-", dir=FEED.parent) as temp:
        scratch = Path(temp)
        downloads = scratch / "downloads"
        downloads.mkdir()
        run(
            "gh",
            "release",
            "download",
            tag,
            "--repo",
            REPO,
            "--pattern",
            name,
            "--pattern",
            name + ".sha256",
            "--dir",
            downloads,
        )
        dmg = downloads / name
        verify_checksum(dmg)
        verify_app(dmg, scratch / "mount", tag, build, key, team)
        dmg.with_suffix(".md").write_text(release.get("body") or "")
        run(
            TOOLS / "generate_appcast",
            "--account",
            ACCOUNT,
            "--maximum-deltas",
            "0",
            "--download-url-prefix",
            f"{RELEASES}/download/{tag}/",
            "--embed-release-notes",
            "--full-release-notes-url",
            f"{RELEASES}/tag/{tag}",
            downloads,
        )
        generated = downloads / "appcast.xml"
        verify_feed(generated, dmg, tag, build)
        # Lock the containing directory rather than the renamed file inode.
        descriptor = os.open(FEED.parent, os.O_RDONLY)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            if FEED.exists():
                run(TOOLS / "sign_update", "--account", ACCOUNT, "--verify", FEED)
                require_newer_build(build, FEED)
            published = live_feed()
            if published is not None:
                require(
                    build > parse_builds(published)[0],
                    "New release build must exceed the published feed",
                )
            generated.replace(FEED)
        finally:
            os.close(descriptor)
    print(f"Prepared signed feed for {tag} (build {build}). Review and commit updates/appcast.xml.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--validate-deployment", action="store_true")
    parser.add_argument("tag", nargs="?", help="Published stable release tag, e.g. v0.8.0")
    args = parser.parse_args()
    try:
        if args.validate_deployment:
            validate_deployment()
        elif args.tag:
            publish(args.tag)
        else:
            parser.error("a release tag is required")
    except (OSError, ValueError, subprocess.CalledProcessError, ET.ParseError) as exc:
        parser.exit(1, f"error: {exc}\n")


if __name__ == "__main__":
    main()
