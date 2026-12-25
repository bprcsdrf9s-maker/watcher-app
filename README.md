# Watcher

A native iPhone and iPad app for your Stremio account.

- **Sign in with Stremio.** Use your email and password, or a code if your account uses Apple or Facebook.
- **Home.** A featured title, then a short list of rows: Continue Watching, Explore (Movies, TV Shows, Sports), My List, Picked for You, Live Sports, the Top 10s, a trending list of movies and one of shows, and Because You Watched. The Explore tiles open every other list your addons have, with genre filters. Profile → Advanced → Show Every Row on Home puts them all on Home.
- **Search.** Searches every addon that supports it. Before you type, a Genre drop-down browses the popular movies or shows of one genre.
- **Library.** Your saved titles, filterable by Movies or Series. Tap + on any title to save it.
- **Details.** Season tabs and an episode list, plus a Play or Resume button that remembers your episode.
- **Streams.** Grouped by addon, with quality badges (4K, Dolby Vision, HDR, HEVC, Atmos, size), a ⚡ mark on cached debrid results, and a "Play Best Match" button.
- **Two built-in players.** The app picks one automatically:
  - **Apple's player** for MP4/MOV/HLS. You get AirPlay to the Apple TV, Picture in Picture, and native controls.
  - **mpv** for MKV, AVI, WebM, DTS/TrueHD audio, and anything Apple's player can't open. It has audio and subtitle track menus, addon subtitles, playback speed, and double-tap to skip.

  If Apple's player can't open a file, mpv takes over at the same spot. To force one player, long-press a stream, or change the default in Settings.
- **Set Up Streaming.** A new Watcher account (or one with no stream sources) gets a one-screen setup: copy add-ons from a Stremio account, or paste a source's link. Pressing Play with no sources opens it too. Add-ons themselves live under Profile → Advanced.
- **Progress syncs to Stremio.** Continue Watching stays in step with your other devices, using Stremio's own rules: 70% counts as watched, and finishing an episode moves Continue Watching on to the next one.
- **Play a File.** On the Library tab, opens any video from the Files app.
- **Built for both devices.** A sidebar and two-column layouts on iPad, a tab bar on iPhone.

Torrent-only streams (no debrid) can't play in the app. Debrid streams, like your TorBox setup, play normally.

---

## Install on iPhone with AltStore (no Mac needed for updates)

Every push to `main` makes GitHub build the app on one of its Macs (about 15 minutes) and publish it as a release with an AltStore/SideStore source. Watch progress in the repo's **Actions** tab.

1. In AltStore, go to **Browse → Sources → +**. In SideStore, go to **Sources → +**. Add:
   `https://github.com/bprcsdrf9s-maker/watcher-app/releases/latest/download/source.json`
2. Open **Watcher** and tap **Free** or **Install**.
3. Every new GitHub build shows up as an update.

With a free Apple ID, sideloaded apps need refreshing every 7 days. AltStore and SideStore do this in the background.

**If a build fails:** open the failed run in **Actions**. Its Summary lists the error lines. Send those to Claude.

**Why the repo is public:** AltStore has to download the app without a GitHub login, and GitHub's Mac builds are free for public repos. Nothing private is in the project, because you sign in to Stremio inside the app.

---

## Install from a Mac with Xcode (iPad, other iPhones, Apple TV)

You need Xcode 16 or newer. The Xcode project is still named `Matinee` inside; the app it installs is Watcher.

1. Run `xcodegen generate` in this folder (`brew install xcodegen` first if needed).
2. Open `Matinee.xcodeproj`.
3. Pick the **Matinee** scheme for iPhone/iPad, or **MatineeTV** for Apple TV, and your device as the destination.
4. Under **Signing & Capabilities**, pick your Personal Team. If Xcode says the bundle ID is taken, change it.
5. Press **Run**.

With a free Apple ID, apps installed this way stop opening after 7 days; running them again from Xcode renews them.

**Releases install themselves:** the maintainer's Mac checks for a new release every few minutes and installs it on the Mac, iPhone, iPad and Apple TV, so publishing a release is all an update needs. The script that does this lives on that Mac, not in this repo. The two servers (`accounts-server`, `tmdb-proxy`) aren't part of it: deploy them separately when their code changes.

To build an `.ipa` instead: `bash build-ipa.sh` writes `Watcher.ipa`, which you can install with AltServer (**menu-bar icon → Sideload .ipa…**).

---

## Project layout

| Folder | What's in it |
|---|---|
| `Matinee/Stremio` | Stremio account API, addon protocol, library entries and progress rules, stream quality parsing |
| `Matinee/Views` | Home, Search, Library, details, stream picker, sign-in, settings |
| `Matinee/Player` | Apple player, the mpv player (via MPVKit), progress tracking |
| `project.yml` | XcodeGen spec (iOS 18+, iPhone + iPad, MPVKit 1.1.0) |
| `ci/` | Build and publish scripts used by the GitHub workflow |

The API calls, addon URLs and progress rules follow Stremio's open-source core (`stremio-core`).
