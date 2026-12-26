# TailRemote Viewer for macOS

A native viewer for TailRemote hosts (macOS, Windows, Linux), used instead of a browser window.
It speaks the same `/api/offer` signaling and binary DataChannel protocol as `web/`, so hosts need no changes,
except that Game Mouse and multi-monitor edge control need a Windows host built from this branch (input messages 0x09 and 0x0A).

```sh
./macos-client/build.sh --install      # ~/Applications/TailRemote Viewer.app
./macos-client/build.sh --dmg          # macos-client/.build/TailRemote-Viewer-<version>-<arch>.dmg
```

Requires macOS 14 and Xcode. SwiftPM downloads a prebuilt libwebrtc M158 from
[stasel/WebRTC](https://github.com/stasel/WebRTC), pinned by SHA-256.

## Using it

Pick a computer found over Tailscale or Bonjour, or type an address, IP or share link.
While a remote desktop is focused every shortcut goes to it, except the ⌃⌥⌘ ones:

| Shortcut | Action |
| --- | --- |
| ⌃⌥⌘F | Full screen |
| ⌃⌥⌘N | Computers |
| ⌃⌥⌘R / ⌃⌥⌘W | Reconnect / disconnect |
| ⌃⌥⌘K | Capture system shortcuts (⌘Tab, ⌘Space; needs Accessibility) |
| ⌃⌥⌘G | Game mouse: locks the pointer and sends motion only |
| ⌃⌥⌘I | Statistics |

### Screen edge control

TailRemote Viewer → Screen Edge Control… shares this Mac's mouse and keyboard with a computer whose own monitor
stands next to it. Push the pointer against the chosen edge to move over and back to return, or press ⌃⌥⌘ and an
arrow. ⌃⌥⌘G keeps the mouse there for games. Copied text follows. It needs the Accessibility permission and the
computer's access code saved by opening it in the viewer once. If the host disappears, control returns to this Mac.

Windows hosts built from this branch accept input-only sessions (`"inputOnly": true` in the offer), covering all
their monitors. Older hosts work too, but only on the primary monitor and with a minimal video stream nobody sees.

Connection → Audio Output picks the device that plays the remote sound. If it is unplugged, the system output
takes over until it is back.

If the picture gets stuck while data keeps arriving, the viewer restarts the stream by itself and switches
to H.264 when that repeats. Connection problems are logged to `~/Library/Logs/TailRemote Viewer.log`.

Not supported yet: file transfer, rich clipboard and copied files, HDR, creating or resizing virtual
displays, Ctrl+Alt+Del, host updates. Use the browser viewer for those.

## Layout

- `TailRemoteKit`: wire protocol, HTTP API, discovery. No WebRTC or UI.
- `TailRemoteViewer`: the app. `HEVCDecoder` exists because the prebuilt framework has no H265 decoder.
- `FakeHost`: streams a test pattern through the real TailRTC engine; needs no permissions.

```sh
./tailrtc/scripts/build_mbedtls_min.sh    # once, enables FakeHost and the end-to-end tests
swift test --package-path macos-client
```
