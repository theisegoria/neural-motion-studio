# Neural Motion Studio architecture and roadmap

See the [0.2 plan](Version-0.2.md) for proposed features, migration and acceptance tests.

The document window and `neural-motion` share StudioKit. The front end owns selection, camera and playback. The kit owns project decoding, the processing pipeline, preview geometry and export. The game-facing reader lives in `Runtime`. The app does not need a game checkout.

A `.nmotionproject` project is a versioned JSON document with the tool identifier, a name, numerical controls and optional embedded input. Imports may contain private data. Inspect a project before sharing it. `.nmotion` is the runtime export. The [engine guide](Engine.md) covers the format and supported inputs.

## Validation and development priorities

These are targets for continued development. A passing demo covers only the included fixture.

1. [Held-out turns](Engine.md#held-out-turns) measure steering error and ankle drift on independent procedural takes. [Recorded walking and running](Engine.md#recorded-walking-and-running) compare source cleanup on CMU motion. Compare controller playback on measured, variable-length support next, including simultaneous support and flight.
2. [Multi-clip editing](Engine.md#editing-a-collection-of-takes) and [tagged search](Engine.md#search-by-motion-tag) share the Clips timeline. The holdout command now scores disjoint tagged ranges separately. Compare the two fits on independent performers.
3. Validate Swift, Core ML and ONNX adapters and pose interchange.
