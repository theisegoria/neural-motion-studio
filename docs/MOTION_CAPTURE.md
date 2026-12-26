# Motion capture bundles

Motion Capture is the iPhone companion app in `iOS/`. It records a performer's body and writes each take as a
`.motioncapture` bundle. The studio imports a bundle as a clip with the rig that came with it.

This page describes bundle format version 1, the two commands that read it, and how a take reaches the Mac.

## Recovering an interrupted take

Leaving **Capture** or switching away from the app cancels a countdown. During a recording it stops the
live preview and asks iOS for time to save the take. Check **Library** when you return. A usable take needs
at least two frames and a tracked body in at least one frame.

The performer label can use up to 256 UTF-8 bytes. For example, 85 copies of 歩 use 255 bytes.
Shorten or clear an oversized default in **Settings → Capture** before recording. Review checks
the same limit when you edit a saved take.

If an older unsaved take has a label over the limit, edit the label in **Capture** and choose
**Retry Save**. Changing the default in Settings does not rename that recording. The original
recovery copy stays intact until saving succeeds or you discard it. If you close the app before
the save succeeds, you may need to shorten the label again. If an interrupted save left a
part in the library, use the same repaired label or move the saved take out of the capture
folder in Files before retrying. Ordinary retries keep any label already edited in the library.

The complete manifest must fit within 1 MiB after JSON encoding. If a long action pushes
the description over this limit, shorten it and save again. The original take and reference
movie remain available after a rejected edit.

If the library write fails or the reference movie cannot be completed, return to **Capture**. Identify the pending take by its performer, date, frame count and duration. If tracking data is available, the preview shows the first and last tracked poses from the front and a pose near the midpoint from the side. It skips gaps in tracking. Read the recovery message before closing the app.

- **A protected copy is on this phone.** Open Capture again after restarting the app. Unlock the phone, check available space and choose **Retry Save**.
- **Motion can be recovered after reopening.** The private copy has the motion only. Keep the app open to retry with the original movie. If the movie is unavailable after restarting, choose **Save Without Video…** and confirm.
- **This take is only in memory.** The recovery write also failed. Keep the app open, free some space or unlock the phone and choose **Retry Save**.
- **Retry Recovery** appears if the private copy cannot be read. A new capture cannot overwrite the pending one. Unlock the phone and try again. **Discard… → Discard Take** deletes the private copy and abandons the unsaved take.
- **The movie is unavailable.** Choose **Save Without Video…** and confirm to keep the motion. If the app says the motion is only in memory, keep the app open until the save succeeds.

The extra copy is attempted only after a completed recording fails to save. The phone saves the recovery motion before copying a reference movie. If the app closes during the movie copy, reopen Capture to recover the motion. An interruption during recording, finishing a movie or writing the initial motion and its metadata can still lose data. The simulator exercises process termination after a successful recovery write. Locking during capture and running out of physical storage need device tests.

### How recovery works

A recovery directory in the app’s private Application Support area holds the raw frames, filter settings, performer label, original timestamp, skeleton and an optional finished movie. It is excluded from backups and uses complete file protection on iOS. The app stages the directory before publishing it. It checks the motion and movie with SHA-256 when reopening. A missing or changed movie requires explicit permission to save motion alone. A corrupt motion file blocks recording until the copy can be read or is discarded.

The recovery reader only opens fixed filenames inside that directory. Recovery files never appear as takes in Files or in transfer lists. The saved library format stays at version 1. A repeated save checks each existing part's bundle, capture ID and raw-frame digest. If the retry includes video, the first saved part must also contain the same movie. If the movies differ or the library copy lacks the movie, move the saved take out of the capture folder in Files and retry to keep both copies. **Delete all takes** in Settings clears saved library entries. Discard a pending recording separately in Capture.

For long sessions, leave **Settings → Capture → Reference video** off unless you need the movie.
The video writer holds up to two camera frames for processing. When it falls behind, it skips video frames and preserves the camera timestamps on those it saves. The motion recorder runs independently.

If ARKit reports a body but delivers 30 consecutive empty skeletons before a usable pose is recorded, the app switches to Vision and restarts the movie with the new take. Once the take contains usable motion, it keeps the ARKit skeleton, timestamps, clap markers and movie. Empty skeletons count as untracked frames. Playback holds the last tracked pose through the gap. If the tracking warning appears, wait for tracking to resume or stop to save the take so far. The next take can use Vision.
The recorder splits long motion into parts but keeps the whole reference movie in the first bundle.
That bundle must fit the same 1 GiB limit as every other part.

