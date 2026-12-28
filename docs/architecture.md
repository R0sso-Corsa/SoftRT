# Architecture

Pipeline and data layout of SoftRT. For measurement/development workflow notes see [development-notes.md](development-notes.md); for current status see [known-issues.md](known-issues.md).

## Pipeline

- **Primary pass** (`softrt_bvh_trace_cs.shader`): visibility, GI, reflections, dynamic lights, ambient, debug view modes — one BVH trace per shading ray.
- **ReSTIR**: `softrt_restir_temporal_cs.shader` (temporal reservoir reuse with Jacobian solid-angle correction) → `softrt_restir_spatial_cs.shader` (multi-sample RGB spatial gather with visibility validation).
- **Temporal accumulation**: in the trace pass (non-ReSTIR path) and the spatial pass — history-length-ramped EMA with dynamic-light change detection.
- **SVGF denoise**: `softrt_bvh_denoise_cs.shader` — variance-guided 3×3 A-Trous, 3 passes (steps 1/2/4), jointly filtering GI, sun, dynamic lights, and reflections with depth/normal edge stopping.
- **Composite**: `softrt.shader` — full-res: upsampled smooth lighting (bilinear-fraction weights) + per-pixel relief (normal-mapped NdotL, ambient orientation lobe, POM) from the surface identity + full-res depth.
- All shading rays trace the same compute BVH; hit data (position, flat/smooth normal, barycentrics, triangle id) drives everything.

## Resolution strategy

The expensive rays run at **half resolution** (≈½ screen per axis); the buffers they produce carry *smooth* lighting only. All per-texel (high-frequency) shading — normal-mapped NdotL, ambient orientation, parallax occlusion mapping — is re-evaluated **per full-res pixel** in the composite from surface identity + full-res depth. This separation is what keeps texture relief crisp while the trace stays cheap. (Historically, relief lived in the half-res buffers and displayed as chunky pixel blocks — that was the original pixelation defect.)

## BVH contents (`Bvh`, engine `Systems/Render/Bvh.cs`)

- Nodes, triangles, triangle UVs (`TriUv`), vertex normals (`TriNormal` — 3× octahedral-f16-packed uints per triangle, world space), blends (`TriBlend`), materials, blend layers, layer params, water planes, glass.
- Disk cache is versioned; the format round-trips byte-identically (verified).
- Built on a background thread; `SoftRTBvh.cs` extracts geometry/materials/normals from map + dynamic entities (`SoftRTDynScene.cs`).

## Normal data flow

- Extraction (`SoftRTBvh.cs`, `ExtractVertexNormals` / `ExtractModelVertexVertexNormals` paths): read the vertex `NORMAL` field via `ModelMesh` vertex fields. **Source 2 packs the tangent frame into that field** (10:10:10:2 OctDiamond or legacy 8:8:8:8) — decode with `Borealis.Source2.TangentFrame` (`UnpackOctDiamond` / legacy path), rotate to world space, octahedral re-pack into the BVH. Scene-mesh path uses `Vertex.Normal` directly. Face-normal fallback on empty/degenerate data.
- Shader side (`softrt_bvh_common.slangh`): `g_BvhTriNormals` buffer + `SoftRtDecodeOctSigned` + `SoftRtSmoothNormal(triIdx, bary, geometric)` — barycentric interpolation with geometric fallback.
- Applied at: trace primary/dynamic/viewmodel/debug hits, ReSTIR temporal candidate, reflection hits.

## Ambient gating

Sky-colored bounce ambient is conditional: a ray from the hit position along a horizon-tinted sky direction (`normalize(hitN * 0.35 + up)`), 1500 units, visibility-tested — enclosed surfaces get no sky-colored fill. The spatial gather additionally requires `dot(nC, skyDir) > 0.02` **and** a 1500-unit occlusion ray from the current pixel, so sky radiance cannot bleed from window-facing pixels onto enclosed ones.

## Temporal stability

- GI: EMA with `alpha = max(floor, 1/histLen)`, history clamped to 32 frames.
- Dynamic lights: change detection compares the current raw sample against the **accumulated** history luma with a relative threshold (floor 0.25) plus an absolute dead-band (|Δ| < 0.06). Stable lights accumulate (alpha ≥ 0.12); genuine jumps (e.g. flashlight toggling) react at 0.35–0.9 within a frame. *The original implementation compared two raw samples with a 0.1 floor — in low light the delta was pure noise, the "light jumped" path fired every frame, nothing ever accumulated, and the denoiser over-blurred (see known-issues.md).*
- Camera cuts: history resets when the camera moves > 128 units.

## Engine facts (verified — do not re-litigate)

- `NormalsTextureIndex` is set to −1 per view; no Vulkan device overrides `GpuDevice.WritesForwardNormals` (base false), so there is **no forward-normals G-buffer on Borealis** — a compute pass cannot consume one that is never created.
- Source 2's vertex `NORMAL` field packs the tangent frame, not a raw normal; `VertexField.Read` throws on those formats — decode via `Borealis.Source2.TangentFrame` first.
- Post-process shader dialect: no `#include` of game headers beyond s&box's own, no `<Attribute(...)>` annotations — use `[Attribute("Name")]` prefix syntax. Attribute-bound textures/buffers work in post shaders; everything on the shared `CommandList.Attributes` reaches the composite Blit.
- `RGBA16F` channels cannot hold float indices: `float(triIdx)` > 65504 → inf in 16F targets. Split indices across channels (hi/lo) or use a 32F target. Symptom: silent always-false bounds checks, zero A/B response, no errors anywhere.
