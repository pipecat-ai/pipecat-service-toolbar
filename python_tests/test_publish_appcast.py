"""Validate stable release selection and signed-feed metadata before publication."""

import base64
import hashlib
import json
import plistlib
import os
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
        "assets": [{"name": name, "state": "uploaded", "size": 8} for name in names],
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


@pytest.mark.parametrize(
    "replacement", ["unchanged", "worktree", "committed", "removed", "shallow"]
)
def test_committed_key_requires_original_first_parent_key(tmp_path, monkeypatch, replacement):
    root = tmp_path / "repo"
    root.mkdir()
    key_file = root / "updates/public-key.txt"
    key_file.parent.mkdir()
    original = b"a" * 32
    key_file.write_text(base64.b64encode(original).decode() + "\n")
    git = [
        "git",
        "-C",
        root,
        "-c",
        "user.name=Test Fixture",
        "-c",
        "user.email=test@example.invalid",
        "-c",
        "commit.gpgsign=false",
    ]
    subprocess.run([*git, "init", "-q"], check=True)
    subprocess.run([*git, "add", "updates/public-key.txt"], check=True)
    subprocess.run([*git, "commit", "-qm", "Original key"], check=True)
    monkeypatch.setattr(updater, "ROOT", root)
    if replacement == "unchanged":
        assert updater.committed_key() == original
        return
    if replacement == "shallow":
        clone = tmp_path / "shallow"
        subprocess.run(["git", "clone", "-q", "--depth=1", root.as_uri(), clone], check=True)
        monkeypatch.setattr(updater, "ROOT", clone)
        with pytest.raises(ValueError, match="Full Git history"):
            updater.committed_key()
        return
    if replacement == "removed":
        key_file.unlink()
        with pytest.raises(FileNotFoundError):
            updater.committed_key()
        return
    key_file.write_text(base64.b64encode(b"b" * 32).decode() + "\n")
    if replacement == "committed":
        subprocess.run([*git, "commit", "-qam", "Replacement key"], check=True)
    with pytest.raises(ValueError, match="differs from the original committed key"):
        updater.committed_key()
    with pytest.raises(ValueError, match="differs from the original committed key"):
        updater.validate_deployment()
    monkeypatch.setenv("APPLE_TEAM_ID", "ABCDE12345")
    monkeypatch.setattr(updater, "openssl_command", lambda: "openssl")
    with pytest.raises(ValueError, match="differs from the original committed key"):
        updater.publish(TAG)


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


@pytest.fixture
def signed_feed(tmp_path, monkeypatch):
    private = tmp_path / "ephemeral-key.der"
    # PKCS#8 Ed25519 private seed. Never enters the Keychain.
    seed = os.urandom(32)
    private.write_bytes(bytes.fromhex("302e020100300506032b657004220420") + seed)
    public = subprocess.check_output(
        [
            updater.openssl_command(),
            "pkey",
            "-inform",
            "DER",
            "-in",
            private,
            "-pubout",
            "-outform",
            "DER",
        ]
    )[-32:]
    monkeypatch.setattr(updater, "committed_key", lambda: public)

    def sign(build=480, *, suffix="", bad_field=None, sparkle=False):
        fields = {
            "version": "0.8.0",
            "build": str(build),
            "bundle": updater.BUNDLE_ID,
            "url": f"{updater.RELEASES}/download/{TAG}/{NAME.replace('480', str(build))}",
            "length": "8",
            "signature": base64.b64encode(bytes(64)).decode(),
        }
        if bad_field:
            fields[bad_field] = "wrong"
        content = (
            f'<rss xmlns:sparkle="{updater.NS[1:-1]}"><channel>'
            f"<sparkle:bundleIdentifier>{fields['bundle']}</sparkle:bundleIdentifier>"
            f"<item><sparkle:version>{fields['build']}</sparkle:version>"
            f"<sparkle:shortVersionString>{fields['version']}</sparkle:shortVersionString>"
            f'<enclosure url="{fields["url"]}" length="{fields["length"]}" '
            f'sparkle:edSignature="{fields["signature"]}"/></item></channel></rss>{suffix}'
        ).encode()
        file = tmp_path / "signing.xml"
        file.write_bytes(content)
        if sparkle:
            seed_file = tmp_path / "seed"
            seed_file.write_bytes(base64.b64encode(seed))
            subprocess.run(
                [updater.TOOLS / "sign_update", "--ed-key-file", seed_file, file], check=True
            )
            return file.read_bytes()
        signature = subprocess.check_output(
            [
                updater.openssl_command(),
                "pkeyutl",
                "-sign",
                "-keyform",
                "DER",
                "-inkey",
                private,
                "-rawin",
                "-in",
                file,
            ]
        )
        return (
            content
            + (
                f"<!-- sparkle-signatures:\nedSignature: {base64.b64encode(signature).decode()}\n"
                f"length: {len(content)}\n-->\n"
            ).encode()
        )

    return sign, public


