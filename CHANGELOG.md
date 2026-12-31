# Changelog

## 0.12.0

- Use SPIv3 guidance providers for DSTM candidate selection.
- Preserve provider resource leases and recover interrupted sessions safely.

## 0.11.10

- Retain WARN as the default plugin log level.

## 0.11.9

- Fall back to LastMix's current-library DSTM when Bliss cannot add tracks, if
  LastMix is enabled. Recheck candidate membership and player context before
  adding tracks; LastMix applies its own selection rules.
- Update the plugin icon.

## 0.11.8

- Support ListenBrainz guidance for DSTM candidate selection and diagnostics.

## 0.11.7

- Shorten Last.fm selection evidence labels in the server log.
- Preserve the upstream fallback while guarding virtual-library restrictions.

## 0.11.6

- Speed up virtual-library candidate snapshot loading in the native mixer.
- Add separate debug timings for snapshot reading and track-ID resolution.

## 0.11.5

- Use prepared exact-credit listening-history indexes for real-time guidance
  without blocking Lyrion; preserve independent signals when an index is unavailable.
- Reuse shared candidate inventories across unrelated listening-history updates.

## 0.11.4

- Clarify and regroup the learned matrix, track selection and Material library settings.
- Replace the two library synchronization checkboxes with a four-mode selector and preserve existing preferences.
- Disable conflicting Lab controls when Material manages the player's library, with a localized link to Material settings.

## 0.11.3

- Fix native guidance policy serialization so configured numeric influences
  apply to track, album and artist listening-history signals.

## 0.11.2

- Keep DSTM running during library scans and improve recovery after unavailable seeds.
- Carry player libraries with Material queue transfers when enabled.
- Refresh Material's home lists after a player-library change; coalesce and delay refreshes to reduce a Lyrion temporary-table lock, which is not yet fully fixed.
- Optionally retry an empty genre-restricted DSTM mix after a player-library change, while preserving the new library and other filters.

## 0.11.1

- Share candidate-library snapshots with Better Call Bliss and refresh previously used scopes after library scans.
- Improve recovery after DSTM cannot use queue seeds and add debug logging for shared snapshot refreshes.
- Known limitation: DSTM may fail to add tracks during a library scan; genre restrictions can also prevent continuation after switching libraries.

## 0.11.0

- Restrict DSTM candidates to the player's effective virtual library.
- Add opt-in Material and player library synchronization and per-library Christmas-filter exceptions.
- Log the effective DSTM candidate library.
- Bundle bliss-mixer 0.11.8 with virtual-library candidate support.

## 0.10.9

- Respect provider-owned controls in guidance settings.

## 0.10.8

- Add German settings translations and clarify artist repeat identity options.

## 0.10.7

- Bundle mixer 0.11.7 and learner 0.1.3 with updated third-party notices.

## 0.10.6

- Bundle mixer 0.11.6 and learner 0.1.2, with version-specific source and
  third-party license material available alongside the release.

## 0.10.5 - 2026-10-16

- Cover persistence of provider-declared enum overrides such as the Last.fm
  acquisition source on the Lab settings page.

## 0.10.4 - 2026-10-16

- Publish MusicBrainz-aware artist identities and a configurable repeat
  identity policy to the native mixer.
- Default repeat-window matching to any shared credited artist, while keeping
  primary-artist and exact Bliss-credit modes available.
- Bundle `bliss-mixer` 0.11.5 with native MBID-aware repeat enforcement and
  the previously integrated guidance-host behavior.
- Preserve the established DSTM candidate-selection log format and provider
  observability.

## 0.9.1 - 2026-10-03

- Fix shared provider controls so Material Skin slider changes immediately
  become explicit Lab overrides and persist after save.
- Keep the existing guidance-provider settings layout, annotations, and
  inherited-default behavior intact.

## 0.8.0 - 2026-10-02

- Add the optional **Bliss Guidance: Library Signals** provider host. When it
  is installed and enabled, Lab obtains play-count, last-played, and
  library-age candidate refinements through the shared guidance protocol.
- Render provider controls with inherited defaults and host overrides, while
  retaining the direct local fallback only when no provider is discovered.
- Preserve trusted Lyrion URL-MD5 identities through the provider score
  request, restoring play-count, last-played, and library-age refinements and
  their established candidate-log metadata.
- Select the native mixer binary strictly for the current Linux architecture,
  including GNU ARMHF hosts.

## 0.6.1 - 2026-09-09

- Clarify Companion status by naming the upstream analysis database as
  `bliss.db`.

## 0.6.0 - 2026-09-08

- Remove the Lab-owned play-count setting now that play-count influence is
  configured and implemented by Bliss Mixer.
- Inherit Bliss Mixer's Static Weights, EIF, or Adaptive Weightings strategy
  and its shared Last.fm artist/play-count candidate refinements.
- Apply the Lab-owned Last.fm recording-similarity guidance to candidates from
  all three strategies; learned-matrix influence remains Adaptive-only.

## 0.5.0 - 2026-09-06

- Rename the companion plugin from Bliss Mixer Extensions to **Bliss Mixer Lab**.
- Switch the technical plugin identity, Perl namespace, command namespace,
  preferences, web paths, icon path, package names, and release metadata from
  `BlissMixerExt`/`blissmixerext` to `BlissMixerLab`/`blissmixerlab`.
