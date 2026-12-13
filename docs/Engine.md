# Motion database and controllers

The generated Switchback scene has a 19-joint rig and 360 frames of changing stride, speed and heading. It uses no captured or third-party animation. The playhead samples a 60 Hz clip. Drag the viewport to inspect the pose, then choose **Both** to compare the orange database controller to the blue learned controller. The contact tracks show the two feet. The floor markers indicate the requested path at 20, 40 and 60 frames.

## Inputs

Import up to 64 BVH, embedded glTF 2.0 or GLB clips together. All clips must share joint names, parent order and units. The project embeds its source. BVH defaults to centimetres and supports channel-ordered Euler rotations, positions and end sites. Set the scale to 1 for metre units. The glTF reader selects the first animation, handles STEP and LINEAR translation and rotation, and includes rig ancestors. Bake scale into joint offsets before export. Multiple disconnected skeletons, sparse accessors, network buffers and cubic curves are unsupported. Keep each clip below 72,000 frames and two million joint samples. The first joint defines the root and positive Z faces forward.

The importer recognizes foot, ankle and toe names. For unusual naming it uses the two lowest non-root joints. Foot clearance and vertical speed determine initial contact flags.

## Pipeline

1. Resample translation and unit quaternions at 60 Hz. Run forward kinematics and remove root yaw for the search feature frame.
2. Concatenate left and right foot positions (6), velocities (6), hip velocity (3), projected future positions (6) and facing directions (6). Clamp future samples and finite-difference stencils at each clip end. No velocity or stepper transition is formed across a cut. Standardize each dimension with a minimum standard deviation of 0.08.
3. Replace the last twelve dimensions with the requested forward speed and turn. Search by weighted squared distance with early rejection. Apply a decaying joint-local translation and quaternion offset at a transition.
4. Train three deterministic random-feature networks locally using Accelerate. The 32-dimensional latent is a cosine projection of the root-relative pose. The projector maps a query to a 59-dimensional state, the stepper advances that state and the decompressor returns joint transforms. Each has a frozen 96-unit tanh hidden layer and a fitted linear readout. This is a small experimental approximation, without an end-to-end learned encoder.
5. Export a database by default, or enable **Export learned** to export the compact networks. Both use the same parent order and coordinate conventions. A trained model can be larger on tiny input clips.

## Command line

Run these after building and adding the product directory to PATH.

```sh
neural-motion demo --out walk.nmotionproject
neural-motion preview walk.nmotionproject
neural-motion features walk.nmotionproject --out walk.nmotiondb
neural-motion match walk.nmotionproject --frame 94
neural-motion train walk.nmotionproject --out learned.nmotion
neural-motion evaluate walk.nmotionproject
neural-motion export walk.nmotionproject --out classical.nmotion
clang -std=c99 -O2 Runtime/example.c -o /tmp/nmotion-example
/tmp/nmotion-example classical.nmotion
/tmp/nmotion-example learned.nmotion
```

Use `neural-motion import walk.bvh turn.bvh --out captured.nmotionproject` for recorded clips on the same rig. The evaluation command measures held-out reconstruction using every seventh frame. Do not treat reconstruction accuracy on the synthetic demo as evidence for general motion-capture quality.

## Runtime format

NMOT is little-endian. Without a recovery set a single clip uses layout 1 and multiple clips use layout 2. A [tagged recovery set](NMOTION_FORMAT.md) selects layout 3. The 32-byte header contains ASCII NMOT followed by seven UInt32 values for version, mode (0 database, 1 networks), joint count, source frame count, sample rate, feature width and latent width. Next are the parent indices plus one (zero denotes root), then each joint's UInt32 UTF-8 byte count and name. For layouts 2 and 3, the names are followed by a UInt32 segment count and each segment’s exclusive end frame as a UInt32. Two arrays of 27 Float32 values hold feature means and inverse standard deviations.

Database rows store 27 standardized features, two contact flags and seven Float32 values per joint in translation XYZ and quaternion XYZW order. The horizontal root translation and yaw are removed. The host controls world motion. The learned payload instead stores three networks in projector, stepper and decompressor order. Each begins with a UInt32 layer count and widths including the input. Each dense matrix is row-major Float32 with the bias in the final input row.

