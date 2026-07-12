# Volume normalization design

## Problem

Sounds in FROK's library have wildly different natural loudness (e.g. `quack.mp3` vs `air-horn.mp3`). Today the only volume control is `SoundEntry.volume` (0–150%, user-set per sound), so users have to manually re-tune volume for every sound they add to make them feel comparable. There is no correction based on the sound's actual content.

## Goal

At the default volume setting (100%), every sound should play back at roughly the same *perceived* loudness — a fixed baseline — regardless of how loud/quiet the source file is. This must be fully automatic and invisible: no new UI, no user-facing controls, no change to the existing 0–150% volume slider's meaning.

## Design

### Two independent gain factors

Final mixer gain for a sound = `userVolume × normalizationGain`

- **`userVolume`** — existing `SoundEntry.volume`, 0.0–1.5, set via the existing UI slider. Unchanged.
- **`normalizationGain`** — new, computed once per sound from the decoded audio buffer, corrects for the sound's natural loudness relative to a fixed target. Invisible to the user.

No additional clamp is applied to the product at playback time. Instead, `normalizationGain`'s own computation (below) already accounts for the full `userVolume` range (0–1.5), so the product is guaranteed not to clip regardless of slider position.

### Data model

- `SoundEntry.normalizationGain: Double?` (runtime)
- `StoredSoundEntry.normalizationGain: Double?` (persisted via `SoundPersistence`)
- `nil` means "not yet computed" — this is how existing (pre-feature) persisted entries are distinguished from entries that were computed and legitimately landed on `1.0`.
- `StoredSoundEntry.init(from:)` decodes this with `decodeIfPresent` so old `UserDefaults` records without the key decode to `nil` (no migration step needed, consistent with how `playbackMode` already defaults for legacy records).

### Computation algorithm

Runs once per sound, inside the existing off-main-thread preload path (`SoundLibrary.preload` → `Task.detached` that already decodes the `AVAudioPCMBuffer`). Computed alongside buffer decoding so it costs nothing extra on top of the existing async preload:

```
if rms < epsilon { return 1.0 }                     // effectively silent buffer — leave untouched,
                                                     // and guarantees rmsDBFS/rawGain below never see rms == 0

rmsDBFS = 20 * log10(rms)
targetDBFS = -20.0                                  // fixed constant, tuned for short SFX clips

rawGain = 10^((targetDBFS - rmsDBFS) / 20)

peak = max(|sample|) across the buffer
maxUserVolume = 1.5                                 // matches the existing 0–150% slider ceiling
peakSafeGain = peak > 0 ? 1.0 / (peak * maxUserVolume) : Double.infinity
                                                     // caps normalizationGain so that even at the
                                                     // slider's max (150%), peak*normalizationGain*userVolume
                                                     // can't exceed 1.0 (0 dBFS) — not just at 100%

gain = min(rawGain, peakSafeGain)
gain = min(gain, 4.0)                               // absolute ceiling — don't blow up near-silent/noise-floor files
```

The epsilon check runs *first* and returns early — this is the idiomatic Swift shape (a `guard`) and it means `rmsDBFS`/`rawGain` are never even computed for a silent buffer, rather than being computed as `±infinity` and then overridden. (An earlier draft of this spec had the check last, relying on `Double` tolerating `±infinity` intermediates safely — also correct, but the early-return shape is simpler to reason about and is what the implementation uses.)

`targetDBFS = -20.0`, `maxUserVolume = 1.5`, ceiling `= 4.0`, and `epsilon = 1e-4` (~ -80 dBFS) are named constants in code, not user-configurable.

**Known limitation:** RMS is computed over the entire buffer, including any leading/trailing silence. For clips with a long pause or tail, this understates perceived loudness relative to the clip's actual sounding portion and can over-boost `normalizationGain` for that sound. Acceptable for short SFX clips (this library's use case); not addressed here — a fix would require silence-trimming or windowed RMS, which is out of scope.

**Trade-off accepted:** for sounds where `peakSafeGain` is the binding constraint (i.e. `gain = peakSafeGain < rawGain`), the sound lands *below* `targetDBFS` at 100% volume, not just below it above 100% — reserving headroom for the full slider range costs ~3.5 dB (a factor of `maxUserVolume` = 1.5) of unification accuracy for those specific sounds at the default setting. Non-peak-limited sounds still land exactly on target at 100%. Clipping-free behavior across the whole slider is treated as more important than exact loudness matching for this subset of sounds.

### Where it plugs in

- `SoundLibrary.preload(entryID:)`: after decoding the buffer, if `entries[index].normalizationGain == nil`, compute it from the same buffer and persist (`persist()`) so it's calculated exactly once, ever, per sound — including for sounds that existed before this feature shipped (they backfill lazily on their next preload, which already happens for every entry at launch).
- `SoundLibrary.startPlayback` / `applyPlaybackVolume`: multiply `userVolume` by `entry.normalizationGain ?? 1.0` when setting `mixerNode.outputVolume`.
- `SoundLibrary.updateVolume`: same combined multiply when live-updating volume on already-active playbacks.

This applies uniformly to bundled sounds and user-added sounds, since both go through the same `preload` path.

### Non-goals

- No UI indicator, badge, or manual "renormalize" control.
- No per-sound opt-out — normalization is always on.
- No true perceptual/LUFS loudness model (K-weighting etc.) — plain RMS is the approximation, chosen as materially better than peak-only for this use case without the complexity of full loudness standards.

## Verification plan

No test target exists in this project (see `CLAUDE.md`) — verification is manual:

1. Build Debug, run the app.
2. Add/inspect two contrasting bundled sounds (e.g. `quack.mp3`, quiet, vs `air-horn.mp3`, loud) and confirm they play back at comparable loudness at the default 100% volume.
3. Confirm the 0–150% slider still behaves as a relative adjustment on top of the corrected baseline (turning it up/down still scales loudness as before).
4. Simulate the pre-feature state (a `StoredSoundEntry` blob without `normalizationGain`) and confirm it gets a computed value written back after the next preload, with no user action required.
