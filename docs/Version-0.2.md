# Neural Motion Studio 0.2 plan

**Proposed work.** The commands, formats and acceptance targets below describe future changes. The [roadmap](Roadmap.md) and [engine guide](Engine.md) describe the starting point. Keep the native macOS 27 SwiftUI app and `neural-motion` on one offline StudioKit implementation. Train learned models locally on Apple silicon without a Python setup. Resolve each prerequisite before starting its dependent feature. P0 covers the core workflow, followed by P1 integration and any P2 calibration.

## Clean, retarget and recover motion

The [current pipeline](Engine.md) combines up to 64 BVH or glTF clips with matching hierarchies. `Clip.swift` computes poses at 60 Hz, `Annotation.swift` records contact edits and `Mirror.swift` handles paired joints. The host controls world motion and contact timing. The [optional runtime plant solver](Engine.md#controller-foot-locks) acts after matching and reports its pose and continuity tradeoffs. A database built from drifting clips can reproduce that drift. Fix source motion first, then evaluate both controller paths against the same contacts.

### 0.2-P0-1 · Footskate cleanup

**Source progress.** The [first implementation and fixture results](Engine.md#source-foot-cleanup) use an optional setting in the existing project. `neural-motion derive` writes the operation journal and derived arrays below to a [derived store](Engine.md#derived-store) beside the project. The Clean action in the app still recalculates.

Add a **Clean** action in Clips and `neural-motion clean`. Leave import unchanged. First build length-preserving two-bone leg IK and validate the detected and hand-edited intervals on clean procedural walks and runs. The current turning demo alone cannot establish a zero-slip baseline.

For each interval, project the contact-weighted mean foot position onto the inferred floor. Solve both legs against those targets. When necessary lower the hips by the minimum feasible distance, capped at 3 cm. Smooth root corrections with a critically damped filter and ease each boundary over six frames. Report unresolved frames without stretching bones. Keep the original clip and store ordered parameters and seeds in `clip.<i>.ops.json`. Derive `clip.<i>.clean.rotations.f32` and `clip.<i>.clean.root.f32` in the same units and layout as the pose interchange.

- Inject seeded root drift of 1–5 cm per contact. Require planted mean speed below both 0.5 cm/s and 10% of the injected value. Compare before and after using the same intervals.
- Outside easing, keep every joint within 2 cm of the clean reference. Bound length error by 0.00001 m and the largest knee-angle step by the clean maximum plus 2°. A clean input may move by at most 1 mm.
- Exercise first and final contacts, unreachable targets and the root cap. Repeating the same operation and seed must produce identical bytes.

### 0.2-P0-2 · Retargeting between rigs

The [whole-take study](Engine.md#whole-take-evaluation) covers independent poses and two changes in cadence. The opt-in tests use direct forward synthesis to check transfer, stance, knee motion and wrist error. A separate host steering test compares unplanned ankle capture with predictive placement using only the host gait clock and current travel. Recorded performers and visual acceptance remain open.

**Source progress.** [Aligned-rig transfer](Engine.md#retarget-a-clip) now covers named chains, root scaling, plant correction and tagged wrists. The project embeds the mapping and target hash. The independent gait fixture passes the proposed bounds. The turning demo also meets the proposed drift goal with the [reach-aware stance fit](Engine.md#source-foot-cleanup). The [runtime comparison](Engine.md#controller-foot-locks) reports remaining pose and height changes. [Version 2 rigs](Engine.md#reference-axes) state reference rotations for target and source joints, so rigs with different bind axes transfer through world-aligned frames. Seeded tests on rotated copies of each fixture reproduce the shared-axis result within 0.000002 m without constraints. [glTF skeletons](Engine.md#rest-rotations-from-gltf) now supply those rotations: a skeleton file is read as a version 2 target, and a glTF source fills `sourceRotations` when such a rig is applied. Synthetic skeletons with rotated rest frames on both rigs reproduce the shared-axis result within 0.000001 m. A rotated root is rejected. The [Blender walk](Engine.md#blender-walk) now checks import and same-rig transfer against 187 independently evaluated joint positions. Other authoring tools and recorded performances remain open. The [derived store](Engine.md#derived-store) keeps `retarget.json` and the transferred clip. Command-line readers and saved documents with **Save prepared motion beside projects** enabled reuse it while its key and hashes match, with byte-identical results in the tests. [Timed](Engine.md#timing) on generated takes of 2, 5 and 10 minutes, it gave no practical saving: at best 14 ms of 130 ms with both stages, and a loss with cleanup alone.

Establish an identity and uniform-scale retarget baseline before generalising the importer. Detect editable spine, neck, arm, leg and finger chains in Import. Interpolate rotations by spherical interpolation at normalised rest-chain arc lengths, preserving total bend. Scale root travel and stride length by the leg-length ratio. Preserve timing, reapply the P0-1 plant constraints and optionally pin tagged hand contacts in root space. List dropped chains and leave unmapped target joints at rest. Save mapping, options, target-relative path and SHA-256 in `retarget.json`. Cache the result as another derived clip.

Generate independent targets at equal phase and seed with 1.2× legs, 0.8× arms and three versus five spine joints. Require planted positions within 2 cm, drift below 0.5 cm/s, cadence within 1% and root-relative hands within 4 cm. Report hand p95 and each target separately. Check chain detection, a hand-calculated 3-to-5 map, missing fingers, mirroring after conversion and playback through the database controller in `neural-motion demo`.

### 0.2-P1-1 · Whole-body handoff and recovery

**Source preview.** [Handoff and return](HANDOFF.md) now covers host capture, packet interchange and automatic pose-only search over `getup` ranges. [NMOT layout 3](NMOTION_FORMAT.md) includes the same bounded recovery database with either the ordinary matcher or the networks. Layouts 1 and 2 continue to play and report how to add tags. The sample rig supplies four generated get-ups. Match can scrub the recovery and return to ordinary control.

The [recovery comparison](HANDOFF.md#recovery-validation) checks both exported paths, restarts, complete deterministic replays and first-interval continuity on 200 perturbed starts. Real capture, visual review and integration with a live physics host remain open. The host owns simulation and decides when to return control.

## Shared suite work

Transport, benchmark and history code comes from the local `studio-suite` project. This tool includes its own copies and builds independently.

### 0.2-S1 · Local live link

**Available in the source preview.** [Studio Link 1.0](STUDIOLINK.md) supports `.nmotion` clips and learned controllers. Use the toolbar, the 500 ms send-on-save option or `neural-motion link send`. [Pinned files](../script/studio-link-1.0.sha256) cover the Swift sender, editor integration, C99 receiver and checks. Run the motion reader on the host. Preserve its contact timing and controller state at the swap.

The shared test host saw 1,000 ordered tickets from two senders. A separate test exercised 1,000 process exits at 28 points in publication, including incomplete temporary writes. No committed payload was missing or had an incorrect CRC. The 60 Hz polling test measured about 9 ms median and 20 ms maximum from the start of the marker rename to a returned ticket on this Mac. This excludes export and any subsequent host work. No allocator callbacks or direct header allocations were detected after opening. System library internals were outside the measurement.

### 0.2-S2 · Benchmark history

**Shared benchmark preview.** The [local benchmark guide](Benchmarks.md) lists the implemented metrics and the remaining noise limitations. Each CLI can generate a combined offline board. The `cpu` gate now also records cleanup deltas, per-target retarget errors, recovery time and the conditioned fit. A `long` gate records the holdout studies for both fits. The [identifiers](Benchmarks.md#metric-identifiers) carry the plan's bounds as thresholds. `--gate long --soak` adds a ten-minute [soak](Benchmarks.md#soak) of preparation and both controllers with bounds on drift and non-finite values. A GPU gate is not built, because no measured path uses the GPU.

Add `neural-motion bench [--gate cpu|gpu|long] [--out file]`. Record database and learned trajectory, facing, transition and contact errors from `Evaluation.swift`, held-out reconstruction, model size, timing, cleanup deltas, per-target retarget errors and recovery time. Document stable metric IDs in the README. Append one `studio.bench` schema 1 JSON record per metric to ignored `.bench/history.jsonl` with tool version, commit or `unknown`, dirty flag, UTC date, machine model, chip, memory, OS, gate, metric, value, unit, better direction, item, threshold and seed.

The standalone `studio-bench` command emits deterministic Markdown and standalone HTML with inline SVG trends, latest values, bounds and status. Separate machines and gates. Use the previous five clean runs per metric, median baseline and noise equal to 1.4826 times median absolute deviation with a floor of 1% of the baseline magnitude. Flag a worsening beyond three noise units, any threshold breach or any exact hash change. Show insufficient history explicitly. Let `--fail-on-regression` return a failing status.

Check every injected shift of at least four noise units on seeded histories. Target fewer than 1% false alarms across 100 noise-only series of 50 runs. Report misses and false alarms before adopting the rule. Test machine isolation, a single changed hash, absent metrics and renames via an alias map and byte-identical board regeneration.

### 0.2-S3 · Project history

**Available in the source preview.** The [portable project format](STUDIO_PROJECT.md) stores an optional versioned history block in each `.nmotionproject` document. The window’s undo manager and `neural-motion history` operate on the same saved cursor. The first edit offers to keep history. File links use relative paths and SHA-256 checks. Editing after undo discards the redo branch.

Try adjusting the transition half-life, tagging frames or switching the target skeleton. Training logs and interchange arrays stay outside the edit history.

The local history covers edits that change the document. A separate CLI export or training run is independent. Record an external model or dataset explicitly with a file or manifest reference. Updating a reference is an undoable action. The linked asset stays intact.

## Migration and release evidence

The history schema has its own version. Existing readers still see their usual fields and tool format version. Test each reader against the included plain sample and an upgraded copy. Older writers can drop unknown fields on save. To keep the original project, use `history extract --original` with a fresh output path. For an inspection folder, use `history unpack`.

Run `./script/test_history.sh` for CLI checks or pass both the new and old executable paths to compare readers. Run `STUDIO_HISTORY_LONG=1 swift test -c release --filter projectHistoryReplay` for 1,000 sequences of 50 edits. Each sequence checks intermediate payloads through undo, redo and reopening. The short suite checks corruption, partial journal recovery, pruning and unchanged source files after failed edits. The shared sources and tests are pinned in `script/studio-project-1.0.sha256`.

Run the [release checks](Release.md), app and CLI fixtures, portable runtime tests and applicable hardware gates. Publish measured comparisons including failed targets, skipped gates and exact blockers. Keep the simpler reference as default when an approximation loses. List the pinned suite revision and observed feature status alongside the benchmark results. For comparisons needing an empirical limit, measure first and then allow 20% deterioration in the relevant direction. Keep hardware observations specific to the machine tested.
