# Local benchmarks

On the built-in switching trajectory, the CPU gate compares the database and learned controllers. It records payload bytes, trajectory RMSE, mean facing error, search-boundary displacement, foot drift, frame time and held-out pose error. The fitting stages use seeds 441–443. The same run records the learned scores of the [conditioned fit](Engine.md#conditioned-fit), source cleanup on the sample, three independently generated retarget targets and the time to normal control from the four procedural get-ups.

`--gate long` runs the [synthetic and confirmation studies](Engine.md#whole-take-evaluation) on both generated rigs with the original and the conditioned fit, 104 records with fit seeds 1001–1004. It took about 2 s in a Release build on the Mac used here and about 23 s in Debug. This build has no GPU gate, because no measured path uses the GPU. The only Metal code draws the window. `--gate gpu` reports the available gates and writes nothing.

`--gate long --soak` runs the [soak](#soak) instead of the studies: ten minutes of generated motion through preparation, the derived store and both runtime controllers, 81 records with seed 7001.

Run a Release build on the same Mac as previous runs. Each command appends to `.bench/history.jsonl` in the working directory. This directory is ignored by Git. Choose an empty destination directory name for the report.

```sh
swift build -c release --product neural-motion
cli="$(swift build -c release --show-bin-path)/neural-motion"
"$cli" bench --gate cpu
"$cli" bench --gate long
"$cli" bench --gate long --soak
mkdir -p build
"$cli" bench report .bench/history.jsonl --out build/benchmark-board
```

Open `index.html` or `index.md` in the result directory. Both work offline. The HTML trend covers at most the last 30 values in each group. To combine tools, supply multiple JSONL paths or project directories after `bench report`. Use `--out other.jsonl` on a measurement to choose another history. Existing histories are validated before appending. Avoid putting personal or unrelated data in a history file.

## Metric identifiers

Identifiers are stable. Rename one only with an entry in an `--aliases` map.

| Gate | Identifier | Unit | Bound |
| --- | --- | --- | --- |
| cpu | `motion.databaseBytes`, `motion.learnedBytes` | bytes | |
| cpu | `motion.heldOutPoseMeanMeters` | m | |
| cpu | `motion.<path>TrajectoryRMSEMeters`, `motion.<path>MaxSearchBoundaryDisplacementMeters` | m | |
| cpu | `motion.<path>FacingMeanDegrees` | deg | |
| cpu | `motion.<path>PlantSlipMetersPerSecond` | m/s | |
| cpu | `motion.<path>MicrosecondsPerFrame` | µs/frame | |
| cpu | `motion.conditioned.heldOutPoseMeanMeters` and `motion.conditioned.learned…` with the suffixes above | as above | |
| cpu | `motion.cleanup.beforeMetersPerSecond` | m/s | |
| cpu | `motion.cleanup.afterMetersPerSecond` | m/s | at most 0.005 |
| cpu | `motion.cleanup.rootDropMeters`, `motion.cleanup.supportAdjustmentMeters` | m | |
| cpu | `motion.cleanup.unreachableFrames` | frames | |
| cpu | `motion.retarget.<target>.plantedMaxMeters` | m | at most 0.02 |
| cpu | `motion.retarget.<target>.driftMetersPerSecond` | m/s | at most 0.005 |
| cpu | `motion.retarget.<target>.handP95Meters` | m | |
| cpu | `motion.retarget.<target>.handMaxMeters` | m | at most 0.04 |
| cpu | `motion.recovery.<start>.secondsUntilNormal` | s | |
| long | `motion.holdout.<rig>.<study>.<partition>.nearestMeters`, `….streamingDatabaseMeters` | m | |
| long | `motion.holdout.<rig>.<study>.<partition>.<fit>.learnedMeters`, `….rollout60Meters`, `….streamingLearnedMeters` | m | |
| long | `motion.holdout.<rig>.<study>.<fit>.playbackCompleted` | runs | at least 4 |
| long, `--soak` | `motion.soak.<controller>.completedTicks` | ticks | at least 36,000 |
| long, `--soak` | `motion.soak.<controller>.nonFiniteValues`, `motion.soak.prepare.<stages>.nonFiniteValues` | values | at most 0 |
| long, `--soak` | `motion.soak.<controller>.quaternionNormError`, `motion.soak.prepare.<stages>.quaternionNormError` | 1 | at most 0.0001 |
| long, `--soak` | `motion.soak.<controller>.boneLengthErrorMeters` | m | at most 0.0001 |
| long, `--soak` | `motion.soak.<controller>.rootHeightDriftMeters` | m | at most 0.005 |
| long, `--soak` | `motion.soak.<controller>.plantSlipMetersPerSecond` | m/s | at most 0.005 |
| long, `--soak` | `motion.soak.<controller>.plantSlipDriftMetersPerSecond` | m/s | at most 0.0005 |
| long, `--soak` | `motion.soak.<controller>.maxJointStepMeters`, `motion.soak.<controller>.limitedTicks` | m, ticks | |
| long, `--soak` | `motion.soak.<controller>.poseBytes` | bytes | exact |
| long, `--soak` | `motion.soak.prepare.<stages>.frames` | frames | at least 36,000 |
| long, `--soak` | `motion.soak.prepare.<stages>.restoredMismatchedValues` | values | at most 0 |
| long, `--soak` | `motion.soak.prepare.<stages>.cleanupDriftMetersPerSecond`, `….retargetDriftMetersPerSecond` | m/s | at most 0.005 |
| long, `--soak` | `motion.soak.store.<stages>.<seconds>s.importMilliseconds`, `….freshMilliseconds`, `….restoredMilliseconds`, `….writeMilliseconds` | ms | |
| long, `--soak` | `motion.soak.store.<stages>.<seconds>s.bytes` | bytes | |

`<path>` is `database` or `learned`. `<target>` is `spine5Legs120Arms120`, `spine3Legs120Arms80` or `spine5Legs100Arms80`. `<start>` is `prone`, `supine`, `left` or `right`. `<rig>` is `spine5` or `spine3`. `<study>` is `synthetic` with partitions `development`, `test` and `cadence`, or `confirmation` with `confirmation`, `cadence` and `turn`. `<fit>` is `original` or `conditioned`. `<controller>` is `database` or `learned`. `<stages>` is `clean`, `retarget` or `cleanRetarget`. `<seconds>` is `120`, `300` or `600`. Holdout values are means of the per-take mean joint distance. The bounds come from the [0.2 plan](Version-0.2.md) and are stored as record thresholds, so a breach is flagged without history. The long-gate values carry no thresholds.

A Release run on this Mac recorded 41 `cpu`, 104 `long` and 81 soak records. Cleanup reduced planted drift on the sample from 0.566 m/s to 0.0000131 m/s with a 0.030 m root drop and no unreachable frame. The three retarget targets stayed within 0.00000065 m at planted feet, 0.0000065 m/s of drift and 0.00000048 m at the hands. Each get-up returned to normal control after 1.617 s. The report on that single run showed no regressions and marked every metric `baseline needed`.

## Soak

`neural-motion bench --gate long --soak` needs both the gate and the flag. `--soak` with any other gate, or with `report`, prints its usage and writes nothing. The records carry gate `long` and seed 7001, so the board keeps them as a series of their own beside the studies. Nothing in the run reads a recording.

**Preparation.** One continuous walk is joined from successive seeded strides, written as binary glTF and imported as a project. Three projects prepare it: with source cleanup, with the long-legged three-spine target, and with both. The ten-minute take has 36,000 frames. Each project is prepared fresh, written to a [derived store](Engine.md#timing) in a temporary directory and restored. The same is timed at 2 and 5 minutes.

**Controllers.** The database controller and the learned controller of the original fit, seeds 1001–1004, each run 36,000 ticks at 60 Hz through the C runtime with plant support, a host gait clock of 24-tick stances and the host landing plan. The request is 1.2 m/s with a yaw rate that changes every two seconds through 28, −37, 0, 45, −45, 10, 0 and −20 degrees per second and repeats after 16 s. Only the steering request and the controller's own previous output enter each tick.

| Check | Bound | Why this value |
| --- | --- | --- |
| Completed ticks and frames | all 36,000 | A rejected tick or a non-finite pose stops the run. |
| Non-finite values in raw and plant-corrected poses, and in prepared poses | 0 | |
| Largest departure of a rotation from unit length | 0.0001 | Float32 normalisation leaves about 0.0000005. A hundredth of a percent is far above rounding and far below a visible shear. |
| Largest change of a bone length in corrected poses | 0.0001 m | Offsets are fixed on these rigs. |
| Root height, mean of the last 64 s against the first 64 s | 0.005 m | Both windows span four repeats of the steering, so a difference is drift and not phase. |
| Planted ankle speed over the run | 0.005 m/s | The plan's planted drift bound, as in the cleanup and retarget rows of the `cpu` gate. |
| Planted ankle speed, last 64 s against first 64 s | 0.0005 m/s | A tenth of the bound above. |
| Planted drift after cleanup and after retargeting the take | 0.005 m/s | The plan's bound. |
| Restored values that differ from the fresh ones | 0 | The store returns stored bytes. |

Slip is measured in the actor's frame from one tick to the next, so the 720 m travelled do not enter the rounding. The pose hash is an exact metric: a later clean run on the same Mac and configuration must reproduce every corrected pose. Timings and the largest single-tick joint step carry no bound.

A Release run on this Mac took 25–31 s while three other builds were running. Three runs gave identical values and pose hashes for every record except the timings.

| Measured | Database | Learned |
| --- | ---: | ---: |
| Completed ticks | 36,000 | 36,000 |
| Non-finite values | 0 | 0 |
| Rotation length error | 1.2e−7 | 1.8e−7 |
| Bone length change | 0 m | 0 m |
| Root height drift | 0 m | 0.00041 m |
| Planted ankle speed | 0.0000077 m/s | 0.0000079 m/s |
| Planted ankle speed drift | 1.1e−8 m/s | 2.6e−7 m/s |
| Largest joint step in one tick | 0.109 m | 0.181 m |
| Ticks at the support limit | 0 | 0 |

Preparation of the ten-minute take produced 36,000 finite frames in each project with a rotation length error of at most 4.8e−7. Planted drift was 0.00061 m/s after cleanup and 0.00072 m/s after retargeting alone, 0.00055 m/s with both. No restored value differed. The [engine guide](Engine.md#timing) has the timing table.

The run covers one generated gait, one fit and one steering pattern for ten minutes. It does not cover recorded motion, get-up recovery, the conditioned fit, hours of play or memory growth. The largest joint step is reported without a bound because no acceptance value exists for it yet.

## Confirm a timing alert

Keep the original report and history. From the same clean revision, machine, build and gate, record four fresh runs in a **separate** file. Use a new folder for each investigation. This CPU example uses the executable selected above.

~~~sh
mkdir -p build
check=$(mktemp -d "$PWD/build/repeat.XXXXXXXX")
for trial in 1 2 3 4; do
  "$cli" bench --gate cpu --out "$check/repeats.jsonl" || break
done
"$cli" bench report .bench/history.jsonl --confirm-with "$check/repeats.jsonl" --out "$check/board" --fail-on-confirmed
~~~

The original alert still requires a change strictly worse than three noise units. To confirm it, all four fresh values must be worse by more than two units against the **same** five original clean samples. Repeated values never enter that baseline. `--fail-on-confirmed` also fails on incomplete evidence and immediate hash or acceptance-limit failures. `--fail-on-regression` keeps the original alert gate. Choose just one exit policy. A missing or stale repeat file cannot confirm a result.

The extra column reports each repeat. Independent noise can cancel an isolated spike. Repeating the same interference can confirm a false signal, and genuine changes can fail to reproduce. Keep the original alert visible when investigating.

## Interpreting the report

- Each row is scoped by the originating tool, local installation, hardware, OS, build configuration, gate, seed, metric, unit and direction. Seed zero denotes a deterministic fixture without a dedicated random seed. Histories never require a network connection.
- A random installation ID in `~/Library/Application Support/StudioBench/installation.txt` distinguishes similar Macs on the same configuration. The tools read no hardware serial number. Records contain the chip name, model identifier, memory size, OS, UTC time and Git revision when run at the matching repository root. That revision describes the checkout. Rebuild after edits to measure the intended code. Unknown revisions and dirty trees cannot supply baseline values.
- Copied records with the same run ID and metric count once. Conflicting copies are rejected. Separate runs in one millisecond have distinct IDs. A metric absent from the most recent run is marked missing. Use `--aliases names.json` with a JSON object mapping earlier metric names directly to their current names. Alias chains are rejected.
- An exact-byte metric compares the full SHA-256 against the last clean result. A numeric threshold violation is flagged immediately. Other numeric checks compare against the median of five prior clean results. The noise estimate is the larger of 1.4826 times the median absolute deviation and 1% of the absolute median. Worsening by more than three noise units flags a regression. The command writes the report before returning nonzero when `--fail-on-regression` is set and a regression is found.
- The [suite’s Swift reference experiment](https://github.com/theisegoria/studio-suite/blob/main/STUDIO_BENCH.md) uses seed 761 with a fixed generator and 100 histories of 50 observations. The initial rule flagged 13 of 4,500 steady samples at 1% variability and 339 at 5%. It detected all deterministic shifts of four estimated noise units. With measurement noise, it detected 69.78% and 80.02% of four-standard-deviation shifts. Confirm noisy alerts with four independent repeats against the original five-run baseline.

## Source and scope

The CLI uses the same `studio.bench` schema 1 implementation in each independent repository. [StudioBench.swift](../Sources/Kit/StudioBench.swift) has SHA-256 `073cbb2dc111600114e3e206b5a8db6d3c95c308f5adfe705a5b51e5a6bf5993`. [BenchMeasurements.swift](../Sources/Kit/BenchMeasurements.swift) contains the tool-specific fixture and metric list. Tests cover threshold direction, machine separation, clean-history selection, duplicates, missing and renamed metrics, deterministic reporting and malformed input. They also run the `cpu` gate and check its identifiers and bounds. The `long` gate test needs `MOTION_HOLDOUT_FULL=1`. The shared usage text lists `cpu|gpu`. This tool measures `cpu` and `long`. The [capture report](MOTION_CAPTURE.md#commands) appends its five measurements under `capture-quality` using the same writer. Only the command and writer wrapper differ from the shared implementation. The report model and statistics still pass the suite’s `check_bench_core.py` comparison. [Soak.swift](../Sources/Kit/Soak.swift) holds the soak and its bounds. The `--soak` flag selects a measurement function for one command. A concurrent holdout run keeps seed 1001 and its 104 metrics. A soak uses seed 7001 and its 81 metrics. Older builds shared a flag between in-process commands. If a holdout run reports only `motion.soak.` rows, repeat that run with this build. Default tests run each soak step on a six-second take and 480 ticks. `MOTION_HOLDOUT_FULL=1` adds a 64-second run of the whole gate and the ten-minute command. In a Debug build those two took 17 s and 757 s while the Mac was heavily loaded.
