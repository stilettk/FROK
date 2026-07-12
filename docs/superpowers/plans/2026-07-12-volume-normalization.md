# Volume Normalization Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every sound plays back at roughly the same perceived loudness at 100% volume, via a hidden per-sound gain correction computed once from the decoded audio buffer.

**Architecture:** A new pure-math unit (`SoundNormalization`) computes a `normalizationGain: Double` from a sound's RMS/peak, using a fixed target loudness and a peak-safety cap that accounts for the full 0–150% volume slider range. `SoundLibrary` computes this once per sound (during the existing preload step) and persists it, then multiplies it into every place mixer gain is set, alongside the existing user-set `volume`.

**Tech Stack:** Swift, AVFoundation (`AVAudioPCMBuffer`, `AVAudioMixerNode`), existing `SoundLibrary`/`SoundPersistence` patterns.

## Global Constraints

- `targetDBFS = -20.0` — fixed RMS loudness target, not user-configurable.
- `maxUserVolume = 1.5` — matches the existing 0–150% volume slider ceiling; must be folded into the peak-safety formula, not applied only at 100%.
- `gainCeiling = 4.0` — absolute cap on `normalizationGain`, regardless of how quiet the source is.
- `rmsEpsilon = 1e-4` (~ -80 dBFS) — below this, treat the buffer as silence and leave gain at `1.0`.
- No new UI, no per-sound toggle, no manual "renormalize" control — fully automatic and invisible.
- **This project has no test targets** (see `CLAUDE.md`) and the user has explicitly decided not to add one for this feature — every task's verification step is "build + manual check," not automated tests. Do not add an XCTest target.
- Build command: `xcodebuild -project FROK.xcodeproj -scheme FROK -configuration Debug build` (run from repo root).
- Design source of truth: `docs/superpowers/specs/2026-07-12-volume-normalization-design.md` — read it before starting if anything here is ambiguous.

---

## File Structure

- **Modify** `FROK/Models/SoundEntry.swift` — add `normalizationGain: Double?` to `SoundEntry` and `StoredSoundEntry`, threaded through both initializers and the `stored`/`init(stored:)` conversions. `nil` = "not yet computed," distinguishing legacy persisted records from ones that were computed and happen to equal `1.0`.
- **Create** `FROK/Services/SoundNormalization.swift` — pure gain-computation logic, isolated from `AVAudioEngine`/playback concerns. One responsibility: given a decoded buffer, return the gain multiplier.
- **Modify** `FROK/Services/SoundLibrary.swift` — wire `SoundNormalization` into the existing `preload` (compute + persist once) and playback paths (`playEntry`, `startPlayback`, `applyPlaybackVolume`, `updateVolume`) so the computed gain is combined with user volume wherever mixer gain is set.

---

### Task 1: Add `normalizationGain` to the sound data model

**Files:**
- Modify: `FROK/Models/SoundEntry.swift`

**Interfaces:**
- Produces: `SoundEntry.normalizationGain: Double?`, `StoredSoundEntry.normalizationGain: Double?` — consumed by Task 3.

- [ ] **Step 1: Add the field to `SoundEntry` and its initializer**

Replace the `SoundEntry` struct (currently lines 3–35) with:

```swift
struct SoundEntry: Identifiable, Equatable {
    let id: UUID
    var alias: String
    var bookmarkData: Data
    var bundledResourceName: String?
    var volume: Double
    var normalizationGain: Double?
    var hotkey: SoundHotkey?
    var playbackMode: SoundPlaybackMode
    var loadStatus: SoundLoadStatus
    var playbackState: SoundPlaybackState

    init(
        id: UUID = UUID(),
        alias: String,
        bookmarkData: Data,
        bundledResourceName: String? = nil,
        volume: Double = 1.0,
        normalizationGain: Double? = nil,
        hotkey: SoundHotkey? = nil,
        playbackMode: SoundPlaybackMode = .oneShot,
        loadStatus: SoundLoadStatus = .loading,
        playbackState: SoundPlaybackState = .idle
    ) {
        self.id = id
        self.alias = alias
        self.bookmarkData = bookmarkData
        self.bundledResourceName = bundledResourceName
        self.volume = volume
        self.normalizationGain = normalizationGain
        self.hotkey = hotkey
        self.playbackMode = playbackMode
        self.loadStatus = loadStatus
        self.playbackState = playbackState
    }
}
```

