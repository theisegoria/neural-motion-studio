# Device checks

Everything in the app was built and tested in the iOS Simulator with a replayed synthetic take. The simulator has
no camera and no body tracking, so each item below needs an iPhone. Every result starts as Unverified. Fill in the
phone model and the iOS build when a check is run.

Build for a device with your own team: set `DEVELOPMENT_TEAM` and remove `CODE_SIGNING_ALLOWED: NO` in a local copy
of `iOS/project.yml`, then run `xcodegen generate` in `iOS/`.

| # | Check | How | Result | Phone, iOS build, notes |
|---:|---|---|---|---|
| 1 | The app installs and starts | Build and run on the phone | Unverified | |
| 2 | The first-run list matches the phone | Compare ARKit body tracking, camera pose and LiDAR with the hardware | Unverified | |
| 3 | The camera prompt appears with the app's wording | First visit to Capture | Unverified | |
| 4 | ARKit's skeleton has 91 joints with the names the rig uses | Run `skeletonDefinitionIsReadWhereARKitHasOne` on the phone | Unverified | |
| 5 | Whether `spine_1_joint` hangs from `root` or from `hips_joint` | Read `skeleton.json` of a take. The writer handles both | Unverified | |
| 6 | Body tracking delivers joints, or the known bug appears | Stand in view for ten seconds. Note the phone, the iOS build and whether the message "Body tracking returns no joints on this iOS build; switching to camera pose" appeared | Unverified | |
| 7 | When the bug appears the app continues with camera pose | The source label changes to Camera pose (Vision) and a skeleton is drawn | Unverified | |
| 8 | The overlay lies on the body (ARKit) | Watch the green skeleton while moving. The projection uses `projectPoint(_:orientation:viewportSize:)`, deprecated in iOS 27 | Unverified | |
| 9 | The whole-body check | Step in and out of frame between 2 m and 5 m | Unverified | |
| 10 | A take faces +Z after import | Import a walk towards the phone and look at it in the studio | Unverified | |
| 11 | `estimatedScale` is plausible | Compare it with the performer's height against 1.66 m | Unverified | |
| 12 | The camera delivers 60 Hz | `frameRate` and the timestamps in `raw.bin` | Unverified | |
| 13 | Camera pose: Vision returns 17 joints from ARKit's camera image | Turn on "Use camera pose (Vision) always" | Unverified | |
| 14 | Camera pose: the axes are right | Vision's skeleton space is taken as +Y up. The root is placed with `cameraOriginMatrix` and a quarter turn for portrait. Check that an imported take stands upright and travels the way the performer did | Unverified | |
| 15 | Camera pose: the overlay lies on the body | `pointInImage` mapped to the filled view | Unverified | |
| 16 | Camera pose: the rate Vision reaches | Frames a second in `raw.bin` | Unverified | |
| 17 | Camera pose: height | Without depth data Vision reports a reference height of 1.8 m, so `estimatedScale` is left out. Confirm | Unverified | |
| 18 | The reference video | Turn it on, record, and play `reference.mov`: HEVC, upright, in step with the stick figure. The writer uses AVAssetWriter calls deprecated in iOS 27 | Unverified | |
| 19 | The camera preview | The image is upright and fills the view. The preview uses `AVSampleBufferVideoRenderer.enqueue`, deprecated in iOS 27 | Unverified | |
| 20 | Files are protected | Run `aReplayedTakeIsRecordedReviewedAndDeleted` on the phone: it reads the protection of `raw.bin` | Unverified | |
| 21 | A long take is split | Record seven minutes and expect two parts in the Library | Unverified | |
| 22 | Memory and heat over a ten-minute take | Watch the memory gauge. The take is held in memory until it is saved | Unverified | |
| 23 | The clap marker | Clap, press the button, and find the frame in `markers` | Unverified | |
| 24 | Share sheet and AirDrop | Send a take to the Mac and use File > Import Capture… | Unverified | |
| 25 | The Files app shows the takes | On My iPhone > Motion Capture > captures | Unverified | |
| 26 | Pairing | File > Pair iPhone… on the Mac, scan with the Macs tab, allow local network access | Unverified | |
| 27 | Sending over the local link | Send a take, accept on the Mac, import it | Unverified | |
| 28 | Live preview | Turn it on, scan a new code, record, and watch the pairing window. Note the delay | Unverified | |
| 29 | One Euro filter defaults | Record a still pose and a fast move with and without the filter and compare | Unverified | |
| 30 | `capture-report` on a real walk | The contact count matches the steps taken | Unverified | |
| 31 | `Samples/Rigs/arkit-body.rig.json` | Copy `arkit-rig.json` from the first real take into `Samples/Rigs/` | Unverified | |
| 32 | A real walk on a target rig | Import a take, set a target rig with a matching rest pose, and judge the result by eye | Unverified | |
| 33 | Leaving Capture during a take | Record a tracked walk with a clap, switch to Library without pressing Stop and open the new take. Check the marker and confirm that the live preview on the Mac ends | Unverified | |
| 34 | Locking the phone during a take | Enable reference video, record a tracked walk and lock the screen. Unlock and check for one playable take or a prompt to retry the save. Check the movie and raw frames | Unverified | |
| 35 | Interrupted pairing | Leave Capture while a live preview awaits Mac approval. Start another preview with a fresh code and check that the previous session cannot cancel it | Unverified | |
| 36 | Recover motion without a movie | With **Settings → Capture → Reference video** enabled, test an oversized take. Choose **Save Without Video…**, confirm **Save Without Video**, check that the motion opens in Library and verify there is no movie in the saved bundle | Unverified | |

Leaving Capture or switching away from the app cancels a countdown. Once recording
has started, the app tries to save any usable take and requests background time to
finish writing. If the write fails, keep the app open and return to Capture to
choose **Retry Save**. With a finished reference movie you can also choose
**Save Without Video…** if the movie would exceed the 1 GiB bundle limit. Confirm
to keep the motion and delete the temporary movie after the save succeeds. If that
attempt fails, **Retry Save** still includes the movie. **Discard… → Discard Take**
deletes the pending motion and temporary movie. The pending recording stays in
memory and cannot survive termination. The simulator tests exercise the save logic
with synthetic frames, a small stand-in file for the movie and a blocked output
directory. Device locking, camera video, an oversized take and live pairing still
require the checks above.
