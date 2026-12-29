# Motion database and controllers

The generated Switchback scene has a 19-joint rig and 360 frames of changing stride, speed and heading. It uses no captured or third-party animation. The playhead samples a 60 Hz clip. Drag the viewport to inspect the pose, then choose **Both** to compare the orange database controller to the blue learned controller. The contact tracks show the two feet. The floor markers indicate the requested path at 20, 40 and 60 frames.

## Inputs

Import up to 64 BVH, embedded glTF 2.0 or GLB clips together. All clips must share joint names, parent order and units. The project embeds its source. BVH defaults to centimetres and supports channel-ordered Euler rotations, positions and end sites. Set the scale to 1 for metre units. A position channel below the root replaces that joint's `OFFSET`, as Blender writes it. A glTF file with several animations gives one take per animation, named after it. The takes share the joints of the skin and of every animation. A joint that an animation leaves alone holds its rest pose. Motion skips an animation that moves no joint and says so. A file with one animation gives one take named after the file. Neighbouring takes of one file share its stored bytes. A take moved between those of another file stores them again. Earlier versions of Motion cannot open a project with several takes from one file. The glTF reader includes rig ancestors except for static identity wrappers above a single skinned root. Multiple disconnected skeletons, sparse accessors and network buffers are unsupported. Keep each clip below 72,000 frames and two million joint samples. The first joint defines the root and positive Z faces forward.

When a BVH root has both a nonzero `OFFSET` and a nonzero position channel on one axis, files disagree about the result. Motion uses the channel alone and says so. Choose **Offset plus channel** under **BVH root** in Import, or pass `--bvh-root add`, to add the two. Projects saved by earlier versions added the offset at every joint. They keep that reading and their poses until you change it, including for takes you add later.