- [ ] **Step 2: Add the field to `StoredSoundEntry`, its initializer, and its decoder**

Replace the `StoredSoundEntry` struct (currently lines 37–74) with:

```swift
struct StoredSoundEntry: Codable, Equatable {
    let id: UUID
    var alias: String
    var bookmarkData: Data
    var bundledResourceName: String?
    var volume: Double
    var normalizationGain: Double?
    var hotkey: SoundHotkey?
    var playbackMode: SoundPlaybackMode

    init(
        id: UUID,
        alias: String,
        bookmarkData: Data,
        volume: Double,
        hotkey: SoundHotkey?,
        playbackMode: SoundPlaybackMode = .oneShot,
        bundledResourceName: String? = nil,
        normalizationGain: Double? = nil
    ) {
        self.id = id
        self.alias = alias
        self.bookmarkData = bookmarkData
        self.bundledResourceName = bundledResourceName
        self.volume = volume
        self.normalizationGain = normalizationGain
        self.hotkey = hotkey
        self.playbackMode = playbackMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        alias = try container.decode(String.self, forKey: .alias)
        bookmarkData = try container.decode(Data.self, forKey: .bookmarkData)
        bundledResourceName = try container.decodeIfPresent(String.self, forKey: .bundledResourceName)
        volume = try container.decode(Double.self, forKey: .volume)
        normalizationGain = try container.decodeIfPresent(Double.self, forKey: .normalizationGain)
        hotkey = try container.decodeIfPresent(SoundHotkey.self, forKey: .hotkey)
        playbackMode = try container.decodeIfPresent(SoundPlaybackMode.self, forKey: .playbackMode) ?? .hold
    }
}
```

Note: `CodingKeys` here is the compiler auto-synthesized enum (matches every stored property by name) — same mechanism already relied on for `bundledResourceName`/`hotkey`/`playbackMode` above. No explicit `CodingKeys` declaration exists or is needed; adding the `normalizationGain` property automatically adds a matching case, and the auto-synthesized `encode(to:)` will call `encodeIfPresent` for it (same as it already does for the other two `Optional` properties in this struct).

- [ ] **Step 3: Thread the field through `stored`/`init(stored:)`**

Replace the `extension SoundEntry` block (currently lines 76–102) with:

```swift
extension SoundEntry {
    var stored: StoredSoundEntry {
        StoredSoundEntry(
            id: id,
            alias: alias,
            bookmarkData: bookmarkData,
            volume: volume,
            hotkey: hotkey,
            playbackMode: playbackMode,
            bundledResourceName: bundledResourceName,
            normalizationGain: normalizationGain
        )
    }

    init(stored: StoredSoundEntry) {
        self.init(
            id: stored.id,
            alias: stored.alias,
            bookmarkData: stored.bookmarkData,
            bundledResourceName: stored.bundledResourceName,
            volume: stored.volume,
            normalizationGain: stored.normalizationGain,
            hotkey: stored.hotkey,
            playbackMode: stored.playbackMode,
            loadStatus: .loading,
            playbackState: .idle
        )
    }
}
```

- [ ] **Step 4: Build and verify it compiles**

Run: `xcodebuild -project FROK.xcodeproj -scheme FROK -configuration Debug build`
Expected: `** BUILD SUCCEEDED **`. (No behavior change yet — `normalizationGain` is unused outside this file until Task 3.)

- [ ] **Step 5: Commit**

```bash
git add FROK/Models/SoundEntry.swift
git commit -m "Add normalizationGain field to sound data model"
```

