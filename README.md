# TwitchAdBlock

An iOS tweak that blocks video ads in the Twitch app. It supports Twitch 31.7 through 32.5 and runs on jailbroken devices (rootful or rootless `.deb`) or sideloaded as a patched IPA.

This is a fork of [level3tjg/TwitchAdBlock](https://github.com/level3tjg/TwitchAdBlock), whose maintainer no longer works on it, rewritten for current Twitch versions.

## How it works

Twitch inserts ads into the stream itself (server-side ad insertion, or SSAI). The app's player gets HLS playlists where ad segments take the place of live ones. So the tweak works on the playlists:

1. **Playlist interception.** A `NSURLProtocol` (`TWAdBlockPlaylistProtocol`) is installed on the Amazon IVS player's URL session only. It sees every usher master playlist and every `.m3u8` media playlist from `*.ttvnw.net` / `*.live-video.net`. Master playlists are only read. Media playlists are what the tweak changes, and only while Ad Block is on.
2. **Ad detection.** `TWAdBlockPlaylist` parses each media playlist and spots ad breaks by their `twitch-stitched-ad` DATERANGEs, `EXT-X-CUE-OUT`, and ad segment titles and URLs (`Amazon|…`, `DCM`, `/adsquared/`, …). Twitch leaves a finished ad in the playlist for about 30 seconds after the stream is back, so once enough live video follows it, the ad is cut out and the break counts as over.
3. **Backup streams.** When a break is announced, `TWAdBlockBackups` asks for a new playback token with a different player type (the last one that worked for the channel, then `mobile_feed`, `mobile_player`, `embed`, `popout`, `site`, `channel_home_live`, …, some of them also asked for as another platform such as `ios`, `android`, `ps4` or `ps5`), using the app's own request headers. It builds a new usher URL, picks the variant closest to what the player is watching, and serves the first playlist that has no ads and is no more than 20 seconds behind the stream, in place of the original. It tries up to three types each time the player refreshes the playlist, and carries on down the list next time.
4. **Seamless numbering.** The backup and the original count segments differently, and every SSAI break shifts the original's numbers and timestamps. To keep the player from replaying or skipping video, every media playlist for a channel is renumbered onto one timeline, lined up by `#EXT-X-TWITCH-LIVE-SEQUENCE` (Twitch's own number for the live segment), or by `PROGRAM-DATE-TIME` when there isn't one. A playlist that can't be lined up either way keeps its own numbers.
5. **Cleanup.** Ad DATERANGEs (which drive the yellow "Ad 00:00" bar) are removed from every media playlist the player gets. Prefetch and preload hints are removed only from playlists that signal an ad break, so low latency keeps working on the rest.

The tweak also:

