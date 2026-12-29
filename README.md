# Cadence

With Spotify connected, **Explore** starts with your recent search results when available. Click a suggestion to play it and explore from there. The label above each title tells you what connects it to your selection. Hover over a sparkle to see whether Apple Intelligence picked the track or the artist. **New paths** gives you another set of choices. Click a previous cover in the top bar to go back without interrupting playback.

Click a cover to play it. Click it again to pause. To browse without interrupting the music, click the title under a cover. Click the artist to hear more of their work. The **…** menu holds other versions, start times and the Spotify queue.

![Exploring from a song in the silent demo library](assets/listening.png)

Follow a Spotify mix in **Now Playing** (⌘3). **Love** (L), **Later** (B) and **Pass** (X) save a reference to the recording on this Mac. Click the same reaction again to clear it, or press ⌘Z. These choices leave your Spotify likes and playlists alone.

Open **Cadence Picks** (⌘4) for new tracks, or choose **Picks** to sort the undecided tracks in the current view. Love a remix and pass on the original mixes by that artist, and Cadence puts their remixes first. It matches artist credits and version labels using up to 50 Loves and Passes. **Later** sets a track aside without influencing the order. Your Spotify queue keeps its order.

Press **⌘K** and try `quiet trance 8 min` for tracks between 7:30 and 8:30. You can play the first covers while Cadence looks for more. Pick a track and try `plus planant` or `mélange avec du post-rock`. Cadence keeps the length you asked for. The note beside the track tells you why it came up.

When the bass comes back at 4:21, press **⌥⌘6** to save that moment without leaving the page. Press **⌘6** to explore from the current position. You can describe a moment you love or pick **Drop** to find other drops you've marked. Click the saved cover to hear the lead-in from 4:14 on Spotify Connect. A **Pass** here applies only to that passage.

If you have your own file of the same recording, choose **… → Analyze my copy** in Moments. Cadence estimates the tempo and compares changes in the sound with other tracks you've analyzed. It saves a profile on this Mac without copying the audio. Check the edition yourself when the file has no recording code. Only saved moments and matches between analyzed tracks can suggest a start time.

**More like this** finds up to 25 tracks close in sound to your selection. If Cadence has no sound matches, it looks for artists, collaborators, titles and related styles on Spotify. **Less like this** leaves those artists out of the current exploration without adding a Pass. Type `goto shoegaze` to start fresh. Use **⌘[** and **⌘]** to revisit recent selections without changing playback. Cadence keeps up to 16 steps in memory for this session.

