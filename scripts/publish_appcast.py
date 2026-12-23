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
from xml.dom import expatbuilder, Node
from xml.parsers.expat import ExpatError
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
            "CFBundleExecutable": "PipecatServiceToolbar",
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
        framework = app / "Contents/Frameworks/Sparkle.framework"
        binary = framework / "Versions/Current/Sparkle"
        require(
            framework.is_dir()
            and not framework.is_symlink()
            and binary.is_file()
            and binary.resolve().is_relative_to(framework.resolve()),
            "Release bundle is missing the embedded Sparkle framework",
        )
        executable = app / "Contents/MacOS" / expected["CFBundleExecutable"]
        linked_paths = {
            "@rpath/Sparkle.framework/Versions/Current/Sparkle",
            f"@rpath/Sparkle.framework/Versions/{binary.resolve().parent.name}/Sparkle",
        }
        require(
            any(
                line.split()[0] in linked_paths
                for line in run("otool", "-L", executable).splitlines()
                if line.strip()
            ),
            "Release executable has no linked Sparkle framework",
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


class InvalidSignature(ValueError):
    pass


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
            raise InvalidSignature("Invalid Ed25519 signature")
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


class AppcastXMLBuilder(expatbuilder.ExpatBuilderNS):
    def start_doctype_decl_handler(self, *args):
        raise ValueError("Unexpected appcast document type")


def canonical_element(node, name: str, attributes: dict | None = None) -> dict:
    require(node.tagName == name, f"Unexpected appcast element: {node.tagName}")
    require(dict(node.attributes.items()) == (attributes or {}), f"Unexpected {name} attributes")
    children = {}
    for child in node.childNodes:
        if child.nodeType == Node.ELEMENT_NODE:
            require(child.tagName not in children, f"Duplicate appcast element: {child.tagName}")
            children[child.tagName] = child
        else:
            require(
                child.nodeType == Node.TEXT_NODE and not child.data.strip(),
                f"Unexpected content in {name}",
            )
    return children


def scalar(node, attributes: dict | None = None, *, cdata: bool = False) -> str:
    require(
        dict(node.attributes.items()) == (attributes or {}), f"Unexpected {node.tagName} attributes"
    )
    node_type = Node.CDATA_SECTION_NODE if cdata else Node.TEXT_NODE
    require(
        all(child.nodeType == node_type for child in node.childNodes),
        f"Unexpected {node.tagName} content",
    )
    return "".join(child.data for child in node.childNodes)


def authenticated_feed(data: bytes, key: bytes) -> tuple[str, int, str, int, str]:
    # Match the canonical footer emitted by Sparkle 2.11.0 signAppcast.
    content, separator, footer = data.rpartition(b"<!-- sparkle-signatures:\n")
    match = re.fullmatch(rb"edSignature: ([A-Za-z0-9+/=]+)\nlength: ([1-9][0-9]*)\n-->\n", footer)
    require(bool(separator) and match is not None, "Missing or malformed signed appcast footer")
    require(int(match[2]) == len(content), "Appcast signed length mismatch")
    verify_signature(content, base64.b64decode(match[1], validate=True), key)

    # Foundation can fall back to raw node names for unknown namespaces and choose
    # localized variants. Pin the generator's lexical names, attributes and tree.
    document = AppcastXMLBuilder().parseString(content)
    require(
        all(
            child.nodeType in (Node.COMMENT_NODE, Node.ELEMENT_NODE)
            for child in document.childNodes
        ),
        "Unexpected appcast document content",
    )
    root = canonical_element(
        document.documentElement,
        "rss",
        {
            "xmlns:sparkle": NS[1:-1],
            "version": "2.0",
        },
    )
    require(set(root) == {"channel"}, "Expected one RSS channel")
    channel = canonical_element(root["channel"], "channel")
    require(
        set(channel) == {"title", "sparkle:bundleIdentifier", "item"},
        "Unexpected RSS channel elements",
    )
    require(scalar(channel["title"]) == "Pipecat Service Toolbar", "Wrong appcast title")
    require(scalar(channel["sparkle:bundleIdentifier"]) == BUNDLE_ID, "Wrong appcast bundle ID")
    item = canonical_element(channel["item"], "item")
    required = {
        "title",
        "pubDate",
        "sparkle:version",
        "sparkle:shortVersionString",
        "sparkle:minimumSystemVersion",
        "sparkle:fullReleaseNotesLink",
        "enclosure",
    }
    optional = {"sparkle:hardwareRequirements", "description"}
    require(required <= set(item) <= required | optional, "Unexpected appcast item elements")
    version = scalar(item["sparkle:shortVersionString"])
    build_text = scalar(item["sparkle:version"])
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) is not None, "Invalid stable version")
    require(re.fullmatch(r"[1-9][0-9]*", build_text) is not None, "Invalid appcast build")
    tag = f"v{version}"
    build = int(build_text)
    name = f"Pipecat-Service-Toolbar-{version}-b{build}.dmg"
    require(scalar(item["title"]) == version, "Unexpected release title")
    require(bool(scalar(item["pubDate"])), "Missing release date")
    require(
        re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", scalar(item["sparkle:minimumSystemVersion"]))
        is not None,
        "Invalid minimum system version",
    )
    if "sparkle:hardwareRequirements" in item:
        require(
            scalar(item["sparkle:hardwareRequirements"]) == "arm64",
            "Unexpected hardware requirements",
        )
    require(
        scalar(item["sparkle:fullReleaseNotesLink"]) == f"{RELEASES}/tag/{tag}",
        "Wrong release notes URL",
    )
    if "description" in item:
        scalar(item["description"], {"sparkle:format": "markdown"}, cdata=True)
    enclosure = item["enclosure"]
    attributes = dict(enclosure.attributes.items())
    require(
        set(attributes) == {"url", "length", "type", "sparkle:edSignature"},
        "Unexpected enclosure attributes",
    )
    require(not enclosure.childNodes, "Unexpected enclosure content")
    require(attributes["url"] == f"{RELEASES}/download/{tag}/{name}", "Wrong update URL")
    require(attributes["type"] == "application/octet-stream", "Wrong archive type")
    length = attributes["length"]
    require(re.fullmatch(r"[1-9][0-9]*", length) is not None, "Wrong update length")
    signature = attributes["sparkle:edSignature"]
    require(len(base64.b64decode(signature, validate=True)) == 64, "Invalid archive signature")
    return tag, build, name, int(length), signature


