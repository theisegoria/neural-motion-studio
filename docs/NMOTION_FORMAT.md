# NMOT 1.1 binary contract

Both `.nmotion` and `.nmotiondb` are little-endian NMOT payloads. File extensions do not select the reader. The second word is a **layout number**, independent of project, suite and NHOF versions. Layouts 1 and 2 retain their original meanings. Layout 3 adds a bounded recovery directory and a small pose database beside either normal payload. An export without a recovery set still uses layout 1 or 2. Older readers fail closed on layout 3. Use an updated Studio Link sender and host for layout 3. Earlier hosts may reject it. Check the actual NMOT reader before replacing a running model. Recompile consumers of the C model struct when updating the header.

## Existing body

1. ASCII NMOT, then seven UInt32 words giving layout, learned flag (0 or 1), joint count J (3–256), ordinary frame count (2–72,000), sample rate 60, feature width 27 and latent width 32.
2. J UInt32 parent indices biased by one (zero is the root), followed by J names as a UInt32 byte count and that many UTF-8 bytes. No padding.
3. Layout 1 implies a single clip. Layouts 2 and 3 include a UInt32 segment count and that many increasing exclusive frame ends. The count is 2–64 in layout 2 or 1–64 in layout 3. Each segment contains at least two frames and the last ends at the ordinary frame count.
4. Two vectors of 27 Float32 values, means then inverse deviations. The database stores one row per ordinary frame with 27 standardised values, two Float32 contact indicators and J groups of seven Float32 values (translation XYZ in metres, quaternion XYZW). Root XZ travel and heading are external to this pose. Learned payloads contain three networks with dimensions 27→96→59, 59→96→59 and 59→96→7J. Each starts with four UInt32 words (2, input, 96, output) followed by the first then second affine layer's row-major Float32 weights and bias vector. Hidden activation is tanh.

## Layout 3 recovery directory

Immediately after the last ordinary row or neural weight, write the following without alignment padding. There is no trailing data.

| Relative byte | Field |
|---:|---|
| 0 | ASCII RCVR |
| 4 | UInt32 directory version 1 |
| 8 | UInt32 recovery frame count N, 2–4,096 with N × J ≤ 524,288 |
| 12 | UInt32 range count R, 1–64 |
| 16 | Five distinct nonroot UInt32 joint indices in order torso, left hand, right hand, left foot, right foot |
| 36 | Nonzero UInt64 rig identifier. Supply this exact ID in the incoming NHOF state. Verify the joint basis and order when binding a host rig. |
| 44 | UInt32 byte count of the canonical UTF-8 schema below, then the schema, with no NUL |

```json
{"recovery":{"tag":"getup","width":19,"up":0,"hipHeight":3,"hands":4,"feet":10,"spin":16,"offsets":0,"scales":76,"ranges":152,"rangeBytes":16}}
```

The JSON describes the tensor without a general JSON parser in the host. The reader requires this exact schema. The first five field indices count Float32 components. The final offsets count bytes from the end of the JSON. Store 19 Float32 means at offset 0, then 19 positive Float32 inverse deviations at offset 76. At offset 152 store R consecutive 16-byte range records, each four UInt32 values.

- First row, exclusive end row, first source frame and source kind. Rows cover [0,N) exactly, in order. Every range contains at least two frames.
- Kind 0 is an inclusive project `getup` annotation converted to a half-open interval. Its source frame uses the edited clip timeline. Kinds 1 through 4 are generated prone, supine, left and right get-ups with local source frame zero. Only ordinary frames enter the ordinary matcher and network training data.
- Starting at byte 152 + 16R after the schema, each record is 19 standardised Float32 features, one UInt32 of foot contacts (left 1, right 2) then J transforms of seven Float32 values in [handoff](HANDOFF.md) order. Keep actual root position and orientation in world coordinates, including height above a horizontal Y=0 floor. Store other joints in parent space. Row size is 80 + 28J bytes. Velocities use adjacent samples inside the same range, forward except for the final backward sample.

The query uses +Y expressed in torso space, root height above the host floor, left then right hand and left then right foot positions relative to the torso origin in torso axes, and torso angular velocity in torso axes (rad/s). Compute world spin by adding the parent spin and each parent-rotated local angular velocity. Subtract each column mean and multiply by the reciprocal population standard deviation with a 0.08 floor. Compare by squared Euclidean distance over all 19 components, breaking ties by the first stored row. No future trajectory, route or tag hint enters this search.

The rig identifier uses 64-bit FNV-1a over the parent word, UTF-8 name length and name of each joint in order, followed for each nonroot joint by that joint’s three Float32 translations in the first edited pose. Replace a zero digest with 1. This layout fingerprint cannot identify differences in rest axes or replace host rig validation.

The reader bounds all sections before accessing them. For the recovery section it validates ranges, indices, finite scales and rows, contact flags and unit rotations. Data remains owned by the caller. Transport integrity and rig binding are separate host responsibilities.

## Optional stance guide

Export a separate `.nmguide` with **Export → Stance guide** or `neural-motion stance-guide project --out Guide.nmguide`. All NMOT layouts retain their previous bytes. A database and a learned model can share one guide when both use the same prepared selection and contacts. The guide has exactly 2,088 little-endian bytes without padding.

