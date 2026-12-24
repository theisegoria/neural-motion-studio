# Solo checkpoint · 24 December 2026

The owner paused the [two-studio roadmap](https://chatgpt.com/space/page_2bb2f1172e8c819186dac15dca5645d9). Resume solo on main only when requested. Motion started at `ac429f5`. Leave the pre-existing iPhone Motion Capture stash intact. Check the adjacent Neural Biped Studio docs/RESUME.md and training ledger before using the GPU.

## What is saved

- Document caches, fit cancellation, latest-frame preview and transactional exports have regression coverage. The recorded comparison uses the exact exported .nmotion files and includes the host's search, weighting and blending controls.
- [Recorded playback](RecordedPlayback.md) records the commands, six-take comparison, accuracy bounds and eight regressions. The original controller remains the default. The separate confirmation takes have not been used for tuning. The current comparison and reports are under `build/validation/solo/recorded-release`. Keep the matching files in `build/solo-exports/recorded-release` and the local project split in `build/validation/recorded.rXnod8nj`.
- The transfer check at `build/validation/solo/bridge1/report.json` covered 15 replays and ten eligible training drafts. Repeat with both new embedded helpers after rebuilding. Switchback frames 24–78 and 07_01 frames 20–87 qualify for drafts. Keep 03_01 as a replay.
- The full CPU Release run passed 220 tests before the final viewport adjustment. The Debug app built and 11 focused tests passed after that edit. See `build/validation/solo/weighted-release.log`, `pause-check.log` and `pause-build.log`. The earlier CPU, long and soak logs are in the same folder. The latest revision still needs the full Release and native rendering checks.

## Next verification

1. Once Biped is idle and disk space is checked, rebuild the local Release app and run `MOTION_HOLDOUT_FULL=1 swift test -c release -j 3 --no-parallel`. The Debug build-only command is `script/build_and_run.sh --build`. Repeat model parity, foot-clock and recovery checks against the bundled CLI. Check the local signature.
2. Use the copied sample launch in `script/test.sh` with a new isolated directory, the Release app and `STUDIO_SMOKE_STILLS=1` alongside `STUDIO_SMOKE_RESULT`. Inspect stage.png and side.png and confirm that the test instance exits. Leave existing app processes alone. Review source and controller views during turns and changes in elevation. The source grid uses recorded travel. The Match grid, landing locations and trail use the requested 60 Hz speed and turn. The pads mark measured contacts, with no geometry inferred between them.
3. Repeat the CPU preview timing using measuredPreviewLatency and MOTION_INTERACTION_PATH. Compare with `build/validation/solo/active-preview.json`. Verify pause, scrub, undo, save, reopen and export in separate documents. Investigate the two running takes' contact drift and steering losses before qualifying any new default.

Generated evidence is local and ignored by Git. No push, external release or verified cloud backup was performed.
