# Third-party notices

The starter uses the Apple platform SDK and system libraries supplied with macOS. No external model weights, training datasets or proprietary game assets are bundled. Artwork provenance is recorded in [IconArtwork](Resources/IconArtwork/README.md).

## Articulated mannequin

The Mac viewport uses two unmodified files from [Neural Biped Studio](https://github.com/theisegoria/neural-biped-trainer/tree/6e5f1678426888ab6c99b83fd7af43f7bcab840a/Resources/Bodies), copyright 2026 Benjamin Haire, under the [Apache License, Version 2.0](https://github.com/theisegoria/neural-biped-trainer/blob/6e5f1678426888ab6c99b83fd7af43f7bcab840a/LICENSE).
The [generator](https://github.com/theisegoria/neural-biped-trainer/blob/6e5f1678426888ab6c99b83fd7af43f7bcab840a/Scripts/build-mannequin.py)
constructs the shell, joints, visor, hands and boots from geometric sections.
Motion decodes the 18 rigid links and adapts Biped’s normal smoothing and seven linear
surface colours for its viewer. The mannequin is a display asset. The original motion
and its skeleton remain the inputs to training and export.

The joint endpoints come from the realistic male rig in
[Human Base Meshes, Asset Bundle 1.4.1](https://download.blender.org/demo/asset-bundles/human-base-meshes/human-base-meshes-bundle-v1.4.1.zip)
by Blender Studio and the Blender community, released into the public domain under
[CC0](https://creativecommons.org/publicdomain/zero/1.0/). Biped’s
[source record](https://github.com/theisegoria/neural-biped-trainer/blob/6e5f1678426888ab6c99b83fd7af43f7bcab840a/Resources/Bodies/PROVENANCE.md)
documents the source object, licence statement and rig extraction.

| Bundled file | SHA-256 |
|---|---|
| `App/Mannequin/mannequin.nbsbody` | `44a8325d6f379cbe3739179077271f0a44182487b7281aadb2d7463013635d42` |
| `App/Mannequin/mannequin.nbsshade` | `3cc047fd90870c8c37039b4d13ca5f5f03e620af4ff3648e124f1ad5946b0e76` |