- clears the client-side ad controllers (stream display ads, VAST) by hooking Swift weak references with [fishhook](https://github.com/facebook/fishhook)
- removes sponsored channel skins (the "Ad" banner under the player with a sponsor's logo and promo line) from GraphQL responses (Hide Promotions)
- hides the "Try Ad-Free" Turbo upsells (the Following tab button and the one in the player) (Hide Promotions)
- removes headliner ads from the Following tab
- filters `FeedAd` entries out of GraphQL feed responses
- turns off the app update prompt

The backup strategy draws on [Purple Adblock](https://github.com/arthurbolsoni/Purple-adblock) and on vaft ([pixeltris/TwitchAdSolutions](https://github.com/pixeltris/TwitchAdSolutions) and [ryanbr's fork](https://github.com/ryanbr/TwitchAdSolutions)).

### Limitations

- If no usable backup turns up, the last clean playlist is repeated for up to 10 seconds, then the ads play (with their markers removed).
- A break can show a second or two of ad before the swap.
- Twitch changes how it serves ads often, so expect things to break.

## Installation

### Jailbroken

Grab the rootful or rootless `.deb` from the latest [CI run](https://github.com/wkangg/TwitchAdBlock/actions/workflows/build.yml) (every push that changes the tweak builds both) and install it with your package manager.

### Sideloaded

Build a patched IPA from your own **decrypted** Twitch IPA (see [Building an IPA](#building-an-ipa)), then sideload it with the tool you normally use (AltStore, Sideloadly, TrollStore, …).

## Settings

In Twitch, go to your account menu → **Settings**, then the **TwitchAdBlock** row at the bottom.

| Setting | Default | What it does |
| --- | --- | --- |
| Ad Block | On | Turns ad blocking on or off |
| Signed-Out Backup Streams | Off | Experimental: during an ad, requests the backup stream as a signed-out viewer, because on the web, ones requested with the account often carried the same ad. A channel that refuses signed-out viewers gets signed-in requests again |
| Hide Promotions | On | Hides the sponsor banner under the player and the "Try Ad-Free" Turbo upsells (works with Ad Block off). If you update from a version without this setting, it starts out matching Ad Block |
| Ad Detection Log | Off | Records the stream tokens, playlists and ad breaks the player sees |
| View Log | | Shows the end of the log and lets you share the whole file |

The log lives at `Library/Caches/TwitchAdBlock.log` in the app's container (once it passes 5 MB, the older half is dropped). Each entry also goes to the device log as `[TwitchAdBlock] …`. To report a problem, turn the log on, watch until it happens, then share the log along with roughly when it happened.

To follow the device log live from a computer (along with Freemote's entries), use [pymobiledevice3](https://github.com/doronz88/pymobiledevice3):

```sh
uvx --python 3.13 pymobiledevice3 syslog live -e "\[Freemote\]" -e "\[TwitchAdBlock\]"
```

## Building

The tweak uses [Theos](https://theos.dev) and Logos.

```sh
git clone https://github.com/wkangg/TwitchAdBlock
cd TwitchAdBlock

make package                                # rootful .deb
THEOS_PACKAGE_SCHEME=rootless make package  # rootless .deb
```

### Building an IPA

Sideloaded builds need [theos-jailed](https://github.com/level3tjg/theos-jailed) and a decrypted IPA:

```sh
make package SIDELOADED=1 FINALPACKAGE=1 IPA=/path/to/Twitch.ipa
```

Set `TW_BUNDLE_ID=tv.twitch.beta` when patching the beta app.

You can also let GitHub Actions do it. Run the **CI** workflow by hand with a direct link to the decrypted IPA:

```sh
gh workflow run build.yml -R wkangg/TwitchAdBlock --ref master -f ipa_url=<url>
```

Optional inputs: `bundle_freemote` (also inject [Freemote](https://github.com/wkangg/Freemote) for BTTV, 7TV and FFZ emotes), `freemote_ref` (the Freemote branch to use, `master` by default) and `create_release` (save the IPA to a draft release).

The run fails without an IPA if [`tools/check.py`](tools/README.md) finds something in that Twitch version the tweak no longer matches.

## Project layout

| File | Purpose |
| --- | --- |
| `src/Tweak.x` | Hooks: IVS session setup, GraphQL token requests and responses, client-side ad controllers, Following tab, update prompt |
| `src/Sideloaded.x` | Sideload-only fixes: original bundle ID (for the low-latency player), keychain and app group containers |
| `src/AdBlock/NSData+TwitchAdBlock.m` | Token request recording, GraphQL response rewriting |
| `src/AdBlock/TWAdBlockPlaylistProtocol.m` | `NSURLProtocol` that intercepts master and media playlists |
| `src/AdBlock/TWAdBlockPlaylist.m` | HLS parsing: ad detection, variants, cleanup |
| `src/AdBlock/TWAdBlockBackups.m` | Backup tokens, variant matching, sequence alignment |
| `src/Log/TWAdBlockLog.m` | Debug log |
| `src/Settings/` | Settings entry (`Settings.x`), settings screen and log viewer |
| `include/` | Headers for the Twitch classes the settings entry uses |
| `tools/` | Scripts that check a new Twitch release against the tweak, see [tools/README.md](tools/README.md) |
| `vendor/fishhook/` | [fishhook](https://github.com/facebook/fishhook), vendored unmodified |
| `layout/` | Localized strings bundle installed with the tweak |
| `tests/` | Tests for ad detection and segment numbering. CI runs them on pushes and fork pull requests that change code; on a Mac, run `sh tests/run.sh` |

## License

[MIT](LICENSE)

fishhook is under the BSD 3-Clause license, see [vendor/fishhook/LICENSE](vendor/fishhook/LICENSE).
