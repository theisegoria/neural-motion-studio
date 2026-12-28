# Check a folder of clips

`check` reads every BVH, GLB and embedded glTF file in a folder and its subfolders. It needs no project. Each file is released before the next one opens. In the app, choose **File → Check Clips…**. The worst clip comes first. Click a finding to open its take in **Clips** at that frame.

```sh
neural-motion check Library
neural-motion check Library --limits limits.json --out build/Report
neural-motion check Library --json
```

The command exits with 0 when nothing passed a limit, 1 when something did or a file could not be read, and 64 for wrong usage. `--out` writes `report.json` and `report.txt` into a new folder. Two runs on the same files write the same bytes. Reports contain no dates and no absolute paths, but they do list file and joint names.

## What it measures

Frames count from 0 on the 60 Hz timeline in **Clips**. A glTF file with several animations gives one row per animation.

| Check | Measured as | Default limit |
|---|---|---:|
| Joint jump | Largest rotation between two neighbouring keys of one joint, in degrees | 60 |
| Foot slide | Mean horizontal ankle speed within one planted interval of at least 0.1 s, in cm/s | 4 |
| Root pop | Distance the root leaves its path for a single key, in cm | 3 |
| Loop gap | Largest joint distance and rotation between the first and last pose, in cm and degrees | 3 and 5 |
| Frozen joint | A joint that turns less than 0.05° and moves less than 0.05 mm here, but turns 1° or moves 1 mm in more than half of the clips on the same skeleton | on |

- **Clips are read with +Y up.** Foot slide, planted share and loop gap measure along the ground, so convert a Z-up file first.
- **Joint jumps and root pops use the keys in the file.** Import resamples to 60 Hz, which would split one large jump into two smaller ones. Keys more than 0.05 s apart are poses to blend between, so they are not compared. STEP rotations are always compared, and a STEP root position when it is held for 0.05 s or less. The frame named is the first at 60 Hz that shows the key.
- **Read foot slide beside the planted share.** Contacts come from the [steady detector](Engine.md). A foot that slides faster than its limit is not planted at all. It then shows a low share instead of a high slide.
- **Loop gap ignores travel** along the ground and turning about the vertical. Every row reports it. It is flagged only for clips that the limits file names as loops.
- **Frozen joints** need at least three clips with the same joint names and parents.

These are measurements of the motion. A flag is a place to look. It does not prove that a clip is wrong, and a clip without flags can still look wrong.

## Limits file

Every field is optional. `null` turns a check off. Unknown fields are an error.

```json
{
  "jointJumpDegrees": 60,
  "footSlideCmPerSecond": 4,
  "rootPopCm": 3,
  "loopGapCm": 3,
  "loopGapDegrees": 5,
  "frozenJoints": true,
  "loops": ["Walk*", "library.glb/Idle"],
  "bvhMetersPerUnit": 0.01
}
```

`loops` accepts a take name, a file name with or without its extension, or `file.glb/Take`. `*` matches any characters. `bvhMetersPerUnit` applies to every BVH file in the folder. Position channels in BVH replace the joint offset, as they do for [new imports](Engine.md).