@pytest.mark.parametrize(
    "bad_field", [None, "version", "build", "bundle", "url", "length", "signature"]
)
def test_verify_feed_checks_release_identity(tmp_path, monkeypatch, signed_feed, bad_field):
    sign, key = signed_feed
    calls = []
    monkeypatch.setattr(updater, "run", lambda *args: calls.append(args))
    dmg = tmp_path / NAME
    dmg.write_bytes(b"test DMG")
    feed = tmp_path / "appcast.xml"
    feed.write_bytes(sign(bad_field=bad_field))
    metadata = release(NAME, NAME + ".sha256")
    if bad_field:
        with pytest.raises(ValueError):
            updater.verify_feed(feed, dmg, TAG, 480, key, metadata)
    else:
        updater.verify_feed(feed, dmg, TAG, 480, key, metadata)
        assert calls == [
            (
                updater.TOOLS / "sign_update",
                "--account",
                updater.ACCOUNT,
                "--verify",
                dmg,
                base64.b64encode(bytes(64)).decode(),
            )
        ]


@pytest.mark.skipif(
    not (updater.TOOLS / "sign_update").exists(), reason="Pinned Sparkle tool unavailable"
)
def test_pinned_sparkle_signer_compatible_with_public_verifier(signed_feed):
    sign, key = signed_feed
    data = sign(sparkle=True)
    assert updater.authenticated_feed(data, key)[:4] == (TAG, 480, NAME, 8)
    with pytest.raises(ValueError):
        updater.authenticated_feed(data.replace(b"480", b"481"), key)


def test_pinned_sparkle_public_fixture():
    # Generated by the pinned sign_update with a disposable random seed.
    # The seed was discarded; the fixture can also run on Linux.
    fixture = Path(__file__).parent / "fixtures/sparkle"
    key = base64.b64decode((fixture / "public-key.txt").read_bytes().strip())
    data = (fixture / "appcast.xml").read_bytes()
    assert updater.authenticated_feed(data, key)[:4] == (TAG, 480, NAME, 8)


@pytest.mark.parametrize(
    "metadata",
    [
        release(NAME, NAME + ".sha256", immutable=False),
        release(NAME, NAME + ".sha256", draft=True),
        release(NAME, NAME + ".sha256", prerelease=True),
        release(
            NAME,
            NAME + ".sha256",
            assets=[
                {"name": NAME, "state": "uploaded", "size": 9},
                {"name": NAME + ".sha256", "state": "uploaded"},
            ],
        ),
    ],
)
def test_candidate_requires_release_metadata(signed_feed, metadata):
    sign, key = signed_feed
    with pytest.raises(ValueError):
        updater.verify_release_metadata(updater.authenticated_feed(sign(), key), metadata)