---

### Task 2: Pure gain-computation logic

**Files:**
- Create: `FROK/Services/SoundNormalization.swift`

**Interfaces:**
- Consumes: `AVAudioPCMBuffer` (standard AVFoundation type, already used throughout `SoundLibrary`).
- Produces: `SoundNormalization.analyze(buffer: AVAudioPCMBuffer) -> Double`, `SoundNormalization.computeGain(rms: Double, peak: Double) -> Double` — consumed by Task 3.

- [ ] **Step 1: Write the file**

```swift
import AVFoundation
import Foundation

enum SoundNormalization {
    static let targetDBFS = -20.0
    static let maxUserVolume = 1.5
    static let gainCeiling = 4.0
    static let rmsEpsilon = 1e-4

    static func analyze(buffer: AVAudioPCMBuffer) -> Double {
        let (rms, peak) = measure(buffer: buffer)
        return computeGain(rms: rms, peak: peak)
    }

    static func computeGain(rms: Double, peak: Double) -> Double {
        guard rms >= rmsEpsilon else { return 1.0 }

        let rmsDBFS = 20 * log10(rms)
        let rawGain = pow(10, (targetDBFS - rmsDBFS) / 20)
        let peakSafeGain = peak > 0 ? 1.0 / (peak * maxUserVolume) : Double.infinity

        return min(min(rawGain, peakSafeGain), gainCeiling)
    }

    private static func measure(buffer: AVAudioPCMBuffer) -> (rms: Double, peak: Double) {
        guard let channelData = buffer.floatChannelData else { return (0, 0) }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return (0, 0) }

        var sumOfSquares = 0.0
        var peak = 0.0

        for channel in 0..<channelCount {
            let samples = channelData[channel]
            for frame in 0..<frameCount {
                let sample = Double(samples[frame])
                sumOfSquares += sample * sample
                peak = max(peak, abs(sample))
            }
        }

        let sampleCount = frameCount * channelCount
        let rms = sqrt(sumOfSquares / Double(sampleCount))
        return (rms, peak)
    }
}
```

`floatChannelData` is non-nil here in practice: every buffer in this app is created via `AVAudioPCMBuffer(pcmFormat: file.processingFormat, ...)` (see `SoundLibrary.loadPCMBuffer`), and `AVAudioFile.processingFormat` is always non-interleaved 32-bit float — the guard is defensive, not expected to trigger.

The `rms == 0` (or `< rmsEpsilon`) early-return is intentional and must stay *first*: if it ran after the `rmsDBFS`/`rawGain` lines instead, `log10(0)` (`-infinity`) and `pow(10, +infinity)` (`+infinity`) would be computed first — safe in Swift (no crash, no exception), but only because nothing else touches `rawGain` before this guard would otherwise discard it. Keep the early return where it is; don't reorder it after adding future logic.

- [ ] **Step 2: Build and verify it compiles**

