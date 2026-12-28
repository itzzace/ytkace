# YTKACE

An open-source YouTube enhancement for iOS.

News, test builds and giveaways: [Telegram](https://t.me/ytkace)

## Features

| Area | Included |
|---|---|
| Ad blocking | Video, feed and Shorts ads, Shorts sticker ads, product tags and Premium prompts |
| Downloads | Video, audio, Shorts and whole-playlist downloads, with a default quality, audio language and embedded subtitles; save to the library, Photos or the share sheet; sorting; backup and restore |
| Queue | Play next or play last without Premium, with reorder, swipe to remove, shuffle, loop and clear |
| Playback | Background audio, PiP, loop, sleep timer, default speed and quality, custom hold speed, auto fullscreen, zoom past 8x, end time, lock screen skip, Keep Playing and an HLS playback fix |
| Player | Speed, quality, loop, PiP and sleep timer buttons; hide any player or fullscreen button; keep controls visible; remove dimming, end screens and autoplay prompts |
| Gestures | Brightness and volume swipes with a YouTube volume boost, swipe, hold and tap to seek, custom double tap and two-finger tap to pause |
| Captions | Default captions and language, captions on AirPlay, and a transcript button to copy or share them |
| SponsorBlock | Category controls, progress markers, skip modes, skip notices and sounds, a player button to vote and submit segments, and DeArrow titles and thumbnails |
| Return YouTube Dislike | Dislike counts on videos and Shorts, with optional vote submission |
| Shorts | Limit, auto-scroll, play once, speed, progress bar, pinch to fullscreen, button cleanup, and hiding live Shorts, posts and pause suggestions |
| Home & Feed | Normal Home layout, stop feed previews, and remove Shorts shelves, mixes, posts, live videos, playables, AI summaries, filter chips and the Subscriptions channel list |
| AI channels | Hide channels on the AiSList blocklist and report AI channels from the ⋯ menu |
| Watch Page | Edit the button row; hide comments, comment GIFs and suggested videos |
| Sharing and links | iOS share sheet, share at the current time, clean copied links and open links directly |
| Interface | OLED black, 120 Hz on ProMotion screens, classic font, skip launch animation, menu and top bar cleanup, hold to copy text, enlarge avatars and save post images |
| Liquid Glass | Glass tab bar, top bar buttons, menus, sheets, player buttons and YTKACE popups on iOS 26, with shrink on scroll and a selected tab color |
| Tabs | Hide, reorder, rename and add YouTube destinations, with frosted or label-free tab bars |
| iPhone Duo | System tab bar in every position, video above the crease with controls below when half open like a laptop, the status bar hidden over the watch page video, and fullscreen video moved clear of the camera |
| Library | Downloaded video, Shorts and audio players with resume support |
| Settings | Quick Setup on first launch, searchable settings, 17 languages and a native YouTube settings section |

## Compatibility

- **iOS:** 15.0 and newer (tweak packages); the prebuilt IPAs follow their YouTube base
- **Architecture:** arm64
- **YTKACE:** 1.3.2

YouTube 21.51.1 requires iOS 17, so two IPAs are published:

| IPA | YouTube base | iOS |
| --- | --- | --- |
| `YTKACE_1.3.2_YouTube_iOS16_21.33.6.ipa` | 21.33.6 | 16.0 and newer |
| `YTKACE_1.3.2_YouTube_21.51.1.ipa` | 21.51.1 | 17.0 and newer |

Pick the 21.51.1 build unless you are on iOS 16. Either one installs with TrollStore or a developer-certificate sideloader.

Need a certificate? [FlareStore](https://flarestore.vip/p/ytkace)

## Install

**Jailbroken.** Add the repository in Sileo, Zebra or Cydia:

```
https://itzzace.github.io/ytkace/
```

Rootless and roothide packages are both published. The repository page also has an
[Add to Sileo](https://itzzace.github.io/ytkace/) button.

**Sideloaded.** Download the IPA for your iOS version from the [latest release](https://github.com/itzzace/ytkace/releases/latest) and install it with TrollStore, AltStore, SideStore or LiveContainer.

To get updates in AltStore, SideStore, Feather or FlareStore, add this source there and install YTKACE from it:

```
https://itzzace.github.io/ytkace/apps.json
```

Your sideloading app shows the YTKACE version at the end of YouTube's: `21.51.10303` is YTKACE 1.3.3 on YouTube 21.51. Feather always picks the newest YouTube, so on iOS 16 download the IPA instead.

**Open in YTKACE.** Sideloaded IPAs include a Safari extension that opens YouTube links in the app. Go to Settings → Apps → Safari → Extensions → Open in YTKACE (Settings → Safari on older iOS versions). Turn it on, set YouTube website access to **Allow**, then reload any open YouTube tabs.

## Build

Fork the repository, enable Actions, open the **IPA** workflow and provide a direct link to a decrypted YouTube IPA you are legally allowed to use. The completed workflow provides the injected IPA as an artifact. The **Deb** workflow builds the tweak package.

To build both IPAs in one run, fill in the second URL field as well: the workflow takes an iOS 16 base (21.33.6) and an optional iOS 17+ base (21.51.1), and uploads them as separate artifacts. Leaving the second field empty builds a single IPA.

## Settings

Open the YTKACE tab and tap the gear, or open YouTube Settings and choose YTKACE.
Both pages carry the same options, and the YouTube Settings section has a search bar.

## Screenshots

<p align="center">
  <img src="screenshots/framed/settings.png" width="220" alt="YTKACE settings">
  <img src="screenshots/framed/video-download-menu.png" width="220" alt="Video download menu">
  <img src="screenshots/framed/audio-player.png" width="220" alt="Audio player">
</p>

<p align="center">
  <sub>Settings · Downloads · Audio Player</sub>
</p>

<p align="center">
  <img src="screenshots/framed/glass-menu.png" width="220" alt="Liquid Glass menu">
  <img src="screenshots/framed/glass-quality-sheet.png" width="220" alt="Liquid Glass quality sheet">
  <img src="screenshots/framed/glass-download.png" width="220" alt="Liquid Glass download progress">
</p>

<p align="center">
  <sub>Liquid Glass · Menus · Sheets · Tab Bar</sub>
</p>

<details>
  <summary>More screenshots</summary>
  <br>
  <p align="center">
    <img src="screenshots/framed/shorts-download-menu.png" width="190" alt="Shorts download menu">
    <img src="screenshots/framed/tab-editor.png" width="190" alt="Tab editor">
    <img src="screenshots/framed/download-progress.png" width="190" alt="Download progress">
  </p>
  <p align="center">
    <img src="screenshots/framed/download-library.png" width="190" alt="Download library">
    <img src="screenshots/framed/video-player.png" width="190" alt="Downloaded video player">
    <img src="screenshots/framed/player-settings.png" width="190" alt="Player settings">
  </p>
  <p align="center">
    <img src="screenshots/framed/sponsorblock-settings.png" width="190" alt="SponsorBlock settings">
    <img src="screenshots/framed/audio-queue.png" width="190" alt="Audio queue">
  </p>
  <p align="center">
    <img src="screenshots/framed/playlist-download.png" width="190" alt="Playlist download menu">
    <img src="screenshots/framed/playlist-select.png" width="190" alt="Choosing videos from a playlist">
    <img src="screenshots/framed/playlist-downloading.png" width="190" alt="Playlist downloading">
  </p>
  <p align="center">
    <img src="screenshots/framed/library-playlists.png" width="190" alt="Downloaded playlists in the library">
    <img src="screenshots/framed/playlist-queue.png" width="190" alt="Queue while playing a downloaded playlist">
  </p>
  <p align="center">
    <img src="screenshots/framed/glass-settings.png" width="190" alt="Liquid Glass settings">
    <img src="screenshots/framed/glass-share-sheet.png" width="190" alt="Liquid Glass share sheet">
    <img src="screenshots/framed/glass-home.png" width="190" alt="Liquid Glass tab bar">
  </p>
</details>

## Privacy

YTKACE has no activation service, analytics or telemetry. Update Alerts, when on, checks GitHub once a day.

## Notes

The playback fix that shipped after 0.8.0 was taken from another project without credit and has been removed. The current Playback Fix is adapted from Mark02's YTPlaybackFix under the MIT license and is credited in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). If you find anything else that isn't credited, open an issue and it will be credited or removed.

## Contributing

Contributions are welcome — issues and pull requests both help.

For bug reports, include your device, iOS version and YouTube version.

For pull requests, keep each one focused on a single change and match the
surrounding style. Two things worth knowing:

- Hooks are installed by name through the helpers in `Tweak/Runtime/Hooking.h`,
  not a hooking framework, so a missing class or selector fails quietly instead
  of crashing on older YouTube versions.
- New user-facing strings go through `YTKACELocalized` and belong in
  `Resources/YTKACE.bundle/en.lproj/Localizable.strings`. Translations for the
  other 14 languages can follow separately.

Build instructions are above.

## Donate

If YTKACE is useful to you, you can support it on [Ko-fi](https://ko-fi.com/itzzace) or with crypto:

- **BTC:** `bc1q6ahl2mghgq34r3w26yhwevsza0vl8436gugxke`
- **LTC:** `LYQ2ivZ52d2zAsm896MwWEkPEi15WwprS4`

## License

YTKACE source is available under the [MIT License](LICENSE). See [Third-Party Notices](THIRD_PARTY_NOTICES.md) for components and services with separate terms.
