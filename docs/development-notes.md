# Development notes

Operational knowledge for building, testing and measuring SoftRT. Written from live macOS sessions; paths are relative to a sbox-public clone.

## Build / run

```bash
# engine (incremental ~30s, DLL -> game/bin/managed/)
dotnet build engine/Sandbox.Engine/Sandbox.Engine.csproj -c Release

# shaders (incremental: recompiles changed .shader only)
dotnet run --project engine/Tools/SboxBuild/SboxBuild.csproj -- build-content --root addons/sandbox

# run
cd game && ./sbox            # add -mcp for the automation pipe (below)
```

Shader changes require a game restart to load (the compiled `.shader_c` content is read at startup); engine C# changes require the engine build before launch.

## In-game automation (`-mcp`)

`./sbox -mcp` exposes a JSON-RPC unix socket `CoreFxPipe_sbox-mcp-<pid>-<start>` in `$TMPDIR` with a `run_csharp` tool (trusted C# executed on the main thread in game scope).

- **Addon types only resolve after a map loads** — at the main menu `Game.ActiveScene` is null and `SoftRTSystem`/`Player` don't compile in scripts.
- From a fresh menu launch, plain `map <id>` is refused ("Cannot change map while the game is not playing!"). Start a session first: `game facepunch.sandbox` (console), then `map <workshop id or path>`.
- Console commands registered by addons (`softrt_toggle`, `softrt_ui`, …) likewise only exist in-map.
- Camera control: telegraphing the **pawn** (`pawn.WorldPosition`) + `controller.EyeAngles` works; the camera follows at eye height. Photo Mode's detached camera gets dragged back by `Player`'s `ICameraModifier`.
- `run_csharp` has full local process privileges — don't run `-mcp` when streaming/sharing the machine.

## Measuring renders (what actually worked)

- **Deterministic A/B**: disable `TemporalAccumulation`, `EnableReSTIR`, `AnimateJitter`, `Denoise` before comparing shader changes; default-preset noise (~12% pixel churn) swamps small signals. Force a history reset (teleport far and back) after changing anything temporal — ReSTIR reservoirs replicate stale radiance until a camera cut (>128 units).
- **softrt_toggle mid-session is unreliable for OFF baselines** — the lightmap `PreviewEnabled` restore races and produces near-black OFF frames. Compare OFF captured at fresh launch, or same-pose ON-vs-ON across builds.
- **Screen-capture metrics** (numerate the pixels instead of eyeballing):
  - 2×2 lattice ratio: mean adjacent-pixel diff at even offsets vs odd offsets — the signature of a half-res buffer magnified into 2×2/4×4 blocks. ~1.0 = crisp.
  - Laplacian variance per frame: fine-detail retention (ON vs OFF ratio ≈ 1.0 = the ray tracer costs no visible detail).
  - Consecutive-frame |diff| with a locked camera: temporal noise; should settle toward the baked baseline.
- **Pick scenes that don't move**: animated maps (trains, flickering lamps, fade overlays) dominate frame diffs and contaminate A/Bs — measure in static screen regions, or filter frames by cross-correlation.
- **GPU buffer readbacks** via `Texture.GetPixels` + reflection can return STALE data (dead texture object after a re-allocate) — fine for one-shot content inspection, not for A/B. Don't call `GetPixel` thousands of times from a script (GPU sync per call; one probe caused `ErrorDeviceLost`).

## Gotchas

- Post-process shader dialect: no `#include`, no `<Attribute()>`; use `[Attribute("Name")]`. Everything on the shared `CommandList.Attributes` reaches the composite for free.
- `RGBA16F` can't hold float indices > 65504 (inf). Split hi/lo or use 32F.
- `Records.g.cs` in the working tree carries a pre-existing CRLF-only diff — unrelated, don't commit it incidentally.
