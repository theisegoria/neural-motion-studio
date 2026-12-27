# Solo checkpoint · 27 December 2026

The owner resumed the [two-studio roadmap](https://chatgpt.com/space/page_2bb2f1172e8c819186dac15dca5645d9) on 27 December. Work solo on main. Motion advanced from the 24 December checkpoint `28c4d71` to `6f4f45b`. Leave the pre-existing iPhone Motion Capture stash intact. Check the adjacent Neural Biped Studio docs/RESUME.md, training ledger, free space and shared GPU ownership before using the GPU.

## Prior checkpoint · 24 December

- Document caches, fit cancellation, latest-frame preview and transactional exports have regression coverage. The recorded comparison uses the exact exported .nmotion files and includes the host's search, weighting and blending controls.
- [Recorded playback](RecordedPlayback.md) records the commands, six-take comparison, accuracy bounds and eight regressions. The original controller remains the default. The separate confirmation takes have not been used for tuning. The current comparison and reports are under `build/validation/solo/recorded-release`. Keep the matching files in `build/solo-exports/recorded-release` and the local project split in `build/validation/recorded.rXnod8nj`.
- The transfer check at `build/validation/solo/bridge1/report.json` covered 15 replays and ten eligible training drafts. Switchback frames 24–78 and 07_01 frames 20–87 qualify for drafts. Keep 03_01 as a replay.
- The full CPU Release run passed 220 tests before the final viewport adjustment. The Debug app built and 11 focused tests passed after that edit. See `build/validation/solo/weighted-release.log`, `pause-check.log` and `pause-build.log`. The earlier CPU, long and soak logs are in the same folder.

## 27 December checks

- The SwiftPM Release run with `MOTION_HOLDOUT_FULL=1` passed 268 tests across four targets. The two opt-in measurements passed separately. See `build/validation/resumed/preview-cpu-2.log` and `timing-loaded.log`. The first attempt lacked the app's mannequin in the command-line test host. The regression now loads the original asset and checks the two controller views against an independently integrated turn through five nonsequential seeks.
- In `timing-loaded.json`, preview preparation took 0.381 ms at p95 over 135 playback frames and 0.099 ms over 45 scrub releases. The older concurrent Biped run measured 2.198 and 0.735 ms. The loads differ. These are CPU queue measurements and exclude rendering and display. The 32 planted-foot seeks into 2,880 frames returned identical poses with a shared median of 0.118 ms versus 0.390 ms without reuse.
- The command-line Release products passed 15 replays and ten drafts (`bridge-swiftpm/report.json`). The database, learned and conditioned models each passed 591 seek checks (`foot-clock-swiftpm.log`). Keep these results separate from validation of the helpers embedded in the two apps. The recovery script requires at least 40 GiB free.

- The Xcode Release build and deep, strict local signature checks passed. See `release-2.log`. The copied Switchback instance exported and closed independently. The stage and split Metal views passed the offscreen pixel check with 34,640 triangles. Inspect `sample-2/stage.png`, `side.png`, `review.png` and [the comparison movie](../build/validation/resumed/sample-2/comparison.mov) locally. The 1920 × 1024 H.264 movie decodes to 360 frames in six seconds. Both views have 360 distinct images excluding their clocks. See `inspect-movie.py` and `sample-2/decoded.json`.
- The embedded helpers matched the 15 replay and ten draft results. Nine Motion model files matched the SwiftPM products byte for byte. The C and Swift foot clock checks passed 591 seeks per model. See `bridge-release/report.json`, `model-parity.log` and `foot-clock-release.log`.
- The signed helper repeated the six recorded fits on 981 held-out frames. The conditioned controller reduced mean streaming error from 14.38 to 10.97 cm, with seven regressions including running drift and loss of steering accuracy. Keep the original default. See [the updated results](RecordedPlayback.md#27-december-repeat).
- The CPU, long and soak benchmarks produced 41, 104 and 81 records in `bench/history.jsonl`. The two controllers each completed 36,000 ticks of generated motion with planted slip below 0.000008 m/s. The soak used 419,823,616 bytes peak resident memory. No fixed limits were breached. The two-run report in `bench/comparison/index.md` still marks all series as needing baselines. These measurements do not certify recorded human gait.
- The embedded CLI passed the history and linked-output checks in `test-history.log` and `test-outputs.log`. It recovered exact saved bytes and rejected export back onto the original project through hard links, symlinks and aliased directories. Four tests of the recorded comparison passed. Rechecking both archived fits preserved all original verdicts.

## Next verification

1. With at least 40 GiB free, run `bash script/check_recovery.sh "$cli"` with the Release app's embedded helper. Preserve the separate studio capture work and stash.
2. Test two isolated documents through fit, pause, scrub, undo, save, relaunch, interrupted recovery and export cancellation. Repeat the preview timing during Biped training. Check the actual release-frame pose and time to display.
3. Follow the [running diagnosis](RecordedPlayback.md#running-diagnosis). Check contact phase across searches and complete strides on longer development takes. The current drift persists beyond the initial search. Verify the contact labels and the controller's path through changes in elevation and speed. Keep the independent confirmation split closed.

Generated evidence is local and ignored by Git. No push, external release or verified cloud backup was performed.
