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
import shutil
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET
from urllib.request import Request, urlopen
from urllib.error import HTTPError
from pathlib import Path
from functools import cache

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
        f'=anchor apple generic and certificate leaf[subject.OU] = "{team}" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists',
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


@cache
def openssl_command() -> str:
    paths = [
        shutil.which("openssl"),
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/opt/openssl@3/bin/openssl",
    ]
    for path in paths:
        if path and Path(path).is_file():
            version = subprocess.check_output([path, "version"], text=True)
            match = re.match(r"OpenSSL ([0-9]+)\.", version)
            if match and int(match[1]) >= 3:
                return path
    raise RuntimeError(
        "OpenSSL 3 or newer required for Ed25519 verification (brew install openssl@3)"
    )


def verify_signature(data: bytes, signature: bytes, key: bytes) -> None:
    require(len(signature) == 64, "Invalid Ed25519 signature length")
    require(len(key) == 32, "Invalid update public key")
    with tempfile.TemporaryDirectory() as temp:
        scratch = Path(temp)
        # RFC 8410 SubjectPublicKeyInfo prefix for a raw Ed25519 public key.
        (scratch / "key").write_bytes(bytes.fromhex("302a300506032b6570032100") + key)
        (scratch / "content").write_bytes(data)
        (scratch / "signature").write_bytes(signature)
        result = subprocess.run(
            [
                openssl_command(),
                "pkeyutl",
                "-verify",
                "-pubin",
                "-keyform",
                "DER",
                "-inkey",
                scratch / "key",
                "-rawin",
                "-in",
                scratch / "content",
                "-sigfile",
                scratch / "signature",
            ],
            capture_output=True,
            check=False,
        )
    if result.returncode != 0:
        if b"Signature Verification Failure" in result.stdout:
            raise ValueError("Invalid appcast signature")
        raise RuntimeError("OpenSSL Ed25519 verification failed; require OpenSSL 3 or newer")


def committed_key() -> bytes:
    path = "updates/public-key.txt"
    encoded = (ROOT / path).read_text().strip()
    try:
        key = base64.b64decode(encoded, validate=True)
    except ValueError as exc:
        raise ValueError(f"Invalid {path}: expected a canonical Ed25519 public key") from exc
    require(
        len(key) == 32 and base64.b64encode(key).decode() == encoded,
        f"Invalid {path}: expected a canonical Ed25519 public key",
    )
    git = ["git", "-C", ROOT]
    require(
        subprocess.check_output([*git, "rev-parse", "--is-shallow-repository"], text=True).strip()
        == "false",
        "Full Git history is required to verify update key continuity",
    )
    revisions = subprocess.check_output(
        [*git, "log", "--first-parent", "--reverse", "--format=%H", "--", path], text=True
    ).splitlines()
    require(bool(revisions), f"{path} must be committed before building a release")
    original = subprocess.check_output([*git, "show", f"{revisions[0]}:{path}"], text=True).strip()
    require(encoded == original, "Update public key differs from the original committed key")
    return key


def authenticated_feed(data: bytes, key: bytes) -> tuple[str, int, str, int, str]:
    # Match the canonical footer emitted by Sparkle 2.11.0 signAppcast.
    content, separator, footer = data.rpartition(b"<!-- sparkle-signatures:\n")
    match = re.fullmatch(rb"edSignature: ([A-Za-z0-9+/=]+)\nlength: ([1-9][0-9]*)\n-->\n", footer)
    require(bool(separator) and match is not None, "Missing or malformed signed appcast footer")
    require(int(match[2]) == len(content), "Appcast signed length mismatch")
    verify_signature(content, base64.b64decode(match[1], validate=True), key)
    root = ET.fromstring(content)
    channels = root.findall("channel")
    require(root.tag == "rss" and len(channels) == 1, "Expected one RSS channel")
    channel = channels[0]
    require(
        [node.text for node in channel.findall(f"{NS}bundleIdentifier")] == [BUNDLE_ID],
        "Wrong appcast bundle ID",
    )
    items = channel.findall("item")
    require(len(items) == 1, "Expected exactly one stable update")
    item = items[0]
    versions = item.findall(f"{NS}shortVersionString")
    builds = item.findall(f"{NS}version")
    require(len(versions) == len(builds) == 1, "Expected one appcast version and build")
    version = versions[0].text or ""
    build_text = builds[0].text or ""
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) is not None, "Invalid stable version")
    require(re.fullmatch(r"[1-9][0-9]*", build_text) is not None, "Invalid appcast build")
    tag = f"v{version}"
    build = int(build_text)
    name = f"Pipecat-Service-Toolbar-{version}-b{build}.dmg"
    enclosures = item.findall("enclosure")
    require(
        len(enclosures) == 1 and len(list(item.iter("enclosure"))) == 1,
        "Expected one full update enclosure",
    )
    enclosure = enclosures[0]
    require(enclosure.get("url") == f"{RELEASES}/download/{tag}/{name}", "Wrong update URL")
    length = enclosure.get("length", "")
    require(re.fullmatch(r"[1-9][0-9]*", length) is not None, "Wrong update length")
    signature = enclosure.get(f"{NS}edSignature", "")
    require(len(base64.b64decode(signature, validate=True)) == 64, "Invalid archive signature")
    require(
        not any(
            enclosure.get(f"{NS}{attribute}") is not None
            for attribute in ("version", "shortVersionString", "deltaFrom", "installationType")
        ),
        "Unexpected enclosure update metadata",
    )
    require(item.find(f"{NS}channel") is None, "Expected stable update channel")
    return tag, build, name, int(length), signature


