# Install the app

Install Pipecat Service Toolbar from a DMG someone on the team sent you, or one you downloaded from the
[Releases page](https://github.com/pipecat-ai/pipecat-service-toolbar/releases). You do not need Xcode,
Python or a terminal.

## Requirements

- A Mac with Apple silicon (M1 or later)
- macOS 15 or later; Apple Speech needs macOS 26 or later
- Disk space for the models you choose (from a few hundred MB to several GB each)

## Install

1. Open the `Pipecat-Service-Toolbar-<version>-b<build>.dmg` file (a build from a commit other than the
   version bump also carries `-<shortsha>`).
2. Drag **Pipecat Service Toolbar** onto the **Applications** folder in the window that opens.
3. Eject the disk image (the eject button next to it in Finder's sidebar).
4. Open **Pipecat Service Toolbar** from Applications. macOS asks once whether to open an app downloaded
   from the internet; click **Open**.

The app lives in the menu bar (a cat icon) and has no Dock icon. Continue with
[Using the toolbar](usage.md).

The DMG is signed and notarized by Apple. If macOS says the app "cannot be verified" or "is damaged",
the download is incomplete or was changed: download it again and do not bypass the warning.

## Check the download (optional)

If you were also given the `.dmg.sha256` file, compare it with the download:

```bash
shasum -a 256 ~/Downloads/Pipecat-Service-Toolbar-*.dmg
```

The long hexadecimal value must equal the one in the `.sha256` file.

## Update

Open the toolbar's gear menu and choose **Check for Updates…** or **Update Available…**. The update
dialog shows release notes and offers to install and relaunch. Automatic checks are enabled by default.
You can opt into **Automatically download future updates (install on quit)** in the gear menu.
Automatic downloads are prepared in the background and installed when you quit normally.

The gear menu shows when an update is ready to install on quit. Turning off automatic downloads
affects future downloads; an update already being prepared or ready to install can still install on quit.
Choose **Review Update…** to return to Sparkle's update dialog. A manually prepared update may still
be showing the Ready to Install window, which offers Install and Relaunch. When Sparkle offers
**Skip This Version**, you can request cancellation. Sparkle does not confirm that the external installer canceled, so the gear menu warns
that cancellation is unconfirmed and the update may still install on quit. If a later check no longer
reports the prepared installer, the normal update action returns, with a warning that the previous
installer may still be active because the installer probe may have timed out. When you choose to relaunch,
the toolbar asks for confirmation before Sparkle requests the restart. The prompt reports connected
clients when known. If you decline the first confirmation, Sparkle has not been asked to relaunch.
Use **Check for Updates…** or **Update Available…** to check again, or **Review Update…** if an update
is ready. When the toolbar refuses an approved restart (for example, because a quit confirmation
is already open), retry from Sparkle or choose **Retry Install and Relaunch…** when the gear menu
offers it. Every retry requires a fresh confirmation of current client connections, including when
the original quit request was delayed or never received. Once Sparkle has been asked to
relaunch, declining a retry does not confirm external cancellation. The gear menu warns that a
previously approved update may still install and relaunch on ordinary quit. A prepared update can
also install on ordinary quit.
The usual restore setting applies on
the next launch.

For an older app without the updater, quit the running app first, then repeat the install steps and
choose **Replace**. Your models, settings and logs stay where they are with either update method.

If you previously ran a self-signed tester build or a build made from source, macOS asks once again
for Microphone and Speech Recognition access, because the app is now signed by a different certificate.

## Uninstall

Quit the app and move it from Applications to the Bin. Models and settings stay on disk; see
[Using the toolbar](usage.md) for where they are and how to remove them.
