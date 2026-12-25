# ClipSync

Copy on your Android phone, paste on your Linux PCs, and the other way round.
Text, images and files, over your own network, end-to-end encrypted, no server.

One phone pairs with any number of PCs. A copy on one PC also reaches the other
PCs, by way of the phone.

## Set up a PC

You need `wl-clipboard` (Wayland) or `xclip` (X11, and GNOME on Wayland), plus
[Odin](https://odin-lang.org/docs/install/) unless a built `clipsync` is already in this folder.

    ./install.sh
    ~/.local/bin/clipsync pair

If the PC has a firewall, allow port 47823 for both TCP and UDP.

`clipsync devices` lists phones and `clipsync unpair <name>` forgets one. Add
`--skip-secrets` to `ExecStart` in the service file to keep password manager
copies on the PC.

## Set up the phone

Android 10 or later on a 64-bit ARM phone. Install the APK, scan the code, then:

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
pastes as a file into a file manager and as a picture into an editor. On Wayland
compositors other than GNOME it may paste only as a picture.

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
`Noise_IK_25519_ChaChaPoly_BLAKE2s` handshake. The QR code carries the PC's
public key and a one-time secret that expires after five minutes.

## Build the app

Needs the Android SDK, NDK 28.2 and `odin` on the PATH.

    cd android && gradle assembleRelease
