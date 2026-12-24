# Recorded motion and standalone exports

## Inspect a take

Use **Clips** to inspect the original motion, then **Match** and **Both** to compare the database and learned controller. The panes share the camera. Choose **Skeleton** to check joint alignment and **Fit** to reset the camera. Changing the display does not edit the clip, contacts or rig.

The mannequin uses the same link bindings through playback. Shells, joints, soles and visor respond differently to light. A stationary grid and separate contact shadows help reveal sliding. The preview anchors a take once instead of cancelling the vertical root motion at every frame. Where marked support heights differ, short platforms show the measured landings. A take does not describe the geometry between landings. The viewport leaves those gaps open. A platform is a visual cue, with no collision or exported mesh.

The steady contact detector uses a local support height, respects manual marks and restarts at each cut. Keep explicit marks when the recording supplies reliable contact labels. For Biped transfer, export the original trajectory and joint roles with **Export → Biped reference motion**. Switchback gives a complete left-to-left cycle from frame 24 to 78. The recorded walking sample 07_01 gives 20 to 87. The local 03_01 example without a complete annotated cycle remains available as a replay.

## Reopen exact files

The regular holdout command fits from the supplied projects. Use **holdout --exports** for an independent reading of existing .nmotion files. It checks the database, shared rig metadata, clip boundaries and separation of fit and test recordings. It reports hashes and frame counts. The fit project supplies the search interval, blending half-life and 27 weights. A host can pass these to `nmotion_tick_weighted` and `nmotion_nearest_weighted` in the C headers. Existing callers can still use `nmotion_tick` and `nmotion_nearest` with one trajectory weight.

```sh
cli="build/Build/Products/Release/Neural Motion Studio.app/Contents/MacOS/neural-motion"
"$cli" holdout --exports database.nmotion learned.nmotion fit.nmotionproject \
    reserved-a.nmotionproject reserved-b.nmotionproject > playback.json
```

Direct prediction sees one observed feature vector per frame. Streaming uses the requested horizontal trajectory and the actor's own previous body state. It never reads the observed vertical path or joint poses for steering. The contact score measures horizontal ankle motion in consecutive marked contact frames. The separate plant, recovery and foot-clock tests measure the host's contact constraints.

To repeat the six paired exports, supply the prepared CMU split, a Python environment with ONNX and ONNX Runtime and two new output directories. Keep the model directory outside build/validation. The check compiles the C and Swift readers there.

```sh
bash script/check_recorded_exports.sh "$cli" "$ONNX_PYTHON" "$PROJECTS" \
    build/recorded-models build/validation/recorded-reports
python3 script/check_biped_transfer.py "$cli" "$BIPED_CLI" "$PROJECTS" build/transfer-review
```

## 24 December local comparison

The split uses 07, 08 and 09 subjects, fitting _01 and _02 for each subject, then testing _03 and _04. Each mode covers 981 frames at 60 Hz. The two walking pairs contain 431 and 418 frames. The running pair contains 132 frames. Figures below give equal weight to each of the six takes. They describe these recordings only.

| Measurement | Database | Original fit | Conditioned fit |
| --- | ---: | ---: | ---: |
| Direct mean joint error, cm | 3.98 | 5.63 | 4.42 |
| Streaming mean joint error, cm | 6.65 | 14.15 | 11.10 |
| Streaming root height error, cm | 2.26 | 7.52 | 2.66 |
| Mean of peak joint steps, cm | 12.45 | 18.80 | 9.73 |
| Ankle speed during marked contact, m/s | 1.32 | 2.66 | 2.39 |

**Keep the original fit as the default.** The conditioned fit lowers the average error, but contact speed rises from 3.58 to 4.53 m/s on 09_03 and from 3.46 to 4.67 m/s on 09_04. Those takes also lose facing and position accuracy at 60 ticks. Take 08_04 regresses at 20 ticks. The report lists all eight regressions. Keep the separate confirmation takes unopened until a candidate is frozen.

The signed local Release helper produced both file types for all six fits. The C and Swift readers reopened them. For each fit, each of the projector, stepper and decompressor used 17 common test vectors. The largest absolute error was 0.00000191 on Core ML CPU and 0.00000287 on ONNX Runtime, rounded up. These checks establish numerical agreement for the tested files. The motion comparison remains a separate decision.

Local evidence lives under `build/validation/solo/recorded-release/` with a per-take summary, model digests and network results. The corresponding exact files are under `build/solo-exports/recorded-release/`. The package test log is `build/validation/solo/weighted-release.log`. These generated files stay outside source control.
