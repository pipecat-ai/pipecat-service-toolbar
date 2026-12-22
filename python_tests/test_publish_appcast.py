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


@pytest.mark.parametrize("failure", [None, "signature", "concurrent", "published"])
def test_publish_replaces_feed_only_after_verification(tmp_path, monkeypatch, failure):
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
        if failure == "signature":
            raise ValueError("signature failure")
        if failure == "concurrent":
            feed.write_text(old.replace("479", "481"))

    monkeypatch.setattr(updater, "run", run)
    monkeypatch.setattr(
        updater,
        "live_feed",
        lambda: old.replace("479", "481").encode() if failure == "published" else None,
    )
    monkeypatch.setattr(updater, "verify_app", verified_app)
    monkeypatch.setattr(updater, "verify_feed", verified_feed)
    if failure:
        with pytest.raises(
            ValueError, match="signature failure" if failure == "signature" else "exceed"
        ):
            updater.publish(TAG)
        assert feed.read_text() == (old.replace("479", "481") if failure == "concurrent" else old)
    else:
        updater.publish(TAG)
        assert feed.read_text() == "new signed feed"
    assert sorted(p.name for p in updates.iterdir()) == ["appcast.xml", "public-key.txt"]


@pytest.mark.parametrize("entry", ["alternate.app", ".hidden", "folder"])
def test_refuses_alternate_dmg_payload(tmp_path, entry):
    (tmp_path / "Pipecat Service Toolbar.app").mkdir()
    (tmp_path / entry).mkdir()
    with pytest.raises(ValueError, match="payload"):
        updater.verify_volume_layout(tmp_path)


@pytest.mark.parametrize("candidate,current", [(479, 480), (480, 480), (481, 480)])
def test_monotonic_feed(candidate, current, tmp_path):
    feed = tmp_path / "appcast.xml"
    feed.write_text(
        f'<rss xmlns:sparkle="{updater.NS[1:-1]}"><channel><item>'
        f"<sparkle:version>{current}</sparkle:version></item></channel></rss>"
    )
    if candidate <= current:
        with pytest.raises(ValueError, match="exceed"):
            updater.require_newer_build(candidate, feed)
    else:
        updater.require_newer_build(candidate, feed)


def feed_bytes(build, suffix=""):
    return (
        f'<rss xmlns:sparkle="{updater.NS[1:-1]}"><channel><item>'
        f"<sparkle:version>{build}</sparkle:version></item></channel></rss>{suffix}"
    ).encode()


@pytest.mark.parametrize(
    "candidate,previous,allowed",
    [
        (feed_bytes(480), feed_bytes(479), True),
        (feed_bytes(480), feed_bytes(480), True),
        (feed_bytes(480), feed_bytes(480, " "), False),
        (feed_bytes(479), feed_bytes(480), False),
    ],
)
def test_deployment_monotonicity(candidate, previous, allowed):
    if allowed:
        updater.require_deployable(candidate, previous)
    else:
        with pytest.raises(ValueError, match="roll back"):
            updater.require_deployable(candidate, previous)


@pytest.mark.parametrize("link", [None, "/Applications", "/tmp", "Pipecat Service Toolbar.app"])
def test_volume_layout_application_link(tmp_path, link):
    (tmp_path / "Pipecat Service Toolbar.app").mkdir()
    if link:
        (tmp_path / "Applications").symlink_to(link)
    if link in (None, "/Applications"):
        updater.verify_volume_layout(tmp_path)
    else:
        with pytest.raises(ValueError, match="payload"):
            updater.verify_volume_layout(tmp_path)


def test_dmg_signature_requires_team_and_developer_id(monkeypatch, tmp_path):
    calls = []

    def run(*args):
        calls.append(args)
        if "-R" in args:
            raise subprocess.CalledProcessError(1, args)

    monkeypatch.setattr(updater, "run", run)
    with pytest.raises(subprocess.CalledProcessError):
        updater.verify_dmg_signature(tmp_path / NAME, "ABCDE12345")
    requirement = calls[-1][calls[-1].index("-R") + 1]
    assert "anchor apple generic" in requirement
    assert 'certificate leaf[subject.OU] = "ABCDE12345"' in requirement
    assert "certificate leaf[field.1.2.840.113635.100.6.1.13] exists" in requirement


@pytest.mark.parametrize(
    "history,live,allowed",
    [
        ([480], None, True),
        ([479, 480], 479, True),
        ([481, 480], None, False),
        ([481, 480], 479, False),
        ([479, 480], 481, False),
        ([479, 480], 480, True),
    ],
)
def test_validate_deployment_checks_history_and_live_feed(
    tmp_path, monkeypatch, history, live, allowed
):
    monkeypatch.chdir(tmp_path)
    feed = tmp_path / "updates/appcast.xml"
    feed.parent.mkdir()
    monkeypatch.setattr(updater, "FEED", feed)
    monkeypatch.setattr(
        updater, "live_feed", lambda: feed_bytes(live) if live is not None else None
    )

    def git(*args):
        subprocess.run(["git", *args], cwd=tmp_path, check=True, capture_output=True)

    git("init", "-q")
    for number in history:
        feed.write_bytes(feed_bytes(number))
        git("add", "updates/appcast.xml")
        git(
            "-c",
            "user.name=Test Fixture",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-qm",
            str(number),
        )
    if allowed:
        updater.validate_deployment()
    else:
        with pytest.raises(ValueError, match="roll back"):
            updater.validate_deployment()