If **Retry Save** keeps failing and the take has a movie, choose **Save Without Video…** and confirm.
The app saves the motion and deletes the temporary movie only after the write succeeds. If the write
fails again, the original movie stays available for another **Retry Save** while the app remains open.

### Editing and deleting takes

The **Start** and **End** handles select an inclusive range of captured samples. After you adjust
the trim, the three views restart at the first selected pose. Playback and scrubbing use the same
resampled, smoothed poses as the exported motion. The frame counter can differ from the sample
count when the camera drops frames or the export rate differs. The reference movie seeks relative
to the first selected timestamp. If a whole movie was saved with a later part because earlier parts
had no tracked body, its origin is unknown. Review that movie separately using its video controls.
Saving keeps all the raw samples and the original movie, so you can extend the trim again later.

The capture folder is visible in Files. If another review or Files changes a take, reopen it from **Library** before
editing, deleting or sharing it. The app checks the saved manifest, including each listed payload's digest, against
the version you reviewed. A label change counts as an edit even when the file size and capture ID stay the same.

**Settings → Delete all takes** removes the library entries listed when the confirmation opened. A later arrival
stays in the library. If a selected take has already changed or moved, the app asks you to check the library again.
The operation leaves other documents, symbolic links, hidden staging folders and bundles without a readable
manifest alone. Use Files to inspect those separately. Before sharing, replacing or deleting an entire capture
folder, the app also checks the contents against the manifest. If the folder contains extra files, such as private
notes, move those files out of the bundle first. You can still play the verified take with extra files present.
If a listed payload has changed, restore it from a good copy.

## The bundle

A bundle is a folder with the extension `.motioncapture` and the type `io.github.theisegoria.motioncapture`.

| File | Role | Contents |
|---|---|---|
| `manifest.json` | | Lists every other file with its size and SHA-256 |
| `take.bvh` | `motion` | The take as BVH, in centimetres, rotation order ZXY |
| `arkit-rig.json` or `vision-rig.json` | `rig` | The same skeleton as a version 2 rig file, in metres |
| `raw.bin` | `raw` | Every captured frame as it arrived, before resampling or filtering |
| `skeleton.json` | `skeleton` | Names, parents and neutral pose of the joints in `raw.bin` |
| `reference.mov` | `video` | Optional HEVC movie of the camera |

A reader checks `formatVersion` first. If it is higher than the reader knows, the reader stops with a message that
names both versions. It then checks the size and SHA-256 of every listed file. A bundle is at most 1 GiB.

`manifest.json` holds `format`, `formatVersion`, `captureId` (a UUID), `createdAt` (RFC 3339, UTC), `app`, `device`
(hardware model, system version and capabilities; nothing that names the owner), `clock`, `files`, optional `notes`,
and a `studio` block:

| Field | Meaning |
|---|---|
| `source` | `arkit` (body tracking, 91 joints with rotations) or `vision` (17 joint positions) |
| `frameRate`, `frameCount`, `jointCount` | What `take.bvh` holds |
| `estimatedScale` | The source's estimate of the performer's size against its default skeleton, if it gave one |
| `filter` | One Euro settings, and whether the filter was applied to `take.bvh` |
| `performer`, `action` | Free labels typed in the app |
| `twist` | `unknown` for `vision`: positions do not say how a bone turns about its own axis |
| `restAxes` | `world`: every joint's rest frame is aligned with the world axes |
| `untrackedJoints` | `neutral` (kept at rest) or `dropped` (left out of the BVH and the rig) |
| `untrackedFrames` | Frames without a tracked body. They hold the last tracked pose |
| `markers` | BVH frames where the clap marker was pressed |
| `rawRange` | First and last raw frame the BVH covers, after a trim |
| `part` | The part number when a long take was split |

### take.bvh and the rig

The BVH root is the hips. The skeleton faces +Z with +Y up and the performer's left on +X. The whole take is turned
about the vertical axis so that the hips face +Z on average over the first second. Rest offsets come from the neutral
pose, and the neutral pose's joint rotations are folded into the motion, so the rig needs no rest rotations.

Frames are resampled to a constant rate from the capture timestamps. The studio's importer keeps
`round(duration × 60) + 1` frames. It accepts at most 72,000 frames and fewer than two million joint samples per file,
so the app splits a longer take into parts. With ARKit's joints a part is about six minutes at 60 Hz.
The recorder uses the elapsed time between raw frames when it chooses each boundary. A 400-second recording
from a 30 Hz camera exported at 60 Hz needs two parts. If the camera slows mid-take the split moves with
the recorded clock. Each part has at least two output poses, and the raw ranges do not overlap.

