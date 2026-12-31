# Sceneo network playback test

## Start the app

On a Mac with Xcode 26.3, check out the ci/ios-foundation branch and open Sceneo.xcodeproj. Allow Swift packages to resolve, select the Sceneo scheme and choose an iPhone or iPad simulator running iOS 17 or later. Press Run. For a personal device choose your own development team and unique bundle identifier in Signing & Capabilities and use an authorized test device. The development workflow does not distribute an IPA.

On Windows, GitHub Actions runs the automated tests on a hosted Mac. It does not provide an interactive simulator session. No NAS credentials are required by CI.

## Quick simulator trial

Run these commands from the project root on the same Mac. The first terminal needs Node 24. The second needs Xcode, its command-line tools and an installed simulator. The script builds Sceneo without the automated test entry point.

1. Run `node Scripts/network-fixture.mjs --demo` in Terminal.
2. In another Terminal, run `bash Scripts/try-simulator.sh iPhone` or `bash Scripts/try-simulator.sh iPad`.
3. Open **Network**, choose **HTTP / HTTPS** and enter `http://127.0.0.1:18781/movie.mp4`. Enable local HTTP, then tap **Stream video**. Seek to six seconds. You should see a moving test pattern. Use Audio and Subtitles to switch tracks.
4. Press Control-C in the first terminal to stop the loopback server. This address is only for the simulator on that Mac. On a physical device, use one of your own media servers.

## Try a connection

Select **Network** in Home or Library. Allow local network access when prompted. Use your own authorized server in place of the examples. Test with a small fast-start MP4 containing H.264 video and AAC audio first. The sample TestMedia/playback.mp4 also contains two subtitle tracks. Its audio is intentionally quiet test tones.

| Type | Example | Expected behavior |
|---|---|---|
| HTTPS | `https://media.example.org/Movies/Example.mp4` | Play a direct, seekable media file. The server needs a trusted certificate and correct 206 byte-range responses. |
| HTTP | `http://192.168.1.20:8080/Example.mp4` | Enable unencrypted local HTTP only on a trusted network. No passwords or query strings. |
| WebDAV | `https://media.example.org/dav/videos/` | Enter a collection URL. Use HTTPS Basic authentication if needed. Browse folders, move to the parent and play a file. |
| SMB | `smb://nas.local/Movies` | Enter a share name, optionally followed by a subfolder. Enter credentials separately. SMB 3 encryption is requested by default. Disable only for a trusted share if the server does not support encryption. |

The player uses read-only operations. A network video does not become a local download. Closing the Network view or disconnecting clears temporary playback state, credentials and attached network subtitles. Local library imports are separate.

## Check playback

1. Start the file, seek forward and back, pause, change speed, then choose the second audio and subtitle tracks.
2. Add a bookmark, close playback and select the same file on the same connection. Check that progress and the bookmark are available.
3. Disconnect and confirm the local library is unchanged. The source should remain on the server.
4. Try an incorrect password, an unavailable server and a link that redirects. Expect a recoverable error with no credentials displayed.
5. Test large files and poor connectivity separately. Check reconnect behavior, buffering, memory, battery and device audio. Do not paste private links into issue reports.

This pass targets native progressive media. HLS playlists, website extraction, remote downloads, provider sign-in, persistent network profiles, SMB server discovery and extended codecs are outside this test. A redirect requires entering the final address. External subtitles are selected manually from Files. Remote previews are disabled.
