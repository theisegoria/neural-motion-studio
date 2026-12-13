# Neural Motion Studio 0.2 plan

**Proposed work.** The commands, formats and acceptance targets below describe future changes. The [roadmap](Roadmap.md) and [engine guide](Engine.md) describe the starting point. Keep the native macOS 27 SwiftUI app and `neural-motion` on one offline StudioKit implementation. Train learned models locally on Apple silicon without a Python setup. Resolve each prerequisite before starting its dependent feature. P0 covers the core workflow, followed by P1 integration and any P2 calibration.

## Clean, retarget and recover motion

The [current pipeline](Engine.md) combines up to 64 BVH or glTF clips with matching hierarchies. `Clip.swift` computes poses at 60 Hz, `Annotation.swift` records contact edits and `Mirror.swift` handles paired joints. The host controls world motion and contact timing. The [optional runtime plant solver](Engine.md#controller-foot-locks) acts after matching and reports its pose and continuity tradeoffs. A database built from drifting clips can reproduce that drift. Fix source motion first, then evaluate both controller paths against the same contacts.

### 0.2-P0-1 · Footskate cleanup

**Source progress.** The [first implementation and fixture results](Engine.md#source-foot-cleanup) use an optional setting in the existing project. The operation journal and derived storage below remain planned.

Add a **Clean** action in Clips and `neural-motion clean`. Leave import unchanged. First build length-preserving two-bone leg IK and validate the detected and hand-edited intervals on clean procedural walks and runs. The current turning demo alone cannot establish a zero-slip baseline.

For each interval, project the contact-weighted mean foot position onto the inferred floor. Solve both legs against those targets. When necessary lower the hips by the minimum feasible distance, capped at 3 cm. Smooth root corrections with a critically damped filter and ease each boundary over six frames. Report unresolved frames without stretching bones. Keep the original clip and store ordered parameters and seeds in `clip.<i>.ops.json`. Derive `clip.<i>.clean.rotations.f32` and `clip.<i>.clean.root.f32` in the same units and layout as the pose interchange.

- Inject seeded root drift of 1–5 cm per contact. Require planted mean speed below both 0.5 cm/s and 10% of the injected value. Compare before and after using the same intervals.
- Outside easing, keep every joint within 2 cm of the clean reference. Bound length error by 0.00001 m and the largest knee-angle step by the clean maximum plus 2°. A clean input may move by at most 1 mm.
- Exercise first and final contacts, unreachable targets and the root cap. Repeating the same operation and seed must produce identical bytes.

### 0.2-P0-2 · Retargeting between rigs

**Source progress.** [Aligned-rig transfer](Engine.md#retarget-a-clip) now covers named chains, root scaling, plant correction and tagged wrists. The project embeds the mapping and target hash. The independent gait fixture passes the proposed bounds. The turning demo exceeds the drift goal, and bind-axis conversion and a persistent derived cache remain open.

Establish an identity and uniform-scale retarget baseline before generalising the importer. Detect editable spine, neck, arm, leg and finger chains in Import. Interpolate rotations by spherical interpolation at normalised rest-chain arc lengths, preserving total bend. Scale root travel and stride length by the leg-length ratio. Preserve timing, reapply the P0-1 plant constraints and optionally pin tagged hand contacts in root space. List dropped chains and leave unmapped target joints at rest. Save mapping, options, target-relative path and SHA-256 in `retarget.json`. Cache the result as another derived clip.

Generate independent targets at equal phase and seed with 1.2× legs, 0.8× arms and three versus five spine joints. Require planted positions within 2 cm, drift below 0.5 cm/s, cadence within 1% and root-relative hands within 4 cm. Report hand p95 and each target separately. Check chain detection, a hand-calculated 3-to-5 map, missing fingers, mirroring after conversion and playback through the database controller in `neural-motion demo`.

### 0.2-P1-1 · Whole-body handoff and recovery

First add runtime tag ranges and verify continuity of both value and velocity through an inertial transition. The existing half-life blend in `Runtime/nmotion_controller.h` needs that test before recovery can rely on it. Specify axes, units, timestamps, ownership and tolerances in `HANDOFF.md`. Physics stays in the host.

1. `nmotion_controller_handoff_out` returns local joint rotations and angular velocities, world root pose and linear and angular velocities, and foot contacts. Require identical Swift and C round trips.
2. `nmotion_controller_recover` accepts the host pose and velocities. Search only `getup` frames using torso up relative to gravity, hip height, hands and feet in torso space and torso angular velocity. Inertialise into the nearest frame and resume normal control at the end of its tag. A second handoff restarts recovery.
3. Specify the optional `recovery` section in `NMOTION_FORMAT.md`. Existing binary NMOT v1 serves a single clip and v2 stores segments. Reserve v3 for a bounded directory with the feature scales, offsets, ranges and recovery tensor. Keep a small searchable set alongside learned networks. Older files must play normally and explain how to add missing `getup` tags when recovery is requested.

Generate prone, supine and both side get-ups with key poses and IK. On 200 seeded perturbed poses require exact agreement with an independent exhaustive reference, the measured transition tolerances and repeatable full cycles. Report elapsed time to normal control for each starting pose.

## Shared suite work

The transport and benchmark utilities originate in the local `studio-suite` project. This tool includes its own copies and builds independently. The proposed persistent history remains separate.

### 0.2-S1 · Local live link

**Available in the source preview.** [Studio Link 1.0](STUDIOLINK.md) supports `.nmotion` clips and learned controllers. Use the toolbar, the 500 ms send-on-save option or `neural-motion link send`. [Pinned files](../script/studio-link-1.0.sha256) cover the Swift sender, editor integration, C99 receiver and checks. Run the motion reader on the host. Preserve its contact timing and controller state at the swap.

The shared test host saw 1,000 ordered tickets from two senders. A separate test exercised 1,000 process exits at 28 points in publication, including incomplete temporary writes. No committed payload was missing or had an incorrect CRC. The 60 Hz polling test measured about 9 ms median and 20 ms maximum from the start of the marker rename to a returned ticket on this Mac. This excludes export and any subsequent host work. No allocator callbacks or direct header allocations were detected after opening. System library internals were outside the measurement.

### 0.2-S2 · Benchmark history

**Shared benchmark preview.** The [local benchmark guide](Benchmarks.md) lists the implemented metrics and the remaining noise limitations. Each CLI can generate a combined offline board. Additional metrics and long-duration gates remain proposed.

Add `neural-motion bench [--gate cpu|gpu|long] [--out file]`. Record database and learned trajectory, facing, transition and contact errors from `Evaluation.swift`, held-out reconstruction, model size, timing, cleanup deltas, per-target retarget errors and recovery time. Document stable metric IDs in the README. Append one `studio.bench` schema 1 JSON record per metric to ignored `.bench/history.jsonl` with tool version, commit or `unknown`, dirty flag, UTC date, machine model, chip, memory, OS, gate, metric, value, unit, better direction, item, threshold and seed.

The standalone `studio-bench` command emits deterministic Markdown and standalone HTML with inline SVG trends, latest values, bounds and status. Separate machines and gates. Use the previous five clean runs per metric, median baseline and noise equal to 1.4826 times median absolute deviation with a floor of 1% of the baseline magnitude. Flag a worsening beyond three noise units, any threshold breach or any exact hash change. Show insufficient history explicitly. Let `--fail-on-regression` return a failing status.

Check every injected shift of at least four noise units on seeded histories. Target fewer than 1% false alarms across 100 noise-only series of 50 runs. Report misses and false alarms before adopting the rule. Test machine isolation, a single changed hash, absent metrics and renames via an alias map and byte-identical board regeneration.

### 0.2-S3 · Project envelope and persistent undo

The current `.nmotionproject` is a flat JSON file. Keep its extension and embedded inputs. On first upgraded save, explain the change once and retain the original. Propose `version` 2 with an inline `suite` block and a project-specific companion directory for history and derived files. Define copy, rename and recovery behaviour before enabling migration. Keep export files independent of this directory.

Specify `STUDIO_PROJECT.md` with `studio.project` schema 1, project UUID, tool, tool format version, creating version and references by kind, role, relative path and SHA-256 of the file or folder manifest. Use CryptoKit for hashes. Identify stale references and offer explicit relinking.

Journal import, trim, tag, mirror, clean, retarget and train. Link target skeletons by hash. Keep `TrainingHistory.swift` run measurements and the existing `pose.0.*.f32` interchange paths separate from undo. Store sequence, operation, parameters and before/after hashes in `history/journal.jsonl`, deduplicated bytes in `history/objects/<sha256>` and position in `history/head.json`. Integrate the window’s UndoManager and `neural-motion history list|undo|redo|verify`. Verify by replaying from the oldest retained step. Editing after undo discards redo. Prune oldest images first at a default 2 GB budget. Undo changes pointers only for training runs and never removes datasets or exports.

Run 1,000 sequences of 50 edits covering at least five real operation kinds. Require byte-exact initial and final states after undo and redo across relaunch. Warn and ignore a torn final line, detect altered content and retain exact replay within the pruned range.

## Migration and release evidence

Write format specifications before changing writers. Generate small golden fixtures with the existing project and asset writers. Load them in new readers, check equivalent results with optional sections absent and reject malformed lengths and unsupported versions. `Project.read` in [Types.swift](../Sources/Kit/Types.swift) currently requires `version == 1`. Document the old reader’s rejection of a v2 project in a migration test. Provide and reopen a v1-compatible copy for representable content. Warn before omitting unsupported features.

Run the [release checks](Release.md), app and CLI fixtures, portable runtime tests and applicable hardware gates. Publish measured comparisons including failed targets, skipped gates and exact blockers. Keep the simpler reference as default when an approximation loses. List the pinned suite revision and observed feature status alongside the benchmark results. For comparisons needing an empirical limit, measure first and then allow 20% deterioration in the relevant direction. Keep hardware observations specific to the machine tested.