The rig file lists `chains` and the same `sourceChains`: legs and arms of three joints, spine, neck, head, one role
per clavicle, and fingers when the source has them.

### raw.bin

Little-endian. `MCAP`, then UInt32 version 1, UInt32 frame count, UInt32 joint count J, and one byte for the source
(0 ARKit, 1 Vision). Each frame is a Float64 timestamp in seconds, a UInt32 of flags (1 body tracked, 2 camera
tracking normal, 4 clap marker, 8 height measured with depth), the body's world transform as sixteen Float32 values
in column order, then for each joint its local transform in the same layout and one byte that is 1 when the joint was
tracked. A Vision frame stores each joint's offset from its parent with no rotation.

## Commands

```
neural-motion import-capture take.motioncapture [--project scene.nmotionproject]
neural-motion capture-report take.motioncapture [--out history.jsonl]
```

`import-capture` verifies the bundle and transfers the clip onto its own rig as a check. With `--project` it also
writes the project. A new project takes the clip as its input. An existing project gains the clip as a further clip,
which needs the same joints. The bundle is copied to `captures/` beside the project, and the project's suite block
gets a reference of kind `capture` with the SHA-256 of the bundle's `manifest.json`. A bundle that fails a check
changes nothing.

`capture-report` prints the share of frames with a tracked body, the longest gap, the number of foot contacts found
by the studio's contact detector, and the variance of each bone's length in `raw.bin`. It appends the numbers to a
bench history file under the gate `capture-quality`. Without `--out` that file is `.bench/history.jsonl`.

In the Mac app, **File > Check Capture Quality…** reads a bundle without writing files. The window shows the proportion of tracked frames, the longest gap, foot contacts and the standard deviation of each bone length in millimetres. Each row needs at least two tracked samples. The window and CLI use the same inclusive raw trim as the BVH. For example, a 60 Hz recording trimmed to frames 30 through 90 contributes 61 raw frames, even if the BVH has 31 frames at 30 Hz.

**File > Import Capture…** creates a new project and opens it. Choose an unused file name. Only the CLI can append to an existing project. Both paths check the raw clock, trim, skeleton, BVH time step and frame count before saving. The copied bundle still contains the complete original recording, including frames outside the trim and any reference movie. Review it before sharing.

## End-to-end check

From a source checkout, run `./script/check_capture.sh` to import the [synthetic walk](../iOS/docs/FIXTURES.md), verify the history link, and check for 120 tracked frames and five contacts. The check trains a conditioned model locally and reads both exports with the C99 and Swift runtimes. It also checks all three networks against Core ML on the CPU. The fixture's skeleton is a stand-in for a camera recording.

## Getting a take to the Mac

- **Share sheet.** The app shares the bundle folder. AirDrop it to the Mac and use **File > Import Capture…**.
- **Local link.** Choose **File > Pair iPhone…** in the studio and scan the code with the app's Macs tab. The phone
  then sends a take over TLS on the local network, and the Mac asks once before it accepts. A code allows one
  transfer or one live preview and lasts five minutes. The transport is the shared `CompanionLink` module, pinned by
  `script/companion-link-1.0.sha256`. Close the pairing window to stop listening. The next time it opens, unimported transfers appear under **Received**. **New Code** invalidates earlier unused codes.
- **Live preview.** With the option on, the phone streams joint positions while it records and the pairing window
  draws them. Events use the format `io.github.theisegoria.motioncapture.live`: a `skeleton` event with names and
  parents, then `pose` events with three world coordinates per joint in metres.

## Isolated replay tests

`-reset` starts a fresh fixture replay with temporary captures and recovery files, default settings and an empty in-memory list of trusted Macs. It leaves the ordinary library, interrupted take, settings and pairings intact. Restart without test arguments to return to the ordinary library.

For simulator tests that terminate and relaunch the app, pass `-replay-session <UUID>` on every launch with the same newly generated UUID. The test shares temporary files and separate preferences across those launches. Use a new UUID for each test. Adding `-reset` always starts a separate, fresh replay. The `-replay` flag alone changes the motion source and still uses the ordinary library.

## What has not been checked on a device

The iPhone 17 Pro simulator running iOS 27.0 exercised recording, markers, playback, filtering, labels,
the library, invalid pairing codes, settings, deletion and the switch to Vision after empty ARKit frames.
Tests also interrupted a synthetic take by switching tabs and leaving the app. A blocked output folder
exercised failed writes and recovery. The local transfer tests use loopback.

The [device checklist](../iOS/docs/DEVICE_CHECKS.md) covers the remaining work on a physical iPhone,
including a real performer, camera tracking, reference video, locked-device saves, Wi-Fi transfer
and live preview with the Mac.
