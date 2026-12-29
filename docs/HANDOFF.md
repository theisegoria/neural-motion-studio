# Whole-body animation handoff

An optional C99 adapter captures the pose a player is displaying, transfers it to a local host and blends an externally selected pose back into a moving animation. The host owns physics, root motion and contact detection. It can select a target or let the [recovery search](#automatic-recovery) choose an authored get-up. No changes are required to existing NMOT v1/v2 files or calls to `nmotion_tick`.

## Try a transition

Run `./script/check_handoff.sh` from the checkout, optionally passing a built Release CLI path. It builds the [C example](../Examples/handoff.c), checks the header with a C++17 compiler and exercises the Swift bridge with the Switchback and LongLegs clips, using both database and learned controllers. Results and a cleanup log go to a new directory under `build/validation`.

To use an exported asset directly, run the following from a release folder with a fresh output filename.

```sh
mkdir -p build
cc -std=c99 -O2 -IRuntime Examples/handoff.c -lm -o build/handoff
build/handoff walk.nmotion walk.nhof
```

The example runs two real controller instances on different steering requests. The first instance supplies the outgoing pose. The second supplies a time-aligned destination. The example deliberately switches just before the next search. Its alternating foot flags demonstrate an explicit host input. The clips contain no captured falls.

## Host contract

Include [nmotion_handoff.h](../Runtime/nmotion_handoff.h) with its sibling headers. Each actor needs its own capture state and transition plan. The header uses bounded caller-owned storage, no heap allocations and no callbacks. The host keeps the bytes passed to `nmotion_open` alive. Captures and plans own their values independently. The largest capture uses about 13 KiB, a plan about 12 KiB. Avoid putting many simultaneous actors on a small thread stack.

- Use a right-handed coordinate system, +Y up, +Z forward, XZ ground plane. Lengths are metres. Angles are radians. One monotonically increasing unsigned tick spans 1/60 second. Keep both systems on the same clock and reset captures after a teleport, discontinuity or rig change.
- Choose a nonzero 64-bit rig identity for each exact joint layout, rest basis and scale. Verify this mapping on both sides before using a packet. The example's ID is a fixture constant. Joint indices and parent order follow the NMOT skeleton. A single root at index zero is required.
- Supply the host transform as seven Float32 values, translation XYZ and unit quaternion XYZW, excluding the local root transform in the controller pose. The adapter rotates and translates the local root into world space. Every other row keeps its parent-local translation and rotation. Rotations act on column vectors with Hamilton product order `parent * local`.
- Linear velocity is the derivative of each stored translation in m/s. Angular velocity is the rotation vector of `q(now) * inverse(q(previous))` divided by the sampling interval, in rad/s. It is expressed in world axes for the root and parent axes elsewhere. It is not a world-space end-effector velocity. The shortest arc is used, with a deterministic tie at π. Motions exceeding half a turn per tick are ambiguous.
- Foot flags are independent bits, left 1 and right 2. Supply current contacts explicitly for both database and network use. If foot locking is active, capture the final corrected drawing pose. The handoff preserves state and never infers support or applies ground constraints.

## Send and resume

1. Call `nmotion_controller_handoff_out` after a successful tick. For a separate corrected pose use `nmotion_handoff_capture` instead. Pass NULL for the previous state on the first frame. That sample has zero velocities and the velocity-valid bit clear. On the following frame pass the previous state, which can also be the destination. Nonconsecutive ticks and mismatched rigs fail. A host may supply measured velocities directly.
2. Send a copy of the structure in-process, or use `nmotion_handoff_encode` and `nmotion_handoff_decode` across a file or ABI boundary. The Swift [MotionHandoff](../Runtime/MotionHandoff.swift) adapter imports CMotion, exposes typed joint rows and round-trips the same bytes. Compile with `-I Runtime`. The Swift byte bridge allocates transient buffers. For tight frame loops use the C structs directly.
3. To blend at a shared instant, call `nmotion_inertial_begin` with both states at the same tick and a duration of 2–120 frames. Both states need velocities. Each tick supply the evolving destination to `nmotion_inertial_sample`. The optional fraction in [0,1) is for sampling between ticks. Supply the target pose and velocities at that same fraction. The output carries the integer tick, not the fraction. At completion the target is returned exactly.
4. For a discrete stream call `nmotion_inertial_begin_next` with the **last displayed** pose, the **next** destination tick and 4–120 frames. The first interval extrapolates the outgoing velocities for one tick. The offset decays through the interior. The last two samples are unmodified target samples, so the final interval follows the target velocity. At a new search the destination's backward difference can straddle two segments. With one tick of lookahead, use `nmotion_handoff_forward_velocity` on the initial destination to measure the new segment's own velocity. The example previews a copy of the incoming controller without advancing its live state.
5. Use `nmotion_handoff_pose` to remove the supplied host transform for rendering. Keep this drawing pose separate from controller feedback. An interrupted blend can begin again from the currently visible state and its velocities. Foot flags come from the outgoing state on the first blended sample and the destination thereafter. A host that needs a precise contact switch must schedule it explicitly.

Functions return one on success and zero on invalid input, except the encoder which returns a byte count or zero. Reject failed states. An absent or invalid velocity cannot be used to begin a blend. Use a different rig ID for a different hierarchy even if the joint count matches. For the manual path the host supplies a compatible moving target. The automatic path below selects its target from a tagged model. The host always decides when to return authority to animation.

## NHOF version 1

This packet is independent of the model file. It uses little-endian IEEE-754 binary32 on the same little-endian systems as the NMOT reader. Never transmit the padded C struct.

| Offset | Type | Meaning |
| ---: | --- | --- |
| 0 | 4 bytes | ASCII NHOF |
| 4 | UInt32 | 1 |
| 8 | UInt32 | Joint count N from 3 through 256 |
| 12 | UInt32 | Bit 0 left foot, bit 1 right foot, bit 2 velocity valid. All other bits zero |
| 16 | UInt64 | 60 Hz host tick |
| 24 | UInt64 | Host-assigned rig identity |
| 32 | N × 13 Float32 | Translation XYZ, quaternion XYZW, linear velocity XYZ, angular velocity XYZ |

Exact length is 32 + 52N bytes. Each scalar must be finite. Squared quaternion lengths must be within 0.0001 of one. If bit 2 is clear all velocities must be zero. A transport must separately protect integrity, identify the actor and check the expected rig and timeline.

## What continuity means

For a moving destination the position offset uses cubic Hermite weights `(1−u)²(1+2u)` and `T u(1−u)²` on the initial displacement and velocity difference. The rotation offset starts at the principal logarithm of the relative quaternion. The inverse SO(3) left Jacobian converts the difference between the source spin and the rotated destination spin into a rotation-vector rate. The forward Jacobian gives the blended angular velocity. This accounts for rotations about different axes. Both offset and offset rate reach zero at the end.

With a continuously differentiable target, this construction matches value and first derivative at both boundaries. A real matching search can itself change pose or velocity abruptly. A handoff cannot make every subsequent selection smooth. The 60 Hz entry variant constrains sampled boundary velocities and can increase acceleration inside the transition. Long blends or large incoming velocities can overshoot. No acceleration bound, physical feasibility, collision avoidance or visual smoothness guarantee is implied.

### Local validation

On Apple silicon, the Release CLI produced four packets that survived C → Swift → C → Swift byte comparison. Two were 1,020 bytes with 19 joints and two were 1,124 bytes with 21 joints. The test also rejects malformed lengths, unsupported versions, invalid quaternions, nonfinite values and clock mismatches.

For 200 seeded three-joint pose pairs with independent nonparallel spins, the maximum entry errors were 0 m, 4.41 × 10⁻⁷ rad, 0 m/s and 2.41 × 10⁻⁶ rad/s. Endpoint values matched the final moving target exactly. Restarting at the middle step gave a worst angular position or angular rate discrepancy of 1.66 × 10⁻⁶. These are numerical interpolation fixtures, separate from the lying-pose recovery test below.

A second-order one-sided finite difference at each endpoint and a centred check halfway through used a spacing of 1/600 second on the continuously moving targets. Maximum discrepancies from the reported velocity were 0.00118 m/s and 0.00223 rad/s. Regression guards are 10⁻⁵ m or rad for the example entry pose, 10⁻⁴ m/s or rad/s for boundary velocities and 0.01 m/s or rad/s for the numerical derivative check. They are implementation checks, not measured perception thresholds.

For the real-controller test, tick 19 is the last outgoing sample and tick 37 the end of the 18-frame transition. The table reports maximum changes of per-joint finite-difference velocities in **m/s and rad/s**. The first column shows the following frame for the shared-instant blend. The next two show the sampled variant with one tick of destination lookahead.

| Clip and path | Shared-instant first interval | Discrete first interval | Discrete peak over all intervals |
| --- | ---: | ---: | ---: |
| Switchback database | 0.688 / 9.285 | 0 / 0.0000072 | 0.752 / 9.688 |
| Switchback learned | 2.837 / 4.087 | 0 / 0.0000041 | 3.049 / 4.178 |
| LongLegs database | 0.251 / 9.272 | 0 / 0.0000036 | 0.342 / 9.339 |
| LongLegs learned | 0.642 / 13.832 | 0 / 0.0000134 | 3.521 / 16.978 |

LongLegs uses the revised [reach-aware source cleanup](Engine.md#source-foot-cleanup) and embedded target from the controller foot-lock example. No post-match foot locks are applied in these handoff tests. The larger interior changes, especially in learned playback, still warrant review before production use.

## Automatic recovery

Open [Recovery.nmotionproject](../Examples/Recovery.nmotionproject) in **Match**, choose **Preview pose** and press Play. Choose **Both** to compare the ordinary and learned controllers. Orange indicates tagged playback. Blue indicates normal control, including its initial return blend. Scrub across the change and check the time shown in the viewport. The recovery preview uses the portable controller, centres the root horizontally, holds the selected steering request after the tag and does not run the optional foot-lock postprocessor.

The sample's **Include four get-ups** switch is saved and undoable. It adds four 96-frame ranges beside Switchback's 360 locomotion frames. The generator rotates a prone, supine or side-lying pose into a crouch and then extends the legs with two-bone ankle IK. It keeps offsets fixed, lifts the pose to clear the horizontal floor and marks both ankles planted in the final stand. These are synthetic tests. There is no collision handling, fall simulation, balance test or claim of natural-looking motion.

### Author and export

Use **Clips → Set start**, scrub to the last frame, type `getup` in the tag field and choose **Add range**. Both endpoints count. Pick a complete get-up recorded on the same rig as the ordinary motions. Use a single root at the hips, a named spine or chest, and left and right arms ending at the hands, with the floor at Y=0. The final spine joint supplies the torso. The editor retains the original timeline for repair. Ordinary matching and network training exclude tagged frames and split the remaining motion at cuts. Each get-up must fit in one clip. Overlaps, one-frame ranges, single-frame leftovers and an empty ordinary database are rejected. Check the [layout limits](NMOTION_FORMAT.md) before tagging longer takes.

Each output below needs a fresh name. The first command creates the equivalent of the bundled recovery example.

```sh
mkdir -p build
neural-motion getups Examples/Sample.nmotionproject --out build/Recovery.nmotionproject
neural-motion features build/Recovery.nmotionproject --out build/Walk.nmotiondb
neural-motion train build/Recovery.nmotionproject --out build/Walk.nmotion
neural-motion recover build/Walk.nmotion --pose prone --out build/Prone
neural-motion recover build/Walk.nmotiondb --state build/Prone/Input.nhof --out build/Returned
cc -std=c99 -O2 -IRuntime Examples/recovery.c -lm -o build/recovery
build/recovery build/Walk.nmotion build/Prone/Input.nhof build/Host.nhof
```

`train` keeps a model that already exists. Add `--force` to run it again.

For imported takes, use `neural-motion tag-getup recorded.nmotionproject 360 455 --out tagged.nmotionproject` with the appropriate zero-based range. Export as above. Try `recover model.nmotion --row 0 --out replay` to seed from the first stored get-up. The search still considers all rows. A live capture uses `--state input.nhof`, optionally followed after the output path by `--floor 1.5` for a floor 1.5 m above world zero. Supply both pose and velocities. Use exactly the rig identifier from the exported model.

The output directory holds the incoming single packet in `Input.nhof`, consecutive packets in `Frames.nhof` and a `report.json`. Start reading at byte zero and step by `packetBytes`. The first packet is the incoming state, followed by the remaining tagged ticks and 30 normal ticks. The CLI holds the training mean as its ordinary query. `normalAtTick` is a **relative** tick offset. The two absolute host tick values are decimal strings. `rigID` is hexadecimal. Old models play normally and refuse recovery with guidance about the required tag. The independent Core ML and ONNX directories carry ordinary networks only.

### Integrate a host

Include [nmotion_recovery.h](../Runtime/nmotion_recovery.h) and keep the opened model and its backing bytes alive throughout a plan. Reserve one `nmotion_recovery` per character, preferably outside a small thread stack. The C path performs no allocation. Recompile C consumers against the same headers.

1. Check `m.recovery.frames` and `nmotion_recovery_status(&m)`. Capture the last displayed pose with `m.recovery.rig_id`. The physics host returns an NHOF with the velocity flag set in the same rig basis.
2. Call `nmotion_controller_recover(&m, &input, floorY, 18, &plan)`. On success draw `plan.visible` at the shared instant. The exhaustive search measures gravity, hip height, hands, feet and spin in [19 documented channels](NMOTION_FORMAT.md). It uses no trajectory request. The plan aligns the chosen root horizontally and fits a yaw about gravity using the twist of the relative rotation. An ambiguous upside-down twist defaults to identity.
3. Call `nmotion_recovery_tick(&m, &plan, query, 0.9f, 10, 2.5f, contacts)` once per 60 Hz tick. Supply 27 raw steering values and host contact bits. Draw `plan.visible`, never the underlying unblended actor. Zero indicates failure. One indicates a tagged sample. Two indicates the ordinary matcher or networks are advancing. The first ordinary tick follows the last tagged frame and starts its own blend. An 18-tick blend is the example setting, with 4–120 accepted. A shorter tail clips the incoming transition. With fewer than four available samples the return interrupts it before convergence.
4. Once `plan.row == plan.end`, advance `plan.world` from its final placement before each ordinary tick to supply continued travel. The first tick estimates its incoming slope with one-tick lookahead and fixed world placement. Subsequent velocities include actual host displacement. Capture the corrected drawing pose separately if the renderer applies additional constraints.
5. To restart, call recover again with the current visible state or a new compatible host pose. A new model requires a fresh plan. The host decides whether recovery is appropriate. A nearest result is always returned for a valid finite query even when no example is physically suitable.

For Swift, compile [MotionRecovery.swift](../Runtime/MotionRecovery.swift) and [MotionHandoff.swift](../Runtime/MotionHandoff.swift) together with `-I Runtime`. One `MotionRecovery(data:)` holds an immutable copy of the bytes and one controller. Use `recover(from:floorY:blendFrames:)`, then `step(query:)`. Inspect `matchedRow`, `matchedRange`, `secondsUntilNormal`, `world` and `normalControl`. Pass the updated seven-component origin with `world:` as ordinary playback resumes. Serialise calls for each actor.

### Recovery validation

Run `./script/check_recovery.sh` or pass an existing Release CLI path. The script compares the standalone C99 example with the Swift CLI, exercises all four starts and incoming packet replay, checks C++17 inclusion and writes one CSV per mode under a fresh `build/validation/recovery.*` folder. The [independent reference](../Tests/Runtime/RecoverySurvey.swift) reconstructs all 384 feature rows from the demo transforms with Swift SIMD, known joint roles and independently computed population means and scales.

An Apple silicon Release run tested the same 200 seeds in each mode, 50 per starting orientation. Starts vary across the first nine frames. Perturbations include up to 0.055 rad per joint, 2 cm of hip-height noise, 0.08 m/s and 0.12 rad/s per velocity component, arbitrary yaw, horizontal translation and floor offsets. Both modes matched the reference nearest row on **200 of 200** starts. All selected the originating pose category. The largest standardised feature discrepancy was 2.78 × 10⁻⁶.

| Start | Minimum seconds | Median seconds | Maximum seconds |
|---|---:|---:|---:|
| Prone | 1.467 | 1.558 | 1.617 |
| Supine | 1.467 | 1.550 | 1.617 |
| Left side | 1.433 | 1.567 | 1.617 |
| Right side | 1.450 | 1.550 | 1.617 |

These are animation times to the first ordinary controller tick, independent of computation speed. The unperturbed starts all resumed at tick 97. Both modes use the same recovery rows, so their timing agrees. The example database occupies 469,250 bytes and the learned export 390,238 bytes.

The initial state retained the input components. Comparing orientations by relative quaternion gave a maximum numerical difference of 9.58 × 10⁻⁸ rad. Across both modes, first-interval finite-difference velocity discrepancies peaked at 5.32 × 10⁻⁶ m/s and 1.39 × 10⁻⁵ rad/s. At the return to ordinary control the corresponding maxima were 0 m/s and 1.44 × 10⁻⁵ rad/s. Restarting on tick seven gave 5.34 × 10⁻⁶ m/s and 1.98 × 10⁻⁵ rad/s. These pass the existing 10⁻⁴ boundary checks. The survey also checked agreement with the ordinary actor after blending and repeated each complete cycle through 30 ordinary ticks.

Each C packet decoded and re-encoded through Swift with identical bytes. Independently compiled C and Swift trajectories can differ in low floating-point bits. Across the eight fixture runs the largest measured orientation discrepancy was below 1.20 × 10⁻⁷ rad. These checks cover the selected synthetic starts and boundary intervals. They do not establish motion quality inside a blend, smoothness at later searches, behaviour on uneven ground or accuracy for real captures.