Run: `xcodebuild -project FROK.xcodeproj -scheme FROK -configuration Debug build`
Expected: `** BUILD SUCCEEDED **`. (This file isn't called from anywhere yet — nothing to manually verify behaviorally until Task 3 wires it in.)

- [ ] **Step 3: Commit**

```bash
git add FROK/Services/SoundNormalization.swift
git commit -m "Add SoundNormalization: RMS-based gain calculation"
```

---

### Task 3: Wire normalization into `SoundLibrary` preload and playback

**Files:**
- Modify: `FROK/Services/SoundLibrary.swift`

**Interfaces:**
- Consumes: `SoundEntry.normalizationGain` (Task 1), `SoundNormalization.analyze(buffer:)` (Task 2).
- Produces: n/a (terminal task — this is the end-to-end feature).

- [ ] **Step 1: Add the combined-gain helper**

Add this private static method to `SoundLibrary` (place it near the other private helpers, e.g. right above `private func uniqueAlias`):

```swift
private static func effectiveGain(volume: Double, normalizationGain: Double?) -> Double {
    volume * (normalizationGain ?? 1.0)
}
```

- [ ] **Step 2: Compute and persist `normalizationGain` once per sound, in `preload`**

Replace the `preload` method with:

```swift
private func preload(entryID: UUID) async {
    guard let index = entries.firstIndex(where: { $0.id == entryID }) else { return }

    entries[index].loadStatus = .loading
    let needsNormalization = entries[index].normalizationGain == nil

    do {
        let url = try resolveAndAccessURL(for: entryID)
        let (buffer, computedGain) = try await Task.detached(priority: .userInitiated) {
            let buffer = try Self.loadPCMBuffer(from: url)
            let gain = needsNormalization ? SoundNormalization.analyze(buffer: buffer) : nil
            return (buffer, gain)
        }.value

        guard let currentIndex = entries.firstIndex(where: { $0.id == entryID }) else { return }
        buffers[entryID] = buffer
        entries[currentIndex].loadStatus = .loaded
        if let computedGain {
            entries[currentIndex].normalizationGain = computedGain
            persist()
        }
    } catch {
        guard let currentIndex = entries.firstIndex(where: { $0.id == entryID }) else { return }
        entries[currentIndex].loadStatus = .failed(error.localizedDescription)
        Logger.frok.error("Failed to preload sound: \(error.localizedDescription, privacy: .public)")
    }
}
```

This computes `normalizationGain` exactly once ever per sound (guarded by `needsNormalization`), inside the same off-main-thread `Task.detached` that already decodes the buffer — no extra async hop. Sounds persisted before this feature shipped have `normalizationGain == nil` and get backfilled the first time they go through this path (which already happens for every entry at launch, per `SoundLibrary.init`).

- [ ] **Step 3: Apply the combined gain when starting playback**

Replace `playEntry` with:

```swift
private func playEntry(id: UUID) {
    guard let buffer = buffers[id],
          let index = entries.firstIndex(where: { $0.id == id }),
          entries[index].loadStatus == .loaded else { return }

    if entries[index].playbackMode == .restart {
        stopPlaybacks(for: id, manualFromUI: false)
    }

    let gain = Self.effectiveGain(volume: entries[index].volume, normalizationGain: entries[index].normalizationGain)

    do {
        try startPlayback(entryID: id, buffer: buffer, gain: gain)
    } catch {
        Logger.frok.error("Failed to play sound: \(error.localizedDescription, privacy: .public)")
    }
}
```

- [ ] **Step 4: Rename `startPlayback`'s parameter from `volume` to `gain`**

Change the `startPlayback` signature and its `applyPlaybackVolume` call:

```swift
private func startPlayback(entryID: UUID, buffer: AVAudioPCMBuffer, gain: Double) throws {
    let playerNode = AVAudioPlayerNode()
    let mixerNode = AVAudioMixerNode()

    engine.attach(playerNode)
    engine.attach(mixerNode)

    let format = buffer.format
    engine.connect(playerNode, to: mixerNode, format: format)
    engine.connect(mixerNode, to: engine.mainMixerNode, format: format)

    try ensureEngineRunning()

    applyPlaybackVolume(gain, to: mixerNode)

    let playback = ActivePlayback(entryID: entryID, playerNode: playerNode, mixerNode: mixerNode)
    activePlaybacks.append(playback)
    syncPlayingAny()
    refreshPlaybackState(for: entryID)

    playerNode.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
        Task { @MainActor in
            self?.playbackFinished(playbackID: playback.id)
        }
    }

    playerNode.play()
}
```

(Only the parameter name and the `applyPlaybackVolume` call argument change — the rest of the method body is unchanged from the current implementation.)

- [ ] **Step 5: Remove the stale 0–1.5 clamp from `applyPlaybackVolume`**

Replace:

```swift
private func applyPlaybackVolume(_ volume: Double, to mixerNode: AVAudioMixerNode) {
    mixerNode.outputVolume = Float(min(max(volume, 0), 1.5))
}
```

with:

```swift
private func applyPlaybackVolume(_ gain: Double, to mixerNode: AVAudioMixerNode) {
    mixerNode.outputVolume = Float(gain)
}
```

This clamp used to be safe because its only input was the user's own 0–1.5 volume. Now the input is `userVolume × normalizationGain`, which can legitimately exceed `1.5` (e.g. a quiet sound with `normalizationGain = 2.0` at 100% user volume) — clamping it here would silently defeat the normalization. Both factors are already independently bounded (`volume` by `updateVolume`'s own clamp, `normalizationGain` by `SoundNormalization`'s peak-safety cap and `gainCeiling`), so no clamp is needed at this point.

- [ ] **Step 6: Apply the combined gain when live-updating volume on active playbacks**

Replace `updateVolume` with:

```swift
func updateVolume(id: UUID, volume: Double) {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
    let clamped = min(max(volume, 0), 1.5)
    entries[index].volume = clamped
    persist()

    let gain = Self.effectiveGain(volume: clamped, normalizationGain: entries[index].normalizationGain)
    for playback in activePlaybacks where playback.entryID == id {
        applyPlaybackVolume(gain, to: playback.mixerNode)
    }
}
```

- [ ] **Step 7: Build**

Run: `xcodebuild -project FROK.xcodeproj -scheme FROK -configuration Debug build`
Expected: `** BUILD SUCCEEDED **`.

- [ ] **Step 8: Manual verification — run the app and listen**

This is the project's actual test suite for this feature (no XCTest target exists — see Global Constraints).

1. Launch the built app from Xcode (⌘R) or run `FROK.app` from the Debug build products directory.
2. Open Settings (click the menu bar icon). The existing sound list already has persisted entries from before this change — this naturally exercises the backfill path (`normalizationGain == nil` → computed on this preload). No special setup needed.
3. Play a naturally quiet bundled sound (e.g. `quack.mp3`) and a naturally loud one (e.g. `air-horn.mp3`) back to back at their default 100% volume. Confirm they now sound comparably loud — noticeably closer than before this change, not identical to the decibel (per the spec's documented peak-limited trade-off, some sounds land a bit under target).
4. Move one sound's volume slider from 0% to 150% and confirm it still scales loudness up/down smoothly, with no crackling/clipping/distortion at 150%, including on a sound that sounded quiet before normalization.
5. Quit and relaunch the app. Confirm sounds still play at the same corrected loudness (i.e. `normalizationGain` was actually persisted, not recomputed-and-lost).
6. Open **Log** in the settings footer and confirm sound playback entries still appear as before — this change doesn't touch `EventLogStore`/`SoundCommandHandler`, so this is a quick regression check, not new behavior.

- [ ] **Step 9: Commit**

```bash
git add FROK/Services/SoundLibrary.swift
git commit -m "Wire per-sound RMS normalization into preload and playback"
```

---

## Self-Review Notes

- **Spec coverage:** data model (Task 1) ✓, computation algorithm incl. peak-safety-with-headroom fix and documented trade-off (Task 2) ✓, integration points (`preload`, `startPlayback`/`applyPlaybackVolume`, `updateVolume`) (Task 3) ✓, lazy backfill for pre-existing entries (Task 3, Step 2 + manual verification Step 8.2) ✓, manual verification plan from the spec (Task 3, Step 8) ✓. No UI changes, matching spec's Non-goals — confirmed no `SettingsView`/`SoundRowView` edits anywhere in this plan.
- **Placeholder scan:** no TBD/TODO; all code blocks are complete, copy-pasteable replacements for existing methods.
- **Type consistency:** `normalizationGain: Double?` used identically across Task 1 (declaration) and Task 3 (consumption). `SoundNormalization.analyze(buffer:) -> Double` (Task 2) matches its call site in Task 3 Step 2 exactly. `startPlayback`'s renamed `gain` parameter is consistent between its Step 4 declaration and its Step 3 call site.