def verify_release_metadata(metadata: tuple[str, int, str, int, str], release: dict) -> None:
    tag, build, name, length, _ = metadata
    require(release_asset(release, tag) == (name, build), "Unexpected release asset")
    assets = [asset for asset in release["assets"] if asset["name"] == name]
    require(
        len(assets) == 1 and type(assets[0].get("size")) is int and assets[0]["size"] == length,
        "Appcast length differs from published release",
    )


def fetch_release(tag: str) -> dict | None:
    result = subprocess.run(
        ["gh", "api", "--include", f"repos/{REPO}/releases/tags/{tag}"],
        capture_output=True,
        check=False,
    )
    header, separator, body = result.stdout.partition(b"\r\n\r\n")
    if not separator:
        header, separator, body = result.stdout.partition(b"\n\n")
    status = re.match(rb"HTTP/[^ ]+ ([0-9]{3})", header)
    if status and status[1] == b"404":
        return None
    require(
        result.returncode == 0 and bool(separator) and status is not None and status[1] == b"200",
        f"Could not fetch release {tag}",
    )
    return json.loads(body)


class ReleaseArchives:
    def __init__(self, scratch: Path, key: bytes):
        self.scratch = scratch
        self.key = key
        self.releases: dict[str, dict | None] = {}
        self.downloads: dict[tuple[str, str], Path] = {}

    def release(self, tag: str) -> dict | None:
        if tag not in self.releases:
            self.releases[tag] = fetch_release(tag)
        return self.releases[tag]

    def download(self, tag: str, name: str) -> Path:
        identity = (tag, name)
        if identity not in self.downloads:
            downloads = self.scratch / tag
            downloads.mkdir(exist_ok=True)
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
            self.downloads[identity] = downloads / name
        return self.downloads[identity]

    def verify(self, metadata: tuple[str, int, str, int, str], release: dict) -> Path:
        verify_release_metadata(metadata, release)
        tag, _, name, length, signature = metadata
        dmg = self.download(tag, name)
        self.verify_archive(dmg, length, signature)
        return dmg

    def verify_archive(self, dmg: Path, length: int, signature: str) -> None:
        require(dmg.stat().st_size == length, "Downloaded DMG length mismatch")
        verify_checksum(dmg)
        verify_signature(dmg.read_bytes(), base64.b64decode(signature, validate=True), self.key)

    def require_progression(
        self, build: int, previous: bytes, *, replay: bytes | None = None
    ) -> None:
        try:
            metadata = authenticated_feed(previous, self.key)
        except (ValueError, ExpatError):
            return
        tag, old, name, length, signature = metadata
        if build > old or previous == replay:
            return
        release = self.release(tag)
        if release is not None:
            try:
                verify_release_metadata(metadata, release)
            except ValueError:
                return
            dmg = self.download(tag, name)
            try:
                self.verify_archive(dmg, length, signature)
            except InvalidSignature:
                return
        # Losing a historical release does not establish that its signed
        # archive was invalid. Retain the authenticated high-water mark.
        require(
            False,
            "Deployment would roll back or replace an existing build"
            if replay is not None
            else "New release build must exceed the published feed",
        )


