# SoftRT

A real-time ray tracer for [s&box](https://sbox.game) — a compute-BVH path tracer integrated into the sandbox addon's post-processing stack, running on top of Facepunch's Source 2 engine ([sbox-public](https://github.com/Facepunch/sbox-public)).

SoftRT replaces the rasterized lighting of any map with ray-traced global illumination, ray-traced sun shadows with penumbra handling, ray-traced dynamic lights, hybrid screen-space + BVH reflections, ambient occlusion, and water — filtered through ReSTIR resampling, an SVGF-style A-Trous denoiser, and temporal accumulation, then composited at full resolution with per-texel normal maps and parallax occlusion mapping.

> **Status:** research/WIP. It works and is build-verified, but is under active development — see [Known issues](#known-issues). Not published to the s&box Workshop.

## Features

- **Compute BVH over map geometry** — CPU-built (background thread), cached to disk (versioned format), with per-triangle vertex normals (octahedral f16), blend layers, PBR material table, water planes, and glass. Dynamic scene entities are traced via a separate dynamic-scene BVH.
- **Ray-traced GI** — 1–2 cosine-weighted bounces per pixel, sky-ambient gated by actual sky visibility (enclosed interiors don't glow), emissive and dynamic-light bounce support, luminance-clamped to stay stable.
- **Ray-traced sun + shadows** — visibility with contact-hardening penumbra filtering, dynamic shadow-casting point/spot lights with alpha-tested occlusion, player capsule shadows.
- **ReSTIR** — temporal reservoir reuse (Jacobian solid-angle correction, M-clamped history) + spatial multi-sample RGB gather with visibility validation.
- **SVGF denoiser** — variance-guided 3×3 A-Trous (3 passes), jointly filtering GI / sun / dynamic / reflections with depth+normal edge stopping and history-length-aware luminance stopping.
- **Full-res composite relief** — the half-res trace buffers carry *smooth* lighting only; per-texel normal mapping and parallax occlusion mapping (POM) are evaluated per full-res pixel in the composite from surface identity + full-res depth. This keeps texture-crisp relief while the expensive rays run at half resolution.
- **Hybrid SSR + BVH reflections** — screen-space reflections fed back with half-res history, validated/filled by BVH ray hits; glass and entity reflections included.
- **MapDefault light rig** — reads the map's `light_environment` (sun direction/color, sky zenith/horizon) and calibrates the ray tracer's rig to match automatically, instead of hard-coded values.
- **In-game tuning UI** — floating window with sliders (`NormalStrength`, `ParallaxStrength`, denoise strength, GI intensity, view modes, and more).
- **Debug view modes** — Original / Combined / DirectSun / IndirectGI / AmbientOcclusion / BVH albedo / shadow-penumbra / reflections / depth / normals, for isolating any stage of the pipeline.

## Requirements

- A working clone of [Facepunch/sbox-public](https://github.com/Facepunch/sbox-public) with `Setup.sh` (or `Setup.bat`) run at least once
- .NET 11 SDK (the engine's own runtime is downloaded into `game/bin/dotnet` by Setup)
- Tested on macOS / Apple Silicon (M3 Pro, Vulkan via KosmicKrisp/MoltenVK). The pipeline is cross-platform in principle; Windows is untested.

## Install

The file tree here mirrors sbox-public exactly, so installation is a copy-over (or apply the patches in [`patches/`](patches/) instead — see below).

```bash
# 1. Clone and set up the engine repo
git clone https://github.com/Facepunch/sbox-public.git
cd sbox-public && ./Setup.sh

# 2. Copy the SoftRT tree over it (from this repo's root)
cp -R SoftRT/game/*  sbox-public/game/
cp -R SoftRT/engine/* sbox-public/engine/

# 3. Build the managed engine (DLL lands in game/bin/managed/)
dotnet build engine/Sandbox.Engine/Sandbox.Engine.csproj -c Release

# 4. Compile the shaders (incremental: changed .shader only)
dotnet run --project engine/Tools/SboxBuild/SboxBuild.csproj -- build-content --root addons/sandbox

# 5. Run
cd game && ./sbox
```

### Patches instead of copies

Six upstream engine files are modified (see [`patches/`](patches/)). Full modified copies are included at their real paths, but if you maintain your own tree and prefer minimal diffs, apply the `.patch` files instead:

| Patch | Purpose |
|---|---|
| `Bvh.patch` | `TriNormal` per-triangle vertex normals, `GetBuffers()` 5-tuple, cache format v5 |
| `BackendDevice.patch` | backend hooks required by the readback path |
| `BorealisVulkanRenderBackend.TextureReadback.patch` | GPU→CPU texture readback used by the BVH builder |
| `MapGeometry.patch` | expose map mesh/material data to the BVH extraction |
| `DirectionalLight.patch` | `SkyAmbientBounce` on the sun rig |
| `MapInstance.patch` | wire sky-ambient bounce through map instances |

The SoftRT addon files themselves (everything under `game/addons/sandbox/`) and `SoftRTBvh.cs` / `SoftRTDynScene.cs` are new files — just copy them.

## Usage

In-game (a map must be loaded):

- **`'`** (apostrophe) or **`softrt_toggle`** — toggle the whole effect on/off (A/B against baked lighting)
- **`softrt_ui`** — toggle the floating tuning window (all sliders live here)
- **`softrt_map_gain <sun> <sky>`** — override the auto-calibrated rig gains

Key settings in the UI: `NormalStrength` (0–2), `ParallaxStrength` (0–1.5), denoise strength, temporal accumulation, ReSTIR, dynamic lights, hybrid SSR, GI rays/bounces/intensity, view modes.

## How it works

```
                        ┌──────────────────────── half-res (≈½ screen) ───────────────────────┐
 depth/normal pass ──►  │ trace (2 spp): visibility · GI · RTAO · dyn lights · reflections    │
 (full-res scene)       │ ReSTIR: temporal reservoir ─► spatial gather                       │
                        │ temporal accumulate (GI EMA, dyn-light change detection)           │
                        │ SVGF A-Trous denoise (variance-guided, 3× steps 1/2/4)             │
                        └───────────────────────────────┬───────────────────────────────────┘
                                                        ▼
 full-res composite (softrt.shader): smooth lighting ↑ with bilinear-upsample weights,
 per-pixel relief (normal-mapped NdotL · ambient lobe · POM from atlas normals/AO/height)
```

- **BVH**: built on a background thread from map geometry (+ dynamic entities into a second BVH), serialized to a versioned disk cache; triangles carry octahedral-f16 world-space vertex normals for smooth shading.
- **Materials**: Source 2 layer stack sampled into a PBR table + RGBA8 normal/height atlas (hemi-octahedral encoding, AO-packed height) — the composite decodes these per full-res pixel.
- **Temporal**: GI accumulates with history-length-ramped EMA; dynamic-light changes are detected against the *accumulated* history (dead-banded) so stable lamps denoise fully while flashlight jumps react within a frame.

Details: [docs/architecture.md](docs/architecture.md) · [docs/known-issues.md](docs/known-issues.md) · [docs/development-notes.md](docs/development-notes.md)

## Known issues

- **Pixelation in dark lamp-lit interiors — under active investigation.** A temporal-reset defect (`dynDelta` noise-triggering; fixed — the light-change detector now compares against accumulated history with a dead-band) measurably restored detail parity with baked lighting, but user-perceived pixelation persists in some scenes. Remaining suspects: POM albedo screen-offset (`ParallaxStrength=0` to test), hybrid-SSR half-res feedback (`EnableHybridSsr=false`), denoiser variance in low light.
- **Dynamic-light GI overshoot on map-baked lights** — Hammer `directlight=1 Baked` lights are re-lit at full raw intensity instead of being folded into lightmaps, so some surfaces render brighter than vanilla.
- Parallax is not applied in reflections; dynamic-light NdotL is smooth-only (no per-texel relief on lamp light yet).
- `DynamicLightScale` appears ineffective at runtime — possible wiring bug in the ReSTIR candidate path.

## License & attribution

SoftRT's original code is MIT licensed — see [LICENSE](LICENSE).

This repository also contains modified copies of files from [Facepunch/sbox-public](https://github.com/Facepunch/sbox-public) (the six files listed in the patches table above), which are © Facepunch Studios Ltd under their MIT license — see [NOTICE.md](NOTICE.md) and the upstream [LICENSE](https://github.com/Facepunch/sbox-public/blob/master/LICENSE.md). Those files are included modified, with the changes also provided as diffs in [`patches/`](patches/).