Include `Runtime/nmotion_runtime.h` in a C99 or C++ application. Preserve the loaded bytes while using the model. Normalize the query first. Use `nmotion_nearest` for database poses and `nmotion_predict` for network state projection and stepping. The caller owns output buffers. The C sample demonstrates both paths. For continuous playback, include `Runtime/nmotion_controller.h`, reset a controller per animated character, then call `nmotion_tick` with raw features every 1/60 second. The controller handles search cadence, segment boundaries, advancement and a half-life transition. The host supplies root motion and contact timing for the optional [controller foot locks](#controller-foot-locks).

For a world-space root, parent-local velocities and either a host-selected target or automatic get-up search, see [Handoff and return](HANDOFF.md). Only layout 3 appends a recovery database. Ordinary controller calls remain available on all three layouts.

## Editing and interchange

Select **Clips**, click **Set start** at the first pose and scrub to the last pose. Choose Plant or Lift independently for either foot and add an optional label. **Add range** saves inclusive overrides in the project. Later explicit overrides take priority on overlapping frames. Auto leaves earlier values alone. Click a range to return to its start or delete it to restore the underlying contact estimates. Replacing the source clears the old ranges.

The AABB search rejects whole 256-frame blocks, then 16-frame pages, using the same weighted distance as the exhaustive C implementation. Search ties go to the earliest frame. The projector trains on recorded features and augmented steering queries paired with nearest records. The previous segment is advanced through a search boundary before the local transform offset decays.

```sh
neural-motion networks walk.nmotionproject --out walk-networks
neural-motion cloth walk.nmotionproject --out walk-poses
./script/check_runtime.sh
```

Both directory exports require a fresh destination. **networks** exports the three dense networks as Core ML and ONNX files with a shared skeleton manifest, means, inverse standard deviations and per-network test vectors. Each accepts input `x` and produces output `y`. Use a single Float32 vector in Core ML or a batch of one row in ONNX. Standardize the 27-feature query with `(x - mean) * inverseSD`. Project once, step zero or more times and decompress the 59-value state. Normalize each output quaternion before animation. The Swift adapter in `Runtime/MotionRuntime.swift` wraps the C reader for both database and learned files.

**cloth** writes three pose arrays in [Neural Cloth Studio's documented order](https://github.com/theisegoria/neural-cloth-studio#file-formats) plus a skeleton manifest. These are source motion channels for a matching rig. They do not constitute a complete garment project or retarget an incompatible skeleton.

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

## Editor workflow

Use **Import** to load one or more compatible clips. **Mirror motion** swaps left/right siblings and reflects translations and rotations across the YZ plane. Automatic pairing recognizes Left/Right names and delimited L/R prefixes and suffixes. Remove a pairing, select two free joints and click **Add pair** to override it. The map must preserve parents and must use each joint at most once. Editing the map turns reflection off until you enable it again. Foot assignment is independent of the reflected joint pairs.

```sh
neural-motion mirror walk.nmotionproject --out reflected.nmotionproject
```

**Clips** supports trimming, tags and manual foot contacts. Select **Build Features** to move to Match. Run the timeline, drag to orbit and use WASD in the focused viewport or a connected gamepad for temporary steering. Use the five inspector weights to adjust the database query. **Both** shares the camera and steering between the two viewports. The three Train charts show measured prediction errors in diagnostic-sample order, not optimizer epochs.

**Export** offers a controller file, database, Core ML and ONNX graphs, pose arrays, or the C99 and Swift runtime folder. Choose a new destination for folder exports.

## Training records and recovery

The project stores the twelve latest runs, including settings snapshots, chart points, measured comparison values and completion status. The snapshots exclude source-file bytes and earlier runs. Selecting a historical run displays its measurements. **Restore settings** restores its input parameters without replacing the source, and **Export Metrics** writes one JSON object per chart point.

Pause and resume operate at computation boundaries. Cancellation wakes a paused worker. The app records progress in the document at intermediate stages, so a saved unfinished run appears as interrupted on reopening. **Restart run** restores its configuration and repeats the deterministic fit. It does not restore a process or optimizer state. Replacing the imported asset clears its history.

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

The project keeps the original input bytes. The only new setting is optional `values.cleanFeet` equal to 1. Earlier readers ignore it and display uncorrected motion. Disabling the toggle removes the setting. No new project or NMOT version is required. The app recalculates the derived poses after trim, mirroring, foot assignment and contact edits. The viewport, feature extraction, training, evaluation and pose exports use those poses. The operation journal and persistent derived arrays remain future work.

Each contiguous plant uses its mean horizontal position and lowest ankle height as the support plane. A two-bone solve preserves local bone offsets and ankle orientation. Corrections ease through up to six neighbouring swing frames. The shared root may descend by up to 3 cm with a critically damped release on either side. When a foot cannot reach its target, the limb reaches towards it without stretching. Clip boundaries stop the smoothing and the speed calculation.

### Fixture results

A local Swift test run used two independent analytic strides with seeded 1–5 cm drift per step. These synthetic fixtures have one planted foot per step. Interior error excludes the six frames nearest each step boundary.

| Fixture | Before (cm/s) | After (cm/s) | Largest interior joint error | Extra peak knee step |
| --- | ---: | ---: | ---: | ---: |
| 30 frames per step | 4.759 | 0.000627 | 1.47 cm | 0.158° |
| 18 frames per step | 8.118 | 0.000538 | 0.74 cm | 0.322° |

Across these fixtures the largest bone-length error was below 0.000001 m. Applying the same operation to the clean reference moved no joint by more than 0.001 mm. The separate turning demo measured 56.643 to 0.558 cm/s over 140 pairs, with 17 unreachable frames and the full 3 cm descent. That demo exceeds the 0.5 cm/s target. Captured motion, edited contact quality and visual smoothness on production rigs still require review.

## Retarget a clip

Open the sample, choose **Import → Load Rig** and select [LongLegs.json](../Examples/LongLegs.json). The 19-joint source drives a 21-joint rig with 20% longer legs, 20% shorter arm segments, three spine joints and an unmapped pack. **Edit Rig** lets you revise the target JSON or start from the current source skeleton. **Apply Rig** validates the change before replacing the preview. **Remove target** and Undo both preserve the original clips. The foot and mirror pickers refer to source joints.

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

The standalone JSON uses `version` 1. Supply 7–256 uniquely named `joints` in parent-first order. Each record has a `name`, zero-based `parent` and local XYZ `offset` in metres. Joint zero has parent −1 and zero offset. The maximum file size is 256 KiB. Use a common local rotation basis and fixed non-root translations. The transfer rejects non-root offset changes over 0.1 mm and equal-count limb directions whose normalised dot product falls below 0.95. Bake any bind-axis changes into the source first.

- Each entry of `chains` maps a role to a connected sequence of joint names, proximal first. A joint may occur in only one chain. Both `leftLeg` and `rightLeg` require a hip, knee and ankle. The source leg endpoints are the assigned feet. The importer also looks for spine, chest, neck, hands, wrists and named fingers. Review these guesses for unusual rigs.
- To override source detection, add a `sourceChains` dictionary using the same roles and the source names. An empty list removes an optional detected role. Unassigned joints can still map by exact name. Missing source chains leave the corresponding target joints at identity rotation. The report lists both dropped and resting joints.
- Equal-count chains copy local rotations in order. For differing counts, interpolate the cumulative quaternion product at normalised rest distances and take consecutive differences. This keeps the final bend, including twist. Mean leg length determines the root translation scale. The supported ratio is 0.1–10. Clip boundaries and the 60 Hz frame clock stay unchanged.
- Mirroring, trimming, contact edits and optional source cleanup precede transfer. **Preserve plants** applies the existing two-bone correction to the target with the original contact intervals. Append `--no-plants` to the retarget command to inspect the direct result. **Pin tagged hands** or `--pin-hands` uses `hand.left` and `hand.right` ranges from Clips. Each arm must have shoulder, elbow and wrist joints. The solver aims for the source wrist position relative to the root, clamps to reach and reports misses above 0.1 mm. It applies constraints only within tagged frames. Abrupt tags can cause visible transitions.

### Retargeting checks

The analytic test synthesises a source and each comparison rig independently using the same stride seed and phase, 192 frames, eight planted intervals and 184 adjacent pairs. It compares planted positions, horizontal drift and root-relative wrist positions against the generated target. This deliberately simple motion shares local axes, equal-length spine sections and a fixed contact schedule. The small errors reflect that construction. All three runs retained the same cadence.

| Target spine count | Leg scale | Arm scale | Maximum planted error (m) | Drift (m/s) | Wrist p95 (m) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 5 | 1.2 | 1.2 | 8.00e−7 | 6.67e−6 | 1.19e−7 |
| 3 | 1.2 | 0.8 | 8.00e−7 | 6.67e−6 | 2.68e−7 |
| 5 | 1.0 | 0.8 | 5.62e−7 | 4.40e−6 | 0 |

On the turning sample, the supplied target reduced drift from 68.05 to 1.10 cm/s across 140 pairs. The 3 cm descent cap left 25 unreachable frames. This exceeds the proposed 0.5 cm/s threshold. Inspect those frames before using the result. The test suite also checks identity transfer without IK, three-to-five arc interpolation, missing fingers, mirroring, unreachable wrists, malformed maps, integrity checks and motion matching. Capture data with different bind orientations and complex branching needs separate validation.

## Controller foot locks

In **Match**, enable **Lock controller feet**. **Train** records the raw and locked measurements in the same run. This setting affects matched poses after search and blending. It works independently of **Clips → Clean planted feet** and **Import → Preserve plants**, which change the motion used to build the database. Disabling the switch removes the optional `values.lockControllerFeet` key. Old projects default to off and NMOT v1/v2 files stay byte-compatible.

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

Include [nmotion_plants.h](../Runtime/nmotion_plants.h) alongside [nmotion_controller.h](../Runtime/nmotion_controller.h). Pass two disjoint hip–knee–ankle chains by their ankle indices in the exported rig. The host supplies the current left and right contact flags, actual movement since the previous tick in the previous facing frame (metres along X and Z), and yaw change (radians about +Y). Use one zero-initialized pair of states per character and reset both on cuts, teleports, rig changes or disabling the correction.

```c
#include "nmotion_controller.h"
#include "nmotion_plants.h"

/* Call after a successful nmotion_tick. The destination holds 7 * model->joints floats. */
int apply_plants(const nmotion *model, const nmotion_controller *actor,
                 nmotion_plant feet[2], const int ankle[2], const int contact[2],
                 float dx, float dz, float yaw, float *draw_pose) {
    memcpy(draw_pose, actor->pose, 7 * model->joints * sizeof(float));
    int limited = 0;
    for (int i = 0; i < 2; ++i) {
        int status = nmotion_plant_step(model, &feet[i], draw_pose, ankle[i],
                                        contact[i], dx, dz, yaw, 1);
        if (!status) return 0;
        limited |= status == 2;
    }
    return limited ? 2 : 1;
}
```

Keep the controller's own pose untouched to avoid feeding the correction back into transitions. On invalid input (0), discard the output and reset both states. A limited solve (2) still produces a pose. Normal success returns 1. The app and CLI compile this same C99 solver. Random seeking reconstructs the onset and final held poses under the current constant steering request. A game with changing steering should advance one tick at a time.

At touchdown the post-process records the ankle position and knee bend direction. Each held tick transforms that anchor into the current root frame, limits the requested pull to a quarter of the leg length and clamps to two-bone reach. It rotates the thigh and shin, then compensates at the ankle to retain its original orientation. Bone translations and the root stay unchanged. Near full extension the knee prefers forward (+Z). The last hip and knee rotation offsets ease to identity over eight ticks after lift. A fresh contact restarts immediately.

### Release measurements

These generated clips each cover 360 frames at 60 Hz with 1.2 m/s forward travel and 28°/s turning. Both paths use the 140 consecutive ankle contact pairs from the source timeline as an explicit host gait schedule, including any hand-edited ranges. This tests how well the solver follows known events. It does not measure contact prediction. Ordinary learned locomotion has no contact events of its own. The optional recovery database stores separate get-up contacts.

Slip is mean horizontal speed after applying the host displacement and yaw. Peak step is the largest root-relative joint displacement across **all** adjacent frames in one clip. Peak change compares corresponding joints before and after the post-process on the same frame. Limited counts individual held ankle frames that hit the pull cap or exceeded reach by more than 0.1 mm.

| Fixture and controller | Slip before → after (m/s) | Peak step before → after (m) | Peak change (m) | Limited |
| --- | ---: | ---: | ---: | ---: |
| Switchback · Swift database | 0.48391 → 0.00231 | 0.06839 → 0.07518 | 0.15095 | 10 |
| Switchback · Swift learned | 1.08267 → 0.02420 | 0.12010 → 0.11803 | 0.19957 | 32 |
| Switchback · C database | 0.55322 → 0.00073 | 0.05450 → 0.06191 | 0.16024 | 3 |
| Switchback · C learned | 1.09133 → 0.01707 | 0.08890 → 0.08890 | 0.19723 | 25 |
| LongLegs · Swift database | 0.40135 → 0.00665 | 0.10938 → 0.10879 | 0.27364 | 29 |
| LongLegs · Swift learned | 1.77829 → 0.15970 | 0.23169 → 0.23169 | 0.38583 | 84 |
| LongLegs · C database | 0.40074 → 0.00126 | 0.08166 → 0.08808 | 0.25230 | 2 |
| LongLegs · C learned | 1.54746 → 0.07353 | 0.19752 → 0.19752 | 0.37267 | 74 |

The C rows run `nmotion_tick` on the packed database and networks. Its streaming blend retains a previous pose and uses one trajectory weight. Swift advances the previous selection and supports separate feature weights. The two raw controllers therefore produce different motion. Feeding the same poses to the streaming and seek versions of the plant solver gave a maximum joint difference below 0.001 mm on the 120-frame negative-turn test.

The larger learned corrections can visibly alter knee motion, particularly through release. The maximum step grew by up to 7.41 mm on the database paths. LongLegs learned playback still drifts, and the ankle may start above or below the floor. There is no terrain query, physical support or velocity-continuity guarantee. Review the edited contact schedule and pose changes on each production rig.
