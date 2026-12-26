# ClipSync

Copy on your Android phone, paste on your Linux PCs, and the other way round.
Text, images and files, over your own network, end-to-end encrypted, no server.

One phone pairs with any number of PCs. A copy on one PC also reaches the other
PCs, by way of the phone.

## Set up a PC

ClipSync needs an X11 session. On Ubuntu 24.04 or another Debian-based x86-64
system, download the `.deb` from the latest release, then:

    sudo apt install ./clipsync_*_amd64.deb
    systemctl --user start clipsync
    clipsync pair

It starts by itself from the next login. To update, install the newer `.deb`.

Elsewhere, install `xclip` and [Odin](https://odin-lang.org/docs/install/), and run
`./install.sh` from this folder. The command is then `~/.local/bin/clipsync`.

If the PC has a firewall, allow port 47823 for both TCP and UDP.

`clipsync devices` lists phones and `clipsync unpair <name>` forgets one.

To keep password manager copies on the PC, run `systemctl --user edit clipsync`, add
these lines, and restart it with `systemctl --user restart clipsync`:

    [Service]
    ExecStart=
    ExecStart=/usr/bin/clipsync run --skip-secrets

### Moving from install.sh

The copy in your home folder takes priority over the package. After installing the
`.deb`, remove that copy. Your phones stay paired, as pairings live in
`~/.config/clipsync`.

    systemctl --user disable --now clipsync
    rm ~/.local/bin/clipsync ~/.config/systemd/user/clipsync.service
    systemctl --user daemon-reload
    systemctl --user start clipsync

## Set up the phone

Android 10 or later on a 64-bit ARM phone. Install the APK from the
latest release, scan the code, then:

- **Automatic copy.** Android doesn't let background apps read the clipboard, so
  sending automatically needs the accessibility permission. If Android calls it a
  restricted setting, open the app's info page, tap the menu, and choose
  *Allow restricted settings*. Advanced Protection mode blocks it entirely.
- **Battery.** Allow background use, or Android may cut the connection while the
  screen is off.

Without automatic copy, use the quick settings tile, the share menu, the text
selection menu, or the notification's button. PC to phone needs no permission.

## Files

Copy files in the PC's file manager and they arrive on the phone's clipboard, with a
notification to open, share or save them, as few Android apps can paste files.
From the phone, share files to ClipSync and paste them on the PC. A shared photo
pastes as a file into a file manager and as a picture into an editor.

## Limits

- Automatic copy looks for buttons labelled "Copy" and for Android 13's copy
  popup. An app that copies without either goes unnoticed.
- Android may show "ClipSync pasted from your clipboard" after a copy. You can turn that
  off in the system's privacy settings.
- Files copied on a PC are sent if they add up to 100 MB or less. Folders, and
  files that are cut rather than copied, stay put. Sharing from the phone allows 2 GB.
- Android refuses very long text (roughly 1 MB).

## How it works

    core/     Odin: Noise IK session, framing, pairing codes, QR encoder
    jni/      Odin: exposes core/ to the app as libclipsync.so
    linux/    Odin: the daemon and command line
    android/  Kotlin: the app
    e2e/      the app's sync code against a real daemon (e2e/run.sh)

The phone finds a PC by UDP broadcast, connects over TCP, and runs a
`Noise_IK_25519_ChaChaPoly_BLAKE2s` handshake. Away from home it can connect through a
VPN, and it moves to the direct path once both are on the same network. The QR code carries the PC's
public key and a one-time secret that expires after five minutes.

## Build the app

Needs the Android SDK, NDK 28.2 and `odin` on the PATH.

    cd android && ./gradlew assembleRelease

An APK you build is signed with your own key, so it can't update one from a release.

## Release a version

Change the number in `VERSION` and push to `main`. GitHub Actions builds the APK and
the `.deb` and publishes them as a release. It signs the APK using these repository
secrets:

- `ANDROID_KEYSTORE`: the keystore file, base64-encoded
- `ANDROID_KEYSTORE_PASSWORD`
- `ANDROID_KEY_ALIAS`
- `ANDROID_KEY_PASSWORD`: only if it differs from the keystore's password

Keep a backup of the keystore, as updates only install if they're signed with the same key.
