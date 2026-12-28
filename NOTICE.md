# Third-party notices

## Facepunch Studios Ltd — sbox-public (MIT)

The following files in this repository are modified copies of files from
https://github.com/Facepunch/sbox-public, © 2025 Facepunch Studios Ltd,
licensed under the MIT license (see
https://github.com/Facepunch/sbox-public/blob/master/LICENSE.md):

- `engine/Borealis.Backend/BackendDevice.cs`
- `engine/Sandbox.Engine/Scene/Components/Light/DirectionalLight.cs`
- `engine/Sandbox.Engine/Scene/Components/Map/MapInstance.cs`
- `engine/Sandbox.Engine/Systems/Render/Bvh.cs`
- `engine/Sandbox.Engine/Systems/Render/Gpu/BorealisVulkanRenderBackend.TextureReadback.cs`
- `engine/Sandbox.Engine/Systems/SceneSystem/MapGeometry.cs`

The modifications are the SoftRT integration (BVH vertex normals, texture
readback hooks, `SkyAmbientBounce` rig property, map geometry exposure); the
identical diffs are available in `patches/` so the original files can be
patched upstream-style instead of copied.

s&box, Source 2 and all related trademarks are property of their respective
owners. This project is not affiliated with or endorsed by Facepunch Studios
or Valve.
