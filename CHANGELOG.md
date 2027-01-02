# Changelog

## 0.23.1

- Fix preview and route startup when a guidance provider supplies JSON::PP booleans.

## 0.23.0

- Use SPIv3 guidance providers for previews and Bliss me there.
- Preserve provider sessions across multi-gap improvements with newly inserted anchors.
- Recover and release provider resource leases safely after interrupted jobs.

## 0.22.22

- Retain WARN as the default plugin log level.
- Include the updated plugin icon.

## 0.22.21

- Report enabled guidance providers and their actual contributions in preview summaries.
- Recognize ListenBrainz guidance in preview results and diagnostics.

## 0.22.20

- Reuse shared candidate inventories across unrelated listening-history updates.
- Run unmatched-file diagnostics in the background without delaying previews,
  and show the status and date of the most recently completed audit.

## 0.22.19

- Bundle optimizer 0.2.10 with bounded album- and artist-level listening
  guidance support for compatible providers.

## 0.22.18

- Allow previews and Bliss me there actions during Lyrion library scans on
  Unix-like systems using isolated database snapshots and live output checks.
- Keep Windows scan-time jobs blocked until non-blocking preparation is available;
  jobs overtaken by a scan fail safely and can be retried.

## 0.22.17

- Share candidate-library snapshots with Bliss Mixer Lab and refresh previously used scopes after library scans.
- Add debug logging for shared snapshot refreshes.

## 0.22.16

- Use consistent job terminology throughout the interface.
- Follow Bliss Mixer Lab's artist repeat identity by default when available.
- Respect provider-owned controls in guidance settings.

## 0.22.15

- Clarify run and result terminology in the Extras interface.
- Disable the spacing goal when repeat rules are disabled, while retaining the
  previous selection for later use and when reopening a run.

## 0.22.14

- Bundle optimizer 0.2.9 with earlier repeat-window feasibility checks and
  improved preservation of queue anchors for destination round trips.
- Report impossible repeat constraints before candidate preparation where
  they can be proven, including destination albums and fixed-gap previews.
- Localize scan-pause messages and report rejected destination actions through
  the player's error notification.
- Improve recent preview navigation layout.

## 0.22.13

- Add German translations for settings and Extras, including preview and route explanations.
- Size optional preview-history fields to fit their localized placeholders and values.

## 0.22.12

- Bundle optimizer 0.2.8, enabling combined automatic playlist improvement and
  duration-target extension with independent shorter/longer tolerances.
- Offer reusable Extras defaults, preserve virtual-library context, reuse
  on-demand candidate caches, and recover from transient preview status errors.

## 0.22.11

- Refresh release packaging with the current optimizer 0.2.7 and its source and license material.

## 0.22.10

- Bundle optimizer 0.2.7 and distribute version-specific source and
  third-party license material with the release.

## 0.22.9

- Make **Add spacing tracks as needed** use the optimizer's global
  minimum-total repeat-window repair instead of treating a calculated minimum
  size as an exact fixed-source extension target.
- Allow every frozen source gap to receive a different number of additions,
  add none at the beginning or end, and preserve the existing maximum-additions
  control as a hard global ceiling.
- Validate native per-gap counts, source subsequence, unique membership,
  candidate identities per physical gap, endpoint exclusion, and final artist,
  album, and track repeat proofs before a repaired preview can be accepted.
- Use a positional preflight for preserved source order so local repeat
  conflicts are not mistaken for an already feasible playlist; optimized
  source order is frozen before the native repair determines its real minimum.
- Retain globally valid multi-leg repairs when an isolated bridge detour check
  would reject one of their selected spacing tracks.
- Default player-queue output to the currently selected player, replacing its
  queue and starting playback after the preview is accepted.
- Bundle optimizer 0.2.6.

## 0.22.8

- Add **Fill every gap with N bridge tracks** as a preserved-order playlist
  workflow with an exact per-gap count.
- Plan all source gaps together so repeat windows, unique membership, and
  candidate reuse constraints apply to the complete generated playlist.
- Report live per-gap search progress and fail before expensive artifact or
  candidate preparation when fixed spacing cannot satisfy source-track repeat
  constraints.
- Bundle optimizer 0.2.5.

## 0.22.7

- Bundle optimizer 0.2.4 so destination routes enforce artist, album, and
  track repeat windows at their locked destination anchors.
- Fail fast when the configured `Bliss me there...` bridge budget cannot
  satisfy the repeat windows, instead of accepting an invalid direct route.

## 0.22.6

- Show a player-targeted Material error notification when an automatic
  `Bliss me there...` route fails before changing the queue.
- Return immediate preview-start feedback from Extras and keep its elapsed
  timer responsive while server-side preparation continues.
- Move cold candidate-inventory rebuilds out of Lyrion's main event loop,
  report their preparation phases, and run native background work at reduced
  CPU and I/O priority.
- Avoid repeated native-process polling and expensive re-hashing or playlist
  object inflation during preview preparation.

## 0.22.5

- Cover persistence of provider-declared enum overrides such as the Last.fm
  acquisition source on the host settings page.

## 0.22.4

- Add configurable MusicBrainz-aware artist repeat identities. The default
  blocks any shared credited artist, while primary-artist and exact Bliss
  credit modes remain available per job.
- Publish Lyrion contributor and MusicBrainz artist identities to the native
  optimizer so repeat windows use the selected policy during candidate
  admission and routing.
- Clarify the repeat-identity choices in settings, Extras, completed-preview
  diagnostics, and the algorithm guide.

- Relay validated structured diagnostics from native guidance providers back
  to the provider plugin that owns their Lyrion log category.
- Track direct Last.fm provider preparation through native optimizer
  diagnostics instead of fabricating an artifact-backed semantic provider
  state, preserving accurate fresh, degraded, and failed reporting.
- Support the optimizer's provider-facing candidate metadata flow so direct
  Last.fm scoring can match bounded candidates by title, artist, album,
  recording MBID, and artist MBIDs without changing Bliss eligibility.
- Update the strategy guide, guidance data flow, implementation history, and
  improvement backlog for the operational LastMix and API Key acquisition
  paths.

