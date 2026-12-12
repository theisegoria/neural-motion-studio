# Motion database and controllers

The generated Switchback scene has a 19-joint rig and 360 frames of changing stride, speed and heading. It uses no captured or third-party animation. The playhead samples a 60 Hz clip. Drag the viewport to inspect the pose, then choose **Both** to compare the orange database controller to the blue learned controller. The contact tracks show the two feet. The floor markers indicate the requested path at 20, 40 and 60 frames.

## Inputs

Import one BVH, embedded glTF 2.0 or GLB file. The project embeds its source. BVH defaults to centimetres and supports channel-ordered Euler rotations, positions and end sites. Set the scale to 1 for metre units. The glTF reader selects the first animation, handles STEP and LINEAR translation and rotation, and includes rig ancestors. Bake scale into joint offsets before export. Multiple disconnected skeletons, sparse accessors, network buffers and cubic curves are unsupported. Keep each clip below 72,000 frames and two million joint samples. The first joint defines the root and positive Z faces forward.

The importer recognizes foot, ankle and toe names. For unusual naming it uses the two lowest non-root joints. Foot clearance and vertical speed determine initial contact flags.

## Pipeline

1. Resample translation and unit quaternions at 60 Hz. Run forward kinematics and remove root yaw for the search feature frame.
2. Concatenate left and right foot positions (6), velocities (6), hip velocity (3), projected future positions (6) and facing directions (6). Clamp future samples at the clip end. Standardize each dimension with a minimum standard deviation of 0.08.
3. Replace the last twelve dimensions with the requested forward speed and turn. Search by weighted squared distance with early rejection. Apply a decaying joint-local translation and quaternion offset at a transition.
4. Train three deterministic random-feature networks locally using Accelerate. The 32-dimensional latent is a cosine projection of the root-relative pose. The projector maps a query to a 59-dimensional state, the stepper advances that state and the decompressor returns joint transforms. Each has a frozen 96-unit tanh hidden layer and a fitted linear readout. This is a small experimental approximation, without an end-to-end learned encoder.
5. Export a database by default, or enable **Export learned** to export the compact networks. Both use the same parent order and coordinate conventions. A trained model can be larger on tiny input clips.

## Command line

Run these after building and adding the product directory to PATH.

```sh
neural-motion demo --out walk.nmotionproject
neural-motion preview walk.nmotionproject
neural-motion features walk.nmotionproject --out walk.nmotiondb
neural-motion match walk.nmotionproject --frame 94
neural-motion train walk.nmotionproject --out learned.nmotion
neural-motion evaluate walk.nmotionproject
neural-motion export walk.nmotionproject --out classical.nmotion
clang -std=c99 -O2 Runtime/example.c -o /tmp/nmotion-example
/tmp/nmotion-example classical.nmotion
/tmp/nmotion-example learned.nmotion
```

Use `neural-motion import path/to/recording.bvh --out captured.nmotionproject` for a recorded clip. The evaluation command measures held-out reconstruction using every seventh frame. Do not treat reconstruction accuracy on the synthetic demo as evidence for general motion-capture quality.

## Runtime format

NMOT version 1 is little-endian. The 32-byte header contains ASCII NMOT followed by seven UInt32 values for version, mode (0 database, 1 networks), joint count, source frame count, sample rate, feature width and latent width. Next are the parent indices plus one (zero denotes root), then each joint's UInt32 UTF-8 byte count and name. Two arrays of 27 Float32 values hold feature means and inverse standard deviations.

Database rows store 27 standardized features, two contact flags and seven Float32 values per joint in translation XYZ and quaternion XYZW order. The horizontal root translation and yaw are removed. The host controls world motion. The learned payload instead stores three networks in projector, stepper and decompressor order. Each begins with a UInt32 layer count and widths including the input. Each dense matrix is row-major Float32 with the bias in the final input row.

Include `Runtime/nmotion_runtime.h` in a C99 or C++ application. Preserve the loaded bytes while using the model. Normalize the query first. Use `nmotion_nearest` for database poses and `nmotion_predict` for network state projection and stepping. The caller owns output buffers. The C sample demonstrates both paths.
