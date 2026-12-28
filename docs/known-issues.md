# Known issues

## Pixelation in dark lamp-lit interiors — under active investigation

**Symptom:** in dark, lamp-lit interiors the image reads as chunky/flickering pixel blocks ("severe pixelation"), while bright/sunlit scenes look clean.

**Work so far (6 passes):**

1. Half-res upsample weights — `SoftRTUpsample` used depth-only weights so every 2×2 full-res block shared one average. Fixed with bilinear-fraction weights.
2. Half-res relief (the true early root cause) — normal-mapped NdotL, ambient modulation, and parallax were all computed in the half-res (≈¼-area on retina) buffers and magnified 4×. Fixed architecturally: buffers are smooth-only; all per-texel relief moved to the full-res composite. Brick-wall lattice measured eliminated (p4mod 0.20 → 0.009).
3. RGBA16F `triIdx` overflow (> 65504 → inf silently disabled relief). Fixed by splitting the index into hi/lo halves.
4. Dark-scene temporal reset loop — the dynamic-light change detector compared two raw 2-spp samples (0.1 luma floor), so in low light noise alone re-triggered the "light jumped" fast path every frame: direct light never accumulated (alpha floored at 0.35), GI history reset to 2 frames, and the denoiser sat at maximum blur. Fixed (dead-band + accumulated-history comparison + stable-path accumulation). Measured: dark-scene detail retention vs baked lighting went from ratio 0.64 → 1.04; static-surface temporal noise and 2px lattice now match baked.
5. Video-config resolution stretch was investigated and **disproven**: the game window is retina-native (2× backing), and the effect-off frame shows no 2×2 lattice.

**Still open / next bisect** (in order):

- POM albedo screen-offset (depth-guarded neighbor borrowing) — set `ParallaxStrength=0` in the UI to exonerate.
- Hybrid SSR: `_prevLitTex` is captured at half resolution and fed back — half-res reflection history. Toggle `EnableHybridSsr=false`.
- SVGF denoiser variance behavior in low light (residual noise blocks where dynamic light dominates).
- If none of those: full-res dynamic-light NdotL in the composite (currently lamp light is smooth-only, which can read as low-res gradients when it dominates a dark scene).

## Dynamic-light GI overshoot on map-baked lights

Hammer `directlight=1 Baked` lights are re-lit by SoftRT at full raw intensity, while vanilla folds them into lightmaps; the mapper tuned intensities for the bake. An away-from-sun wall that vanilla renders at [55,47,35] renders ≈[125,139,140] under SoftRT. `EnableDynamicLights=false` collapses it to baked levels. Candidate fixes: scale FlagBaked light intensity at collection (≈0.4–0.5), or scale the GI-bounce multipliers.

## Other

- `DynamicLightScale` appears ineffective at runtime (0.15/0.5/0.8 render nearly identically even after a forced history reset) — possible wiring bug in the ReSTIR candidate path.
- Parallax is not applied in reflections (removed to keep half-res reflections smooth).
- Dynamic-prop relief is limited (static-BVH only).
- BVH `lodBias=1` → reconstructed per-pixel UV can drift a few texels from raster on curved meshes (exact on flat surfaces).
