# Haru

**🇺🇸 English** (this page) · 👉 [한국어로 보려면 여기를 누르세요](README.md)

A personal music app that plays audio from YouTube, for Mac and iPhone. It's a test build made to share with friends.
**Please use it for personal use only.** Downloading YouTube videos or audio isn't allowed by YouTube's Terms of Service.

## What it does
- Imports your Spotify library and plays it from YouTube audio, with a music-video mode
- Live lyrics with translation
- YouTube tab: recommendations, watch history, likes and playlists from your account, Shorts, Picture in Picture, Ambient lighting
- Videos play at the highest quality available, and you can pick a quality yourself in Shorts
- Save songs and videos for offline listening
- Mac: Touch Bar lyrics, live waveform and volume controls; follows light/dark mode
- iPhone: video thumbnail and scrubber on the lock screen; Picture in Picture and background audio when you leave the app

## Install on Mac
1. Download `Haru-mac.zip` from [Releases](https://github.com/christiannomad/MusicGlass/releases), unzip it, and move the app into your **Applications** folder.
   (Apple Silicon Mac, macOS 26 or later)
2. If you see an "unidentified developer" warning the first time you open it, go to
   **System Settings › Privacy & Security** and click **Open Anyway** at the bottom.
   Or run this in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Haru.app
   ```
3. Install the required tools (needs [Homebrew](https://brew.sh)):
   ```bash
   brew install yt-dlp ffmpeg deno
   ```

### Connect your YouTube account (Mac)
Sign in to youtube.com in the browser you normally use (Chrome, Safari, Whale, Edge, Brave, Firefox, etc.),
then pick that browser on the app's YouTube screen. That's it.
- The app reads that browser's login cookies **only on this Mac** and never sends them anywhere.
- Chromium-based browsers show a Keychain prompt the first time. Choose **Always Allow**.
- For Safari, turn on Haru under **System Settings › Privacy & Security › Full Disk Access**.

### Connect Spotify (optional)
Follow the instructions on the app's Spotify screen: create an app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard)
and paste its Client ID into the app. (A Premium account is required by Spotify's policy.)

## Install on iPhone
`Haru-iOS.ipa` is unsigned, so you need to sign it with your own Apple ID when you install it.
1. Install [Sideloadly](https://sideloadly.io) on your computer (Windows and Mac both work).
2. Connect your iPhone with a cable, drag the ipa onto Sideloadly, enter your Apple ID, and press Start.
3. On the iPhone, turn on **Settings › Privacy & Security › Developer Mode** (it will restart).
4. Go to **Settings › General › VPN & Device Management** and **trust** the app under your Apple ID.
5. A free Apple ID needs a reinstall **every 7 days** the same way. Your data is kept.

## Bug reports and feedback
Open [Issues](https://github.com/christiannomad/MusicGlass/issues), press **New issue**, and choose the bug report or feature request template.
A screenshot helps a lot.

## Build it yourself (for developers)
```bash
./build.sh                 # Mac app → ./Haru.app
cd iOS && xcodegen generate && open MusicGlassIOS.xcodeproj   # iPhone (pick your Team under Signing)
./scripts/release.sh       # release files → release/
```
