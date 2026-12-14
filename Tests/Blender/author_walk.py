"""Optional fixture generator. Run in a fresh headless Blender process with -- OUTPUT_DIRECTORY."""

import json
import math
from pathlib import Path
import sys

import bpy
from mathutils import Quaternion, Vector


def author(folder):
    scene = bpy.context.scene
    scene.render.fps = 60
    scene.frame_start = 1
    scene.frame_end = 121
    data = bpy.data.armatures.new("Walk")
    actor = bpy.data.objects.new("Armature", data)
    scene.collection.objects.link(actor)
    actor.select_set(True)
    bpy.context.view_layer.objects.active = actor
    bpy.ops.object.mode_set(mode="EDIT")

    def bone(name, parent, head, tail, roll=0):
        item = data.edit_bones.new(name)
        item.head, item.tail, item.roll = head, tail, roll
        if parent:
            item.parent = data.edit_bones[parent]

    bone("Hips", None, (0, 0, 1), (0, 0, 1.14))
    bone("Spine", "Hips", (0, 0, 1.14), (0, 0, 1.36))
    bone("Chest", "Spine", (0, 0, 1.36), (0, 0, 1.53))
    bone("Neck", "Chest", (0, 0, 1.53), (0, 0, 1.61))
    bone("Head", "Neck", (0, 0, 1.61), (0, 0, 1.81))
    for suffix, sign in [(".L", 1), (".R", -1)]:
        x = sign * 0.105
        bone("Thigh" + suffix, "Hips", (x, 0, 1), (x, -0.025, 0.55), sign * 0.19)
        bone("Shin" + suffix, "Thigh" + suffix, (x, -0.025, 0.55), (x, 0, 0.1), sign * 0.11)
        bone("Foot" + suffix, "Shin" + suffix, (x, 0, 0.1), (x, -0.18, 0.04))
        bone("UpperArm" + suffix, "Chest", (0.16 * sign, 0, 1.49), (0.46 * sign, 0, 1.49))
        bone("Forearm" + suffix, "UpperArm" + suffix, (0.46 * sign, 0, 1.49), (0.72 * sign, 0, 1.49))
        bone("Hand" + suffix, "Forearm" + suffix, (0.72 * sign, 0, 1.49), (0.83 * sign, 0, 1.49))
    bpy.ops.object.mode_set(mode="OBJECT")

    # A small skinned mesh forces the exporter to include every joint, including static ones.
    vertices, faces = [], []
    for item in data.bones:
        i = len(vertices)
        side = (item.tail_local - item.head_local).orthogonal().normalized() * 0.018
        vertices.extend([item.head_local - side, item.head_local + side, item.tail_local.copy()])
        faces.append((i, i + 1, i + 2))
    mesh = bpy.data.meshes.new("Segments")
    mesh.from_pydata(vertices, [], faces)
    mesh.update()
    skin = bpy.data.objects.new("Segments", mesh)
    scene.collection.objects.link(skin)
    skin.parent = actor
    skin.modifiers.new(name="Armature", type="ARMATURE").object = actor
    for i, item in enumerate(data.bones):
        skin.vertex_groups.new(name=item.name).add(list(faces[i]), 1.0, "REPLACE")

    for tick in range(121):
        phase = tick * math.tau / 60
        hips = actor.pose.bones["Hips"]
        hips.location = Vector((0.015 * math.sin(phase), 0.018 * math.sin(2 * phase), tick * 0.018))
        hips.keyframe_insert(data_path="location", frame=tick + 1)
        for suffix, sign in [(".L", 1), (".R", -1)]:
            step = sign * math.sin(phase)
            for part, angle in [("Thigh", step * 0.42), ("Shin", 0.07 + 0.5 * max(0, -step))]:
                joint = actor.pose.bones[part + suffix]
                joint.rotation_mode = "QUATERNION"
                joint.rotation_quaternion = Quaternion((1, 0, 0), angle)
                joint.keyframe_insert(data_path="rotation_quaternion", frame=tick + 1)

    # Use Blender's evaluated bone heads, independent of its glTF file or the studio's reader.
    check = {}
    for tick in [0, 7, 15, 23, 30, 45, 60, 81, 96, 118, 120]:
        scene.frame_set(tick + 1)
        rig = actor.evaluated_get(bpy.context.evaluated_depsgraph_get())
        heads = {}
        for joint in rig.pose.bones:
            x, y, z = rig.matrix_world @ joint.head
            heads[joint.name] = [x, z, -y]
        check[str(tick)] = heads
    scene.frame_set(1)
    output = folder / "Walk.glb"
    result = bpy.ops.export_scene.gltf(filepath=str(output), export_format="GLB",
        export_yup=True, export_skins=True, export_animations=True, export_frame_range=True,
        export_force_sampling=True, export_animation_mode="ACTIONS")
    if "FINISHED" not in result or not output.is_file():
        raise RuntimeError("Blender did not write Walk.glb")
    (folder / "WalkReference.json").write_text(json.dumps(check, sort_keys=True, indent=2) + "\n")


if __name__ == "__main__":
    if not bpy.app.background:
        raise SystemExit("Use a new headless Blender process.")
    destination = Path(sys.argv[sys.argv.index("--") + 1]).resolve()
    destination.mkdir(parents=True, exist_ok=False)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    author(destination)