def verify_release_metadata(metadata: tuple[str, int, str, int, str], release: dict) -> None:
    tag, build, name, length, _ = metadata
    require(release_asset(release, tag) == (name, build), "Unexpected release asset")
    assets = [asset for asset in release["assets"] if asset["name"] == name]
    require(
        len(assets) == 1 and type(assets[0].get("size")) is int and assets[0]["size"] == length,
        "Appcast length differs from published release",
    )


def baseline_build(data: bytes, key: bytes) -> int | None:
    try:
        return authenticated_feed(data, key)[1]
    except (ValueError, ET.ParseError):
        return None


def require_newer_build(build: int, data: bytes, key: bytes) -> None:
    old = baseline_build(data, key)
    require(old is None or build > old, "New release build must exceed the published feed")


def live_feed() -> bytes | None:
    request = Request(f"{FEED_URL}?check={time.time_ns()}", headers={"Cache-Control": "no-cache"})
    try:
        with urlopen(request, timeout=30) as response:
            return response.read()
    except HTTPError as exc:
        if exc.code == 404:
            return None
        raise


def require_deployable(candidate: bytes, build: int, previous: bytes, key: bytes) -> None:
    old = baseline_build(previous, key)
    require(
        old is None or build > old or candidate == previous,
        "Deployment would roll back or replace an existing build",
    )


def validate_deployment() -> None:
    key = committed_key()
    candidate = FEED.read_bytes()
    metadata = authenticated_feed(candidate, key)
    tag, build, _, _, _ = metadata
    release = json.loads(run("gh", "api", f"repos/{REPO}/releases/tags/{tag}"))
    verify_release_metadata(metadata, release)
    # Each merge contributes its first-parent tree. Only authenticated canonical
    # feeds count, even if their immutable release was subsequently removed.
    git = ["git", "-C", ROOT]
    history = run(*git, "log", "--first-parent", "--format=%H", "--", "updates/appcast.xml")
    for revision in history.splitlines():
        entry = run(*git, "ls-tree", revision, "--", "updates/appcast.xml")
        if entry:
            previous = subprocess.check_output([*git, "show", f"{revision}:updates/appcast.xml"])
            require_deployable(candidate, build, previous, key)
    published = live_feed()
    if published is not None:
        require_deployable(candidate, build, published, key)


def verify_feed(feed: Path, dmg: Path, tag: str, build: int, key: bytes, release: dict) -> None:
    metadata = authenticated_feed(feed.read_bytes(), key)
    verify_release_metadata(metadata, release)
    require(
        metadata[:4] == (tag, build, dmg.name, dmg.stat().st_size),
        "Unexpected appcast release identity",
    )
    run(TOOLS / "sign_update", "--account", ACCOUNT, "--verify", dmg, metadata[4])


def publish(tag: str) -> None:
    require(re.fullmatch(r"v\d+\.\d+\.\d+", tag) is not None, "Expected a stable vX.Y.Z tag")
    team = os.environ.get("APPLE_TEAM_ID", "")
    require(re.fullmatch(r"[A-Z0-9]{10}", team) is not None, "Missing release APPLE_TEAM_ID")
    openssl_command()
    public_key = committed_key()
    key = base64.b64encode(public_key).decode()
    require(
        run(TOOLS / "generate_keys", "--account", ACCOUNT, "-p") == key,
        "Keychain public key differs from the committed update key",
    )
    release = json.loads(run("gh", "api", f"repos/{REPO}/releases/tags/{tag}"))
    name, build = release_asset(release, tag)
    if FEED.exists():
        require_newer_build(build, FEED.read_bytes(), public_key)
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
        verify_feed(generated, dmg, tag, build, public_key, release)
        # Lock the containing directory rather than the renamed file inode.
        descriptor = os.open(FEED.parent, os.O_RDONLY)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            require(committed_key() == public_key, "Update public key changed during publication")
            if FEED.exists():
                require_newer_build(build, FEED.read_bytes(), public_key)
            published = live_feed()
            if published is not None:
                require_newer_build(build, published, public_key)
            generated.replace(FEED)
        finally:
            os.close(descriptor)
    print(f"Prepared signed feed for {tag} (build {build}). Review and commit updates/appcast.xml.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--validate-deployment", action="store_true")
    mode.add_argument("--validate-key", action="store_true")
    parser.add_argument("tag", nargs="?", help="Published stable release tag, e.g. v0.8.0")
    args = parser.parse_args()
    try:
        if args.validate_key:
            print(base64.b64encode(committed_key()).decode())
        elif args.validate_deployment:
            validate_deployment()
        elif args.tag:
            publish(args.tag)
        else:
            parser.error("a release tag is required")
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError, ET.ParseError) as exc:
        parser.exit(1, f"error: {exc}\n")


if __name__ == "__main__":
    main()
