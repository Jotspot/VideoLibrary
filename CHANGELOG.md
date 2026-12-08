# Changelog

VideoLibrary versions are `YY.MM.N`: the year, the month, and the release number within that month.

## 26.12.2 — 2026-12-08

### New
- **Updates from inside the app.** VideoLibrary checks for a new version twice a day and downloads and verifies it in the background. When it's ready, a reminder at the top of your library offers **Update Now**: the new version is swapped in and the app reopens, with no download to open and no Terminal command to unblock it. Dismiss the reminder and it won't come back for that version. **Check for Updates…** is in the VideoLibrary menu, and Settings › General › **Updates** can turn the checks off (**Don't Check**). Updates start working from this version on, so install 26.12.2 from the website one last time.
- **Move to Applications.** Opened from Downloads, the Desktop or the disk image, VideoLibrary offers to move itself to Applications and removes the copy it was opened from.

### Fixed
- **Two songs no longer play at once.** Closing the window kept its music playing, and reopening it made a second player. A play command from the media keys or headphones (AirPods resuming, for example) then started the second song as well, and pausing or skipping changed both. A new window tab did the same. The app now has one music player that a closed window doesn't leave behind, the media keys control only that player, and window tabs are gone.
- **Music search works everywhere.** The search box did nothing in the Playlists view or on an open album, artist or playlist. It now filters those too, matches every word you type across title, artist, album, genre and file name, ignores accents, and says when nothing matches. The same search is on iPhone.

## 26.12.1 — 2026-12-06

### New
- **VideoLibrary for iPhone.** Download videos right on your iPhone (yt-dlp is built in), watch them offline with your caption style, Picture in Picture and AirPlay, and browse your YouTube feed in Suggestions. Install it with AltStore or SideStore: add the source `https://repo.mistr.uk/altstore.json`, or download **VideoLibrary.ipa** below. Needs iOS 26.
- **Sync with your iPhone.** Pair a phone in Settings › **iPhone**, and watch progress, videos and music sync whenever both apps are open nearby, over Wi-Fi, directly (like AirDrop) or over USB. Choose what the phone keeps with rules (channels, newest unwatched, recent days, videos in progress, a size limit), or send single videos with **Send to <iPhone>** in a video's right-click menu. Deleting never crosses devices.
- **Send with AirDrop.** A video's right-click menu sends it, with captions, thumbnail and watch progress, to another Mac or iPhone running VideoLibrary.
- **Caption text edge.** Settings › Captions has a separate **Text Edge** (drop shadow, outline, raised, depressed) that works with any background.
- **Hide Livestreams** in Suggestions (on by default) hides live, upcoming and past streams.

### Improved
- **Sharper downloads for 60 fps and vertical videos.** Resolution is now picked by the video's short side, so Shorts and portrait videos download at full size, and 60 fps videos no longer drop to 480p.
- **The low-quality banner can be dismissed** for videos you're happy to keep as they are.
- **A damaged library file no longer empties your library.** Unreadable entries are skipped, and a file that can't be read at all is kept as a copy before anything is saved.

## 26.11.4 — 2026-11-16

### New
- **Add downloaded songs to your playlists.** When an MP3 goes to Music, Add Video now lets you pick a **Playlist** (one of yours, or a new one) and a **Music folder**, so songs can join music you already have instead of always landing in their own "Downloaded Music" folder.
- **Default resolution in Settings.** Settings › Downloads › **Default resolution** sets what Add Video starts with, including **Audio Only (MP3)**. Picking something else in Add Video now only changes that one download.

### Improved
- **MP3 is now a Resolution choice.** **Audio Only (MP3)** sits at the bottom of Add Video's Resolution menu instead of a separate Video/Audio switch.

## 26.11.3 — 2026-11-13

### New
- **Download audio as MP3.** In Add Video, choose **Audio (MP3)** to save just the sound of a video or a whole playlist, with the title, channel and thumbnail built into each file. Add it to your **Videos**, to **Music** (as songs in the Music tab), or both, or save it to your **Downloads** folder.

### Improved
- **Cut-off playlist links are caught.** Add Video warns when a playlist link's ID is too short to be real, and if YouTube can't find the playlist, the downloads panel now says only the one video was saved instead of finishing silently.

### Fixed
- **Cancelling a download no longer shows "no video file was found".** A cancelled download was reported as a failure (and was sometimes started again on its own). It now just leaves the downloads panel.

## 26.11.2 — 2026-11-05

### New
- **Delete videos after watching them.** Turn it on in Settings › General › **Finished Videos** and pick when a video counts as watched: at the very end (100%), or earlier — 95%, 90%, 85%, 80% or 75% — so videos you stop during the credits or outro are cleaned up too. A video is deleted when you leave it, never while it's playing in the player, miniplayer or Picture in Picture. Videos you imported by linking them are only removed from the library; your own files are never deleted.

## 26.11.1 — 2026-11-04

### Fixed
- **Downloads no longer show as failed when the video was saved.** If YouTube stalled a caption download, yt-dlp gave up on the captions but still saved the video, and the app reported the whole download as failed, so the video only showed up after a relaunch. These now finish normally, and captions are fetched again later.
- **Clearer message for stalled downloads.** "Operation too slow" errors now explain that the connection stalled (usually YouTube slowing the network down for a while, or a VPN) instead of suggesting a tools update that won't help.

## 26.10.4 — 2026-10-29

### New
- **Delete several videos at once.** Click **Select** above the library (or ⌘-click a video) to pick videos; ⇧-click picks everything between two videos. Then delete them together with **Delete** (⌘⌫). **Select All** picks every video shown.
- **Delete a whole channel.** Right-click an uploader in the sidebar, or any of their videos, and choose **Delete All Videos by…**. While you're viewing one uploader, a **Delete Channel…** button does the same.

### Improved
- **Uploader folders are cleaned up.** When deleting leaves an uploader's folder empty, the folder is deleted from Finder too.
- **Your sort order is remembered.** The library keeps the sort you picked (and its direction) after you quit.

### Fixed
- **The Library button is easy to reach in full screen.** The full-screen player's top controls sat where the menu bar slides down, so it covered them when you moved the pointer up. They're now just below it.
- **Library takes you out of full screen.** Going back to the library from a full-screen video now exits full screen, even if the app was full screen before you opened the video. Turn this off in Settings › General › **Going back to the library exits full screen**.

## 26.10.3 — 2026-10-24

### New
- **SABR fallback for YouTube.** Some accounts and networks only get YouTube's newer SABR streams, which left downloads stuck at 360p. VideoLibrary now spots this as soon as yt-dlp picks a format, before anything downloads, and tries other YouTube clients (Safari's, then the TV app's) that often still get HD. Signed-in YouTube downloads now start with Safari's client, so they usually get HD on the first try; if another client works better, it's remembered for a few hours.
- **Optional SABR add-on.** If those don't get HD either, the downloads panel offers an experimental SABR add-on (a preview build of yt-dlp) and retries with it. You can also install it from Settings › Tools › Experimental, after several confirmations. It's checked against its published checksum, kept in Application Support, and never replaces your Homebrew yt-dlp.
- **Disk image download.** VideoLibrary now comes as **VideoLibrary.dmg**, with a window that shows where to drag the app and how to open it the first time. The zip is still available.
- **User manual.** A full manual is on the website, linked from Settings › Help and the Help menu (⌘?), along with What's New and Report a Problem.

### Improved
- **Faster "Contacting YouTube".** The app now asks yt-dlp only for the details it uses (about 4 KB instead of up to 12 MB per video), and after YouTube's bot check turns away a signed-out download it uses your sign-in straight away for the next 30 minutes.
- **Accurate download sizes for streamed videos.** The size no longer keeps growing during HLS downloads (it could show over 1 GB for a 200 MB video), and yt-dlp's up-front guess for these streams (often two or three times too big) isn't shown; the size appears once the download's own estimate has settled.
- **Clean progress between attempts.** When a download retries or switches to another YouTube client, the progress bar, size and speed start fresh instead of showing the last attempt's numbers.
- Settings › Tools: **Update All** is now above the Experimental section.

### Fixed
- **Saved sign-ins could be lost after an update.** If macOS's Keychain prompt was denied or closed after updating, the app replaced its encryption key, making saved sign-ins unreadable. It now waits and asks again instead.
- **Folders inside an added music folder now become playlists too.** Adding a folder of album or playlist folders used to give one big playlist; now each folder with songs is its own playlist under **Folder Playlists**, and you can collapse them.

## 26.10.2 — 2026-10-23

### New
- **Drag videos out of the library.** Drag any downloaded video's card to the desktop or a Finder folder to get a copy of the file. The library's own file is never moved.
- **Full Share menu.** Share now opens the standard macOS share menu (Messages, Mail, AirDrop, Notes and any other share extensions) instead of only AirDrop. It's in the video's right-click menu, the player's toolbar and the full-screen player.
- **Save to Downloads.** A new right-click option copies the video into your Downloads folder (without overwriting anything already there) and shows it in Finder.
- **Download straight to your Downloads folder.** Add Video's "Save to" menu has a new **Downloads Folder** choice: the video is saved to ~/Downloads as "Title.mp4" and isn't added to any library.

## 26.10.1 — 2026-10-19

The first public release.

### Highlights
- Download from YouTube, Nebula and the 1,000+ other sites yt-dlp supports, in the quality you choose, with plain-language errors and one-click fixes.
- Several libraries, including external drives, plus importing your own video files.
- An edge-to-edge player with hover controls, Picture in Picture, a miniplayer, frame stepping and resume.
- YouTube's auto-captions shown word by word, fully restyleable.
- Suggestions from your real YouTube feed, with Hide Shorts.
- Watch your library on your phone over Wi-Fi.
- An optional music player with playlists, Liked Songs, a queue and a floating Liquid Glass bar.
- Sign-ins and cookies encrypted at rest with a Keychain key.

### Fixed
- The playing song's title in the music list was unreadable when its row was selected.
