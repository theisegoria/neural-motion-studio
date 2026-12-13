# Local benchmarks

On the built-in switching trajectory, the CPU gate compares the database and learned controllers. It records payload bytes, trajectory RMSE, mean facing error, search-boundary displacement, foot drift, frame time and held-out pose error. The fitting stages use seeds 441–443. The same run records the learned scores of the [conditioned fit](Engine.md#conditioned-fit), source cleanup on the sample, three independently generated retarget targets and the time to normal control from the four procedural get-ups.

`--gate long` runs the [synthetic and confirmation studies](Engine.md#whole-take-evaluation) on both generated rigs with the original and the conditioned fit, 104 records with fit seeds 1001–1004. It took about 2 s in a Release build on the Mac used here and about 23 s in Debug. This build has no GPU gate, because no measured path uses the GPU. `--gate gpu` reports the available gates and writes nothing.

Run a Release build on the same Mac as previous runs. Each command appends to `.bench/history.jsonl` in the working directory. This directory is ignored by Git. Choose an empty destination directory name for the report.

```sh
swift build -c release --product neural-motion
cli="$(swift build -c release --show-bin-path)/neural-motion"
"$cli" bench --gate cpu
"$cli" bench --gate long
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

`<path>` is `database` or `learned`. `<target>` is `spine5Legs120Arms120`, `spine3Legs120Arms80` or `spine5Legs100Arms80`. `<start>` is `prone`, `supine`, `left` or `right`. `<rig>` is `spine5` or `spine3`. `<study>` is `synthetic` with partitions `development`, `test` and `cadence`, or `confirmation` with `confirmation`, `cadence` and `turn`. `<fit>` is `original` or `conditioned`. Holdout values are means of the per-take mean joint distance. The bounds come from the [0.2 plan](Version-0.2.md) and are stored as record thresholds, so a breach is flagged without history. The long-gate values carry no thresholds.

A Release run on this Mac recorded 41 `cpu` and 104 `long` records. Cleanup reduced planted drift on the sample from 0.566 m/s to 0.0000131 m/s with a 0.030 m root drop and no unreachable frame. The three retarget targets stayed within 0.00000065 m at planted feet, 0.0000065 m/s of drift and 0.00000048 m at the hands. Each get-up returned to normal control after 1.617 s. The report on that single run showed no regressions and marked every metric `baseline needed`.

## Interpreting the report

- Each row is scoped by the originating tool, local installation, hardware, OS, build configuration, gate, seed, metric, unit and direction. Seed zero denotes a deterministic fixture without a dedicated random seed. Histories never require a network connection.
- A random installation ID in `~/Library/Application Support/StudioBench/installation.txt` distinguishes similar Macs on the same configuration. The tools read no hardware serial number. Records contain the chip name, model identifier, memory size, OS, UTC time and Git revision when run at the matching repository root. That revision describes the checkout. Rebuild after edits to measure the intended code. Unknown revisions and dirty trees cannot supply baseline values.
- Copied records with the same run ID and metric count once. Conflicting copies are rejected. Separate runs in one millisecond have distinct IDs. A metric absent from the most recent run is marked missing. Use `--aliases names.json` with a JSON object mapping earlier metric names directly to their current names. Alias chains are rejected.
- An exact-byte metric compares the full SHA-256 against the last clean result. A numeric threshold violation is flagged immediately. Other numeric checks compare against the median of five prior clean results. The noise estimate is the larger of 1.4826 times the median absolute deviation and 1% of the absolute median. Worsening by more than three noise units flags a regression. The command writes the report before returning nonzero when `--fail-on-regression` is set and a regression is found.
- Treat the trend as an investigation aid. In 100 seeded synthetic Gaussian histories of 50 runs each, seed 761, the rule flagged 17 of 4,500 steady samples at 1% relative variability. At 5% variability it flagged 318 of 4,500, above the proposed 1% false-positive goal. All deterministic shifts of four estimated noise units were flagged. With independent measurement noise, a shift of four true standard deviations was detected in 71% and 81% of trials respectively. Repeat noisy timings before drawing conclusions.

## Source and scope

The CLI uses the same `studio.bench` schema 1 implementation in each independent repository. [StudioBench.swift](../Sources/Kit/StudioBench.swift) has SHA-256 `fddb4877f7d7cd7446d031e3a077e7a9ce784a1a5cd282d9178d889eb74acab6`. [BenchMeasurements.swift](../Sources/Kit/BenchMeasurements.swift) contains the tool-specific fixture and metric list. Tests cover threshold direction, machine separation, clean-history selection, duplicates, missing and renamed metrics, deterministic reporting and malformed input. They also run the `cpu` gate and check its identifiers and bounds. The `long` gate test needs `MOTION_HOLDOUT_FULL=1`. The shared usage text lists `cpu|gpu`. This tool measures `cpu` and `long`.