@pytest.mark.parametrize(
    "failure",
    [
        None,
        "signature",
        "concurrent",
        "published",
        "invalid-local",
        "invalid-live",
        "historical",
        "historical-equal",
        "historical-deleted",
        "historical-invalid",
        "concurrent-history",
        "concurrent-live",
        "equal-local",
        "equal-live",
    ],
)
def test_publish_replaces_feed_only_after_verification(tmp_path, monkeypatch, failure, signed_feed):
    sign, public = signed_feed
    updates = tmp_path / "updates"
    updates.mkdir()
    feed = updates / "appcast.xml"
    old = sign(479)
    higher = sign(481)
    candidate = sign(480)
    feed.write_bytes(
        b"invalid"
        if failure in {"invalid-local", "historical"}
        else candidate
        if failure == "equal-local"
        else old
    )
    original = feed.read_bytes()
    key = base64.b64encode(public).decode()
    (updates / "public-key.txt").write_text(key)
    monkeypatch.setattr(updater, "ROOT", tmp_path)
    monkeypatch.setattr(updater, "FEED", feed)
    monkeypatch.setenv("APPLE_TEAM_ID", "ABCDE12345")
    git = [
        "git",
        "-C",
        tmp_path,
        "-c",
        "user.name=Test Fixture",
        "-c",
        "user.email=test@example.invalid",
        "-c",
        "commit.gpgsign=false",
    ]

    def commit_feed(data):
        existing = feed.read_bytes()
        feed.write_bytes(data)
        subprocess.run([*git, "add", "updates/appcast.xml"], check=True)
        subprocess.run([*git, "commit", "-qm", "Feed revision"], check=True)
        feed.write_bytes(existing)

    subprocess.run([*git, "init", "-q"], check=True)
    commit_feed(
        higher
        if failure in {"historical", "historical-deleted"}
        else candidate
        if failure == "historical-equal"
        else higher.replace(b"481", b"999")
        if failure == "historical-invalid"
        else old
    )
    if failure == "historical":
        commit_feed(b"invalid")
    elif failure == "historical-deleted":
        subprocess.run([*git, "rm", "-f", "updates/appcast.xml"], check=True)
        subprocess.run([*git, "commit", "-qm", "Remove feed"], check=True)

    live = {"published": higher, "invalid-live": b"invalid", "equal-live": candidate}.get(failure)
    generated = False

    def run(*args):
        nonlocal live, generated
        if args[0] == "git":
            return subprocess.check_output(args, text=True).strip()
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
            generated = True
            (args[-1] / "appcast.xml").write_bytes(
                b"invalid" if failure == "signature" else candidate
            )
            if failure == "concurrent":
                feed.write_bytes(higher)
            if failure == "concurrent-history":
                commit_feed(higher)
            if failure == "concurrent-live":
                live = higher
        return ""

    monkeypatch.setattr(updater, "run", run)
    monkeypatch.setattr(updater, "live_feed", lambda: live)
    monkeypatch.setattr(updater, "verify_app", lambda *args: None)
    preflight_failures = {
        "published",
        "historical",
        "historical-equal",
        "historical-deleted",
        "equal-local",
        "equal-live",
    }
    locked_failures = {"signature", "concurrent", "concurrent-history", "concurrent-live"}
    if failure in preflight_failures | locked_failures:
        with pytest.raises(ValueError, match="footer" if failure == "signature" else "exceed"):
            updater.publish(TAG)
        if failure == "historical-deleted":
            assert not feed.exists()
        else:
            assert feed.read_bytes() == (higher if failure == "concurrent" else original)
        assert generated == (failure in locked_failures)
    else:
        updater.publish(TAG)
        assert feed.read_bytes() == candidate
    expected = (
        ["public-key.txt"] if failure == "historical-deleted" else ["appcast.xml", "public-key.txt"]
    )
    assert sorted(p.name for p in updates.iterdir()) == expected


@pytest.mark.parametrize("entry", ["alternate.app", ".hidden", "folder"])
def test_refuses_alternate_dmg_payload(tmp_path, entry):
    (tmp_path / "Pipecat Service Toolbar.app").mkdir()
    (tmp_path / entry).mkdir()
    with pytest.raises(ValueError, match="payload"):
        updater.verify_volume_layout(tmp_path)


@pytest.mark.parametrize("candidate,current", [(479, 480), (480, 480), (481, 480)])
def test_monotonic_feed(candidate, current, signed_feed):
    sign, key = signed_feed
    data = sign(current)
    if candidate <= current:
        with pytest.raises(ValueError, match="exceed"):
            updater.require_newer_build(candidate, data, key)
    else:
        updater.require_newer_build(candidate, data, key)


