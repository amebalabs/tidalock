# Tidalock

**Share a screen, keyboard and mouse between two computers over one Thunderbolt cable.**

Use Tidalock to work on one Mac from another, or to go back and forth between a Mac and an [Omarchy](https://omarchy.org) PC. Everything travels over the cable, so there’s no Wi-Fi lag and no server in the middle. Pair once, and your computers reconnect whenever you plug them in.

<img src="docs/settings-display.png" width="526" alt="Tidalock’s Display settings, with five workspace sizes from Larger Text to More Space">

## What you can do

**With two Macs**

- Work on a second Mac in a sharp [4K or 5K Retina window](#mac-to-mac-display-and-controls), or in full screen.
- [Hear its sound](#listen-to-the-shared-mac) and [use your microphone on it](#use-your-microphone-on-the-shared-mac).
- Switch its desktops with trackpad swipes.
- [Copy and paste text between them, and send files of any size](#share-the-clipboard-and-files).

**With a Mac and Omarchy**

- Bring your Mac’s built-in display to Omarchy, or give the Mac an extra 5K desktop there.
- View or control Omarchy from a window on your Mac, [even with no monitor attached](#use-omarchy-without-a-monitor).
- Switch direction from the menu bar on either computer.
- [Copy and paste text between them, and send files of any size](#share-the-clipboard-and-files).

## What you need

- A Thunderbolt or USB4 **data** cable connecting the two computers directly
- For each Mac: Apple silicon and macOS 14 or later
- For a PC: Omarchy with the Quickshell bar

## Install

### On a Mac

```sh
brew install --cask melonamin/formulae/tidalock
```

Prefer to do it by hand? [Download Tidalock.zip](https://github.com/amebalabs/tidalock/releases/latest/download/Tidalock.zip), unzip it and drag **Tidalock.app** into Applications. Releases are signed, notarized by Apple and update themselves.

### On Omarchy

Install Rust stable, pkgconf, OpenSSL and the SDL2 compatibility libraries. Then download and extract the [v0.11.0 source](https://github.com/amebalabs/tidalock/archive/refs/tags/v0.11.0.tar.gz) and run this from its folder:

```sh
./linux/desktop/install.sh
```

You’ll get a monitor icon in the bar, next to the network indicator. Tidalock’s menu link starts at login, but your screen is only shared when you ask.

## Pair your computers

Connect the cable and open Tidalock on both computers. You only need to do this once.

### Two Macs

1. On the Mac you’ll sit at, choose **Main Mac**.
2. On the Mac you want to use remotely, choose **Secondary Mac**. Allow Screen Recording, plus Accessibility if you want to control it.
3. If macOS asks for Local Network access on either Mac, allow it.
4. Click **Connect** on the Main Mac, then **Pair & Allow** on the Secondary Mac.

The Secondary Mac’s desktop opens on your Main Mac. Choose **Pause Automatic Connections** in the Tidalock menu to end the session and prevent reconnection until you resume.

### A Mac and Omarchy

1. On the Mac, choose **Secondary Mac**. Allow Local Network and Screen Recording, plus Accessibility if you want to control the Mac from Omarchy.
2. On Omarchy, click the monitor icon and choose **Built-in display**.
3. On the Mac, click **Pair & Allow**.

After that, start from either menu. These are the choices on Omarchy:

| Choose | To |
| --- | --- |
| **Built-in display** | Use the MacBook’s own screen and Spaces from Omarchy |
| **Virtual 5K display** | Give the Mac a separate 5120 × 2880 desktop |
| **Share with control** | Use Omarchy with the Mac’s keyboard and pointer |
| **Share view only** | Show Omarchy on the Mac without remote input |

On the Mac, the four desktop choices appear directly in the Tidalock menu until you connect. During a session, use **Switch Desktop** to change direction or switch between control and view only. **Disconnect** ends this session. **Switch Desktop → Pause Automatic Connections** also prevents reconnection until you resume.

The [Linux guide](linux/README.md) covers network setup, firewall rules and the command line.

> [!IMPORTANT]
> Only pair with a computer you trust, over a cable you trust. A paired computer can reconnect without asking again. Tidalock remembers one computer at a time, so choose **Forget Computer…** before pairing with another.

## Switch between computers from the Mac viewer

In **Settings… → Keyboard & Gestures**, choose **Switch to and from Remote Desktop**. Pick ⌃⌥Space, ⌃⇧Space or ⌥⌘Return. The shortcut is off by default and only registered while a remote desktop is connected.

Press it from a local app to focus the viewer. Press it again to return to that app without closing the connection or leaving full screen. This also works when sending keyboard shortcuts to Omarchy. If the shortcut is unavailable, choose a different combination.

## Inspect a connection

While viewing or sharing, choose **Window → Connection Inspector** on the Mac, or use the Tidalock menu bar icon. **Copy Report** puts the current readings and app version on the local clipboard. Tidalock won’t sync the report. It leaves out computer names, addresses, pairing details, clipboard contents and input.

- **Stream** is the picture size in pixels. **Local display mode** is the Mac’s configured refresh rate, not the number of frames delivered. A still desktop can show 0 fps. **Video payload** excludes audio, file transfers and protocol overhead.
- **Decoded** counts frames received and decoded. **Presented** counts distinct frames reported as presented by Metal, not physical screen refreshes. Skipped frames include those replaced while the viewer was hidden or busy, not just playback problems.
- **Reduce Display Latency** turns off Metal display sync for the current viewer session only. Try it for typing or pointer-heavy work. It can reduce waiting, but motion may tear or look less even and Metal may report more presentations than your display can show. Turn it off to restore synchronization. It does not change resolution, image quality or the peer’s capture rate.
- **TCP round trip** is the operating system’s smoothed transport estimate. **Decode to presentation** runs from when the decoded image is ready until Metal presents it. When sharing a tiled stream, **Capture to decode ACK** ends when the viewer’s acknowledgment returns. None measures end-to-end input lag. A dash means there’s no sample.

## Mac-to-Mac display and controls

Open Settings with **⌘,** or from the Tidalock icon in the menu bar. The icon shows what Tidalock is doing; point at it for details. Display size is set on the Mac being shared. Shortcuts and swipes are set on the Mac you’re sitting at.

### Choose a workspace size

On the shared Mac, open **Settings… → Display** and pick a size, from **Larger Text** to **More Space**. For the sharpest text in full screen, choose the size marked **Native 2×**.

Turn on **Use Tidalock as main display** to put the menu bar and new windows on the shared desktop while you’re connected. Tidalock switches back when you disconnect.

<details>
<summary>How 4K and 5K streaming work</summary>

- Tidalock uses the 4K stream when both Macs support it and your viewing display renders at 3840 × 2160. Otherwise it uses 5K.
- **Native 2×** is **Larger Text** (1920 × 1080) on 4K and **Default** (2560 × 1440) on 5K.
- Each stream remembers its own workspace size. With v0.11.0 or later on both Macs, **Window → Connection Inspector → Stream resolution** changes the transmitted pixels without rearranging the shared Mac’s windows. **Match Display** targets 4K or 5K without upscaling beyond the shared workspace’s backing pixels, **Match Window** fits the 16:9 picture to the viewer, and **Keep Current** stops automatic changes. With older peers, reconnect to change the stream resolution.
- If a size isn’t available, Tidalock tries Default. If you change the display yourself, your choice stays for that session. Mirrored displays are left alone.

</details>

When controlling a Mac with v0.11.0 or later on both computers, the pointer moves locally and follows common Mac cursor shapes, including the text cursor and resize arrows. Custom shapes fall back to an arrow. View-only sessions show the pointer in the video.

### Use shortcuts and swipes

Click inside the viewer, and shortcuts like **⌘W** go to the shared Mac. To add a desktop there, choose **Remote Desktops → Mission Control** and click **+**.

You can also switch desktops with your trackpad. On the Mac you’re sitting at, open **Settings… → Keyboard & Gestures**, set **Send Swipes to Remote Mac** to **With ⌘ Held** and allow Accessibility. Then keep the pointer over the viewer:

| Hold ⌘ and swipe | On the shared Mac |
| --- | --- |
| Left or right | Switch desktops |
| Up | Open Mission Control |
| Down | Show the current app’s windows |

Swipes without ⌘ stay on your own Mac. Prefer it the other way around? Choose **Without ⌘ Held**.

<details>
<summary>If a shortcut or swipe doesn’t work</summary>

- **System shortcuts stay on your Mac:** allow Accessibility on the viewing Mac and turn on **Send System Shortcuts to Remote Mac**. macOS keeps a few shortcuts for itself.
- **Swipes do nothing:** turn on the gestures in **System Settings → Trackpad → More Gestures**. Swipe forwarding relies on undocumented macOS events, but the **Remote Desktops** menu works either way.
- **The shared Mac uses different shortcuts:** if it uses F12 for Mission Control or ⌃⌥← and ⌃⌥→ for desktops, select those in **Settings… → Keyboard & Gestures** on the viewing Mac.
- **You can’t find the menu in full screen:** move the pointer to the top edge. **Window → Close** closes the viewer on your own Mac.
- **Nothing happens at all:** check that the session isn’t view only.
- **The picture is gone after sleep:** wake or unlock the shared Mac. Tidalock reconnects once its displays settle.

</details>

### Listen to the shared Mac

1. On the shared Mac, open **Settings… → Audio** and turn on **Share System Audio**. This needs macOS 14.2 or later.
2. On the Mac you’re sitting at, open the same tab and turn on **Play Remote Audio**.
3. To silence the shared Mac itself, turn on **Mute This Mac While Streaming** there.

You’ll hear everything the shared Mac plays, including notifications. Audio is off until you turn it on, and Tidalock remembers your choice.

### Use your microphone on the shared Mac

Dictate, take calls or use voice input on the shared Mac with the microphone in front of you. This is separate from system audio and also off by default.

**Set up the shared Mac once**

1. Open **Settings… → Audio** and click **Set Up Tidalock Microphone…**, then **Show Both Folders**.
2. Copy `TidalockMicrophone.driver` into `/Library/Audio/Plug-Ins/HAL`, approve the copy as an administrator and restart that Mac.
3. Back in **Settings… → Audio**, turn on **Use Remote Microphone**.

**Then, on the Mac you’re sitting at**

1. Click **Audio…** in the viewer’s title bar and choose a microphone.
2. Turn on **Send Microphone** and allow microphone access.

The shared Mac switches to **Tidalock Microphone** when sound arrives and switches back when it stops. If an app there has its own microphone setting, choose **Tidalock Microphone** in it.

The Tidalock icon in your menu bar turns into a microphone while you’re sending. To stop, click **Stop Mic** in the viewer’s title bar.

> [!NOTE]
> While the microphone is on, it sends continuously, even if no app is listening. Any app with microphone access on the shared Mac can hear it.

<details>
<summary>More about microphone forwarding</summary>

- Closing the remote desktop pauses the microphone until you reopen it. Minimizing the window or switching apps doesn’t.
- If the microphone you chose is unplugged, sending pauses until it returns or you choose another.
- If an update reopens Tidalock with the desktop hidden, show the desktop to resume.
- If you pick a different input on the shared Mac, Tidalock respects it. Choose **Use Tidalock Microphone as Default** in **Settings… → Audio** to switch back.
- If Tidalock quits unexpectedly, it tries to restore the previous input the next time it opens.
- The driver stays installed and is silent when unused. To remove it, turn off **Use Remote Microphone**, delete only `TidalockMicrophone.driver` from `/Library/Audio/Plug-Ins/HAL` and restart the shared Mac.

</details>

### Keep a shared Mac available

On the Secondary Mac, turn on **Keep Awake on External Power** in **Settings… → General** or from the menu bar icon. While it’s plugged in and ready to share, it won’t go to sleep on its own.

On the shared Mac, **Lock This Mac on Disconnect** (off by default) requests a screen lock when a desktop session ends after streaming starts, including Pause and Quit. It applies to the active console user only. The command depends on a private macOS login framework and may be unavailable on some versions. Keep your normal automatic lock policy in place.

Tidalock can’t reach a Mac that’s fully asleep, and it can’t sign in or unlock one for you. Closing a MacBook’s lid can still put it to sleep.

<details>
<summary>What this does to the display</summary>

The display can still sleep while the Mac waits. When you connect to a virtual desktop or return to it, Tidalock wakes the display, which can also keep a physical screen on and delay automatic locking. It can sleep again once you’re away or disconnected.

Pausing, quitting or switching to battery turns this off for the time being. **Forget Computer…** resets the option.

</details>

## Using Omarchy from your Mac

### Use Omarchy without a monitor

Pair the computers and leave Omarchy logged in. With no monitor connected to the PC, choose **View Omarchy** or **Control Omarchy** from the Mac’s menu. Tidalock creates a virtual display that matches the Mac screen you’re viewing it on. Full screen gives you the closest pixel match.

In the Mac’s **Connection Inspector**, choose a resolution for this session:

- **Match Display** follows the screen the viewer is on (default).
- **Match Display at 1×** uses one pixel per Mac point. On a 2× Retina display, a 2560 × 1440 workspace streams at 2560 × 1440 instead of 5120 × 2880. That’s a quarter of the pixels, with softer text but less work per frame. Choose **Match Display** to restore full detail.
- **Match Window** updates the virtual desktop after you finish resizing the viewer. Changing the desktop size can move windows on Omarchy.
- **Keep Current** stops requesting changes, even if you move the viewer to another screen.

These controls need an adaptive Omarchy peer. They don’t change a physical monitor or a Mac-to-Mac stream.

Your windows and workspaces stay put when you disconnect. If you plug in a monitor, Tidalock shares that instead. It can’t sign in to the PC or unlock it.

This needs v0.2.0 or later on both computers. See [display limits and testing](linux/README.md#headless-omarchy) for the technical requirements.

### Change the scroll direction in Omarchy

Scrolling in the viewer follows the Mac’s **Natural scrolling** setting, not the one in Omarchy. If it feels backwards, open **Settings… → Keyboard & Gestures** and reverse the mouse wheel, or the trackpad and Magic Mouse. This only affects Omarchy and needs v0.8.0 or later on the Mac.

### Hear Omarchy and use your Mac’s microphone there

Both are off until you turn them on. On the Mac, open **Settings… → Audio** while it’s connected to Omarchy, or click **Audio…** in the viewer’s title bar.

- **Play Remote Audio** plays Omarchy’s sound on your Mac. Omarchy’s own speakers keep playing too. This also works in view-only sessions.
- **Send Microphone** adds an input called **Tidalock Microphone** on Omarchy. It needs **Control Omarchy**, and there’s no driver to install.

Omarchy switches to **Tidalock Microphone** the first time you use it after logging in, and goes back to its previous input when you stop. If you pick a different input on Omarchy, Tidalock keeps your choice.

Use headphones for calls. Otherwise your Mac’s microphone can pick up Omarchy’s sound from its speakers.

This needs v0.9.0 or later on both computers. It doesn’t work when you view the Mac from Omarchy.

### Use Omarchy keyboard shortcuts from the Mac

Choose **Control Omarchy**, then turn on **Keyboard Passthrough to Omarchy** in **Settings… → Keyboard & Gestures**. While the viewer has focus, keys like ⌘W, ⌘Q and ⌃⌘F go to Omarchy. Allow Accessibility to send macOS system shortcuts too. macOS still keeps a few shortcuts and media keys.

To get your Mac shortcuts back, press **⌃⌥Esc**. Passthrough stays on, but the keyboard belongs to your Mac until you come back, so you can use shortcuts such as ⌃← and ⌃→ to switch Spaces. Click the viewer, return to it from another app, or press ⌃⌥Esc again to resume.

Passthrough needs v0.3.0 or later on both computers. ⌃⌥Esc needs v0.8.0 or later on the Mac.

<details>
<summary>If you use Karabiner-Elements</summary>

With Karabiner-Elements 16 or later, do this once so its Complex Modifications don’t get in the way:

1. In **Settings… → Keyboard & Gestures**, click **Set Up Karabiner…**. This adds a rule to Karabiner’s library without changing your profile.
2. In Karabiner, open **Complex Modifications → Add predefined rule** and enable **Tidalock: keyboard passthrough to Omarchy**. Drag it to the top of your profile.
3. Return to the viewer and try a shortcut. For example, if your Mac maps Caps Lock to Hyper and Omarchy’s `keyd` maps `capslock = leftmeta`, Caps Lock + 1 switches to workspace 1.

Good to know:

- [Simple Modifications run earlier](https://karabiner-elements.pqrs.org/docs/json/complex-modifications-manipulator-definition/to/from-event/) and still apply. To bypass one, turn it into a Complex Modification below Tidalock’s rule.
- The rule reserves F20 to carry Caps Lock presses and releases.
- Linux sees a keyboard called `DSS Mac keyboard`. If you use a remapper there, include that keyboard.

</details>

## Share the clipboard and files

Both are off until you turn them on in **Settings… → Clipboard & Files**. With two Macs, turn them on in both. With Omarchy, the setting on the Mac covers both computers. They need v0.10.0 or later on both computers and don’t work in view-only sessions.

### Copy and paste text

Turn on **Share Clipboard**, copy text on either computer and paste it on the other. Tidalock shares plain text up to 8 MB and only sends what you copy while the computers are connected.

Choose **Clipboard → Pause Text & Image Sharing** in the Tidalock menu to stop both directions temporarily. Choose **Resume Text & Image Sharing** to start again. File transfers and copied-file offers are separate.

The first time, macOS may ask whether Tidalock can paste from other apps. To stop it asking for every copy, allow Tidalock in **System Settings → Privacy & Security → Paste from Other Apps**.

Text that a password manager marks as private isn’t sent. Not every app marks its passwords, so turn sharing off if that matters to you.

### Copy screenshots and images

In the Mac viewer, choose **Window → Copy Remote Screenshot** or **Copy Screenshot** from the Tidalock menu bar icon. This copies the full remote picture to your Mac at the stream’s original resolution, without the viewer’s controls or borders. It works in view-only mode and doesn’t require clipboard sharing.

To share images, turn on **Share Clipboard** and **Include Images** in **Settings… → Clipboard & Files** on both Macs, or just on the Mac for Omarchy. Both computers need a version that supports images. Older versions still share text only.

Tidalock shares still PNG images and converts TIFF copies on the Mac to PNG. Tidalock prefers editable text to an image preview. On Mac, a copied image with its source URL is shared as an image. The limit is 32 MB encoded, 8192 pixels per side and 33,554,432 pixels total. To send an image file from Finder, use file transfer instead.

### Paste copied files

Turn on **Transfer Files** on both Macs, or just on the Mac for Omarchy. Also turn on **Share Copied Files** on the source Mac, or on the Mac for either direction with Omarchy. It’s off by default and independent of text and image sharing. Both computers need a version that supports file paste.

1. While connected, select files or folders in Finder and press **⌘C**, or copy local files in a Wayland file manager that offers `text/uri-list` on Omarchy.
2. On the other computer, choose where to paste:
   - **Mac:** Right-click one destination folder in Finder and choose **Paste Here with Tidalock** under Services or Quick Actions. Or open **Clipboard** in the Tidalock menu, choose **Paste Files from Other Mac…** or **Paste Files from Omarchy…**, and select a folder.
   - **Omarchy:** Run `tidalock --paste` in the destination directory, or `tidalock --paste ~/Documents`.

Copying sends only a notice, not names, paths or contents. The paired computer can request those files until you copy something else, disable sharing or disconnect. The transfer reads the files at paste time. Once the transfer starts, copying something else won’t interrupt it. Turning off sharing or cancelling the transfer still stops it. You can paste again to retry. Existing files are never replaced. Finder’s ordinary **⌘V** still uses the local clipboard.

### Send files

Turn on **Transfer Files**, then:

- **From the computer you’re sitting at:** drop files or folders on the remote desktop.
- **From either Mac:** right-click files or folders in Finder and choose **Send with Tidalock**, or choose **Send Files…** from the Tidalock menu. Finder may put it under **Services** or **Quick Actions**.
- **From Omarchy:** run `tidalock --send FILE...` in a terminal.

Files go to **Downloads** by default. With v0.11.0 or later on both Macs, the receiving Mac can enable **Allow Option-drops into Finder folders on this Mac** in **Settings… → Clipboard & Files**. While controlling that Mac, hold Option and drop onto a visible Finder folder or window. The shared Mac uses Accessibility to identify the folder locally. Queued drops, slow selections and unrecognized targets go to Downloads instead. Nothing is replaced: a second `photo.jpg` becomes `photo 2.jpg`. A file only appears once all of it has arrived. If the connection drops, send it again, because transfers don’t resume.

Neither Send nor Paste transfers Finder tags or other extended attributes.

## Privacy and security

- Your screen, input, audio, clipboard and files are encrypted and stay on the cable.
- The first pairing isn’t protected against someone tampering with the cable, so use one you trust. After that, each computer checks the other’s saved key.
- On a Mac, the pairing is stored in your Keychain. On Linux, it’s in `~/.local/state/tidalock/pair`. Never share that file.

<details>
<summary>Ports, audio format and Direct Screen Sharing</summary>

| Port | Used for |
| --- | --- |
| UDP 49378 | Finding the other computer |
| TCP 49379 | Video and input |
| TCP 49380 | Menu commands |
| TCP 49381 | System audio |
| TCP 49382 | Microphone |
| TCP 49383 | Clipboard |
| TCP 49384 | Files |

Both computers need an IPv4 address on the cable’s network interface.

System audio is uncompressed 32-bit stereo, about 3.1 Mbps at 48 kHz. The microphone is sent as 48 kHz mono.

The Mac app shares its Keychain pairing with Direct Screen Sharing. Forgetting it affects both apps, so run only one at a time.

</details>

For a local motion workload, recording analysis and opt-in frame timing logs, see [Benchmarks](Benchmarks/README.md).

## Build on macOS

See the [roadmap](ROADMAP.md) for planned work.

With the Xcode Command Line Tools installed, run:

```sh
make test
make install
open ~/Applications/Tidalock.app
```

Quit any other copy of Tidalock first. If macOS asks for access to **Tidalock pairing**, choose **Always Allow** if you trust the build. It can ask again when you switch between development and release builds.

<details>
<summary>Code signing</summary>

Builds use an **Apple Development** certificate from your Keychain if you have one. Without it, they’re signed ad hoc, and macOS may ask for access again after each change. You can create a certificate in **Xcode → Settings → Accounts → Manage Certificates**.

If you have several certificates, Tidalock goes through them in fingerprint order and uses the first that passes macOS signing and revocation checks. If macOS can’t confirm any of them, the build stops. Check your network connection and whether the certificate is still valid.

To choose one yourself, run `security find-identity -v -p codesigning` and set `TIDALOCK_SIGN_IDENTITY` to its 40-character fingerprint. It must pass the same checks. Set it to `-` for ad hoc signing. The next `make install` picks up the change.

Use `make package` to create a zip.

</details>

To build the Linux client, see the [Linux guide](linux/README.md#build-and-verify). For beta builds and how releases are signed, see the [release guide](Release/README.md). What’s new is in the [changelog](CHANGELOG.md).

## Credits

Tidalock is based on [Direct Screen Sharing](https://github.com/jaytel0/direct-screen-sharing/tree/5e29b5fcdfb80ffe6e96e00c006fada37d942c40) and released under the [MIT license](LICENSE), which preserves the original copyright notice.