- Publish platform packages as `lms-blissmixer-lab-*` archives with the
  sidecar mixer installed as `bliss-mixer-lab`.

## 0.4.3 - 2026-09-04

- Bundle bliss-mixer 0.10.1, built against bliss-mixer-core revision
  `a605edc2b61b525bd75bb3d350fd4b41235cf5d6`.

## 0.4.2 - 2026-09-04

- Place the three Lab track context actions, in their established order,
  immediately after Bliss Mixer's three actions.

## 0.4.1 - 2026-09-04

- Add INFO logs for all three Lab context actions, including the effective
  strategy, filters, seeds, resolved results, and failures.
- Add DEBUG logs for request parameters, seed/result paths, raw API responses,
  and HTTP/result/total timing.

## 0.4.0 - 2026-09-04

- Add distinct `Create bliss mix (Lab)` actions for track, album, and artist
  context menus.
- Add `Similar tracks (Lab)` and `Similar tracks by artist (Lab)` track
  actions, routed exclusively through the sidecar mixer.
- Pass the configured adaptive-weighting strategy and learned-matrix influence
  to interactive similarity requests while retaining all upstream filters.
- Extend the upstream-drift workflow to track the adapted interactive command,
  menu, API-response, and request-payload routines.

## 0.3.2 - 2026-09-03

- Add missing (mandatory) string token to strings.txt

## 0.3.1 - 2026-09-03

- Restore the historical centered Last.fm selection columns and distinguish
  artist `(a)`, track `(t)`, and combined `(a+t)` endorsements directly in the
  first column.
- Keep numeric support and weight calculations at debug level, while making
  the INFO summary report both artist and track matches as shares of the pool.
- Continue serving mixes while upstream analysis updates `bliss.db`, deferring
  one mixer refresh until analysis has finished.

## 0.3.0 - 2026-09-03

- Add bounded Last.fm similar-track guidance for local Bliss candidates, using
  recording MBIDs with normalized artist/title fallback.
- Collect track and artist evidence concurrently, accept partial results, and
  fall back after a short deadline without blocking DSTM playback.
- Combine track similarity with the existing artist endorsement and optional
  play-count influence without further enlarging their shared candidate pool.
- Preserve `bliss-only` and `last.fm-endorsed` diagnostics in combined
  selection logs, add recording evidence and play counts, and align every
  pipe-delimited column.
- Make Companion status collapsible and keep each section's separator inside
  the section so it disappears when the section is folded.
- Change Play-count influence to one-point slider steps and remove candidate-
  pool implementation details from its user-facing description.

## 0.2.0 - 2026-09-03

- Add a bidirectional play-count influence setting: negative values favor
  less-played tracks and positive values favor frequently played tracks.
- Expand the Bliss candidate pool progressively with the absolute play-count
  influence, while sharing Last.fm's existing 10x pool when both are enabled.
- Disable play-count influence when LMS was started with `--nostatistics` and
  explain how listening statistics are enabled.
- Group experimental mix settings and metric-learning controls into distinct,
  collapsible settings sections.
- Install the learner under its canonical `bliss-learner` name; only the mixer
  needs an Lab-specific filename for side-by-side process isolation.

## 0.1.6 - 2026-09-03

- Show the same live metric-learning details as BlissMixer: start time,
  elapsed duration, and the learner's current training phase and progress.
- Poll learner status every second while training and return to slower idle
  polling after completion.
- Route native learner notifications to the independent `blissmixerlab`
  command without changing the original BlissMixer notification contract.
- Clarify that the displayed compatible BlissMixer version is the installed,
  enabled version detected live by LMS.

## 0.1.5 - 2026-09-03

- Rename the user-facing plugin to **Bliss Mixer Lab**.
- Describe it as **Experimental and early-access extensions for Bliss Mixer**
  while preserving the `BlissMixerLab` technical identity and **Bliss (Lab)**
  Don't Stop the Music provider.

## 0.1.4 - 2026-09-03

- Restore the established `learned_matrix.json`, `training_triplets.json`, and
  `blissmixer-triplets-<timestamp>.zip` learning-data filenames.
- Migrate data created by BlissMixerLab 0.1.0-0.1.3 to the canonical filenames
  without overwriting an existing canonical file.

## 0.1.3 - 2026-09-03

- Match BlissMixer's persistent training-data backup folder control.
- Match BlissMixer's icon-only backup restore picker and automatic restore
  behavior after selecting a ZIP file.

## 0.1.2 - 2026-09-02

- Restore the LMS slider control for Learned matrix influence.
- Remove the mixer port from the user-facing settings and automatically select
  an available loopback port for the experimental mixer process.

## 0.1.1 - 2026-09-02

- Fix the LMS string catalog delimiters so the plugin name and settings labels
  are localized instead of appearing blank or as raw string IDs.
- Validate the string catalog format and every settings-page localization token
  in CI.

## 0.1.0 - 2026-09-02

- Create a standalone `BlissMixerLab` plugin identity.
- Add the independent **Bliss (Lab)** Don't Stop the Music provider.
- Reuse upstream Bliss Mixer preferences and its read-only analysis database.
- Isolate experimental mixer and learner binaries under Lab-specific names.
- Move the similarity survey, triplets, backups, and learned matrix into the
  sidecar namespace.
- Add an automated, checksum-verified release workflow that publishes all three
  platform packages and updates the LMS plugin feed.