@pytest.mark.parametrize(
    "previous,allowed",
    [
        ("lower", True),
        ("same", True),
        ("same-replaced", False),
        ("higher", False),
        ("malformed", True),
        ("unsigned", True),
        ("tampered", True),
        ("wrong-bundle", True),
    ],
)
def test_deployment_monotonicity(previous, allowed, signed_feed):
    sign, key = signed_feed
    candidate = sign(480)
    data = {
        "lower": sign(479),
        "same": candidate,
        "same-replaced": sign(480, suffix=" "),
        "higher": sign(481),
        "malformed": b"<invalid",
        "unsigned": sign(999).split(b"<!-- sparkle-signatures:")[0],
        "tampered": sign(481).replace(b"481", b"999"),
        "wrong-bundle": sign(999, bad_field="bundle"),
    }[previous]
    if allowed:
        updater.require_deployable(candidate, 480, data, key)
    else:
        with pytest.raises(ValueError, match="roll back"):
            updater.require_deployable(candidate, 480, data, key)


@pytest.mark.parametrize(
    "mutation", ["unsigned", "truncated", "content", "length", "key", "trailing"]
)
def test_authentication_rejects_mutation(signed_feed, mutation):
    sign, key = signed_feed
    data = sign()
    if mutation == "unsigned":
        data = data.split(b"<!-- sparkle-signatures:")[0]
    elif mutation == "truncated":
        data = data[:-1]
    elif mutation == "content":
        data = data.replace(b"480", b"481")
    elif mutation == "length":
        data = data.replace(b"length: ", b"length: 9")
    elif mutation == "key":
        key = bytes(32)
    else:
        data += b" "
    with pytest.raises(ValueError):
        updater.authenticated_feed(data, key)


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
    assert requirement.startswith("=anchor apple generic")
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
        ([479, 480], "same-build-changed", False),
        (["same-build-changed", 480], None, False),
        (["malformed", "unsigned", "tampered", 480], "malformed", True),
        ([479, "tampered", 480], "unsigned", True),
        ([481, "malformed", 480], "tampered", False),
        ([479, 480], "network-error", False),
        (["unsigned"], None, False),
    ],
)
def test_validate_deployment_checks_history_and_live_feed(
    tmp_path, monkeypatch, history, live, allowed, signed_feed
):
    sign, _ = signed_feed
    monkeypatch.chdir(tmp_path)
    feed = tmp_path / "updates/appcast.xml"
    feed.parent.mkdir()
    monkeypatch.setattr(updater, "FEED", feed)
    monkeypatch.setattr(updater, "ROOT", tmp_path)

    def feed_data(number):
        if number == "malformed":
            return b"<invalid"
        if number == "unsigned":
            return sign(999).split(b"<!-- sparkle-signatures:")[0]
        if number == "tampered":
            return sign(481).replace(b"481", b"999")
        if number == "same-build-changed":
            return sign(480, suffix="<!-- other signed bytes -->")
        return sign(number)

    def live_bytes():
        if live == "network-error":
            raise OSError("network failed")
        return feed_data(live) if live is not None else None

    monkeypatch.setattr(updater, "live_feed", live_bytes)

    def git(*args):
        subprocess.run(["git", *args], cwd=tmp_path, check=True, capture_output=True)

    git("init", "-q")
    for number in history:
        feed.write_bytes(feed_data(number))
        git("add", "updates/appcast.xml")
        git(
            "-c",
            "user.name=Test Fixture",
            "-c",
            "commit.gpgsign=false",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-qm",
            str(number),
        )
    monkeypatch.setattr(
        updater,
        "run",
        lambda *args: (
            json.dumps(release(NAME, NAME + ".sha256"))
            if args[:2] == ("gh", "api")
            else subprocess.check_output(args, text=True).strip()
        ),
    )
    if allowed:
        updater.validate_deployment()
    elif live == "network-error":
        with pytest.raises(OSError, match="network failed"):
            updater.validate_deployment()
    else:
        with pytest.raises(
            ValueError, match="footer" if history[-1] == "unsigned" else "roll back"
        ):
            updater.validate_deployment()