On macOS 26 or later, **On device** means [Apple Intelligence](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) interprets your words locally. Try `nouveautés black metal`, `show my most played tracks` or `tag la sélection Voyage`. Review changes to your library before applying them. For suggestions, Cadence looks up the selected track, artists and styles in an offline index from [Wikidata](https://www.wikidata.org/wiki/Wikidata:WikiProject_Music) (CC0). The model can also use your labels, tags, notes and sound profiles from your own files. When the index has no match, Cadence can fall back to your search words. Spotify metadata stays out of the model. **Basic** uses built-in search rules when the model is unavailable. You can still use `+ jazz` to blend in a style, `goto` to jump, and ⌘K to find actions by name.

Choose **Search as words** if Cadence mistakes a title for a genre. **Filters** lets you narrow the search by artist, title, album, year range or ISRC. Choose **Extended** or **Remix** to look for that word in track titles.

**On Mac** marks results from earlier searches. A title lookup can often finish there. When exploring by sound, Cadence checks availability with Spotify even if it found the track locally. **More** or **+20** shows any remaining matches before fetching another page. **Reload** starts a fresh search. **Stop** keeps what you have. Spotify returns up to 10 items at a time and exposes up to 1,000 per query. Cadence checks the length locally. If a search runs out, try a different year range or a wider duration.

Switch between **Listen** (⌘1) and **Table** (⌘2) to keep your place while comparing versions or tagging a selection.

Open **Discover Albums** (⌘5) and choose **New Releases**. Try `black metal`, `trance atmosphérique` or a genre of your own with **Use as genre**. Spotify's album search has no genre filter. Cadence searches for tracks by genre and keeps albums released today or in the preceding 13 days. Albums without an exact date and releases outside Spotify's search window can be missing. Click a cover to play the matching track or the title to browse the full album.

**Hidden Gems** shows releases in Spotify's bottom 10% by popularity. For guest spots and remixes, choose **Appears On** in the track menu or search for them there. Click a compilation's cover to play the first track that credits that artist.

To skip a long intro, Option-click a cover. On tracks longer than two minutes, playback starts at 2:00. For a different time, choose **… → Start at…** on the track. Both use Spotify Connect, including the web player. The start time applies to that play only.

[Matching tracks](assets/deep-work.png) · [Rule editor](assets/rule-editor.png) · [Dark appearance](assets/library-dark.png) · [Mini-player](assets/mini-player.png)

## Build and run

The app targets macOS 14 or later. Build with Xcode 27.2 for the on-device features. Open `Cadence.xcodeproj` and run the shared **Cadence** scheme, or build from the repository root. The first build downloads GRDB and verifies the pinned DuckDB 1.4.4 archive for the bundled Parquet reader.

```sh
xcodebuild -project Cadence.xcodeproj -scheme Cadence -destination 'platform=macOS' \
  -configuration Release -derivedDataPath .build/xcode-release \
  -onlyUsePackageVersionsFromResolvedFile build
open .build/xcode-release/Build/Products/Release/Cadence.app
```

The project uses local ad hoc signing and the Automation entitlement. Keep the same installed build when testing permissions. macOS may ask again after a rebuild.

## Explore by sound

For a request like `trance space`, Apple Intelligence suggests search terms on your Mac. Cadence picks reference tracks from Spotify Search and compares their neighbors in GD Studio's local Embeat catalog. If the results are sparse, repetitive or far apart in sound, Cadence can try a second set of searches. The model gets your words and a short description of the problem. It never sees Spotify results.

The **by sound** count shows how many suggestions came from Embeat. Love or pass on a track to move similar sounds up or down in this selection. This works for tracks that have an Embeat profile and leaves your playback queue alone. Embeat compares whole tracks using descriptors such as tempo and energy. Cadence never records or analyzes the Spotify stream.

For a fresh install, keep the three [Embeat 45M Parquet files](https://huggingface.co/datasets/GD-Studio/embeat_45m_spotify_tracks/tree/ae53c75e3ebc1c22de80d56abc179cdaf9efba2a/data) and [EmbeatMLP model.pt](https://huggingface.co/GD-Studio/embeat-track2vec/blob/69b0e6caa428b7415f72ea7ce8df53732e10cbad/checkpoints/EmbeatMLP/model.pt) in `~/Music/Cadence/Embeat/`. Use authorized copies of those revisions. Cadence checks their hashes and rebuilds missing data offline at launch. **Settings → Sound** lets you choose another folder or pause preparation.

Allow about 37 GB for the working catalog in Application Support, plus temporary space during import. Keep a separate backup of the four inputs (9.5 GB). Library backups omit Embeat. Clearing Spotify’s cache or disconnecting leaves this independent catalog in place.

## Local library and Spotify Desktop

1. Press ⌘I, or focus the table and press ⌘V. Paste one Spotify track link or `spotify:track:…` URI per line. To name a track, append a space and your label. Check the new, duplicate and invalid counts before importing.
2. Select one or more tracks. Press T, type a tag and press Return. Use ⇧⌘N to build a smart playlist. Use ⌘F to filter the table or ⌘K to jump to a track, tag or action.
3. Open Spotify Desktop and sign in. Double-click a track or select it and press Return. Allow Cadence to control Spotify when macOS asks. Space toggles playback with the table focused. ⇧⌘M opens the mini-player.

Organizing links works offline without Spotify credentials. Desktop plays one URI at a time and may be controlling a remote device. Check Spotify for the actual output. If permission is denied, use **System Settings → Privacy & Security → Automation** or choose **Open in Spotify** on a track. Opening a link alone doesn't confirm playback. Quitting Cadence leaves Spotify running.

## Track details and personal totals

![Saved tracks with synthetic Spotify metadata and personal counts](assets/track-columns.png)

Click a column heading to sort the current list or Spotify page. Right-click the headings to customize the columns. **Added** means the date added to the current playlist or local library. **Saved** means the date you liked the track. For local links, select up to 100 rows and choose **Load Spotify Details** from the context menu while connected. Album, year and duration stay in memory.

**My Plays** shows your own totals. A dash means unknown. Spotify's [track API](https://developer.spotify.com/personal/documentation/web-api/reference/get-track) doesn't supply lifetime counts, and Cadence doesn't track listening. Right-click a row to edit its total, or use **Library → Import Play Counts** with a UTF-8 CSV or TSV. The optional header is `spotify_uri,plays`. Supply a track URI, URL or ID and a nonnegative integer per row. Import replaces matching totals without adding tracks or changing tags. These independent personal totals are included in backups and survive disconnection.

## Try the demo

Choose **File → Explore Demo Library**. The 16 sample tracks have their own database and a silent player. To start over, choose **Settings → Library → Reset Demo Library**.

1. Press ⌘2. Tag the first three rows `Focus`, the first two `Instrumental` and just Glass Harbor `Intense`.
2. Press ⇧⌘N and choose **Presets → Deep work**. Only Daylight Signal matches. Pin and save it.
3. In **All Tracks**, remove `Intense` from Glass Harbor in the inspector. Both tracks now appear in Deep work.
4. Press Return on either track. Press S and choose **Hide for 30 days**. The row disappears while the player stays active. ⌘Z restores it. Relaunch to check the pinned playlist and both results.

Use **File → Open Personal Library** to return to real playback.

## Connect a Spotify account

For personal, noncommercial use with a [Spotify Premium developer account](https://developer.spotify.com/personal/documentation/web-api/concepts/access-tiers).

1. Open **Cadence → Settings → Spotify** (⌘,). Create a personal Web API app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard), or use your existing one. Add any other permitted accounts in User Management.
2. Register and save `http://127.0.0.1:43821/callback` exactly. If the port is busy, change it in Cadence and register the new [redirect URI](https://developer.spotify.com/personal/documentation/web-api/concepts/redirect_uri) shown there.
3. Paste the public Client ID. Leave **Playback & queue** checked for Spotify Connect. Saved tracks and playlists are optional. Click **Connect** and approve access in your system browser. Leave Settings open until it says **Connected**. A fresh request expires after two minutes.
4. Pick **Explore**, **Saved Tracks** or **Playlists** in the sidebar. **Add to Cadence** or tag a result to keep its reference. Browsing alone leaves the personal library unchanged.
5. For a list, click the output at the bottom, choose an available Connect device and use **Play All** or **Play from Here**. **Up Next** shows the selection frozen at play time. Click **Read Live Spotify Queue** for the active device's queue. Shuffle and device settings may change the order.

To listen on this Mac with Spotify Desktop closed, choose **Open Web Player** in the output picker. Sign in to the same account and keep the tab open. Return to Cadence and select the browser. If it's missing, start playback in the tab and refresh the device list. Cadence remembers your preference for Connect and asks you to choose an available device in a new session.

Cadence uses [PKCE](https://developer.spotify.com/personal/documentation/web-api/tutorials/user-authorization-with-pkce) and a temporary loopback listener. It keeps the public ID in local preferences, the refresh credential in Keychain and the access token in memory. [Refresh grants expire after 180 days](https://developer.spotify.com/personal/documentation/web-api/concepts/refresh-tokens). Use **Authorize Again** after expiration or revocation. Launching with `--connect` explicitly starts setup for an unconnected personal library using a saved ID. Normal launches never open a sign-in page.

### Personal Web API capabilities

Checked against Spotify's [Personal API schema](https://developer.spotify.com/reference/web-api/open-api-schema-personal.yaml) and [scope reference](https://developer.spotify.com/personal/documentation/web-api/concepts/scopes) on December 28, 2026. Paths below start at `/v1`. With all three options enabled Cadence requests five scopes. Audio stays in the Spotify client. Cadence never writes to Spotify playlists or saved tracks.

| Feature | Request | OAuth scope |
| --- | --- | --- |
| [Account binding](https://developer.spotify.com/personal/documentation/web-api/reference/get-current-users-profile) | `GET /me` for `account_id` | Authorized access |
| [Search](https://developer.spotify.com/personal/documentation/web-api/reference/search) | `GET /search`, 10 per page. Tracks use `type=track`, artists use `type=artist`, albums use `type=album` with `tag:new` or `tag:hipster`. New releases by genre use `type=track` with `genre:` and `year:` | Authorized access |
| [Guest appearances](https://developer.spotify.com/personal/documentation/web-api/reference/get-an-artists-albums) | `GET /artists/{id}/albums?include_groups=appears_on`, 10 per page | Authorized access |
| [Album tracks](https://developer.spotify.com/personal/documentation/web-api/reference/get-an-albums-tracks) | `GET /albums/{id}/tracks`, 50 per page. Appears On checks each track's artist IDs | Authorized access |
| [Selected track details](https://developer.spotify.com/personal/documentation/web-api/reference/get-several-tracks) | `GET /tracks`, up to 100 selected IDs | Authorized access |
| [Saved tracks](https://developer.spotify.com/personal/documentation/web-api/reference/get-users-saved-tracks) | `GET /me/tracks`, 50 per page | `user-library-read` |
| [Playlists](https://developer.spotify.com/personal/documentation/web-api/reference/get-a-list-of-current-users-playlists) and [items](https://developer.spotify.com/personal/documentation/web-api/reference/get-playlists-items) | `GET /me/playlists`, `GET /playlists/{id}/items`, 50 and 100 per page | `playlist-read-private` and `playlist-read-collaborative` for the combined list |
| [Devices](https://developer.spotify.com/personal/documentation/web-api/reference/get-a-users-available-devices), [state](https://developer.spotify.com/personal/documentation/web-api/reference/get-information-about-the-users-current-playback) and [queue](https://developer.spotify.com/personal/documentation/web-api/reference/get-queue) | `GET /me/player/devices`, `GET /me/player`, `GET /me/player/queue` | `user-read-playback-state` |
| [Playback](https://developer.spotify.com/personal/documentation/web-api/reference/start-a-users-playback) | `PUT /me/player/play` (optional `position_ms`) or `/me/player/pause`, `POST /me/player/next` or `/me/player/previous`, each with `device_id` | `user-modify-playback-state` |
| [Seek](https://developer.spotify.com/personal/documentation/web-api/reference/seek-to-position-in-currently-playing-track) and [add to queue](https://developer.spotify.com/personal/documentation/web-api/reference/add-to-queue) | `PUT /me/player/seek`, `POST /me/player/queue`, each with `device_id` | `user-modify-playback-state` |

Spotify publishes no maximum URI count in the play request schema. Cadence asks before sending the first 100 tracks of a larger selection. It sends one ordered URI list starting at the chosen row. If a command times out, check Spotify before trying again. Cadence never retries an uncertain playback command or switches devices automatically.

A 403 can indicate account, source or device restrictions. For a 429, Cadence observes `Retry-After`. Spotify shares [quotas](https://developer.spotify.com/personal/documentation/web-api/concepts/rate-limits-personal) across the owner's apps and doesn't publish fixed thresholds.

## Keep your work

**Library → Back Up Library** saves pasted links, their edits, tag groups, rules and local pins as JSON. **Restore Library** previews the replacement counts. Restore replaces the current library in one transaction. Undo and redo work within the current session. A newer unsupported database or rule format opens read-only with **Export Database Copy** for recovery.

Track searches have no per-result expiry or scheduled refresh. Cadence clears the temporary cache when Spotify authorization expires or is revoked. Automatic searches from Explore stay out of your search cache. The cache contains no audio and macOS may reclaim the space. Empty it in **Settings → Library → Clear Search Cache**.

**Disconnect Spotify** removes the credential, account binding, cache, Spotify pins and entries added only through Spotify, including edits on those entries. Backups also exclude these entries. To keep one independently, paste its link before backing up or disconnecting. **Erase Local Data** clears the personal library and search cache and leaves authorization in Keychain. Both actions clear undo history, moments and sound profiles. Backups exclude moments and sound profiles. The personal and demo libraries live in `~/Library/Application Support/Cadence/`.

## Verification

```sh
swift test
swift test -c release
swift test -c release --filter warmPreview
xcodebuild -project Cadence.xcodeproj -scheme Cadence -destination 'platform=macOS' \
  -configuration Debug -derivedDataPath .build/xcode test
```

Quit Cadence before the UI run. Xcode uses the keyboard and pointer and launches a Debug build with a temporary library and isolated preferences.

The following measurements predate the listening view.

- On an Apple M4 Max with 64 GiB, macOS 26.7.3 and Swift 6.4.2, 41 Debug and 42 Release package tests passed. Coverage includes rule boundaries, migrations, failed restore rollback, concurrent refresh, callback replay, quota errors and device loss. The callback test uses a real loopback socket. Spotify HTTP, credential and permission failures use synthetic fixtures.
- Warm Release preview took 4.252 ms at p50 and 4.578 ms at p95 against a 100 ms p95 target. The benchmark warms 50 nested rules, then times 200 previews over 10,000 entries and 200 tags. It includes filtering, sorting, matching IDs and the next time boundary. It excludes loading, debounce and rendering.
- Three native UI tests exercised first launch, import, typing, bulk tagging, the demo sequence, the mini-player and restart. Window captures cover 720, 1024 and 1440 points. A separate `nettop` sample showed no Cadence traffic during local use.

### Live checks

Use a real link in the personal library. Allow Automation, press Return and verify sound, pause and resume in Spotify Desktop. Check that closing Cadence leaves playback alone. For Connect, authorize Premium, browse a saved track, choose an available device and start two tracks. Compare the selection with the live queue, edit a tag and confirm the queue stays unchanged. Test denial and disconnection on a disposable library. The automated checks do not verify audible playback, live account access, macOS permission dialogs or a VoiceOver session.
