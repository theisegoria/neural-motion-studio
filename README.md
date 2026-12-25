<img src="Resources/IconArtwork/Previews/Default-128.png" width="112" alt="">

# Neural Motion Studio

Compare motion matching and a learned locomotion controller on the same trajectory.

**Developer preview** · macOS 27 on Apple silicon · Swift 6 · Apache-2.0

## Try the sample

The viewport fits the articulated mannequin from Neural Biped Studio to compatible humanoid clips. Choose **Skeleton** to inspect the original joints or **Fit** (⌘0) to reset the camera. In **Match**, the two-person button overlays the matched database pose on the mannequin. Both comparison panes share one camera. **Review in Clips** returns to the source frame with the zoom reset.

The 18 rigid links, contact shadows and surface finishes are for display only. The controller, contact bands and exports use the original rig. Unmapped or incomplete rigs fall back to the skeleton. See [asset credits](THIRD_PARTY_NOTICES.md).

The ground grid follows the clip's world coordinates. On uneven takes, short platforms indicate measured support at different heights. See [viewport, transfer and export verification](docs/RecordedPlayback.md) for the limits of that reconstruction and the latest measurements.

Open `NeuralMotionStudio.xcodeproj` with Xcode 27 and run the app, or use `./script/build_and_run.sh`. Open [Sample.nmotionproject](Examples/Sample.nmotionproject) from the File menu. The sample uses generated data and runs locally.

Choose **Both** and adjust speed and turn. Scrub the clip while watching the foot contacts and target trajectory.

