# The Cocotron
Darling's fork of the Cocotron

## QuartzCore remote layers

`CARemoteLayerServer`, `CARemoteLayerClient`, `CAContext` and `CALayerHost`
connect source-built Darling processes. Transfer the shared server's Mach send
right to a producer, assign the client's layer, and host its `clientId` in the
server process. IDs are server-local, not global WindowServer context IDs.

The transport publishes bounded layer-tree snapshots and actual supported
`CGImage` pixels at transaction commit or flush. An acknowledgement means the
server decoded and installed the complete snapshot. Invalid content leaves the
last accepted scene intact. Clearing the layer publishes an empty scene;
invalidation and loss of the producer's final send capability retire the
context. Retired IDs are not reused. Failed IPC is an error, not an empty
successful frame.

This is a Darling protocol, **not Apple's private render-server wire format**.
It does not provide IOSurface/Metal sharing, native CoreSimulator rendering
interoperability, render fences or nested remote hosts. Unsupported scene
objects are rejected. The format's byte, node, depth and animation limits live
in `QuartzCore/CARemoteScene.mm`.

The software path handles image layers, supported basic animations and nested
opacity groups. Onyx2D applies global alpha to premultiplied source pixels before
blending, retains float bitmap precision, and composites transparency groups in
surface coordinates. Packed RGB24 uses three-byte pixels; opaque bitmap padding
is not alpha. `CALayer.opacity` uses the public SDK's `float` ABI.

`QuartzCore/tests/remote_layers.m` is a real guest fixture compiled against the
guest SDK and linked against the installed frameworks. It checks pixels,
transaction rejection, root replacement, cross-process updates, invalidation
and process-death retirement, plus bitmap formats and glyph blending. It does
not establish OpenGL presentation or Apple wire-protocol compatibility.

Reuse review found no remote provider in the reviewed vendored tree,
[`darling-cocotron` upstream](https://github.com/darlinghq/darling-cocotron/tree/62fd1584c0e5b391665d3e569212076f5abab8d9/QuartzCore),
or VibeDarling. WebKit and Chromium expose consumers of Apple's closed
implementation, not its transport. The implementation reuses Darling Mach IPC
and Cocotron rendering instead of installing native providers.


## Code Formatting
```clang-format``` requires a patch to correctly format ObjC code

### Patch Instructions
Run ```cd formatting; ./build.sh``` to compile the patched ```clang-format``` from source

### Formatting Instrcutions
Run ```cd formatting; ./format.sh``` to format the code
