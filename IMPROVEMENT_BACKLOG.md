# Bliss Mixer Lab improvement backlog

This is a re-orderable list of proposed work. Move complete rows to change
priority; sizes are rough engineering estimates, not time commitments.

| Improvement | Intended outcome | Size | Status | Details |
| --- | --- | ---: | --- | --- |
| Prevent virtual-library playlist query locks | Address Lyrion's re-entrant temporary-table conflict upstream and investigate a guarded Lab-side compatibility fix for existing installations. | L | Reproduced; mitigation deployed; robust fixes proposed | [Virtual-library playlist query locks](#virtual-library-playlist-query-locks) |
| Harden DSTM during library scans | Extend coverage of the released scan-safe scoped inventory path under concurrent changes and platform-specific failures. | L | Released and live-tested; further edge-case testing remains | [DSTM during library scans](#dstm-during-library-scans) |
| Harden DSTM after switching player libraries | Extend verification of the released library-transition retry and recovery paths, including concurrent scans and mixed seeds. | L | Released; further edge-case testing remains | [Switching libraries during playback](#switching-libraries-during-playback) |
| Continue DSTM from non-library tracks | Let Bliss (Lab) continue from eligible Bandcamp, YouTube, or other remote tracks when a reliable seed can be established. | XL | Research and design needed | [Remote and streaming seeds](#remote-and-streaming-seeds) |
| Harden player-library queue transfers | Further verify the released opt-in copy, move and swap behavior under synchronized players, concurrency and partial failures. | L | Released and live-tested; exceptional cases remain | [Queue transfers and player libraries](#queue-transfers-and-player-libraries) |
| Improve exact-credit real-time guidance | Use a reusable, freshness-guarded index so exact Bliss-credit artist history can participate within Lab's real-time budget. | L | In progress; real-data mixer, Lab adapter and live DSTM contributions verified; review and release remain | [Library Signals design](https://github.com/chrober/lms-guidance-library-signals/blob/main/LISTENING_HISTORY_AGGREGATES_DESIGN.md) |

## Virtual-library playlist query locks

**Goal:** Fix the underlying Lyrion issue for all clients while providing a
safe way to use the fix before a Lyrion release is available. The Lab-side
compatibility work and the upstream server fix are separate deliverables; neither
has been implemented yet.

### Evidence and current mitigation

On 27 November 2026, changing a player's virtual library and refreshing Material
home lists produced `DBD::SQLite::db do failed: database table is locked` on
the Pi. At 19:40 and 19:46 the stack showed Material's `home-extra` album query
yielding through `main::idleStreams`; during that query Material's scheduled
library-totals update invoked Lyrion's playlist query. That query failed at
`Slim/Schema/ResultSet/Playlist.pm` line 129 while dropping the temporary
`library_playlists_<library_id>` table. No Lab DSTM retry appears in the error
stack. The interaction can potentially occur without Lab; the trace alone
does not establish which active SQLite statement held the lock.

Lab's Material/player synchronization currently requests a home-list refresh
when it changes the browsing library. This makes the overlap possible but is
not its only potential trigger. In a controlled muted-player test, an immediate
refresh reproduced the lock; a 750 ms delay also produced a lock. Four
switches with a two-second delay produced no new lock, which is not proof of
safety under load or multiple clients. A two-second, coalesced Lab refresh is
currently deployed as a **timing-based mitigation**, not a verified fix.

On 13 December 2026, the Pi logged the same failure at 14:12:00 and
14:13:35 during normal use, with the two-second delay still installed. Both
stacks show a Material `home-extra` album query yielding while iterating its
SQLite result; a scheduled Material `set-lib` totals update then called the
virtual-library playlist query, whose `DROP TABLE IF EXISTS
library_playlists_<library_id>` failed. This is stronger evidence that the
delay does not eliminate the conflict, but does not identify which client
issued `set-lib` or prove which active statement held the lock.

At inspection, both Lab Material/player synchronization directions were
enabled and Material's own **Set player's library** option was disabled. Lab
can therefore contribute library changes and home refreshes, but neither
backtrace contains a Lab DSTM call and the server-side conflict can also occur
independently of Lab. Lab mixes completed around the failures; the log does not
show database corruption.

**Reproduction to investigate:** With a populated virtual library and Material
home album lists enabled, arrange for a player-library change (`set-lib`) and a
home-page album refresh to overlap. Exercise multiple open clients and rapid
library/player switches, including the deployed two-second Lab delay. Capture
the SQL and both request/timer sequences, and repeat with Lab synchronization
disabled to distinguish a contributing Lab trigger from the underlying Lyrion
conflict. This is a suspected timing-dependent reproduction, not a guaranteed
sequence from the 13 December logs; identify the active statement before
claiming a definitive lock owner.

### Work to complete

- **Lyrion:** Investigate replacing the per-library temporary-table drop and
  recreation in `Slim/Schema/ResultSet/Playlist.pm` with an equivalent
  parameterized, re-entrant query (for example `EXISTS`), avoiding schema
  changes during the query. Prepare an upstream issue/change once verified.
  Preserve all playlist types, virtual-library membership, remote/non-file
  playlist items, search, folder queries, ordering and counts. Validate query
  plans and performance with large libraries and playlists. This addresses the
  observed schema-change conflict, not every possible SQLite lock.
- **Lab:** Explore a narrowly scoped, guarded runtime compatibility patch for
  affected Lyrion implementations while waiting for an upstream release. It
  must not edit Material or Lyrion files, must verify compatibility before
  patching, handle other extensions and plugin enable/disable/shutdown safely,
  and log when it is applied, skipped or removed. Fail safe on unknown or
  already-fixed server versions; do not overwrite another plugin's patch.
  A server-wide method replacement has global effects and is not yet proven
  safe: evaluate maintainability and whether to make it opt-in before shipping.
- **Verify together:** Reproduce overlapping home-extra and library-totals
  requests, including rapid switches, multiple clients and players, active
  playback, and scans. Compare results and latency with the unpatched server;
  verify no table-lock errors and no missing/incorrect playlists. Confirm the
  fix works independently of Lab's own refresh request and that an unknown or
  fixed Lyrion version remains untouched.
- Once the compatibility fix is proven, reassess removing the two-second Lab
  delay. Remove the compatibility patch when supported Lyrion versions include
  the upstream fix, subject to safe detection and an explicit migration plan.

## DSTM during library scans

**Current status:** The scan-safe shared-inventory path is released. A real Pi
test added tracks within the selected virtual library during an active scan.
The observations and proposed checks below are retained as historical evidence
and additional reliability work, not a claim that the feature is unimplemented.

**Requirement: Bliss (Lab) DSTM must continue working while a Lyrion library
scan is active.** A scan must not indefinitely prevent eligible tracks from
being added, freeze playback or the UI, or require a server restart to recover.

The shared candidate-inventory implementation must support this requirement
while preserving the selected player-library scope and existing genre and
repeat rules. Design and test a safe way to provide candidates even when no
usable snapshot was previously built; do not silently broaden the library or
admit invalid tracks. Consider how to use a previously verified snapshot during
database changes, handle removed or unavailable tracks, and refresh after the
scan. Do not assume a stale snapshot is always safe. Transient database locks or
worker failures must be handled and reported, with bounded retries and
automatic recovery.

On 14 November 2026, DSTM inventory capture repeatedly failed with an empty
worker response while a scan was active; Lyrion also reported a database lock.
The relationship between the scan, lock and worker failure remains unproven.
See [Switching libraries during playback](#switching-libraries-during-playback)
for the observed sequence.

After the scan on 14 November, two completion notifications queued the same
two previously requested scopes. At 19:30, the refresh of “Alles ohne
Hörbücher” (`4d2ba37f`) detected that `bliss.db` had changed during validation
and failed safely. Christmas (`695435a5`) then refreshed successfully, and a
retry of “Alles ohne Hörbücher” also completed. This demonstrates refresh
retry, not by itself DSTM recovery or continued operation during a scan.

At 19:37, a later Lab DSTM attempt using three Sue Foley tracks as seeds:

- Restarted the native mixer after detecting a changed `bliss.db`, then
  reported it ready.
- Reported a cached shared inventory for Christmas at 19:37:25 and applied
  the configured Christmas-exclusion override. This is a Lab cache hit; it
  does not establish cross-host reuse or identify which operation built it.
- Sent the mixer request at 19:37:54, around 29 seconds after logging the
  candidate library. The mixer scored 852 tracks and reported 20 usable, no
  genre rejections, and 256 ms native processing time.
- Selected Alanis Morissette’s “O Tannenbaum” and Halford’s “Light of the
  World” at 19:37:58, roughly 45 seconds after the DSTM request began. A later
  read-only inspection confirmed both tracks in the Wohnzimmer queue following
  the Sue Foley album. This verifies this post-scan continuation, not operation
  while a scan is active.

The debug-only “would have chosen” comparisons subsequently listed tracks
outside Christmas for the static, isolation-forest and alternative adaptive
strategies. They are hypothetical comparisons, not the two actual additions.
The comparison request builder does not pass the candidate-library snapshot;
investigate whether comparisons should use the same scope so their results are
meaningful and cannot be mistaken for actual selected tracks.

Investigate the approximately 11 seconds from DSTM start to the cache hit and
the subsequent approximately 29-second gap before the mixer request; do not
attribute either delay to the shared inventory without further measurements.
The code prepares an artist-repeat identity snapshot between the library log
and request log; determine whether this accounts for the gap. Measure the full
path, including host-side preparation and responsiveness, and verify cross-host
reuse after refresh.

Verify on the Pi with both warm and missing snapshots, active scans and
concurrent library changes. Check that eligible in-scope tracks are actually
added, playback and the UI stay responsive, other players are unaffected, and
normal freshness and refresh behavior resumes after the scan.

## Switching libraries during playback

**Current status:** Lab has a released, configurable genre-preference retry
after a player-library change; it retains the selected library and other hard
filters. The historical incident below motivated it. Mixed seeds, concurrent
scans and failure recovery still merit broader testing.

On 14 November 2026, while an album from “Alles ohne Hörbücher” was playing,
the browsing and player library were switched to “Christmas”. The expected
behavior was to retain the existing queue as seeds and add eligible Christmas
tracks from the newly selected player library. Manually adding Christmas tracks
afterward did not restore the expected continuation.

### Reproduction sequence

The following records the observed sequence; repeatability and the precise
conditions responsible for each failure still need to be established.

1. With the shared-inventory development builds installed, enable Bliss (Lab)
   DSTM for a player and select “Alles ohne Hörbücher” as its library.
2. Start playing a local album from that library, leaving the album's tracks
   in the queue as DSTM seeds.
3. While the album is playing, switch both the Material browsing library and
   the player's library to “Christmas”. The player library is configured to
   allow Christmas tracks despite the normal Christmas exclusion.
4. Let DSTM attempt to extend the queue. Expect it to preserve the existing
   queue and select eligible additions from Christmas; in the observed run it
   added none and reported that the genre filter rejected all candidates.
5. Manually add individual Christmas tracks to the queue and trigger subsequent
   DSTM attempts. In the observed run these also added nothing, but failed at
   shared-inventory capture instead. Capture the server log and any worker
   error details; do not assume this second failure always occurs.

The Pi's development build logged two distinct failures:

- At 19:06, the shared inventory was built for Christmas, the Christmas
  exclusion was overridden, and the native mixer scored 849 candidates; all
  849 were rejected by the genre filter. Investigate the interaction between
  source-derived genre restrictions and the new candidate library, rather than
  assuming the library switch itself failed.
- At 19:08–19:09, subsequent attempts, including with Christmas seeds, failed
  earlier: the shared-inventory client received empty or malformed JSON while
  capturing the candidate library. A Lyrion SQLite database-lock error occurred
  nearby; whether it caused the worker failure is not yet established.

The “Auto-mixing from random tracks in current playlist” lines in this trace
come from collecting comparison seeds for adaptive debug diagnostics; they do
not establish that tracks were selected or added to the queue.

Investigate both failures and their relationship to shared-inventory work.
Define how a new player library interacts with seed genres and Christmas
exclusions, preserve the existing queue and scope restrictions, and make sure
DSTM can recover after temporary worker/database failures. Test switches in
both directions, mixed old/new-library seeds, explicit genre settings, empty
results, concurrent scans and subsequent retries on the affected player.

## Remote and streaming seeds

Currently, Lab first obtains seed metadata from the player's queue and passes
seed track paths to the native mixer. The mixer looks those paths up in
`bliss.db` for their analyzed features. A remote track displayed as a seed by
Lyrion is therefore not necessarily an acoustically usable Bliss seed.

On 14 November 2026, a Bandcamp queue produced visible seed titles with empty
artist names, followed by no new Bliss tracks. The log does not establish
whether every seed was absent from `bliss.db` or why the artist metadata was
empty; investigate both boundaries before selecting a solution. Some other
remote services are explicitly treated differently in Lab's current code.

Explore, without assuming equivalent coverage or quality:

- Resolve a remote recording to an **exact, confidently matched** analyzed
  local recording using available stable identifiers and metadata. Handle
  ambiguous matches, versions, missing metadata and unavailable IDs safely.
- Investigate whether legally and technically feasible temporary acoustic
  analysis of a remote track can supply a seed vector without adding the track
  to the user's library. Consider service terms, permissions, streaming access,
  latency, memory, cancellation, privacy and cache retention.
- Evaluate a clearly identified metadata/semantic fallback when acoustic
  evidence is unavailable. Do not describe a similar artist or track as an
  exact recording match, or as a Bliss acoustic comparison; decide whether
  such a fallback fits the product's Bliss-first behavior and should be opt-in.

Newly selected tracks must still respect the player's candidate library and
existing repeat and genre rules. Preserve the queue and keep DSTM able to
recover when no safe seed is available; do not silently start an unrelated
random mix. Report the seed source and failure reason clearly while preserving
established log formats. Test single and mixed local/remote queues, missing or
incorrect metadata, multiple versions, service failures, and player-specific
recovery with real examples before claiming support.

## Queue transfers and player libraries

Material offers move, copy and swap actions for player queues, including from
the long-press menu on the queue count and duration. The players can have
different assigned virtual libraries. Add an opt-in Lab setting that makes the
virtual library stick with its queue:

- **Copy:** the destination adopts the source queue's library; the source keeps
  its queue and library.
- **Move:** the destination adopts the source queue's library. Decide what
  happens to the source player's library after its queue is cleared.
- **Swap:** both players adopt the library associated with their incoming queue.

The released implementation hooks Material's transfer command, captures both
effective libraries before the transfer, and updates them after a successful
response. It warns if a lookup or update fails, or a concurrent change is
observed. Material's own **Adjust player library** option must be disabled.
The source player's library is left unchanged after a move. JavaScript and
settings tests cover the local behavior. Copy, move and swap were verified
against real Pi players through the JavaScript served by Lyrion; the actual
Material UI and synchronized-player cases still need verification.
Lab holds DSTM for the participating players before starting a transfer and
rechecks it after releasing the hold. In-flight results are discarded while
held or if the player's library changes. Holds expire after 120 seconds if a
client disappears; test real synchronized players and unusually slow transfers
before considering this behavior verified.
Material's native swap can discard tracks when player libraries differ, so
the local implementation temporarily removes both restrictions while swapping
and restores the libraries associated with the incoming queues afterward.

Remaining questions and validation:

- Verify inherited and removed libraries, partial failures, concurrent actions,
  and the brief non-atomic interval between queue and library updates.
- How should this interact with Material's player-library options, Lab's
  browser/player synchronization, multiple clients, synchronized players and
  DSTM requests already in progress? Define precedence and rollback/error
  handling, and make the scope of any preference clear to users.

Preserve existing queue actions and playback when the option is disabled.
