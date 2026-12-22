"""Validate stable release selection and signed-feed metadata before publication."""

import hashlib
import json
import plistlib
import subprocess
from pathlib import Path

import pytest

from scripts import publish_appcast as updater

TAG = "v0.8.0"
NAME = "Pipecat-Service-Toolbar-0.8.0-b480.dmg"


def release(*names: str, **flags) -> dict:
    return {
        "tag_name": TAG,
        "draft": False,
        "prerelease": False,
        "immutable": True,
        "assets": [{"name": name, "state": "uploaded"} for name in names],
        **flags,
    }


def test_only_canonical_stable_release_dmg_is_selected():
    assert updater.release_asset(release(NAME, NAME + ".sha256"), TAG) == (NAME, 480)


@pytest.mark.parametrize(
    "metadata,tag",
    [
        (release(NAME, NAME + ".sha256", draft=True), TAG),
        (release(NAME, NAME + ".sha256", prerelease=True), TAG),
        (release(NAME, NAME + ".sha256"), "tester-0.8.0-b480"),
        (release(NAME), TAG),
        (release(NAME.replace(".dmg", "-UNNOTARIZED.dmg"), NAME + ".sha256"), TAG),
        (release(NAME.replace(".dmg", "-TESTBUNDLE.dmg"), NAME + ".sha256"), TAG),
        (release(NAME, NAME + ".sha256", NAME.replace("b480", "b481")), TAG),
    ],
)
def test_refuses_unpublished_or_ambiguous_updates(metadata, tag):
    with pytest.raises(ValueError):
        updater.release_asset(metadata, tag)


@pytest.mark.parametrize("immutable", [False, None, "true", 1])
def test_refuses_mutable_release(immutable):
    metadata = release(NAME, NAME + ".sha256", immutable=immutable)
    with pytest.raises(ValueError, match="immutable"):
        updater.release_asset(metadata, TAG)


def test_refuses_release_without_immutability_metadata():
    metadata = release(NAME, NAME + ".sha256")
    del metadata["immutable"]
    with pytest.raises(ValueError, match="immutable"):
        updater.release_asset(metadata, TAG)


@pytest.mark.parametrize("expiration", [0, 0.0, None, False, "0", 1, -1, 1728000])
def test_verify_app_requires_nonexpiring_signed_feed(tmp_path, monkeypatch, expiration):
    mount = tmp_path / "mounted"
    key = "A" * 43 + "="
    calls = []

    def run(*args):
        calls.append(args)
        if args[:2] == ("hdiutil", "attach"):
            contents = mount / "Pipecat Service Toolbar.app/Contents"
            contents.mkdir(parents=True)
            info = {
                "CFBundleIdentifier": updater.BUNDLE_ID,
                "CFBundleShortVersionString": TAG[1:],
                "CFBundleVersion": "480",
                "SUFeedURL": updater.FEED_URL,
                "SUPublicEDKey": key,
                "SURequireSignedFeed": True,
                "SURequireFeedBundleIdentifier": True,
                "SUVerifyUpdateBeforeExtraction": True,
                "SUAllowsPackageUpdates": False,
                "SUAllowsKeyRotationBeforeExtraction": False,
            }
            if expiration is not None:
                info["SUSignedFeedFailureExpirationInterval"] = expiration
            (contents / "Info.plist").write_bytes(plistlib.dumps(info))

    monkeypatch.setattr(updater, "run", run)
    if type(expiration) in (int, float) and expiration == 0:
        updater.verify_app(tmp_path / NAME, mount, TAG, 480, key, "ABCDE12345")
    else:
        with pytest.raises(ValueError, match="SUSignedFeedFailureExpirationInterval"):
            updater.verify_app(tmp_path / NAME, mount, TAG, 480, key, "ABCDE12345")
    assert calls[-1][:2] == ("hdiutil", "detach")


@pytest.mark.parametrize("busy_attempts", [0, 1, 2, 3, 4])
def test_detach_retries_busy_volume_then_forces(tmp_path, monkeypatch, busy_attempts):
    attempts = []
    sleeps = []
    mount = tmp_path / "mount"

    def run(*args):
        attempts.append(args)
        if len(attempts) <= busy_attempts:
            raise subprocess.CalledProcessError(1, args)

    monkeypatch.setattr(updater, "run", run)
    monkeypatch.setattr(updater.time, "sleep", sleeps.append)
    if busy_attempts == 4:
        with pytest.raises(subprocess.CalledProcessError):
            updater.detach_volume(mount)
    else:
        updater.detach_volume(mount)
    assert len(attempts) == min(busy_attempts + 1, 4)
    assert all(call[-1] == mount for call in attempts)
    assert all("-force" not in call for call in attempts[:3])
    assert ("-force" in attempts[-1]) == (busy_attempts >= 3)
    assert sleeps == [2] * min(busy_attempts, 2)


