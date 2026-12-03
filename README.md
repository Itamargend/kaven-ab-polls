<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Media/kaven-header-dark.svg">
  <img alt="Kaven — Native A/B Polls for Telegram Channels" src="Media/kaven-header-light.svg" height="68">
</picture>

# A/B Polls for Telegram Channels

Turn any channel poll into a native A/B test across wording, pictures, or videos. Readers see one version — with spoiler-blur reveal and watch-to-end locks — while channel owners get private A/B results with 95% confidence intervals and one-tap CSV, Excel, or PNG export.

Implemented end-to-end on both **iOS** (`TelegramMessenger/Telegram-iOS@24638bc`) and **Android** (`DrKLO/Telegram@21f7d10`) with full Light/Dark theme and English/Hebrew (RTL) parity.

![A/B Polls for Channels — Create, Split Readers, and Owner A/B Results](Media/preview.jpg)

- **Demo video (`1920×1920`, 60 fps, 19 s):** [`Media/demo.mp4`](Media/demo.mp4)
- **Full runnable forks (`ab-polls`):** [`Itamargend/Kaven-IOS`](https://github.com/Itamargend/Kaven-IOS/tree/ab-polls) ([diff](https://github.com/Itamargend/Kaven-IOS/compare/main...ab-polls)) · [`Itamargend/Kaven-ANDROID`](https://github.com/Itamargend/Kaven-ANDROID/tree/ab-polls) ([diff](https://github.com/Itamargend/Kaven-ANDROID/compare/main...ab-polls)) · [**Android `.apk` Release**](https://github.com/Itamargend/Kaven-ANDROID/releases/tag/v1.0-ab-polls)

---

## Why Native A/B Polls Are a Revenue Engine Waiting Inside Telegram

Telegram Channels are no longer broadcast lists — they are full-scale media businesses, product communities, newsrooms, and creator storefronts reaching hundreds of millions of readers every day. Yet channel owners still make their highest-leverage creative decisions by gut feel.

When a publisher wants to test two headlines, a creator wants to choose between two cover posters, or a brand wants to validate two product teasers before going to press, Telegram gives them two broken choices: post both publicly (polluting the feed and introducing order bias) or link out to an external survey tool (losing ~90% of readers the moment they leave the chat).

Native A/B Polls close that loop right where the audience already reads — and unlock a rare **dual-sided revenue engine** built entirely on monetization rails Telegram already owns:

1. **Telegram Stars (Pay-per-test and scale tiers):** Channel owners spend Stars to run larger audience splits, extended test durations, or multi-question research funnels. Audience insight becomes immediate, recurring Stars demand from the exact segment with the highest willingness to pay: commercial channels and creators.
2. **Channel Boosts (Level-gated power tools):** Unlocking Neutral baseline controls, geographic and language breakdowns, and one-tap CSV / Excel / PNG exports at higher Channel Boost tiers gives channel owners a concrete commercial reason to drive Premium boosts from their audience.
3. **Telegram Business & Telegram Ads (Higher platform-wide CTR):** Before putting paid budget behind a Telegram Ad or sponsored post, businesses can A/B test two creatives organically inside their own channel with blurred or watch-to-end validation, ship only the statistically proven winner, and lift click-through rates — directly increasing advertiser ROI, retention, and Telegram Ads revenue.

### Why this must be native — never a bot or Mini App

Third-party bots and Mini Apps cannot enforce a native spoiler-blur tap-to-reveal lock inside the channel bubble, cannot gate voting behind full-screen watch-to-end video playback, cannot silently assign each subscriber to a single feed message without cluttering the timeline, and immediately break the zero-friction trust of a standard Telegram poll. Only first-party client and server support makes a 50/50 split feel as effortless as tapping an ordinary poll.

---

## How It Works

### 1. Composer (`A/B Test`)
- Open **New Poll** in any channel and switch on **A/B Test** (`Split readers across versions`).
- Choose **Wording**, **Picture**, or **Video** from the segmented bar at the top of the sheet.
- Add **Version A (control)** and **Version B (variant)** back-to-back, plus an optional **Neutral** baseline in Picture or Video mode.
- Add up to **10 sequential questions** with **+ Add question** — readers see each follow-up only after voting on the previous one.
- Tap **Preview A/B test** before posting to inspect every variant and test the media locks.
- Results stay hidden until close (24 hours by default) and channel polls stay anonymous.

### 2. Reader Split & Media Locks
- Each reader is deterministically assigned to a single version (`SHA-256(userId + ":" + groupId) % versionCount`) and never sees the other variants.
- **Picture tests** render behind Telegram's native spoiler dust blur (`Tap to reveal`); voting stays locked until the picture is revealed.
- **Video tests** display `Watch to vote` and unlock voting only after the reader watches the clip to the end in the full-screen video viewer.
- Votes remain completely isolated per version.

### 3. Owner-Only `A/B Results` & Export
- Channel owners and admins see **A/B Results** directly under the poll bubble and in the message context menu.
- **Compare tab:** Clear-winner hero card with side-by-side creative thumbnails, animated `pts` / `%` lift toggle, 95% confidence Forest Plot, 3-tile KPI strip (`Total votes`, `Split`, `Revealed` / `Watched`), tappable version filter chips, answer bars with 95% CI whiskers, against-neutral lift bars, interactive 24-hour area-line chart, and country/language breakdowns.
- **Version tabs (`Version A`, `Version B`, `Neutral`):** Per-variant voter totals, reveal/watch completion rates, and option breakdowns.
- **Export:** One-tap **CSV (`.csv`)**, **Excel (`.xlsx`)**, and shareable **Results image (`.png`)**.

---

## Dual-Platform Implementation Footprint

| Platform | Pinned Upstream Base | New Feature Modules | Upstream Integration Patch | Total Feature Diff |
| :--- | :--- | :---: | :---: | :---: |
| **iOS** (Swift / UIKit / Display) | `TelegramMessenger/Telegram-iOS@24638bc` | 6 files (`+4,778` lines) | [`telegram-ios.patch`](ios/Integration/telegram-ios.patch) (`22` files, `+1,600 / -161`) | **28 files (`+6,378 / -161`)** |
| **Android** (Java / Android Views) | `DrKLO/Telegram@21f7d10` | 7 files (`+4,634` lines) | [`telegram-android.patch`](android/Integration/telegram-android.patch) (`12` files, `+1,639 / -35`) | **19 files (`+6,273 / -35`)** |

### Repository Layout

```text
kaven-ab-polls/
├── README.md
├── LICENSE
├── Media/
│   ├── demo.mp4                               # 1920×1920 @ 60 fps, 19 s (6.3 MB)
│   ├── preview.jpg                            # 2400×800 3-panel visual strip
│   ├── kaven-logo.svg                         # Kaven Split-Delta vector logo (Obsidian)
│   └── kaven-social-preview.png               # 1280×640 GitHub repository social preview
├── ios/
│   ├── Feature/
│   │   └── submodules/TelegramUI/
│   │       ├── Components/KavenAbPolls/       # BUILD, KavenAbTag.swift, KavenAbPolls.swift
│   │       ├── Components/ComposePollScreen/  # KavenPollPreviewSheet.swift
│   │       └── Sources/                       # KavenAbResults.swift, KavenResultsController.swift
│   └── Integration/
│       └── telegram-ios.patch                 # Pure upstream hooks against Telegram-iOS@24638bc
└── android/
    ├── Feature/
    │   └── TMessagesProj/src/main/
    │       ├── java/org/telegram/messenger/kaven/       # KavenAbTag, KavenAbPolls, KavenAbResults, KavenAbHebrew
    │       ├── java/org/telegram/ui/Components/poll/    # KavenPollPreviewSheet, KavenResultsActivity
    │       └── res/values-iw/strings.xml                # Hebrew (RTL) localization
    └── Integration/
        └── telegram-android.patch             # Pure upstream hooks against DrKLO/Telegram@21f7d10
```

---

## Proposed Production MTProto TL Schema

In production, Telegram's servers would assign buckets, enforce reveal/watch gates, and aggregate private owner results natively instead of posting parallel polls:

```tl
poll#... flags:# id:long closed:flags.0?true public_voters:flags.1?true
    multiple_choice:flags.2?true quiz:flags.3?true
    ab_require_view:flags.7?true
    question:TextWithEntities answers:Vector<PollAnswer>
    close_period:flags.4?int close_date:flags.5?int
    ab_group_id:flags.6?long ab_version:flags.6?int ab_version_count:flags.6?int = Poll;

pollAbMetrics#... version:int voters:int impressions:int revealed_or_watched:int
    results:Vector<PollAnswerVoters> = PollAbMetrics;

messages.pollAbResults#... flags:# ab_group_id:long variants:Vector<PollAbMetrics>
    min_confidence:double = messages.PollAbResults;

messages.getPollAbResults#... peer:InputPeer ab_group_id:long = messages.PollAbResults;
```

### Prototype Scope & Known Limits
Because this working prototype runs live against unmodified Telegram test servers:
1. **Client-side split:** Each variant (and follow-up question) posts as a standard Telegram poll tagged with an 8-byte ASCII option-ID prefix. The client computes `SHA-256(userId + ":" + groupId) % versionCount` and filters non-assigned versions out of the channel timeline and chat list preview. Unmodified stock Telegram clients see every posted version and unblurred pictures.
2. **Real votes + deterministic demo scale:** Every vote cast in the channel is real and counted per version on Telegram's servers, and local reveal/watch/vote events are stored on-device. To demonstrate `A/B Results` and exports at realistic channel scale (~10K votes, 95% CI Forest Plot, 24-hour curves, and geo/language splits), real votes layer cleanly onto a deterministic seeded dataset that produces identical numbers across both iOS and Android.

---

## Applying the Patches

Both integration patches are verified with `git apply --check` (zero errors, zero fuzz) against their pinned upstream commits.

### iOS (`TelegramMessenger/Telegram-iOS@24638bc`)

```sh
git clone --recursive https://github.com/TelegramMessenger/Telegram-iOS.git
cd Telegram-iOS
git checkout 24638bc

cp -R /path/to/kaven-ab-polls/ios/Feature/* .
git apply --check /path/to/kaven-ab-polls/ios/Integration/telegram-ios.patch
git apply /path/to/kaven-ab-polls/ios/Integration/telegram-ios.patch
```

### Android (`DrKLO/Telegram@21f7d10`)

```sh
git clone --recursive https://github.com/DrKLO/Telegram.git
cd Telegram
git checkout 21f7d10

cp -R /path/to/kaven-ab-polls/android/Feature/* .
git apply --check /path/to/kaven-ab-polls/android/Integration/telegram-android.patch
git apply /path/to/kaven-ab-polls/android/Integration/telegram-android.patch
```

### Full Runnable Forks & Two-Reader Testing

If you want to build and run directly without manual patching, use the standalone prototype forks (branded **Kaven**, configured for Telegram test servers, with no API keys committed):

- **iOS fork:** [`Itamargend/Kaven-IOS`](https://github.com/Itamargend/Kaven-IOS/tree/ab-polls) (`ab-polls` branch)
- **Android fork:** [`Itamargend/Kaven-ANDROID`](https://github.com/Itamargend/Kaven-ANDROID/tree/ab-polls) (`ab-polls` branch) + [**ready-to-install debug `.apk`**](https://github.com/Itamargend/Kaven-ANDROID/releases/tag/v1.0-ab-polls)

To test **Reader A** vs **Reader B** on a single device in debug/simulator builds, place a single-line file `kaven_demo_reader.txt` containing `A` or `B` in the app's documents/files directory and relaunch; remove the file to return to Owner mode.

---

## License & Attribution

Licensed under the **GNU General Public License v2.0** ([`LICENSE`](LICENSE)), matching upstream Telegram for iOS and Telegram for Android. **Kaven** is an unofficial design and engineering prototype not affiliated with Telegram.