Choose [**Export → Biped reference motion**](docs/Engine.md#biped-reference-motion) to check whether the selected take can guide stride matching in Neural Biped Studio. The sample’s first usable cycle starts at frame 24 and ends at the next left landing at frame 78. You can export a replay even when no stride qualifies.

On slopes or steps, try [**Clips → Prefer steady feet**](docs/Engine.md#detecting-contact-on-uneven-ground). Review each foot on the timeline before applying cleanup. The detector examines local height and motion independently for each foot. Manual marks take priority.

Use [the clip editor](docs/Engine.md#editing-a-collection-of-takes) to add, move, trim and remove takes without reimporting a whole collection. Foot contacts and tags move with their source frames. Original files stay on disk. The same operations are available through `neural-motion clips`.

The current source adds [footskate cleanup](docs/Engine.md#source-foot-cleanup) in **Clips**. Toggle **Clean planted feet** to compare horizontal drift and review unreachable frames. In **Import**, choose **Load Rig** and select [LongLegs.json](Examples/LongLegs.json) to try [retargeting](docs/Engine.md#retarget-a-clip). The target has a longer stride, shorter arms and an extra spine joint. Both tools are newer than the 0.1 preview. A target or source with other joint axes states [reference rotations](docs/Engine.md#reference-axes) in a version 2 rig. `neural-motion derive` keeps the cleaned and retargeted poses with an operation journal in a [derived store](docs/Engine.md#derived-store). **Conditioned fit** in **Model** selects an optional [training method](docs/Engine.md#conditioned-fit). The original fit stays the default.

In **Match**, try [Lock controller feet](docs/Engine.md#controller-foot-locks) to reduce sliding after a database or learned match. The switch defaults to off. The runtime host supplies contact timing and root travel.

Choose **Match → Foot Timing Study…** to see how [stance guidance](docs/Engine.md#stance-guidance) changes unseen turns. Switch between a scheduled stride and a wrongly restarted step to compare ankle drift, pose error and the size of each correction. For your own clip, enable **Guide by stance** and compare both searches in **Train**. Leave it off when the host lacks reliable timing. **Export → Stance guide** writes a small optional file for C and Swift games.

For playback tied to your edited timeline, choose **Export → Foot clock** from the same motion selection. [Jump to any frame](docs/Engine.md#replay-foot-timing) and recover each foot's contact age, total step length in ticks and time to the next touchdown. A tag starting halfway through a step keeps that timing.

Run `neural-motion holdout --synthetic` for a [whole-take evaluation](docs/Engine.md#whole-take-evaluation) across two rigs and three cadences. To compare your own recordings, pass a training project followed by separate test projects. The report separates reconstruction, steering, ankle drift and foot support. Use `neural-motion holdout --tag-study` to [compare training on turns alone with a mixed collection](docs/Engine.md#held-out-turns).

Drag to orbit, use the zoom slider to inspect details, and double-click to reset the camera. Save the project to preserve the inputs. Export creates a separate runtime artifact.

## Xcode

Open [NeuralMotionStudio.xcodeproj](NeuralMotionStudio.xcodeproj) directly. Select **My Mac** on Apple silicon. XcodeGen and a development team are unnecessary for local builds.

| Shared scheme | What to run |
| --- | --- |
| `NeuralMotionStudio` | ⌘R opens the editor. Choose File → Open Demo. ⌘U runs the kit tests. Product → Archive includes the CLI. |
| `NeuralMotionStudioCLI` | ⌘R runs `neural-motion --help` in the debug console. Edit the Run arguments to try a command with an absolute sample path. |
| `NeuralMotionStudioTests` | ⌘U runs the Swift Testing suite without opening a document. |

The static library target `NeuralMotionStudioKit` contains the processing code used by all three schemes. It shares its sources with the Swift package. The checked-in project contains no machine-specific paths or signing team.

## Command line

```sh
swift build
cli="$(swift build --show-bin-path)/neural-motion"
mkdir -p build
"$cli" inspect Examples/Sample.nmotionproject
"$cli" preview Examples/Sample.nmotionproject
"$cli" export Examples/Sample.nmotionproject --out build/Example.nmotion
"$cli" --help
```

[Engine guide](docs/Engine.md) · [Runtime](Runtime) · [Architecture and roadmap](docs/Roadmap.md) · [Contributing](CONTRIBUTING.md) · [Packaging](docs/Release.md)

## Search a collection

[Tag ranges in Clips](docs/Engine.md#search-by-motion-tag) and choose a tag in Match to train and export a controller from selected moments across takes. The CLI reports which original frames each interval contains.

## Animation handoff

Use [the C99 example](Examples/handoff.c) and [Swift packet reader](Runtime/MotionHandoff.swift) to exchange a world-root pose, parent-local joint motion and foot contacts with an external host. The optional [handoff guide](docs/HANDOFF.md) defines units, timing and how to blend back to a host-selected target. Run `./script/check_handoff.sh` for four native round trips. For automatic recovery, open [Recovery.nmotionproject](Examples/Recovery.nmotionproject), choose **Match → Preview pose → Prone** and press Play. Try **Both** to compare the return to normal control. Run `./script/check_recovery.sh` for the [200-start comparison](docs/HANDOFF.md#recovery-validation).

## Project history

After an edit, choose **Keep History** to save undo and redo with the `.nmotionproject` file. Use **Project History** in the toolbar to inspect edits, change the storage limit or relink a moved asset. Try adjusting the transition half-life, tagging frames or switching the target skeleton. Training logs and interchange arrays stay outside the edit history.

Open a writable copy of [History.nmotionproject](Examples/History.nmotionproject) to try it. Three edits are active. Choose **Edit → Redo** for “Lock controller feet”, then undo to return to the saved state.

A project with history may contain deleted data. Use the [history commands](docs/STUDIO_PROJECT.md) to make a clean copy of the current content before sharing.

Use a fresh path for `import`. Repeating an import leaves the previous project intact.
Choose an export destination outside the project’s prepared motion and linked assets, including
assets used by undo and redo. The editor also checks unsaved links when writing metrics and foot timing reports.

The `mirror`, `clean`, `retarget`, `lock-feet`, `fit-mode`, `getups` and `tag-getup` commands write a new project and preserve existing output files. For a project with saved history, choose a new `.nmotionproject` beside the original so linked assets still resolve. A change adds one undo step. Reapplying the same setting keeps pending redo steps.

```sh
mkdir -p build
work=$(mktemp -d "$PWD/build/history-demo.XXXXXXXX")
swift build -c release --product neural-motion
cli=.build/release/neural-motion
"$cli" history init Examples/Sample.nmotionproject --out "$work/Working.nmotionproject"
"$cli" history verify "$work/Working.nmotionproject"
"$cli" history extract "$work/Working.nmotionproject" --out "$work/Current.nmotionproject"
```

## Send to Game

Use **Send to Game** (⌥⌘L) to publish a snapshot into a local development channel. The [Studio Link guide](docs/STUDIOLINK.md) covers optional sending after save, file transfer and host acknowledgements. This tool supports `.nmotion` clips and learned controllers. Run the motion reader on the host. Preserve its contact timing and controller state at the swap.

To send an existing asset, substitute its path in `neural-motion link send Switchback.nmotion --channel preview --id sample`. Use the returned sequence number with `neural-motion link status --channel preview --seq 1`. Run `./script/check_link.sh` for an isolated sender and C99 receiver check. The inspection receiver deliberately rejects updates.

## Capture on iPhone

`iOS/` holds Motion Capture, an iPhone app that records a performer's body with ARKit body tracking, or with Vision's 3D pose where ARKit delivers no joints. Each take is a `.motioncapture` bundle with a BVH file and a matching rig. Bring a take in with **File > Import Capture…** or `neural-motion import-capture take.motioncapture --project Walk.nmotionproject`, and measure it with `neural-motion capture-report take.motioncapture`. **File > Pair iPhone…** receives takes over the local network. Use **File > Check Capture Quality…** to review a trim before importing. The [capture guide](docs/MOTION_CAPTURE.md) describes the bundle and both commands. After a failed library save, check the [recovery message](docs/MOTION_CAPTURE.md#recovering-an-interrupted-take) before closing Motion Capture. Run `./script/check_capture.sh` to take the synthetic walk through training, export and playback checks.

The app has been built and tested only in the simulator with a generated walk. The [device checks](iOS/docs/DEVICE_CHECKS.md) list what still needs an iPhone.

## Local benchmarks

Run `neural-motion bench` to record a local measurement. The [benchmark guide](docs/Benchmarks.md) explains how to compare measurements, combine histories and interpret alerts.

On the built-in switching trajectory, the CPU gate compares the database and learned controllers. It records payload bytes, trajectory RMSE, mean facing error, search-boundary displacement, foot drift, frame time and held-out pose error. The fitting stages use seeds 441–443. It also records the conditioned fit, source cleanup, three retarget targets and get-up recovery time. `neural-motion bench --gate long` records the holdout studies for both fits. `neural-motion bench --gate long --soak` runs ten minutes of generated motion through preparation, the derived store and both controllers, with bounds on drift and non-finite values.

Metric identifiers are stable: `motion.<name>` for the controller comparison, then `motion.conditioned.*`, `motion.cleanup.*`, `motion.retarget.<target>.*`, `motion.recovery.<start>.*`, `motion.holdout.<rig>.<study>.<partition>.*` and `motion.soak.*`. The [benchmark guide](docs/Benchmarks.md#metric-identifiers) lists each identifier with its unit and bound.

## Verification

Run `swift test` for package checks. Run `./script/verify_xcode.sh` to test all three shared schemes and compare the standalone and embedded commands. On a Mac with a graphical login, `./script/test.sh` also builds the application, checks sample reproducibility and export, opens the sample in a dedicated instance and waits for a completed offscreen Metal frame and verified test process exit. Use a new output path for each export.

| Check | Evidence |
| --- | --- |
| Build | Swift package and Xcode application |
| Tests | [Test sources](Tests) and the local verification script |
| Device | The smoke check covers a Mac GPU frame. External hardware and host-game behaviour require separate testing. |
| Reference | See the [engine guide](docs/Engine.md) for methods, limits and reproducible checks. |

This is a source preview. Published binaries, when available, are distributed through GitHub Releases.

## License

[Apache License 2.0](LICENSE) · [NOTICE](NOTICE)
