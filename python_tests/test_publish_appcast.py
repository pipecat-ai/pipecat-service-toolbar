"""Validate stable release selection and signed-feed metadata before publication."""

import hashlib
import json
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