| Byte | Field |
|---:|---|
| 0 | ASCII NMSG |
| 4 | UInt32 version 1 |
| 8 | UInt32 joint count |
| 12 | UInt32 training frame count |
| 16 | Two UInt32 eligible interval counts, left then right |
| 24 | UInt64 fingerprint of NMOT body metadata from the first parent through the final inverse deviation inclusive |
| 32 | UInt64 fingerprint of the training contact masks, one byte per frame with left bit 0 and right bit 1 |
| 40 | 510 finite Float32 values in foot, sample, feature order. Left then right, 17 phases per side, 15 raw body features per phase |
| 2080 | UInt64 fingerprint of the preceding 2,080 guide bytes |

Each fingerprint is 64-bit FNV-1a starting at 14695981039346656037. XOR each byte then multiply by 1099511628211 modulo 2⁶⁴. The reader checks metadata and the guide checksum for both models. Only the database contains the original masks. A learned controller cannot detect a contact-only edit with unchanged metadata. Distribute the guide and controller as one revision and verify provenance separately.

In C, include [nmotion_stance.h](../Runtime/nmotion_stance.h) and call `nmotion_stance_open(&guide, &model, bytes, length)` after `nmotion_open`. A return of 1 copies the guide into caller-owned storage. The NMOT bytes must remain alive. Call `nmotion_stance_query(&guide, rawQuery, contacts, age, ticks)` before normalization or `nmotion_tick`. The 27-element query stays in raw units. At touchdown `age` is zero. The duration `ticks` includes both touchdown and the final planted tick, up to 3,600. Use contacts 1 for left and 2 for right.

- Return 1 means the body features changed. Steering values 15–26 stay intact.
- Return 2 preserves the query in flight (0), double support (3), a one-tick contact or a side without samples.
- Return 0 preserves the query and reports invalid input. Discard that request.

In [Swift](../Runtime/MotionRuntime.swift), use `let guide = try model.stanceGuide(data: bytes)` followed by `let guided = try guide.guiding(rawQuery, contacts: mask, age: elapsed, ticks: duration)`. Pass the result to `model.pose(query: guided)`. The [foot timing study](Engine.md#stance-guidance) shows how wrong timing affects both pose and ankle drift.

For a cut inside a step, [nmotion_plan_stance](../Runtime/nmotion_plants.h) accepts the elapsed stance ticks after `stance_ticks` and before `ticks_until`. Supply a nonzero age only when initializing an active stance after reset. Subsequent steps retain the existing anchor and use the regular landing plan. The elapsed offset assumes constant requested translation and yaw over the missing ticks.

## Optional foot clock

NMSC v1 stores two seekable tracks of contact intervals. Export `.nmclock` with **Export → Foot clock** or `neural-motion foot-clock project --out Steps.nmclock`. Use the same prepared selection for the controller, clock and optional guide. A clock can be empty on a flight-only take. The NMOT and NMSG layouts are unchanged.

| Offset (bytes) | Field |
|---:|---|
| 0 | ASCII NMSC |
| 4 | UInt32 version 1 |
| 8 | UInt32 joint count |
| 12 | UInt32 ordinary frame count, F |
| 16 | UInt32 left run count, L |
| 20 | UInt32 right run count, R |
| 24 | UInt64 model metadata fingerprint, same range as NMSG |
| 32 | UInt64 contact fingerprint of F masks, one byte per frame, left bit 0 and right bit 1 |
| 40 | L left runs followed by R right runs, 16 bytes each |
| 40 + 16 × (L + R) | UInt64 fingerprint of every preceding clock byte |

All numbers are little-endian. The hashes use the NMSG FNV-1a rule. A run contains four UInt32 fields. They give the first retained frame, exclusive end frame, age of the step at that first frame and full source length in ticks. Each foot's runs are maximal, ordered and nonoverlapping within a segment. A step can start earlier or end later than the retained portion only at a segment boundary. Both tracks use the selected model's frame numbers. A seek needs two binary searches and no warm-up.

In C99, include [nmotion_clock.h](../Runtime/nmotion_clock.h). Open the controller with `nmotion_open`, then call `nmotion_clock_open(&index, &model, bytes, size)`. Keep the exact clock bytes immutable. Use `nmotion_clock_at(&index, bytes, size, frame, &sample)`. Both functions return 1 on success and leave the output unchanged on failure. An active foot has zero `until`, nonzero `ticks` and an `age` starting at zero on touchdown. A future contact has positive `until`, zero age and the upcoming duration. All three fields are zero when that segment has no remaining contact for that foot.

Before guiding, open the stance profile normally and call `nmotion_clock_matches(&index, guideBytes, guideSize)`. A learned model lacks direct labels. The extra check binds the companions to the same selected contact mask. It cannot detect every edit outside the selection or authenticate untrusted content. `nmotion_clock_guide(&guide, query, &sample)` returns the same codes as `nmotion_stance_query`. Holds longer than 3,600 ticks keep the incoming body. The [C example](../Runtime/example.c) resets actor state at cuts.

The Swift wrapper validates both companions once. Supply a frame from the ordinary selection, starting at zero. Omit `guide:` to read contact timing alone.

```swift
let runtime = try MotionRuntime(data: modelBytes)
let clock = try runtime.footClock(data: timingBytes, guide: guideBytes)
let support = try clock.at(frame)
if support.left.planted {
    print(support.left.age, support.left.ticks)
}
let guided = try clock.guiding(rawQuery, at: frame)
let pose = try runtime.pose(query: guided)
```

See [Replay foot timing](Engine.md#replay-foot-timing) for command-line examples and the tested scope.