The editor and CLI accept STEP, LINEAR and CUBICSPLINE translation and rotation curves. Cubic keys follow [glTF 2.0 interpolation](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html#interpolation-cubic). Each segment uses its own duration and derivatives. Motion normalizes the resulting quaternion at each sample and rejects samples with a degenerate rotation. Bake scale into joint offsets before export. Cubic scale tracks require unit values and zero tangents on each segment because the runtime stores rigid poses.

Rotation curves in `.gltf` and `.glb` can use Float32 or [normalized signed or unsigned 8-bit and 16-bit components](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html#animations). Integer accessors must set `normalized` to `true`. Motion converts the stored components to floats before interpolation and preserves the magnitude of cubic derivatives. Every rotation key must be nonzero, including keys between 60 Hz ticks. Time, translation and scale curves still require Float32. The project retains the original bytes. Biped reference exports contain the sampled XYZW rotations.

An animated facial mesh may share an armature with the body or sit at a separate scene root. Motion ignores morph weight channels when building the skeleton and measuring the take duration. A mesh node stays in the skeleton if it also carries a joint transform or is a required ancestor. The original file stays embedded. Facial morphs are outside the rigid motion export. Older projects and training snapshots retain manual foot assignments and mirror pairs by glTF node ID when joint indices change. An assignment to a removed mesh or wrapper requires reassignment to a joint in the original project.

Each take ends on the nearest 60 Hz tick. Interior ticks sample the original timeline at 1/60-second intervals. The last tick uses the exact final source pose, including a glTF STEP key at the end of the animation. For example, a 25 Hz take lasting 1.04 seconds keeps all 63 output samples and places the final pose on tick 62. This can shift the final pose by up to half a tick. Clip boundaries and annotation indices stay unchanged. Derived store revision 4 invalidates earlier prepared poses and skeleton layouts. Re-export the database and foot clock together if a take previously lost its final step or included a morph mesh in the skeleton.

The importer recognizes foot, ankle and toe names. For unusual naming it uses the two lowest non-root joints. Foot clearance and vertical speed determine the default contact flags. [Prefer steady feet](#detecting-contact-on-uneven-ground) uses a local estimate for each foot.

## Pipeline

1. Resample translation and unit quaternions at 60 Hz. Run forward kinematics and remove root yaw for the search feature frame.
2. Concatenate left and right foot positions (6), velocities (6), hip velocity (3), projected future positions (6) and facing directions (6). Clamp future samples and finite-difference stencils at each clip end. No velocity or stepper transition is formed across a cut. Standardize each dimension with a minimum standard deviation of 0.08.
3. Replace the last twelve dimensions with the requested forward speed and turn. Search by weighted squared distance with early rejection. Apply a decaying joint-local translation and quaternion offset at a transition.
4. Train three deterministic random-feature networks locally using Accelerate. The 32-dimensional latent is a cosine projection of the root-relative pose. The projector maps a query to a 59-dimensional state, the stepper advances that state and the decompressor returns joint transforms. Each has a frozen 96-unit tanh hidden layer and a fitted linear readout. This is a small experimental approximation, without an end-to-end learned encoder.
5. Export a database by default, or enable **Export learned** to export the compact networks. Both use the same parent order and coordinate conventions. A trained model can be larger on tiny input clips.

## Command line

Run these after building and adding the product directory to PATH. Choose a new path for `demo`. It preserves existing files and links. The `export` command also rejects paths that refer to its input project.

```sh
neural-motion demo --out walk.nmotionproject
neural-motion preview walk.nmotionproject
neural-motion features walk.nmotionproject --out walk.nmotiondb
neural-motion match walk.nmotionproject --frame 94
neural-motion train walk.nmotionproject --out learned.nmotion
neural-motion train walk.nmotionproject --out conditioned.nmotion --conditioned
neural-motion evaluate walk.nmotionproject
neural-motion export walk.nmotionproject --out classical.nmotion
clang -std=c99 -O2 Runtime/example.c -o /tmp/nmotion-example
/tmp/nmotion-example classical.nmotion
/tmp/nmotion-example learned.nmotion
```

`train` refuses an output that already exists. Add `--force` to replace that model. Use `neural-motion import walk.bvh turn.bvh --out captured.nmotionproject` for recorded clips on the same rig. The existing `evaluate` command measures within-clip reconstruction on every seventh frame. Those frames still affect normalization and can contribute next-step targets and projector matches. Use [whole-take evaluation](#whole-take-evaluation) to measure generalization to other recordings.

## Runtime format

NMOT is little-endian. Without a recovery set a single clip uses layout 1 and multiple clips use layout 2. A [tagged recovery set](NMOTION_FORMAT.md) selects layout 3. The 32-byte header contains ASCII NMOT followed by seven UInt32 values for version, mode (0 database, 1 networks), joint count, source frame count, sample rate, feature width and latent width. Next are the parent indices plus one (zero denotes root), then each joint's UInt32 UTF-8 byte count and name. For layouts 2 and 3, the names are followed by a UInt32 segment count and each segment’s exclusive end frame as a UInt32. Two arrays of 27 Float32 values hold feature means and inverse standard deviations.

Database rows store 27 standardized features, two contact flags and seven Float32 values per joint in translation XYZ and quaternion XYZW order. The horizontal root translation and yaw are removed. The host controls world motion. The learned payload instead stores three networks in projector, stepper and decompressor order. Each begins with a UInt32 layer count and widths including the input. Each dense matrix is row-major Float32 with the bias in the final input row.

Include `Runtime/nmotion_runtime.h` in a C99 or C++ application. Preserve the loaded bytes while using the model. Normalize the query first. Use `nmotion_nearest` for database poses and `nmotion_predict` for network state projection and stepping. The caller owns output buffers. The C sample demonstrates both paths. For continuous playback, include `Runtime/nmotion_controller.h`, reset a controller per animated character, then call `nmotion_tick` with raw features every 1/60 second. The controller handles search cadence, segment boundaries, advancement and a half-life transition. The host supplies root motion and contact timing for the optional [controller foot locks](#controller-foot-locks).

For a world-space root, parent-local velocities and either a host-selected target or automatic get-up search, see [Handoff and return](HANDOFF.md). Only layout 3 appends a recovery database. Ordinary controller calls remain available on all three layouts.

## Editing and interchange

Select **Clips**, click **Set start** at the first pose and scrub to the last pose. Choose Plant or Lift independently for either foot and add an optional label. **Add range** saves inclusive overrides in the project. Later explicit overrides take priority on overlapping frames. Auto leaves earlier values alone. Click a range to return to its start or delete it to restore the underlying contact estimates. Replacing the source clears the old ranges.

With playback paused, focus the contact timeline and use the left and right arrow keys to step one source frame at a time. Stepping crosses cuts and stops at the first or last frame. A plain click or drag moves the playhead and edits nothing. Option-click the left or right contact lane to switch that foot between plant and lift at that frame. This or jumping to a saved range places the playhead in the centre of the selected frame.

The AABB search rejects whole 256-frame blocks, then 16-frame pages, using the same weighted distance as the exhaustive C implementation. Search ties go to the earliest frame. The projector trains on recorded features and augmented steering queries paired with nearest records. The previous segment is advanced through a search boundary before the local transform offset decays.

```sh
neural-motion networks walk.nmotionproject --out walk-networks
neural-motion cloth walk.nmotionproject --out walk-poses
neural-motion biped walk.nmotionproject --out walk.nbref
./script/check_runtime.sh
```

Both directory exports require a fresh destination. **networks** exports the three dense networks as Core ML and ONNX files with a shared skeleton manifest, means, inverse standard deviations and per-network test vectors. Each accepts input `x` and produces output `y`. Use a single Float32 vector in Core ML or a batch of one row in ONNX. Standardize the 27-feature query with `(x - mean) * inverseSD`. Project once, step zero or more times and decompress the 59-value state. Normalize each output quaternion before animation. The Swift adapter in `Runtime/MotionRuntime.swift` wraps the C reader for both database and learned files.

**cloth** writes three pose arrays in [Neural Cloth Studio's documented order](https://github.com/theisegoria/neural-cloth-studio#file-formats) plus a skeleton manifest. These are source motion channels for a matching rig. They do not constitute a complete garment project or retarget an incompatible skeleton.

### Biped reference motion

Choose **Export → Biped reference motion**. The inspector checks the exact motion selection, including
tag cuts, manual contacts, cleanup and retargeting. **Stride available** means a cycle passes Motion’s
checks for hip and knee guidance. Confirm the target body in Neural Biped Studio. **Replay only** means the reference still
carries motion for playback. Neither result evaluates a trained policy. **Review in Clips** jumps
to the first left landing of the candidate on the original timeline. When there is no candidate,
it opens the first frame of the selection.

The read-only command reports the same check as JSON for a project or an exported reference.
Use `--require-stride` to stop a batch when a stride is unavailable. An invalid reference fails in both modes.

```sh
out="$(mktemp -d)"
neural-motion biped-check Examples/Sample.nmotionproject
neural-motion biped Examples/Sample.nmotionproject --out "$out/Walk.nbref"
neural-motion biped-check "$out/Walk.nbref" --require-stride
neural-motion contacts Examples/Sample.nmotionproject --mode steady --out "$out/Steady.nmotionproject"
neural-motion biped-check "$out/Steady.nmotionproject"
```

Switchback has 79 left and 74 right contact frames under the original height detector. Its first
usable cycle starts at frame 24. The next left landing is at 78. **Prefer steady feet** finds no
stationary support in this generated take. Compare with it off. To correct an actual step, go to
**Clips**, select **Set start** at touchdown, scrub to the final supported frame, select **Plant**
on that foot and choose **Add range**. Leave the other side on **Auto**. Verify each mark on the
timeline. Switch back to **Export** to check the result.

Frames start at zero and clips at one. In the JSON, `cycle.first` and `cycle.next` are consecutive
left landings on the export timeline. For filtered projects, `sourceFirst` and `sourceNext` point back
to **Clips**. Each take starts a new search. Support already underway at a cut cannot start a
cycle. Look for consecutive left landings 18 to 150 frames apart. The right foot must land
strictly between them. Both feet may be on the ground when the right foot lands. A right foot
that stays planted throughout the interval supplies no new landing.

Motion uses the first cycle that passes all checks. At least one of the 16 guide phases must
show a hip angle difference above 0.1 radians. The speed check covers **every 60 Hz transition**
from the first left landing through the next one, including frames between guide phases.
`peakJointRadiansPerSecond` includes the fastest hip or knee flexion change on the source or
on a limited hinge. A short rotation across ±180° can move a hinge between opposite stops.
The limit is 60 radians per second. The checks run on the source and after applying each bundled humanoid’s
ranges. Hip flexion spans −30° to 120°. Knee flexion spans −3° to 145° or 0° to 145°. At least one
hip or knee must still move across phases in both ranges. Biped reads the limits from its installed
body definitions and performs the final check. If every candidate fails, Motion reports the last
rejected cycle so **Review in Clips** can take you to it.

In an earlier comparison using the previous contact rules on
[28 recorded walking and running takes](#recorded-walking-and-running), the height detector
yielded a qualifying cycle on 10 takes. The steady detector yielded one on those same 10 and 11
others. Seven takes had no qualifying cycle with either method. We checked each take separately
before cleanup and compared all 56 exported files with Biped’s stride reader. Both tools agreed
on eligibility. Inspect contact timing by eye even when a cycle qualifies. These counts measure
whether the training objective can read a cycle. They do not measure foot placement accuracy
or how well a trained character walks.

Run `neural-biped reference walk.nbref --out Library/Walk` to convert the exported motion into a replay.
Use a fresh destination under your selected library. The reference carries the original root path,
including yaw and horizontal travel, so a host can replay the take before training.

The `neural-motion.reference/1` JSON file uses metres, +Y up, +Z forward and 60 Hz. Each
`poses` row and the `rest` row contain local XYZ translation and XYZW quaternion per joint in
parent-first order. Joint zero holds the world transform. The `chains` indices identify the left
and right hip, knee and ankle, plus available arms, spine and neck. `contacts` stores the left
and right stance bits (1 and 2) per frame. `clipEndExclusive` marks each take's exclusive end.
Do not interpolate across these cuts. Each reference contains motion data, so review it before sharing.

The reference keeps joints as they were authored. It does not mirror or relabel sides, so left can
lie on −X (the built-in sample) or on +X (`Walk.glb` and most recordings). A reader must take left
from the `rest` row, such as the X translation of the left hip relative to the right, and not assume an axis.

### Animation clips

**Export → Animation clips** writes one GLB or BVH file per take into a new folder, after trim, mirror,
cleanup and retargeting. A selected match tag limits the export to its intervals. The command does the same:

```sh
neural-motion clips-out walk.nmotionproject --format glb --out WalkClips [--json]
```

It exits with 0 when every file was written, 1 when the export failed and 64 for wrong usage. An existing
folder is refused before any work starts. Files are named after their takes. Characters a file system
cannot hold become `_`, and repeated names get ` 2`, ` 3`.

- **GLB** is metres, +Y up, 60 Hz LINEAR, with a skin and no mesh. The animation has the name of the take.
  The root and every joint whose translation changes get a translation curve.
- **BVH** is centimetres. The root offset is zero. A joint whose translation changes gets position channels that hold
  its whole translation and replace its offset. Choose that reading if another program asks. Spaces, braces and control
  characters in joint names become `_`, and names stay unique.
- Facial weights are not written.

`<name>.origin.json` beside each file states its SHA-256, the tool and version, the hash of each source, the joint names
that changed and `commercialUse`. That value is `yes` only when every source says so, and a target rig counts as a source.
An origin file beside an imported clip is read the same way: Clips shows its `motion` value as "Reference motion",
"Simulated, trained policy" or "Scripted". It is text only and never changes the motion. A statement whose
SHA-256 names another file is ignored. The project stores the statement in optional fields that older versions ignore.

### Reproduced demo comparison

One Release run on an Apple M5 used 360 frames, the same steering controls and 140 adjacent source-contact pairs. The common contact mask prevents either path from reducing its apparent drift by lifting a foot. Compute displacement after adding the requested root advance and yaw, and measure the horizontal distance per second. Trajectory and facing compare the three output feature horizons against the requested values. Timing includes an independent query and transition reconstruction at every sampled frame.

| Measurement | Database | Learned |
| --- | ---: | ---: |
| File bytes | 233,827 | 154,815 |
| Future trajectory RMSE | 0.299 m | 0.200 m |
| Mean facing error | 7.30° | 4.06° |
| Foot drift under the source contact mask | 0.484 m/s | 1.083 m/s |
| Largest joint movement on a search boundary | 0.045 m | 0.071 m |
| Query and pose time | 14.7 µs | 99.2 µs |

The compact model reduced storage and trajectory error but had greater drift and larger transitions. Detector errors and the generated source stride affect these numbers. The demonstration is a controlled comparison, with no claim of production-quality contact locking. The separate reconstruction score excludes every seventh frame from decoder fitting. Adjacent samples share motion and the normalization uses the entire clip. For independent generalization tests, use separate motion recordings.

The C and Swift adapters read the generated files. All three Core ML and ONNX models matched their Swift test vectors within 0.000001 absolute error on one local run. The runtime script exercises C, Swift and Core ML. Independent ONNX checks use the exported JSON test vectors with a standard ONNX Runtime CPU session.

### References

- [glTF 2.0 animation and skin semantics](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html)
- [Core ML model format](https://github.com/apple/coremltools/tree/main/mlmodel/format)
- [ONNX graph format](https://github.com/onnx/onnx/blob/main/onnx/onnx.proto)

## Editing a collection of takes

In **Import**, select a BVH, GLB or embedded glTF file. Once a project has imported motion, **Add Clips…** and dropping files onto the viewport append the new takes. **Replace Clips…** starts a new collection. The editor validates the result before it records one undoable edit. A failed import leaves the existing project in place.

In **Clips**, select a take by name. The inspector shows its original frame number and the interval currently in use. **Set In** and **Set Out** apply to that take alone. A take needs at least two frames. **Clear** restores its full duration. Use the row menu to move, restore or remove a take. Two takes can have the same filename. A whole take hidden by an older project’s trim appears as **Outside trim** and can be restored from that menu.

For a reproducible example, run these commands from the source checkout with the executable on your path.

```sh
out=$(mktemp -d)
neural-motion import Examples/Blender/Walk.glb --out "$out/One.nmotionproject"
neural-motion clips "$out/One.nmotionproject" --append Examples/Blender/Walk.glb --out "$out/Two.nmotionproject"
neural-motion clips "$out/Two.nmotionproject" --trim 2 10 99 --out "$out/Trimmed.nmotionproject"
neural-motion clips "$out/Trimmed.nmotionproject" --move 2 1 --out "$out/Moved.nmotionproject"
neural-motion clips "$out/Moved.nmotionproject"
neural-motion features "$out/Moved.nmotionproject" --out "$out/Moved.nmotiondb"
neural-motion clips "$out/Moved.nmotionproject" --restore 1 --out "$out/Restored.nmotionproject"
neural-motion clips "$out/Restored.nmotionproject" --remove 2 --out "$out/OneAgain.nmotionproject"
```

The CLI numbers takes from 1 in displayed order. Source frames start at 0 at 60 Hz. Both trim endpoints are included. The example uses the same 122-frame Blender export twice, then moves its 90-frame excerpt to the front. The list reports each take’s identity, filename, original length, first retained frame, active count and zero-based timeline offset. The CLI requires a new output file and keeps projects with stored history beside the original so relative asset references still work.

**Saving and undo.** The document retains the original motion bytes. Tags and contact overrides follow the retained source frames, splitting at take boundaries when necessary. Annotations outside a trim are removed. Undo the edit to recover those annotations. Restoring the full clip brings back the original poses. Replacing, adding, removing or reordering source files clears prior training runs because those settings belong to a different collection. The document undo stack can recover the prior project.

**Compatibility.** The optional `primaryClipID` and `clipTrims` fields belong to the project. Stored ranges use a zero-based start and an exclusive end. The editor reads earlier projects with a single global trim and converts their visible ranges on the next collection edit. Older editors ignore the new fields, so use a current build to reopen individually trimmed clips. The NMOT export layout is unchanged. Export still computes derivatives independently on each retained segment.

## Search by motion tag

Use **Clips** to label the moments a controller should learn, such as the turns in a longer run. Click **Set start**, scrub to the last frame, enter a tag and click **Add range**. You can label several ranges across different takes. In **Match**, use **Motion range → Search tag** to select one tag. **All motion** clears the selection. The same picker appears in **Train** and **Export**.

The Clips timeline stays intact. Other pages use a compact database of selected frames in source order. Match shows both the matched database row and its frame on the full Clips timeline. Changing the tag rebuilds the search index and learned model. It can reuse prepared poses from the same source, contact edits, cleanup and retarget settings. A saved training record remembers the selected tag.

In **Match**, the two-person button overlays the raw pose for the displayed database row. Both panes use the same classical search result so you can compare it with the blended or learned motion. The playhead marks the query time, which can differ from the frame selected by search.

Try two ranges in the built-in 360-frame Switchback example. Use a new folder because the tag commands preserve existing files.

~~~sh
out=$(mktemp -d)
neural-motion demo --out "$out/Base.nmotionproject"
neural-motion tags "$out/Base.nmotionproject" --mark turn 40 99 --out "$out/First.nmotionproject"
neural-motion tags "$out/First.nmotionproject" --mark Turn 180 239 --out "$out/Both.nmotionproject"
neural-motion tags "$out/Both.nmotionproject" --only turn --out "$out/Turns.nmotionproject"
neural-motion tags "$out/Turns.nmotionproject"
neural-motion match "$out/Turns.nmotionproject" --frame 60
neural-motion features "$out/Turns.nmotionproject" --out "$out/Turns.nmotiondb"
neural-motion train "$out/Turns.nmotionproject" --out "$out/Turns.nmotion"
neural-motion tags "$out/Turns.nmotionproject" --all --out "$out/Full.nmotionproject"
~~~

The report maps database rows 0–59 to source frames 40–99 and rows 60–119 to 180–239. All endpoints are inclusive at 60 Hz. The match command takes a database row as input and returns the chosen row in `match` and its Clips coordinate in `sourceFrame`. The search can pick a different row from the input. Exported controllers use the existing NMOT layouts, with cuts that prevent stepping across gaps.

Tag comparisons ignore case and surrounding whitespace. Adjacent and overlapping selections merge within a take. A clip boundary or a reserved `getup` range always separates intervals. Get-ups remain available for recovery. Choose up to 64 ordinary intervals with at least two frames each. If an edit removes the active tag, choose another tag or **All motion** before training or exporting. For projects with saved undo history, keep the new project beside its source to preserve relative links.

### Reproduce the export comparison

On a Mac with both CLIs built, run this from the checkout.

~~~sh
script/check_model_parity.sh build/Build/Products/Debug/neural-motion .build/release/neural-motion
~~~

The script compares the complete database, original fit and conditioned fit for Switchback, its two tagged turns, and a tagged interval across two copies of the Blender walk. Each pair reads the same project. Switchback and heading extraction now compute the sine and cosine of each half angle together, as in the original Release fixture.

On the test Mac, the earlier Debug and Release fits differed even when querying the same 120 tagged rows. The largest joint-local position difference in the C99 reader was 0.217 mm at 10 predicted steps and 99.10 mm after 120 uninterrupted steps. The latter is a stress test beyond the editor’s 1–30 frame search interval. After the change all nine pairs matched byte for byte. These measurements concern reproducibility on one machine. They do not measure the accuracy of the learned motion.

## Editor workflow

Use **Import** to load one or more compatible clips. **Mirror motion** swaps left/right siblings and reflects translations and rotations across the YZ plane. Automatic pairing recognizes Left/Right names and delimited L/R prefixes and suffixes. Remove a pairing, select two free joints and click **Add pair** to override it. The map must preserve parents and must use each joint at most once. Editing the map turns reflection off until you enable it again. Foot assignment is independent of the reflected joint pairs.

```sh
neural-motion mirror walk.nmotionproject --out reflected.nmotionproject
```

**Clips** supports trimming, tags and manual foot contacts. Select **Continue to Match** to move to Match, or **Export Clips…** to write the takes as animation files. Run the timeline, drag to orbit and use WASD in the focused viewport or a connected gamepad for temporary steering. Use the five inspector weights to adjust the database query. **Both** shares the camera and steering between the two viewports. The three Train charts show measured prediction errors in diagnostic-sample order, not optimizer epochs.

**Export** offers a controller file, database, Core ML and ONNX graphs, pose arrays, or the C99 and Swift runtime folder. Choose a new destination for folder exports.

## Training records and recovery

The project stores the twelve latest runs, including settings snapshots, chart points, measured comparison values and completion status. The snapshots exclude source-file bytes and earlier runs. Selecting a historical run displays its measurements. **Restore settings** restores its input parameters without replacing the source, and **Export Metrics** writes one JSON object per chart point.

Pause and resume operate at computation boundaries. Cancellation wakes a paused worker. The app records progress in the document at intermediate stages, so a saved unfinished run appears as interrupted on reopening. **Restart run** restores its configuration and repeats the deterministic fit. It does not restore a process or optimizer state. Replacing the imported asset clears its history.

### Finished models

When a run started with **Start Run** has fitted its model, the app writes the model to `~/Library/Application Support/Neural Motion Studio/Trained Results` before it compares the controllers. The file name is a SHA-256 of what the fit used, so the model comes back when a project with the same inputs opens, also after a restart or in another window. The project file does not change. With other settings the model stays on disk, and **Train** says so. Restore the settings of that run to use it again.

The folder holds 100 models or 1 GB. Exported models make room by themselves, the oldest first. For models that were never exported the app asks, and moves the oldest to the Trash only after a yes. If a model can't be written, it stays in memory, **Train** shows the reason, and quitting asks.

While a run is active, the app asks before you close its window, quit, or replace the source. If an undo has already changed the source, the run can go on, and its model is kept with the source it started from. Models fitted for a preview or on the command line are not kept.

## Detecting contact on uneven ground

In **Clips → Contacts**, compare the left and right tracks with **Prefer steady feet** off and on. Check the ankle assignments and the BVH scale first. Mark short landings, moving platforms, slides and deliberate kicks by hand as needed. The option estimates stationary support from motion alone. An actor holding a foot still in the air can still fool it.

The default height detector uses the lowest ankle across the timeline. The steady detector works separately on each side of each clip at 60 Hz. It smooths XYZ positions with weights ¼, ½ and ¼, leaving the end samples intact. At each sample it averages the incoming and outgoing 3D speeds. It uses only the available direction at a boundary. A candidate must stay below 0.65 m/s and within **Foot clearance** of the same ankle's lowest height over the surrounding 12 ticks in either direction. A run needs at least three ticks, including one at or below 0.35 m/s. To exclude high pauses, ankle drop below the root must exceed 60% of that foot's 90th percentile drop when the percentile reaches 10 cm.

Starting with steady detector revision 3, a raw ankle sample must also lie within one tick of travel at 0.65 m/s (about 10.8 mm) of its smoothed position. A sample outside that range breaks the contact and the local floor search. This prevents large alternating tracking errors from averaging into a false plant.

Manual edits override either detector. The full edited timeline determines contacts before tag selection, cleanup and retargeting. The project stores `values.steadyFeet` only when enabled. Switching detectors invalidates derived motion. Older readers ignore this option and use height detection. Re-export the controller, guide and foot clock together after a change.

```sh
cli=.build/release/neural-motion
out=$(mktemp -d)
"$cli" import walk.bvh --bvh-scale 0.01 --out "$out/Take.nmotionproject"
"$cli" contacts "$out/Take.nmotionproject"
"$cli" contacts "$out/Take.nmotionproject" --mode steady --out "$out/Steady.nmotionproject"
"$cli" clean "$out/Steady.nmotionproject" --out "$out/Clean.nmotionproject"
"$cli" foot-clock "$out/Clean.nmotionproject" --out "$out/Take.nmclock"
```

`--bvh-scale` is metres per BVH unit, from 0.001 to 1, and applies only to the BVH inputs. The example assumes centimetres. Use `--mode height` to return to the original detector. Without a mode, `contacts` reads the project without writing. The JSON report numbers clips from 1 and frames from 0, inclusive on the full visible timeline. Speeds use horizontal source travel between adjacent marked frames of one foot within one clip. A single marked frame has no speed. The count may exceed the timeline length during double support.

### Recorded walking and running

We repeated the comparison with steady detector revision 3 on 28 December 2026. The means changed by less than 0.6 cm/s from the first measurement. The comparison does not evaluate its tracking error check separately.

The first comparison used 14 recordings, including sequences 03_01–02 and 07, 08 and 09 takes 01–04 from the [CMU Graphics Lab](https://mocap.cs.cmu.edu/). We then froze the detector and tested 14 additional recordings. Both sets used Bruce Hahn's BVH conversion from the [same archive revision](https://github.com/Shriinivas/cmubvh/tree/3bc9c75c481ac6e622f3c378369b293d8de9be45). The recordings and derived animations are excluded from this repository.

For these specific files we used the [CMU scale](https://mocap.cs.cmu.edu/faqs.php) of 0.0254/0.45 metres per unit and removed the initial reference pose at 60 Hz. Each take ran independently. Forward kinematics from the uncleaned Biped export agreed with an independent read of the original BVH within 0.007 mm on the second set.

To compare identical moments, we selected every adjacent pair where the original toe joint moved at most 0.25 m/s in 3D. The table uses the same pairs for the original recording and both cleaned exports. Ankle speed is horizontal. Toe speed includes vertical motion. Figures are means in cm/s. These are motion measurements without pressure or force labels.

| Confirmation takes | Timeline frames | Fixed pairs | Ankle, source | Ankle, height | Ankle, steady | Toe, height | Toe, steady |
|---|---:|---:|---:|---:|---:|---:|---:|
| 07 and 08, takes 05–08, walking | 1,425 | 1,188 | 13.13 | 12.65 | 6.53 | 15.17 | 13.10 |
| 09, takes 05–08, running | 274 | 43 | 16.77 | 3.40 | 3.31 | 26.35 | 26.25 |
| 03, takes 03–04, uneven ground | 4,642 | 4,359 | 12.01 | 11.65 | 2.37 | 10.79 | 11.40 |
| Combined | 6,341 | 5,590 | 12.28 | 11.80 | 3.26 | 11.84 | 11.88 |

Uneven terrain supplies most of the pairs. Steady detection found many more intervals there, including 123 frames that exceeded the cleanup solver's reach. On the earlier four running takes the height mode gave lower ankle speed, 2.83 versus 3.96 cm/s over just 37 pairs. Check toe roll and short strikes before using the result. These tests measure source cleanup only. Controller playback needs separate evaluation.

The data used in this project was obtained from mocap.cs.cmu.edu. The database was created with funding from NSF EIA-0196217.

## Source foot cleanup

In **Import**, check that each foot is the ankle of a separate two-bone chain. In **Clips**, review the automatic contacts, add manual plant or lift ranges and enable **Clean planted feet**. The toggle supports Undo. **Next unreachable frame** jumps to residuals above 0.1 mm. New imports start with cleanup off.

```sh
swift build -j 3
cli="$(swift build --show-bin-path)/neural-motion"
mkdir -p build
"$cli" clean Examples/Sample.nmotionproject --out build/Clean.nmotionproject
"$cli" evaluate build/Clean.nmotionproject
"$cli" cloth build/Clean.nmotionproject --out build/CleanPoses
```

The command writes a separate project and prints the measured contact speed, interval and pair counts, largest root drop and zero-based unresolved frame indices as JSON. Speed is the mean horizontal world-space displacement per second over adjacent planted pairs within each clip. With no such pairs the speed fields are absent. These are source measurements. Controller drift uses the separate steering comparison.

The project keeps the original input bytes. The only new setting is optional `values.cleanFeet` equal to 1. Earlier readers ignore it and display uncorrected motion. Disabling the toggle removes the setting. No new project or NMOT version is required. The app recalculates the derived poses after trim, mirroring, foot assignment and contact edits. The viewport, feature extraction, training, evaluation and pose exports use those poses. The command line can keep them with an operation journal in a [derived store](#derived-store).

Each contiguous plant uses one fixed XYZ target. Its XZ coordinates are the contact mean. The lowest sampled ankle centre is the initial support height. An ankle centre sits above the sole and its lowest observed height can make the opposite end of a rolling stance unreachable. At the fixed XZ, the reach sphere of each leg supplies a minimum height for a 3 cm hip descent. Take the highest of these lower bounds across the stance, never raising the target beyond the measured mean ankle height. This gives the smallest constant adjustment within that interval. The inspector and `maximumSupportAdjustmentMeters` expose the rise above the low sample. This estimate does not establish the physical floor. A truly unreachable stance stays flagged.

`afterSpatialMetersPerSecond` includes vertical motion and `maximumPlantResidualMeters` is the largest three-dimensional miss from the fitted anchor. A two-bone solve preserves local bone offsets and ankle orientation. Corrections ease through up to six neighbouring swing frames. The shared root may descend by up to 3 cm with a critically damped release on either side. When a foot cannot reach its target, the limb reaches towards it without stretching. Clip boundaries stop the smoothing and the speed calculation.

If a fully straight leg needs to bend, cleanup and **Preserve plants** use the closest measurable bend on that leg within six frames of the same clip. The bend plane follows the character through turns. With no nearby bend, the solver uses the leg direction and the root's right axis (+X) to bend the knee forwards. That axis stays consistent when importing Z-up motion and transferring to a rig with different local limb axes. Derived store revision 5 invalidates older poses. Re-export affected clips if their knees bent backwards after a turn.

### Fixture results

A local Swift test run used two independent analytic strides with seeded 1–5 cm drift per step. These synthetic fixtures have one planted foot per step. Interior error excludes the six frames nearest each step boundary.

| Fixture | Before (cm/s) | After (cm/s) | Largest interior joint error | Extra peak knee step |
| --- | ---: | ---: | ---: | ---: |
| 30 frames per step | 4.759 | 0.000627 | 1.47 cm | 0.158° |
| 18 frames per step | 8.118 | 0.000538 | 0.74 cm | 0.322° |

Across these fixtures the largest bone-length error was below 0.000001 m. Applying the same operation to the clean reference moved no joint by more than 0.001 mm. On the separate turning sample the previous lowest-height fit left 17 unresolved frames and 0.558 cm/s of horizontal drift. The reach-aware fit reduced 56.643 cm/s to 0.00131 cm/s horizontally and 0.00189 cm/s in 3D. It retained all 140 adjacent pairs, used up to 3 cm of hip descent and raised the estimated ankle centre by up to 13.10 mm. No frame missed its adjusted target by more than 0.1 mm. Captured motion, edited contact quality and visual smoothness on production rigs still require review.

## Retarget a clip

Open the sample, choose **Import → Load Rig** and select [LongLegs.json](../Examples/LongLegs.json). **Load Rig** also accepts a `.glb` or `.gltf` skeleton and reads it as a [version 2 rig](#rest-rotations-from-gltf). The 19-joint source drives a 21-joint rig with 20% longer legs, 20% shorter arm segments, three spine joints and an unmapped pack. **Edit Rig** lets you revise the target JSON or start from the current source skeleton. **Apply Rig** validates the change before replacing the preview. **Remove target** and Undo both preserve the original clips. The foot and mirror pickers refer to source joints.

```sh
swift build -j 3
cli="$(swift build --show-bin-path)/neural-motion"
mkdir -p build
"$cli" rig Examples/Sample.nmotionproject --out build/SourceRig.json
"$cli" retarget Examples/Sample.nmotionproject Examples/LongLegs.json --out build/Long.nmotionproject
"$cli" match build/Long.nmotionproject --frame 64
"$cli" evaluate build/Long.nmotionproject
"$cli" features build/Long.nmotionproject --out build/Long.nmotion
"$cli" cloth build/Long.nmotionproject --out build/LongPoses
```

The **rig** command extracts the source hierarchy and first-frame joint offsets. To transfer motion to another supported character, import a clip of that character in a separate project and extract its rig. **retarget** prints a JSON report with the scale, chain names, dropped source joints, target joints held at rest and constraint residuals. Its output is a separate project. The version 1 project embeds the target filename, bytes and SHA-256 in an optional `retarget` field. The input file can move after import. Older readers ignore this field and play the original rig. Reopening in the current app checks the embedded hash. Runtime exports keep their existing NMOT version and use the target joint order.

### Chain mapping

The standalone JSON uses `version` 1. Supply 7–256 uniquely named `joints` in parent-first order. Each record has a `name`, zero-based `parent` and local XYZ `offset` in metres. Joint zero has parent −1 and zero offset. The maximum file size is 256 KiB. Use fixed non-root translations. The transfer rejects non-root offset changes over 0.1 mm and equal-count limb directions whose normalised dot product falls below 0.95 in the reference pose. Version 1 rigs share one local rotation basis. Rigs with other joint axes use [version 2](#reference-axes).

- Each entry of `chains` maps a role to a connected sequence of joint names, proximal first. A joint may occur in only one chain. Both `leftLeg` and `rightLeg` require a hip, knee and ankle. The source leg endpoints are the assigned feet. The importer also looks for spine, chest, neck, hands, wrists and named fingers. Review these guesses for unusual rigs.
- To override source detection, add a `sourceChains` dictionary using the same roles and the source names. An empty list removes an optional detected role. Unassigned joints can still map by exact name. Missing source chains leave the corresponding target joints at identity rotation. The report lists both dropped and resting joints.
- Equal-count chains copy local rotations in order. For differing counts, interpolate the cumulative quaternion product at normalised rest distances and take consecutive differences. This keeps the final bend, including twist. Mean leg length determines the root translation scale. The supported ratio is 0.1–10. Clip boundaries and the 60 Hz frame clock stay unchanged.
- Mirroring, trimming, contact edits and optional source cleanup precede transfer. **Preserve plants** applies the existing two-bone correction to the target with the original contact intervals. Append `--no-plants` to the retarget command to inspect the direct result. **Pin tagged hands** or `--pin-hands` uses `hand.left` and `hand.right` ranges from Clips. Each arm must have shoulder, elbow and wrist joints. The solver aims for the source wrist position relative to the root, clamps to reach and reports misses above 0.1 mm. It applies constraints only within tagged frames. Abrupt tags can cause visible transitions.

### Reference axes

Set `version` to 2 when the joint axes of the two rigs differ. The reference pose is the stance in which both characters correspond, usually a T-pose. Offsets stay in each parent's own frame.

```json
{ "name": "LeftShin", "parent": 5, "offset": [0.5, 0, 0], "rotation": [0, 0, 0, 1] }
```

- A joint's optional `rotation` is its local XYZW unit quaternion in the reference pose. Absent means identity. For a glTF character this is the rest rotation of each node, which the tool [reads for you](#rest-rotations-from-gltf). A rig whose bones run along local +X, or whose rest stance is an A-pose, states the rotations that bring it into the reference pose.
- The optional `sourceRotations` dictionary maps source joint names to their local rotations in the same pose. Use it when the source clip has its own joint axes. Joints left out use identity.
- Joint zero keeps the world axes on both rigs, +Y up and +Z forward, because the heading comes from the root rotation. A rotated root is rejected. Rotations must be finite with a length within 0.001 of one.
- The transfer converts source rotations into world-aligned frames, maps chains as before and writes each target rotation in the target's own frame. Target joints without a source rest at their reference rotation. Limb directions are compared in the reference pose. Plants, pinned hands and the procedural get-ups work on world positions and need no further setting.
- **Mirror** conjugates stored rotations. With `sourceRotations` it is accepted only when paired source joints have reflected frames and unpaired joints have symmetric ones. Otherwise turn Mirror off or bake the source axes first.
- A version 1 reader rejects a version 2 rig instead of reading its offsets in the wrong basis. Version 1 files and projects are read and written unchanged.

### Rest rotations from glTF

Both fields can be read from glTF rest poses, so nothing is typed.

```sh
"$cli" rig Character.glb --out build/Character.json
"$cli" retarget build/Walk.nmotionproject build/Character.json --out build/Adapted.nmotionproject
"$cli" retarget build/Walk.nmotionproject Character.glb --out build/Adapted.nmotionproject
```

- **Target.** `rig` with a `.glb` or `.gltf` file writes a version 2 rig. The joints are those of the first skin and of every animated node, with their ancestors, in the order the importer uses for clips. Node translations become the offsets and each node's rest rotation becomes its `rotation`. Identity rotations are left out. Chains are detected from the joint names as for a project. An animation is not needed. `retarget` and **Load Rig** accept the same file directly and embed the rig as `<name>.rig.json`. A skeleton file may be up to 64 MiB. The rig JSON stays within 256 KiB.
- **Source.** When a version 2 rig without a `sourceRotations` field is applied to a project whose clips are glTF, the rest rotations of the source joints are written into the embedded rig as `sourceRotations`. **Edit Rig** then shows them. BVH clips and the built-in sample rest at identity and add nothing.
- Small joint rotations accumulate along a spine or arm. Earlier versions could omit rotations of about 0.16° or less per joint. If your hands or feet drift after transfer, reload the original target glTF with **Load Rig** to recover omitted rest rotations on both rigs, then re-export. Keep a copy of custom rig edits first. Derived store revision 6 invalidates older prepared poses.
- A version 1 rig is never changed, and neither is a version 2 rig that states `sourceRotations`. Write `"sourceRotations": {}` to keep a glTF source on the shared axes. The embedded rig is filled once when it is applied. Apply the rig again after replacing the source clips.
- The rest pose of the file is taken as the reference pose. The two characters must stand in corresponding poses there, and the limb direction check still applies.
- The root joint must rest at identity. A rotated root, for example an armature node turned to change the up axis, is rejected with the joint's name for either rig. Apply that rotation in the authoring tool, or state the rotations in the rig JSON.
- All clips of a project must share one rest pose. A clip that rests differently from the first is named in the error.
- Mirroring keeps its rule. Asymmetric rest frames are rejected when the motion is prepared, with the message to turn Mirror off or bake the source axes.
- Node scale and scale keys must be within 0.000005 of unity on every axis. The importer checks all LINEAR and STEP scale samples before ignoring numerical noise from TRS decomposition. Bake deliberate stretch into a supported rig. Joint matrices remain unsupported and target joint names must be unique.

### Blender walk

[Walk.glb](../Examples/Blender/Walk.glb) is an original 17-bone exercise exported from Blender 5.2.1. It contains a skinned mesh, mirrored limb rolls, an animated pelvis and an unanimated armature object. The import strips the outer node only when it is an identity transform with one relevant child, no animation, no mesh and no skin of its own. A translated or animated parent is retained. Check any manual foot indices when reopening a clip whose outer armature has been removed. Derived cache revision 2 invalidates earlier results.

The animation keys start at 1/60 s and end at 121/60 s. Motion holds the first pose at tick zero for 122 samples in total. The fixture test compares 17 joint centres at 11 times with the positions Blender evaluated before export. The largest error measured was 0.00104 mm or less through both import and transfer onto the same rig without plant locking. This measures transform fidelity on an authored rig. It does not establish the quality of recorded locomotion.

```sh
swift build --product neural-motion
cli="$(swift build --show-bin-path)/neural-motion"
walk="$(mktemp -d)"
"$cli" import Examples/Blender/Walk.glb --out "$walk/Input.nmotionproject"
"$cli" retarget "$walk/Input.nmotionproject" Examples/Blender/Walk.glb --out "$walk/Transfer.nmotionproject" --no-plants
"$cli" export "$walk/Transfer.nmotionproject" --out "$walk/Walk.nmotion"
```

To regenerate independent test data, run a new headless Blender process with `--background --factory-startup --python-exit-code 1 --python Tests/Blender/author_walk.py -- /path/to/a/new/folder`. It creates Walk.glb and WalkReference.json. The native tests read the committed files and need no Blender installation.

### Retargeting checks

The analytic test synthesises a source and each comparison rig independently using the same stride seed and phase, 192 frames, eight planted intervals and 184 adjacent pairs. It compares planted positions, horizontal drift and root-relative wrist positions against the generated target. This deliberately simple motion shares local axes, equal-length spine sections and a fixed contact schedule. The small errors reflect that construction. All three runs retained the same cadence.

| Target spine count | Leg scale | Arm scale | Maximum planted error (m) | Drift (m/s) | Wrist p95 (m) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 5 | 1.2 | 1.2 | 8.00e−7 | 6.67e−6 | 1.19e−7 |
| 3 | 1.2 | 0.8 | 8.00e−7 | 6.67e−6 | 2.68e−7 |
| 5 | 1.0 | 0.8 | 5.62e−7 | 4.40e−6 | 0 |

On the turning sample, direct transfer to LongLegs previously left 25 unresolved frames at 1.10 cm/s. The revised fit reduced 68.05 cm/s to 0.00159 cm/s horizontally and 0.00229 cm/s in 3D. It retained all 140 pairs with no unresolved frames, up to 3 cm descent and a maximum 21.36 mm change in the estimated support height. This last value measures the change from one low sample. It is separate from the comparison against the independently generated target above. The test suite also checks identity transfer without IK, three-to-five arc interpolation, missing fingers, mirroring, unreachable wrists, malformed maps, integrity checks and motion matching.

The [reference-axis tests](../Tests/KitTests/ReferenceFrameTests.swift) give every non-root joint a seeded rotation of up to about 120° and move the offsets into those frames. The motion is unchanged, so the result is compared with the shared-axis transfer of the same clip. These are Debug runs on one Apple silicon Mac.

| Case | Largest joint difference |
| --- | ---: |
| Rotated target, three proportions, plants on | 1.02e−6 m and 0.000059° |
| Rotated source, direct transfer | 5.14e−7 m |
| Both rigs rotated, direct transfer | 5.87e−7 m |
| Mirror, then transfer to a rotated target | 5.11e−7 m |
| Rotated LongLegs on the turning sample, direct transfer | 9.85e−7 m |
| Rotated LongLegs, planted ankles | 1.07e−6 m |
| Rotated LongLegs, four procedural get-ups, 384 frames | 6.69e−7 m |

With plants on, the rotated LongLegs differed by up to 0.42 mm at knees and by 0.000036 in the largest matching feature. A pinned wrist at full reach moved an elbow by 0.086 mm while the wrist and ankles stayed within 6.8e−7 m. A limb at full reach places its middle joint through the square root of the remaining slack, which magnifies rounding. A hand-calculated leg with bones along local +X, validation of versions, unit length and the root, and the mirror symmetry rule are covered too.

The [glTF rig tests](../Tests/KitTests/GLTFRigTests.swift) write binary glTF files of the generated walk and of the three-spine target, with a seeded rest rotation of up to about 120° on every non-root joint. They import the clip, apply the skeleton file as the target and compare the prepared motion with the same files at identity rest rotations and a version 1 rig. The rig rotations read back match the seeds for all 16 rotated target and 19 rotated source joints.

| Case, Debug build | Largest joint difference |
| --- | ---: |
| Rest rotations on both rigs, direct transfer | 7.75e−7 m |
| Source only | 6.82e−7 m |
| Target only | 5.46e−7 m |
| Both rigs, plants on: planted ankles | 7.38e−7 m |
| Both rigs, plants on: every joint | 7.75e−7 m |
| Mirror with symmetric rest frames | 7.75e−7 m |

The tests use the bounds of the reference-axis tests: 1e−5 m without constraints, 2e−5 m at planted feet and 1e−3 m at interior joints with plants. They also check that a version 1 rig and a rig with stated `sourceRotations` keep their bytes, that a rotated root on either rig, clips with different rest poses and asymmetric frames under Mirror fail with the messages above, and the `rig` and `retarget` commands on skeleton files. Those analytic fixtures use the studio's own glTF writer. The separate Blender walk above covers one external exporter. Recorded motion with other bind orientations and complex branching still need validation.

## Derived store

`derive` writes the cleaned and retargeted poses of a project to a directory, with a journal of the operations that produced them. The project and its embedded clips stay authoritative. Deleting the directory loses nothing.

```sh
"$cli" derive build/Long.nmotionproject --out build/Long.nmotionproject.derived
"$cli" derive build/Long.nmotionproject --check
"$cli" features build/Long.nmotionproject --out build/Long.nmotion
```

| File | Content |
| --- | --- |
| `derived.json` | Key, clip boundaries, stages, cleanup and retarget reports, size and SHA-256 of every other file |
| `clip.<i>.ops.json` | Ordered operations for clip `i` with their parameters and seeds, its first frame and frame count |
| `clip.<i>.clean.rotations.f32`, `clip.<i>.clean.root.f32` | Cleaned source poses, present with **Clean planted feet** |
| `clip.<i>.retarget.rotations.f32`, `clip.<i>.retarget.root.f32` | Poses on the target rig, present with a target |
| `retarget.json` | Target file name and SHA-256, plant and hand options, leg scale, the source and target joints of each chain, joints copied by name, dropped and resting joints |

Arrays are little-endian Float32 in the layout of the `cloth` pose interchange: XYZW per joint per frame, and the root XYZ in metres per frame. Clips are numbered from zero in timeline order after trimming. Every operation is deterministic and records seed 0. Writing twice produces identical bytes. `--out` accepts a new directory, an empty one or an existing store. It replaces only the files listed above and refuses any other directory. The new store is written beside the old one in a hidden `.writing` folder and takes its place in one step, so a cancelled write or a full disk leaves the old store as it was. Until then both need space.

A directory named after the project file with `.derived` appended is picked up by `features`, `train`, `match`, `evaluate`, `networks`, `cloth` and `export`. It is used only while it is current. The key is a SHA-256 over the store revision and the project with its name, training history, controller settings and get-up tags removed. Any other edit, including contact ranges, trim, mirror, feet, cleanup and the target, makes the store stale. A stale store, a missing index, a wrong size or a changed byte is ignored and the motion is recomputed. `--check` prints `current`, `stale`, `missing` or `damaged`. On the command line only `derive` writes. A directory that holds nothing but store files counts as a store, so one that an earlier version left without its index can be replaced.

### In the app

The app prepares motion in memory by default. In **Settings**, turn on **Save prepared motion beside projects** to reuse cleaned and retargeted poses on disk. A saved document then passes its location to [the kit](../Sources/Kit/WorkspaceEngine.swift) for preview, training, restart and export. Disabling the setting leaves existing folders in place. The preference stays on the Mac, and the CLI's explicit `derive` workflow is independent.

- With **Clean planted feet** or a target rig, the first preview after opening restores the poses when the store is current. Otherwise it computes them and writes the store. The inspector shows **Prepared motion** as *Restored from store*, *Computed and stored* or *Computed, not stored*.
- An edit that changes the prepared motion computes again and replaces the store. Controller and training settings reuse the poses in memory. Clips and Match share one store, also when get-up tags are present.
- The store follows the edits in the window, not the last save. Reopening a document that was closed without saving finds a stale store, computes once and rewrites it.
- An untitled document has no store. After the first save, or a save under a new name, the next preview computes once and writes the store beside the new file. Moving or renaming the project in the Finder leaves the old directory behind. It can be deleted.
- A location that cannot be written, or an unrelated folder that already has the store's name, never blocks the document. The motion is computed and the folder is left alone.
- Send to Game does not read or write the store.
- Stores written before this change for projects with get-up tags have another key. They read as stale and are replaced.

The [session tests](../Tests/KitTests/DerivedSessionTests.swift) drive these entry points with a project file in a temporary directory: write on first use, restore after the cache is emptied with unchanged store bytes, byte-identical database export, rewrite after an edit, a second store after a move, one shared store for Clips and Match with get-ups, and the untitled, unwritable, foreign-folder, interrupted and damaged cases. The document type itself is not run by these tests, and the window was not opened for them.

### Timing

The [tests](../Tests/KitTests/DerivedStoreTests.swift) restore the sample with cleanup, with LongLegs, with both and a pinned hand, and a two-clip import. Poses, reports and the exported database were byte-identical to recomputing in each case. Arrays written by one build configuration are returned as stored. Another configuration may round a few components differently when it recomputes.

The store does not make preparation meaningfully faster. The [soak run](Benchmarks.md#soak) times it on one continuous generated walk of 2, 5 and 10 minutes at 60 Hz, imported as binary glTF with 20 joints and retargeted to the 17-joint long-legged rig. Release build, milliseconds, the fastest of seven runs in each of three invocations, lowest shown. Three other builds were running on the Mac and the load average was 44–50, so single values moved by up to a factor of two between invocations.

| Take | Stages | Import and contacts | Fresh | Restored | Writing the store | Store size |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 2 min, 7,200 frames | cleanup | 6.2 | 9.9 | 26.2 | 18.0 | 2.4 MB |
| | retarget | 6.6 | 17.3 | 17.8 | 15.2 | 2.0 MB |
| | cleanup and retarget | 8.2 | 22.0 | 14.6 | 19.0 | 4.4 MB |
| 5 min, 18,000 frames | cleanup | 29.8 | 40.2 | 53.1 | 48.8 | 6.0 MB |
| | retarget | 21.6 | 60.4 | 59.5 | 34.2 | 5.1 MB |
| | cleanup and retarget | 21.6 | 65.2 | 48.7 | 63.9 | 11.1 MB |
| 10 min, 36,000 frames | cleanup | 52.3 | 85.6 | 126.0 | 98.7 | 12.0 MB |
| | retarget | 44.8 | 112.9 | 126.9 | 89.6 | 10.2 MB |
| | cleanup and retarget | 45.8 | 130.2 | 116.0 | 138.0 | 22.2 MB |

**Fresh** and **Restored** are whole preparations and both include the first column, which decodes the take and labels contacts. Restoring then reads, hashes and unpacks the arrays instead of computing them.

- With cleanup alone, restoring was slower than computing at every length.
- With a target alone, the two were equal within the spread.
- With both stages, restoring saved 7 ms of 22 ms at 2 minutes and 14–16 ms of 65–130 ms at 5 and 10 minutes.
- Writing the store took about as long as one fresh preparation. A document that writes on every motion edit therefore pays more than it saves on reopening.
- All 36,000 restored frames equalled the fresh ones in every value.

On these takes the store is worth keeping for its journal, its arrays for other tools and results that stay fixed across build configurations, not for speed. On the 360-frame sample in a Debug build the two paths took 6–13 ms and 5–14 ms. Recorded takes, higher joint counts and pinned hands over long ranges were not timed.

## Controller foot locks

In **Match**, enable **Lock controller feet**. **Train** records the raw and locked measurements in the same run. This setting affects matched poses after search and blending. It works independently of **Clips → Clean planted feet** and **Import → Preserve plants**, which change the motion used to build the database. Disabling the switch removes the optional `values.lockControllerFeet` key. Old projects default to off and NMOT v1/v2 files stay byte-compatible.

When you scrub, Motion reconstructs support from up to 23 successive poses and each foot’s earlier touchdown. The classical controller searches once per distinct query frame during that reconstruction. Each take or selected interval starts a fresh search clock. Moving the playhead or changing a steering control starts a new evaluation with the current settings.

To reproduce the comparison and create a separately editable project, run these commands from the repository root.

```sh
swift build -c release -j 3
cli=.build/release/neural-motion
demo=Examples/Sample.nmotionproject
mkdir -p build
"$cli" evaluate "$demo" --lock-feet
"$cli" clean "$demo" --out build/Clean.nmotionproject
"$cli" retarget build/Clean.nmotionproject Examples/LongLegs.json --out build/Long.nmotionproject
"$cli" evaluate build/Long.nmotionproject --lock-feet
"$cli" lock-feet build/Long.nmotionproject --out build/Locked.nmotionproject
"$cli" match build/Locked.nmotionproject --frame 89
```

For temporary comparison, append `--lock-feet` to a `match` or `evaluate` command. Existing search scores and the timing fields in the report describe the uncorrected matcher. The optional measurements use the same raw poses, match IDs, root request and contact schedule.

### Host integration

Include [nmotion_plants.h](../Runtime/nmotion_plants.h) and keep a zero-initialised `nmotion_controller` and `nmotion_support` per character. Reset both on cuts, teleports, a rig change or disabling this effect. The paired helper advances the normal matcher, then solves on a separate drawing buffer. The actor's own pose, search results and network state stay independent.

```c
#include "nmotion_plants.h"

int draw_supported(const nmotion *m, nmotion_controller *actor, nmotion_support *support,
                   const float query[27], int left, int right, unsigned contacts,
                   float dx, float dz, float yaw, float max_drop,
                   const nmotion_landing cue[2], const float *bind_xyz,
                   float *drawing, size_t capacity) {
    return nmotion_tick_supported(m, actor, support, query, 0.9f, 10, 2.5f,
        left, right, contacts, dx, dz, yaw, max_drop, cue,
        bind_xyz, bind_xyz ? 3u*m->joints : 0u, drawing, capacity);
}
```

- Call at 60 Hz. Use two separate hip–knee–ankle chains with forward-bending knees and pass the ankle indices. Capacity is in floats, at least seven per joint. Supply actual XZ travel in the previous facing frame, yaw about +Y in radians, and contact bits 1 for left and 2 for right. A zero result means discard the drawing and reset both states. One means success. Two means inspect the limited-foot bitmask in `support->limited`.
- A landing cue sets ankle-centre height above the current host origin, a weight from zero to one, and the horizontal advance in metres from the corresponding hip along current X and Z. The app fits the mean observed contact height and places each ankle halfway along the expected host displacement over its stance. It ramps the cue over the preceding six available swing ticks. After touchdown, actual host translation and yaw drive the fixed anchor. Supply NULL instead of the two cues to capture the current ankle position on contact.
- On rigid rigs the learned decoder can distort nominally fixed offsets. Supply three Float32 values per joint from the host bind translations in model order. The optional bind pass estimates common scale by least squares over the nonroot offsets, removes it from root height and restores the original offsets. It refuses a scale outside 0.5–1.5. Omit it for animated bone translations. The app uses it only for learned matching when all nonroot offsets remain constant within 0.001 mm.
- The feet share a single reach calculation. An elastic transition over the final 2.5% of leg reach avoids a sharp change of knee angle at full extension. Near extension the knee pole stays on the +Z side. The solver retains the last six feasible heights for a smooth causal release. Both ankle orientation and position follow the planted world frame. Local corrections ease away over eight ticks after lift. An ankle pull greater than half the leg length or residual reach error over 0.1 mm returns a limited result.
- The caller selects a maximum descent in metres. The preview allows up to 20% of the shorter leg after rebinding. This runtime allowance is independent of the 3 cm source-edit limit. `SupportDescentMeters` measures the solve alone. `LockedRootDropMeters` includes the effect of restoring the rigid skeleton. A smaller budget can leave visible drift. Capture the final drawing pose for [handoff](HANDOFF.md).
- For direct control use `nmotion_support_bind` and `nmotion_support_step` on a copy of the pose. The original single-leg `nmotion_plant_step` remains available with its quarter-leg pull limit, fixed root and original ankle orientation. It cannot coordinate support between two feet. Random-access preview seeds the stance from its onset and warms up at most 22 prior ticks under the current constant steering request.

### Release measurements

Run `./script/check_plants.sh` or pass the path to an existing Release CLI. The command keeps source, retarget and controller reports, an eight-row comparison and model checksums under a new `build/validation` folder. It checks that toggling controller plants leaves both kinds of model byte-identical. It also checks horizontal and 3D drift, limited solves, pair counts and maximum step changes. The usual CPU benchmark retains its original uncorrected measurements.

Each controller followed the same 360-frame request at 1.2 m/s and 28°/s. The 140 adjacent ankle contact pairs come from the source timeline. Each raw baseline uses the same path as its corrected counterpart. The Swift sampler supports five independent feature weights. The portable C controller uses one trajectory weight and a streaming transition history. LongLegs uses the cleaned source and the 21-joint transfer. No contact classifications were removed. The two controllers do not predict the gait schedule.

| Fixture and controller | Horizontal speed before → after (m/s) | 3D speed after (m/s) | Peak joint step before → after (m) | Largest root drop (m) | Peak knee change before → after |
|---|---:|---:|---:|---:|---:|
| Switchback · Swift database | 0.483914 → 0.000002 | 0.000008 | 0.0684 → 0.0761 | 0.0393 | 8.74° → 9.13° |
| Switchback · Swift learned | 1.082668 → 0.000002 | 0.000009 | 0.1201 → 0.1167 | 0.0394 | 19.31° → 14.33° |
| Switchback · C database | 0.553224 → 0.000001 | 0.000007 | 0.0545 → 0.0684 | 0.0372 | 7.20° → 8.69° |
| Switchback · C learned | 1.091326 → 0.000002 | 0.000007 | 0.0889 → 0.0868 | 0.0362 | 15.77° → 12.12° |
| LongLegs · Swift database | 0.398999 → 0.000002 | 0.000011 | 0.1088 → 0.1094 | 0.0701 | 12.49° → 11.36° |
| LongLegs · Swift learned | 1.680041 → 0.000002 | 0.000010 | 0.2009 → 0.1994 | 0.1147 | 23.12° → 23.12° |
| LongLegs · C database | 0.417468 → 0.000002 | 0.000010 | 0.0795 → 0.0883 | 0.0685 | 11.18° → 8.99° |
| LongLegs · C learned | 1.588877 → 0.000002 | 0.000010 | 0.1717 → 0.1756 | 0.1068 | 22.11° → 21.59° |

These runs had no limited solves. The largest increase in peak step was 13.94 mm. A learned LongLegs joint moved up to **0.425 m** relative to the uncorrected pose and the root descended by up to **0.115 m**. Inspect leg placement and swing motion before using large corrections. Low drift alone does not certify natural motion, contact prediction, floor accuracy or production readiness.

The [independent tests](../Tests/KitTests/PlantSupportTests.swift) integrate steering in fixed world coordinates across 0.8×, 1.0× and 1.2× leg lengths and include both ankle and toe markers. They cover 15°, 28° and −37° per second turns. Across the six real streaming runs the mean speed of each marker was below 0.000012 m/s and peak bone-length error was below 0.000001 m. Additional tests exercise simultaneous support during varying translation and yaw, long seeking, a deliberately impossible target, eight-tick release, an unmodified raw controller and disabled export equivalence.

## Whole-take evaluation

Use this command to fit the ordinary database and learned model once and measure separate recordings. It writes deterministic JSON to stdout. It reads only local files. No project, training history or exported model is modified.

```sh
swift build -c release -j 3 --product neural-motion
cli=.build/release/neural-motion
mkdir -p build
"$cli" holdout --synthetic > build/Study.json
MOTION_HOLDOUT_FULL=1 swift test -c release -j 3 --filter holdout
```

For your own recordings, keep each performer or recording session on one side of the split. Use one source recording per test project and up to 16 test projects. The fit project accepts the ordinary multi-clip import.

```sh
neural-motion import walk.bvh turn.bvh --out Fit.nmotionproject
neural-motion import other-session.bvh --out Other.nmotionproject
neural-motion holdout Fit.nmotionproject Other.nmotionproject > Study.json
```

The fit and each test project honour their own [search tag](#search-by-motion-tag). A test project with multiple selected ranges produces one entry in `takes` per range. Each entry carries inclusive `sourceFirst` and `sourceLast` frame numbers on the Clips timeline. Prediction frame numbers within that entry start at zero. Every range restarts the actor and retains the prepared contact annotations. Trajectory windows and ankle pairs never bridge gaps. The repeated-recording check applies to the whole source before any interval is scored, including a source previously used with a different selection.

Use locomotion projects with compatible joint names, hierarchy, foot assignments and first-frame nonroot offsets within 0.1 mm. The playback exercise needs disjoint hip–knee–ankle chains. Clear recovery tags first. Settings such as cleanup and transfer affect the prepared motion. Keep test preprocessing fixed and independent of the learned output. The command rejects repeated source bytes, variants of the built-in sample across partitions and duplicate prepared pose sequences. It cannot identify separate encodings or excerpts of the same performance reliably.

### Reading the report

- **Fit isolation.** [MotionHoldout.swift](../Sources/Kit/MotionHoldout.swift) freezes both NMOT payloads before loading each test partition. The audit hashes training rows, augmented matches, means and inverse scales, and the exact exports from the fit project. Per-take hashes cover the final local poses and contact masks. The [tests](../Tests/KitTests/MotionHoldoutTests.swift) change test height, pose, labels and travel, require the complete fit audit to stay identical and check that the measured errors respond. A second test compares the model hashes with independent `features` and `train` exports.
- **Reconstruction.** Each test query uses its reference body features and future trajectory, normalized once with the fit statistics. `nearest` and `learned` compare zero-step output against the reference after removing root XZ and heading. Rotation errors use joint world orientation in that frame. Distances use every joint. Means and nearest-rank p95 values are in metres, angles in degrees, and worst target frames are zero-based. At most 600 evenly strided starts are scored. Every tenth sampled start also checks 10, 30 and 60 learned steps forward without crossing a cut. A horizon with no eligible start is omitted. The C99 comparison records nearest-row differences and peak zero-step learned component differences.
- **Tracking.** `streamingDatabase` and `streamingLearned` follow the test root's horizontal travel and facing requests at 60 Hz, for up to the first 3,600 frames per reported range. At each cut the actor resets to the same starting body from the fit set. Subsequent queries use the actor’s own previous raw body and backward differences. Test poses and contacts supply no body features. The tests verify that changing knee motion, root height and contact labels while retaining the horizontal path leaves both streams byte-identical. Both actors use a 10-tick interval, 0.9 trajectory weight and a 2.5-tick half-life. These scores include phase differences from the recorded walk.
- **Steering.** Each stream compares the active database row or learned state's path features with the host request. The fit statistics convert the controller state back to metres and directions. At 20, 40 and 60 ticks, `steering` gives the root mean square horizontal displacement error and mean absolute shortest facing angle. Only complete future horizons count. An undefined direction increases `undefinedFacings` and contributes no angle. A metric with no valid samples is absent. This scores the controller’s intended path. The host still owns the actual root motion.
- **Contact.** For each ankle, `contact` counts consecutive pairs labelled planted in the held-out motion. It measures horizontal path length per second from the blended controller pose under the test root motion before foot locking. `referenceHorizontalMPS` measures the original prepared ankle on exactly those pairs. Both speeds are absent for zero pairs. Labels influence scoring only.
- **Support.** The separate `playback` array uses host steering only. Each run covers 360 ticks at 1.2 m/s and three consecutive 120-tick turns at +28, −37 and 0 degrees/s. Feet alternate every 24 ticks. Both runs use the same raw pose feedback. `capture` plants the current ankle. `hostPlan` uses the host clock and an ankle-centre height estimated from training contacts, falling back to the fit pose height when no contacts exist. The floor residual is a proxy at the active ankle, with no sole geometry or collision test. Toe speed uses a virtual marker 0.15 m along local +Z. All speeds are 3D world-space path length divided by contact time. Joint steps use the facing frame.
- **Incomplete trials.** Check `playbackComplete`, then the per-path `stopped`, `completedTicks`, `contactPairs` and `limitedTicks` fields. A failed support solve, including a learned output incompatible with a rigid bind, ends that trial. It reports its partial counts and omits the four speeds. Completion by itself provides no quality guarantee. `inSample` is a training-set comparison.

### Held-out turns

~~~sh
neural-motion holdout --tag-study > Turns.json
neural-motion holdout --tag-study --conditioned > ConditionedTurns.json
~~~

The first run fits two walks (seeds 1001 and 1002) and two turns (6101 and 6102) from [the gait generator](../Sources/Kit/GeneratedTakes.swift). The second uses the same collection with just the two turns selected. Both evaluate the same two independent turns, seeds 6201 and 6202 at 23 and 29 frames per step. Each test uses the first 72 and last 72 frames, leaving the middle out. The four separate intervals supply 48 complete one-second forecasts and 274 contact pairs.

The table pools the four intervals from a Release run on Apple silicon. Position RMS and mean absolute facing error use the one-second horizon. Joint distances and raw ankle speeds cover every available frame and contact pair respectively.

| Controller | Fit rows | Position RMS (cm) | Facing (°) | Mean joint error (mm) | Ankle speed (cm/s) |
|---|---:|---:|---:|---:|---:|
| Database, all | 768 | 13.39 | 18.78 | 56.37 | 78.83 |
| Database, turns | 384 | 13.10 | 14.56 | 54.06 | 75.70 |
| Learned, all | 768 | 29.09 | 15.69 | 66.87 | 128.65 |
| Learned, turns | 384 | 32.89 | 42.64 | 79.98 | 141.76 |
| Conditioned, all | 768 | 18.98 | 6.53 | 47.27 | 69.73 |
| Conditioned, turns | 384 | 14.53 | 7.78 | 48.68 | 73.37 |

Selecting turns improved the database's one-second position and facing error. It increased both for the original learned fit. Conditioning gave the smallest mean joint error with all four takes. The reference ankle itself moved at 8.60 cm/s because the synthetic bend changes the path while keeping the original stance labels. The much higher raw controller speeds warrant a separate support test. These four excerpts cannot establish quality on real captured performances.

### Stance guidance

Use **Match → Foot Timing Study…** to compare both searches across fresh synthetic turns. Choose the training set, controller and host timing in the sheet. **Save Report…** writes every comparison for the chosen fit. For incomplete trials inspect the per-take CLI JSON. The open document stays unchanged. The CLI can also pool both fits into [one CSV](StanceStudy.csv).

~~~sh
neural-motion holdout --stance-study > Timing.json
neural-motion holdout --stance-study --conditioned > ConditionedTiming.json
neural-motion holdout --stance-study --csv > Timing.csv
~~~

The guide learns one body curve per foot from the training set. It averages visible contact observations at 17 phases. A retained interval needs at least two frames and some single support. The original step must have 2–3,600 ticks. A clipped step contributes at the phases it actually covers, without stretching it across the full curve. A step between sampled phases can contribute no observations. The guide interpolates gaps between observed phases and holds the nearest observation outside them. It never reads excluded poses to fill gaps. At single support, the guide replaces the first 15 raw query values with an interpolated body sample. All 12 route values stay intact. Flight, overlap, a one-tick plant or a missing curve keeps the original query.

Each training set, database, network and guide is frozen before the corresponding test. The mixed and turns-only runs repeat the four excerpts above. Each search starts from training data and continues from its own raw output with identical route requests. The guide additionally sees the simulated host's step schedule. The scheduled clock knows the 23- or 29-tick duration and preserves the phase across cuts. A second clock runs three ticks early (50 ms). A third restarts each excerpt at left touchdown and assumes 24 ticks per step. Observed test contacts select the scoring pairs only.

Foot locking runs on a separate pose buffer for both searches. It uses the same host clock, training ankle heights and projected travel. At a cut inside a stance, the planner reconstructs elapsed travel under constant steering. With no forecast beyond the final frame it holds the last request. Corrections never feed into the next search. Joint errors are frame-weighted, ankle speeds are contact-pair-weighted and one-second RMS uses only complete forecasts. The largest correction and largest step are maxima across joints and frames. A limited solve still counts. An incomplete solve blocks the pooled result.

The conditioned, turns-only Release run uses 288 frames, 274 contact pairs and 48 complete forecasts per row.

| Clock and search | Raw ankle (cm/s) | Locked ankle (cm/s) | Raw joint error (mm) | Locked joint error (mm) | Peak correction (mm) | Peak locked step (mm) |
|---|---:|---:|---:|---:|---:|---:|
| Scheduled, original | 73.37 | 0.00040 | 48.68 | 40.26 | 291.99 | 58.04 |
| Scheduled, guided | 25.18 | 0.00036 | 6.80 | 7.43 | 64.31 | 47.59 |
| Early, original | 73.37 | 18.37 | 48.68 | 42.05 | 244.94 | 56.25 |
| Early, guided | 26.42 | 6.75 | 15.22 | 15.99 | 58.45 | 32.86 |
| Restarted, original | 73.37 | 63.90 | 48.68 | 50.75 | 225.18 | 58.84 |
| Restarted, guided | 83.68 | 70.19 | 58.74 | 58.58 | 56.79 | 30.38 |

With scheduled steps the guided controller reduced one-second path RMS from 14.53 to 10.82 cm and facing error from 7.78° to 3.75°. Its largest raw joint step increased from 29.15 to 30.70 mm. Locking the guided pose also increased mean joint error by 0.63 mm. Restarting mid-stride made both drift and pose worse than the original search, even though the corrections were smaller. For the database trained on turns only, scheduled guidance increased path RMS from 13.10 to 13.80 cm.

The long-legged rig trains separately on four straight walks (1001–1004) and scores two entire turns (7301 and 7302, 18 and 30 ticks per step). Over 384 frames and 368 contact pairs, scheduled guidance reduced conditioned ankle speed from 78.75 to 30.15 cm/s. A restarted clock raised it to 108.12 cm/s. Facing error stayed at 34.86° with all three clocks. These synthetic tests use related motions and externally supplied timing. Quality on independent performers remains unverified.

#### Try a project and a game host

**Match → Guide by stance** uses the contact marks in **Clips**. It defaults off and works independently of **Lock controller feet**. **Train** compares ankle drift before locks for both searches over identical frames. Source previews already supply body information, so replacing it can lose detail. On the bundled Switchback sample the original learned fit went from 108.27 to 101.70 cm/s. The conditioned fit went from 72.92 to 90.52 cm/s and the database from 48.39 to 65.72 cm/s over the same 140 contact pairs.

~~~sh
mkdir -p build
project=Examples/Sample.nmotionproject
neural-motion match "$project" --frame 89 --guide-stance
neural-motion evaluate "$project" --guide-stance --lock-feet --conditioned
neural-motion train "$project" --out build/Controller.nmotion --conditioned
neural-motion stance-guide "$project" --out build/Guide.nmguide
cc -std=c99 -O2 Runtime/example.c -lm -o build/stance
build/stance build/Controller.nmotion build/Guide.nmguide
~~~

Export the [optional guide](NMOTION_FORMAT.md#optional-stance-guide) alongside its controller from the same prepared selection. The 120-tick C example uses a demonstration clock. In a game use the actual host schedule or skip guidance.

#### Replay foot timing

Use **Export → Foot clock** when your game knows the current frame in the exported selection. For example, a cinematic can jump to a tagged excerpt that starts in the middle of a left plant. The first frame keeps the original contact age. The clock handles flight, overlapping support, different stride lengths and seeks in any order. Automatic contact detection and the manual overrides in **Clips** both affect it. A free-running controller driven by player input still needs the host's live step timing.

```sh
mkdir -p build
neural-motion demo --out build/Walk.nmotionproject
neural-motion tags build/Walk.nmotionproject --mark step 26 84 --out build/Marked.nmotionproject
neural-motion tags build/Marked.nmotionproject --only step --out build/Steps.nmotionproject
neural-motion features build/Steps.nmotionproject --out build/Steps.nmotiondb
neural-motion stance-guide build/Steps.nmotionproject --out build/Steps.nmguide
neural-motion foot-clock build/Steps.nmotionproject --out build/Steps.nmclock
cc -std=c99 -O2 Runtime/example.c -lm -o build/steps
build/steps build/Steps.nmotiondb build/Steps.nmguide build/Steps.nmclock
```

Timing uses ordinary model frames at 60 Hz, after removing get-ups and applying the tag filter. A tag preserves the age and full length of a plant within its original ordinary segment. Forecasts stop at cuts. A clip trim or a removed recovery interval sets a new boundary. The clock does not reconstruct discarded history across that boundary. Re-export all three files after changing annotations, trims, retargeting or the motion selection. The [format guide](NMOTION_FORMAT.md#optional-foot-clock) covers loading and failure handling.

The [host check](../script/check_foot_clock.sh) extracts five disjoint excerpts from the 360-frame demo. Of 197 retained frames, 94 include contact and 88 are inside steps truncated by a tag. A 224-byte clock reproduced the original timings on all 591 forward, backward and interleaved lookups for each of the database, original learned and conditioned controllers. The comparison scans independent contact flags in the complete source database. It checks timing, query agreement, steering preservation and finite poses. It does not establish a reduction in physical foot slip.

### Measured synthetic results

[GeneratedTakes.swift](../Sources/Kit/GeneratedTakes.swift) synthesizes eight steps per take on each rig separately. One rig has five spine joints. The second has three spine joints, 1.2× legs and 0.8× arms. Each model fits seeds 1001–1004 at 24 frames per step, with 768 frames total. Seeds 1005–1006 are reserved for development. The table shows the test and cadence-stress takes. Every value is a mean joint distance in millimetres on an Apple silicon Release run.

The generator evaluates each rotation’s half-angle sine and cosine as one Float32 pair. Previously, separate evaluations in Debug changed a few quaternion components by up to 5.96 × 10⁻⁸. Refitting and feeding poses back into the learned controller amplified those differences. The `holdoutGeneratorMatchesReleaseSourcesAcrossBuilds` test checks all 20 generated pose sequences against the original Release fingerprints before fitting. Run it in both configurations when changing the generator or toolchain. This change is confined to the synthetic fixture. It leaves imported motion and deployed model readers untouched. Byte equality on other math libraries and architectures has not been verified.

| Spine joints | Seed | Frames per step | Nearest | Learned | Streaming database | Streaming learned |
|---:|---:|---:|---:|---:|---:|---:|
| 5 | 2001 | 24 | 0.55 | 4.79 | 61.83 | 88.42 |
| 5 | 2002 | 24 | 0.64 | 5.51 | 67.03 | 94.02 |
| 5 | 3001 | 18 | 3.49 | 25.59 | 67.83 | 87.91 |
| 5 | 3002 | 30 | 3.12 | 11.45 | 22.44 | 73.80 |
| 3 | 2001 | 24 | 0.77 | 5.46 | 56.04 | 106.63 |
| 3 | 2002 | 24 | 0.90 | 6.09 | 60.49 | 86.62 |
| 3 | 3001 | 18 | 3.95 | 23.73 | 62.30 | 107.17 |
| 3 | 3002 | 30 | 3.45 | 14.31 | 20.68 | 86.68 |

The database had lower mean error on every test take. The worst mean 60-tick learned rollout reached 157.30 mm. Across all 12 separate recordings the portable nearest index agreed on every sampled row and the peak learned component difference stayed below 0.000001. The independent cleanup and transfer tests on the four test seeds kept all stance pairs. Peak interior cleanup error was 14.66 mm and the largest extra knee step was 0.304°. These are procedural straight walks with related motion patterns. Independent performers, different bind axes and visual quality remain unverified.

### Conditioned fit

The original fit draws fixed random hidden weights for unit-scale inputs and regularizes every output weight, including the intercept. **Conditioned fit** keeps the same two dense layers and the same seeds 441–443. It scales each hidden direction by the spread of that input over the source rows, measured before steering augmentation, and ignores inputs that never vary. It centres hidden activations and targets, solves the ridge system without penalizing the intercept and folds the scaling and centring back into the stored weights. Constant targets such as bind offsets are then reproduced exactly on any request.

Turn it on in **Model** or **Networks**, with `neural-motion fit-mode project --conditioned --out copy.nmotionproject`, or by appending `--conditioned` to `train`, `networks`, `evaluate` or `holdout`. The project stores optional `values.conditionedFit` equal to 1. An absent setting selects the original fit and its original bytes, and `fit-mode --original` removes it. The NMOT layout, payload size, Core ML and ONNX graphs and every reader are unchanged. The database export does not depend on the setting. The original fit stays the default.

`holdout --confirmation` adds takes that neither fit was tuned on: two straight walks with seeds 5101–5102, four cadences from 17 to 31 frames per step and two walks bent into a sinusoidal turn. The table lists mean joint distance in millimetres for the original and the conditioned fit on one Apple silicon Release run. The database and the nearest-row results are identical between the two runs.

| Study and partition | Takes | Learned, zero step | Learned, 60 ticks | Streaming learned | Streaming database |
|---|---:|---:|---:|---:|---:|
| Synthetic test | 4 | 5.46 → 1.14 | 116.28 → 5.74 | 93.92 → 63.44 | 61.35 |
| Synthetic cadence | 4 | 18.77 → 3.47 | 115.81 → 70.60 | 88.89 → 39.98 | 43.31 |
| Confirmation straight | 4 | 5.14 → 0.99 | 119.39 → 6.64 | 94.75 → 61.90 | 67.20 |
| Confirmation cadence | 8 | 15.57 → 2.70 | 115.66 → 57.90 | 90.61 → 46.45 | 48.57 |
| Confirmation turn | 4 | 56.06 → 1.62 | 107.62 → 36.81 | 87.25 → 40.96 | 49.80 |

Counting the four development takes, zero-step and streaming learned error fell on all 28 takes. The 60-tick rollout improved on 27 and rose from 84.33 mm to 84.66 mm on the five-spine 17-frame cadence. The portable reader matched Swift within 0.000001 per component. In the support playback the five-spine learned capture run fell from 0.120 m/s of ankle travel and 40 limited ticks to 0.0000105 m/s and none. The three-spine capture run got worse, from 0.052 m/s and 13 limited ticks to 0.086 m/s and 24. Planned landings stayed near 0.00001 m/s for both fits. On the built-in sample the within-clip held-out pose error went from 10.75 mm to 7.59 mm, learned trajectory RMSE from 0.200 m to 0.128 m and mean facing error from 4.06° to 1.86° in a Debug run.

These are procedural walks from one generator. Recorded performers, other gaits and visual quality are unverified. The [tests](../Tests/KitTests/ConditionedFitTests.swift) cover the layout, the portable reader, constant targets, input rescaling, the reversible setting and, with `MOTION_HOLDOUT_FULL=1`, the confirmation study.

### Host gait clock

For a host with a known stance duration, call `nmotion_plan_landing(&cue, ankle_y, stance_ticks, ticks_until, dx, dz, yaw)` from [nmotion_plants.h](../Runtime/nmotion_plants.h) for each foot. Supply the current request in the previous facing frame, in metres and radians per 60 Hz tick. Pass the ankle-centre height above the host origin, 1–3,600 stance ticks including touchdown and zero ticks until landing during contact. The function predicts half the stance displacement under constant steering. It eases the cue over the six preceding ticks. Pass the two cues to `nmotion_tick_supported`. After touchdown, measured travel controls the anchor. A zero return means discard the cue. Contact timing and ground estimates remain the host's responsibility.

| Rig and controller | Raw ankle m/s | Capture m/s | Planned m/s | Limited ticks, capture → plan | Peak planned correction |
|---|---:|---:|---:|---:|---:|
| 5-spine database | 1.326 | 0.277 | 0.0000103 | 62 → 0 | 422 mm |
| 5-spine learned | 1.527 | 0.120 | 0.0000106 | 40 → 0 | 417 mm |
| 3-spine database | 1.202 | 0.132 | 0.0000128 | 34 → 0 | 463 mm |
| 3-spine learned | 2.258 | 0.052 | 0.0000128 | 13 → 0 | 428 mm |

All eight trials retained 345 adjacent plant pairs. Planned mean toe speed stayed below 0.000014 m/s. **Low drift has a pose cost.** The three-spine database's largest joint step rose from 37.9 mm raw to 99.6 mm planned. Check swing timing, root motion and foot placement before using a gait schedule on a new rig.
