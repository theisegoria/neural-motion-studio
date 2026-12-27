# Recorded motion and standalone exports

## Inspect a take

Use **Clips** to inspect the original motion, then **Match** and **Both** to compare the database and learned controller. The panes share the camera. Choose **Skeleton** to check joint alignment and **Fit** to reset the camera. Changing the display does not edit the clip, contacts or rig.

The mannequin uses the same link bindings through playback. Shells, joints, soles and visor respond differently to light. A stationary grid and separate contact shadows help reveal sliding. The preview anchors a take once instead of cancelling the vertical root motion at every frame. Where marked support heights differ, short platforms show the measured landings. A take does not describe the geometry between landings. The viewport leaves those gaps open. A platform is a visual cue, with no collision or exported mesh.

The steady contact detector uses a local support height, respects manual marks and restarts at each cut. Keep explicit marks when the recording supplies reliable contact labels. For Biped transfer, export the original trajectory and joint roles with **Export → Biped reference motion**. Switchback gives a complete left-to-left cycle from frame 24 to 78. The recorded walking sample 07_01 gives 20 to 87. The local 03_01 example without a complete annotated cycle remains available as a replay.

## Save the controller comparison

Choose **Match → Both**, use **Fit** or frame the character with the camera controls, and click **Save Comparison Movie…**. The movie shows the classical controller on the left and the learned controller on the right. Both panes use the same camera, display style, overlay setting, speed and turn from the start of export. The counter above each pane is the zero-based query frame and its time in seconds. It can differ from the row selected by the search.

The QuickTime movie contains the full Match timeline at 60 frames per second, including the first and last poses. The two square views are 960 pixels wide. The label strip brings the total image to 1920 × 1024. The exporter waits for each frame and writes to a staging location. Use **Cancel** to discard an unfinished export. The feature is unavailable during recovery previews.

This comparison records Motion's two previews. Standalone controller measurements still require the exported files. Biped qualification separately requires the physical simulation, exported execution and an independent recording.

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

## 27 December repeat

The Release helper at `6f4f45b` with the local comparison changes repeated the same six-take test. These per-take means use the same units as the earlier comparison.

| Measurement | Database | Original fit | Conditioned fit |
| --- | ---: | ---: | ---: |
| Direct mean joint error, cm | 3.98 | 5.41 | 4.37 |
| Streaming mean joint error, cm | 6.24 | 14.38 | 10.97 |
| Streaming root height error, cm | 2.24 | 7.72 | 2.54 |
| Mean of peak joint steps, cm | 11.61 | 21.95 | 9.60 |
| Ankle speed during marked contact, m/s | 1.21 | 2.82 | 2.39 |

Keep the original fit. Conditioning worsens 08_04 facing at 20 ticks. On 09_03 and 09_04 it worsens facing and trajectory at 60 ticks and increases contact speed from 3.33 to 4.53 m/s and from 3.12 to 4.74 m/s respectively. These seven regressions rule out promotion. Check individual takes before interpreting the lower mean error. No separate confirmation take was used.

The largest observed absolute errors across the three networks and six fits were below 0.00000167 on Core ML CPU and 0.00000287 on ONNX Runtime. The 17 vectors per network check the exported calculations. The 981 frames in each playback comparison test the motion. See `build/validation/resumed/recorded/summary.json` and `build/solo-exports/resumed/` on the validation Mac.

The repeat audit in `build/validation/resumed/recorded/rechecked.json` verifies every file in the export digest list. It also checks that both modes replay the same database output, use the same takes and score all three steering horizons. Each take reports the number of steering samples at each horizon and the reference ankle speed on the same contact pairs. The short running takes contain 64 and 68 frames. Only four and eight starting frames respectively have a complete 60-tick forecast. The drift estimates cover 14 and 18 consecutive contact pairs. Keep these regressions visible and collect longer independent running takes before generalising.

Run `python3 -B script/test_compare_recorded_exports.py` to check handling of incomplete evidence. To recheck saved files, run `python3 -B script/compare_recorded_exports.py REPORT_FOLDER MODEL_FOLDER`. Keeping the files in their original relative layout allows the comparison to run after a move.

### Running diagnosis

Switching one network at a time in copies of the same three model pairs reproduced both original sets of results exactly at the endpoints. No mixture improved all the measured criteria. With the original projector and the conditioned stepper and decoder, the mean streaming error was 10.48 cm and the mean ankle speed was 1.90 m/s. Seven measures regressed. Changing the decoder alone could not correct the 60-tick steering forecast on these running takes. Only the first four or eight starts have enough future motion to score it. They all precede the next search at tick ten.

The generated steering examples used in fitting span 0.4 to 2.2 m/s. The running fit had 139 frames with horizontal root speeds from 3.05 to 4.06 m/s. A separate test changed only the upper speed for the projector examples to the larger of 2.2 m/s and the fit's 90th percentile. This gave 3.83 m/s for the running data. The two walking files were byte-identical to the existing conditioned fits.

| Running take | 60-tick path error in m, original / conditioned / adjusted | Contact speed in m/s, original / conditioned / adjusted |
| --- | --- | --- |
| 09_03 | 1.03 / 1.52 / 1.01 | 3.33 / 4.53 / 4.88 |
| 09_04 | 1.49 / 2.10 / 1.32 | 3.12 / 4.74 / 4.30 |

Both path forecasts improved. Both running takes still regressed on contact speed and 60-tick facing against the original. The 08_04 facing regression remained. Keep this change out of the application. The next test should check contact phase across searches and steering through complete strides using a longer development recording.

These diagnostics used copies under `build/solo-exports/components-1` and `speed-fit-1`. The reproducible checks in `build/validation/resumed/` are `check-components.py`, `probe-speeds.swift` and `compare-speeds.py`. Read `components-1/summary.json` in projector, stepper, decoder order, with O for original and C for conditioned. The complete speed comparison is `speed-review-1/comparison.json`. The CLI runs used the original playback settings in each case. They did not train Biped or change either default.

### Contact windows

The per-frame check reproduced the saved playback poses for both running takes and all three fits. The aggregate ankle speeds matched the recorded results. The conditioned model increased drift in all seven scored contact windows. For example, on 09_04 frames 44–49 the reference measured 0.31 m/s, the original 3.82 m/s, the conditioned fit 6.00 m/s and the adjusted fit 5.90 m/s. The final 66–67 window has only one scored pair. Keep it separate from the longer contacts.

- 09_03 has contacts on frames 16–23, 40–45 and 61–63.
- 09_04 has contacts on frames 0–6, 21–27, 44–49 and 66–67.

The first query already has a 60-tick position error of 1.64 and 2.00 m on the conditioned fit against 0.20 and 0.18 m on the original. Changing speed coverage alone reduced these initial errors to 1.14 and 1.22 m. The contact regressions persist later in both clips. See `build/validation/resumed/contact-audit.swift`, `contacts.csv`, `contact-windows.py` and `contact-windows.log`. Ankle speed is measured from the actor before an optional host applies foot constraints. The score windows use the independent marks only for measurement.
