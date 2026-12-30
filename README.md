# <img src="App/Assets.xcassets/AppIcon.appiconset/Cadence-128@2x.png" alt="" width="44" align="absmiddle"> awesome-spotify

**Cadence** is a native Mac app for discovering music on Spotify with Apple Intelligence.

[**Download Cadence for Mac ↓**](https://github.com/sderosiaux/awesome-spotify/releases/latest/download/Cadence.dmg) · macOS 14+ · Apple silicon and Intel · [First launch](#try-cadence-on-your-mac)

Apple hasn't notarized this build. Spotify search requires Premium and your own Spotify Client ID. You can try the demo or play pasted links through Spotify Desktop without a Client ID.

Start with a song you have on repeat. Keep the pulse, try something softer, or ask for *the same slow build, but with guitars*.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="assets/explore-still.webp">
  <img src="assets/explore.webp" width="100%" alt="From Glass Harbor, a click on Weightless plays Constellation Map. Sunrise leads to Soft Departure. Earlier covers stay within reach at the top.">
</picture>

Click a cover to play it and see where it leads. Curious about the turn you missed? Click an earlier cover in the top bar to go back without interrupting the music.

[How recommendations work](#how-recommendations-work) · [Save a moment](#save-the-moment-at-421) · [Set up Spotify](#try-cadence-on-your-mac)

## Start with a feeling

Press **⌘K** and try `hidden gems in dreamy trance 8 min`. French works too.

![Cadence interprets the request on device, recognizes dreamy trance, sets the length to about eight minutes and selects Less known.](assets/search.png)

Cadence looks for tracks between 7:30 and 8:30. With Embeat, **Less known** puts the deep cuts first. It compares popularity with other trance tracks of that length. Switch to **Most popular** without running another search.

Pick a track and type `+ post-rock` to blend in a second style while keeping the length. Or jump straight to `goto black metal` and browse new releases by genre in **Discover Albums** (⌘5).

## How recommendations work

[Apple's on-device AI](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) turns your description into search terms. Cadence finds a few starting tracks on Spotify. If they have little in common, it can try a different search.

With the optional Embeat catalog, Cadence looks for similar sounds across **45 million track profiles on your Mac**. Choose **More like this** on a favorite for up to 25 suggestions. Cadence checks local matches on Spotify before showing them.

In **Relevance** order, Love (L) pulls similar sounds up the current mix. Pass (X) pushes them down. This works on tracks with sound profiles and leaves your Spotify likes and queue alone.

## Save the moment at 4:21

The bass comes back after a long silence. Press **⌥⌘6**. Replay that moment and Cadence starts at 4:14, so you hear the silence too.

![In Moments, a heart at 4:21 in Outer Lane leads to two other saved passages, at 1:59 in Southbound and 3:14 in Slow Parallels.](assets/moments.webp)

Open **Moments** with ⌘6. Describe the drop to find others you've marked, or choose **Analyze my copy** to compare passages in audio files you own. Cadence never records Spotify audio. New catalog picks play from the start.

*These previews use sample tracks and custom tags. The demo is silent. Search and Moments require Spotify.*

## Try Cadence on your Mac

Open [Cadence.dmg](https://github.com/sderosiaux/awesome-spotify/releases/latest/download/Cadence.dmg), drag **Cadence** into **Applications** and open it from there. The [release page](https://github.com/sderosiaux/awesome-spotify/releases/latest) includes a SHA-256 checksum.

The app has an ad hoc signature. If macOS says it can't verify the developer, read [Apple's guidance](https://support.apple.com/en-us/102445). Only if you trust this build, go to **System Settings → Privacy & Security → Open Anyway** after the first attempt.

**Play a song you know.** Open Spotify Desktop, copy a track link and press ⌘I in Cadence to import it. Select the track, press Return and allow Cadence to control Spotify. This works without a Client ID.

**Try the silent demo.** Choose **File → Explore Demo Library**, select *Glass Harbor* and click **Explore from here**. Return to **File → Open Personal Library** to connect Spotify.

For search and recommendations, follow the Spotify setup below. Basic search works without Apple Intelligence or the Embeat files. On-device AI requires macOS 26+ on Apple silicon with Apple Intelligence enabled.

<details>
<summary><strong>Connect Spotify and play through your browser or another device</strong></summary>

1. Create a [Web API app for personal use](https://developer.spotify.com/dashboard) with a [Spotify Premium account](https://developer.spotify.com/personal/documentation/web-api/concepts/access-tiers).
2. Register `http://127.0.0.1:43821/callback` as the [redirect URI](https://developer.spotify.com/personal/documentation/web-api/concepts/redirect_uri).
3. In **Cadence → Settings → Spotify**, paste the public Client ID, leave **Playback & queue** enabled and click **Connect**. Approve access in your browser. Saved tracks and playlists are optional.
4. Choose an output at the bottom of Cadence. For playback without Spotify Desktop, choose **Open Web Player**, sign in and keep the tab open. Start a song there if the browser doesn't appear, then refresh the device list.

Spotify handles playback. With Spotify Connect, Option-click a cover to start at 2:00 on longer tracks.

</details>

<details>
<summary><strong>Enable sound matching and popularity with Embeat</strong></summary>

Get authorized copies of GD Studio's [three Embeat Parquet files](https://huggingface.co/datasets/GD-Studio/embeat_45m_spotify_tracks/tree/ae53c75e3ebc1c22de80d56abc179cdaf9efba2a/data) and [EmbeatMLP model.pt](https://huggingface.co/GD-Studio/embeat-track2vec/blob/69b0e6caa428b7415f72ea7ce8df53732e10cbad/checkpoints/EmbeatMLP/model.pt). Put them in `~/Music/Cadence/Embeat/` before launch or choose the folder in **Settings → Sound**. Cadence verifies the files and builds the index offline. Keep the originals for reinstalls.

Allow about 37 GB for the working catalog, 9.5 GB for the originals and extra space during preparation. Cadence never downloads the catalog. Artist and style discovery work through Spotify Search even if you skip this step.

Embeat compares whole tracks using characteristics such as tempo and energy. **Popularity** uses a historical [Spotify score](https://developer.spotify.com/business/documentation/web-api/reference/get-track) stored in Embeat. Cadence calculates relative ranks using artist genre tags and your duration and year filters. Unscored tracks sort last in either direction. **My Plays** holds personal counts you enter or import.

</details>

<details>
<summary><strong>Privacy, local data and backups</strong></summary>

Press B to listen later, S to snooze a track or T to tag it. Build a [smart playlist](assets/rule-editor.png) with ⇧⌘N. Your edits stay on this Mac.

**Library → Back Up Library** includes pasted links, their edits, personal play counts, tags and smart playlists. Restore replaces the current library. Backups exclude Moments, audio profiles and tracks added only through Spotify. Paste a track's link with ⌘I to keep it independently.

**Disconnect Spotify** removes those Spotify-only tracks and edits, Spotify pins, cached results, credentials, Moments and audio profiles. **Erase Local Data** clears the whole personal library but leaves Spotify authorization in Keychain. Both clear undo history. The Embeat catalog is separate.

Cadence sends search terms and playback requests to Spotify and fetches artwork from Spotify. The app has no analytics or Cadence server. Spotify results stay out of the language model. You can clear past searches in **Settings → Library**. The offline artist and style index uses [Wikidata](https://www.wikidata.org/wiki/Wikidata:WikiProject_Music) (CC0).

</details>

<details>
<summary><strong>Build from source and run tests</strong></summary>

Open [Cadence.xcodeproj](Cadence.xcodeproj) in Xcode and press ⌘R with the **Cadence** scheme selected, or build from the terminal. The first build fetches GRDB and the pinned DuckDB library used to read Parquet files. This release was built with Xcode 27.2.

```sh
git clone https://github.com/sderosiaux/awesome-spotify.git
cd awesome-spotify
xcodebuild -project Cadence.xcodeproj -scheme Cadence -destination 'platform=macOS' \
  -configuration Release -derivedDataPath .build/xcode-release \
  -onlyUsePackageVersionsFromResolvedFile build
open .build/xcode-release/Build/Products/Release/Cadence.app
```

Run `Tools/package-mac.sh` to create the universal disk image and checksum in `.build/distribution/`.

Run `swift test` for package tests. The optional UI tests use the keyboard and pointer. Quit Cadence before running them.

```sh
xcodebuild -project Cadence.xcodeproj -scheme Cadence -destination 'platform=macOS' \
  -configuration Debug -derivedDataPath .build/xcode test
```

</details>