def test_checksum_matches_exact_download(tmp_path: Path):
    dmg = tmp_path / NAME
    dmg.write_bytes(b"verified bytes")
    checksum = tmp_path / (NAME + ".sha256")
    checksum.write_text(f"{hashlib.sha256(dmg.read_bytes()).hexdigest()}  {NAME}\n")
    updater.verify_checksum(dmg)
    dmg.write_bytes(b"changed bytes")
    with pytest.raises(ValueError, match="checksum mismatch"):
        updater.verify_checksum(dmg)


@pytest.mark.parametrize(
    "bad_field", [None, "version", "build", "bundle", "url", "length", "signature"]
)
def test_verify_feed_checks_release_identity(tmp_path: Path, monkeypatch, bad_field):
    calls = []
    monkeypatch.setattr(updater, "run", lambda *args: calls.append(args))
    dmg = tmp_path / NAME
    dmg.write_bytes(b"bytes")
    feed = tmp_path / "appcast.xml"
    fields = {
        "version": "0.8.0",
        "build": "480",
        "bundle": updater.BUNDLE_ID,
        "url": f"{updater.RELEASES}/download/{TAG}/{NAME}",
        "length": "5",
        "signature": "valid-signature",
    }
    if bad_field:
        fields[bad_field] = "" if bad_field == "signature" else "123"
    feed.write_text(
        f'<rss xmlns:sparkle="{updater.NS[1:-1]}"><channel>'
        f"<sparkle:bundleIdentifier>{fields['bundle']}</sparkle:bundleIdentifier>"
        f"<item><sparkle:version>{fields['build']}</sparkle:version>"
        f"<sparkle:shortVersionString>{fields['version']}</sparkle:shortVersionString>"
        f'<enclosure url="{fields["url"]}" length="{fields["length"]}" '
        f'sparkle:edSignature="{fields["signature"]}"/></item></channel></rss>'
    )
    if bad_field:
        with pytest.raises(ValueError):
            updater.verify_feed(feed, dmg, TAG, 480)
    else:
        updater.verify_feed(feed, dmg, TAG, 480)
        assert calls == [
            (updater.TOOLS / "sign_update", "--account", updater.ACCOUNT, "--verify", feed),
            (
                updater.TOOLS / "sign_update",
                "--account",
                updater.ACCOUNT,
                "--verify",
                dmg,
                "valid-signature",
            ),
        ]


@pytest.mark.parametrize("fail_verify", [False, True])
def test_publish_replaces_feed_only_after_verification(tmp_path, monkeypatch, fail_verify):
    updates = tmp_path / "updates"
    updates.mkdir()
    feed = updates / "appcast.xml"
    old = f'<rss xmlns:sparkle="{updater.NS[1:-1]}"><channel><item>'
    old += "<sparkle:version>479</sparkle:version></item></channel></rss>"
    feed.write_text(old)
    key = "A" * 43 + "="
    (updates / "public-key.txt").write_text(key)
    monkeypatch.setattr(updater, "ROOT", tmp_path)
    monkeypatch.setattr(updater, "FEED", feed)
    monkeypatch.setenv("APPLE_TEAM_ID", "ABCDE12345")

    def run(*args):
        if args[0] == updater.TOOLS / "generate_keys":
            return key
        if args[:2] == ("gh", "api"):
            return json.dumps(release(NAME, NAME + ".sha256"))
        if args[:3] == ("gh", "release", "download"):
            path = args[-1]
            (path / NAME).write_bytes(b"test DMG")
            checksum = hashlib.sha256(b"test DMG").hexdigest()
            (path / (NAME + ".sha256")).write_text(f"{checksum}  {NAME}\n")
        if args[0] == updater.TOOLS / "generate_appcast":
            (args[-1] / "appcast.xml").write_text("new signed feed")
        return ""

    def verified_app(dmg, mount, tag, build, public_key, team):
        assert (dmg.name, tag, build, public_key, team) == (NAME, TAG, 480, key, "ABCDE12345")

    def verified_feed(generated, dmg, tag, build):
        assert generated.read_text() == "new signed feed"
        if fail_verify:
            raise ValueError("signature failure")

    monkeypatch.setattr(updater, "run", run)
    monkeypatch.setattr(updater, "verify_app", verified_app)
    monkeypatch.setattr(updater, "verify_feed", verified_feed)
    if fail_verify:
        with pytest.raises(ValueError, match="signature failure"):
            updater.publish(TAG)
        assert feed.read_text() == old
    else:
        updater.publish(TAG)
        assert feed.read_text() == "new signed feed"
    assert sorted(p.name for p in updates.iterdir()) == ["appcast.xml", "public-key.txt"]
