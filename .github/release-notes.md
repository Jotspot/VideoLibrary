### Install

With [Homebrew](https://brew.sh): `brew install jotspot/tap/videolibrary` installs the app and its download tools, and the app opens straight away. Update with `brew upgrade`.

Or by hand:

1. Download **VideoLibrary.dmg** below and open it (or use **VideoLibrary.zip** and unzip it).
2. Drag **VideoLibrary** onto the **Applications** folder in the window that opens.
3. The app isn't notarized, so the first time you open it macOS will block it. Open **System Settings › Privacy & Security**, scroll down and click **Open Anyway**. (Or run `xattr -dr com.apple.quarantine /Applications/VideoLibrary.app`.)
4. Install the download tools: `brew install yt-dlp ffmpeg deno` (Settings › Tools can do this for you).

Requires macOS 26 (Tahoe) or later on Apple silicon.

### iPhone

Add `https://github.com/Jotspot/VideoLibrary/releases/latest/download/altstore.json` as a source in [AltStore](https://altstore.io) or [SideStore](https://sidestore.io), or download **VideoLibrary.ipa** below and open it with your sideloading app. Requires iOS 26 or later.