def live_feed() -> bytes | None:
    request = Request(f"{FEED_URL}?check={time.time_ns()}", headers={"Cache-Control": "no-cache"})
    try:
        with urlopen(request, timeout=30) as response:
            return response.read()
    except HTTPError as exc:
        if exc.code == 404:
            return None
        raise


def progression_baselines():
    if FEED.exists():
        yield FEED.read_bytes()
    # Each merge contributes its first-parent tree. Only authenticated canonical
    # feeds count, even if their immutable release was subsequently removed.
    git = ["git", "-C", ROOT]
    history = run(*git, "log", "--first-parent", "--format=%H", "--", "updates/appcast.xml")
    for revision in history.splitlines():
        entry = run(*git, "ls-tree", revision, "--", "updates/appcast.xml")
        if entry:
            yield subprocess.check_output([*git, "show", f"{revision}:updates/appcast.xml"])
    published = live_feed()
    if published is not None:
        yield published


def validate_deployment() -> None:
    key = committed_key()
    candidate = FEED.read_bytes()
    metadata = authenticated_feed(candidate, key)
    tag, build, _, _, _ = metadata
    with tempfile.TemporaryDirectory(prefix="appcast-deploy-") as temp:
        archives = ReleaseArchives(Path(temp), key)
        release = archives.release(tag)
        require(release is not None, "Published release missing")
        archives.verify(metadata, release)
        for previous in progression_baselines():
            archives.require_progression(build, previous, replay=candidate)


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
    with tempfile.TemporaryDirectory(prefix="appcast-", dir=FEED.parent) as temp:
        scratch = Path(temp)
        archives = ReleaseArchives(scratch, public_key)
        release = archives.release(tag)
        require(release is not None, "Published release missing")
        name, build = release_asset(release, tag)
        for previous in progression_baselines():
            archives.require_progression(build, previous)
        dmg = archives.download(tag, name)
        downloads = dmg.parent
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
        metadata = authenticated_feed(generated.read_bytes(), public_key)
        require(
            metadata[:4] == (tag, build, dmg.name, dmg.stat().st_size),
            "Unexpected appcast release identity",
        )
        archives.verify(metadata, release)
        # Lock the containing directory rather than the renamed file inode.
        descriptor = os.open(FEED.parent, os.O_RDONLY)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            require(committed_key() == public_key, "Update public key changed during publication")
            for previous in progression_baselines():
                archives.require_progression(build, previous)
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
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError, ExpatError) as exc:
        parser.exit(1, f"error: {exc}\n")


if __name__ == "__main__":
    main()
