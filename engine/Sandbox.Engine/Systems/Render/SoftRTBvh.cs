using Borealis.Source2.Models;
using Borealis.Source2.World;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using NMatrix = System.Numerics.Matrix4x4;

namespace Sandbox.Rendering;

/// <summary>
/// Exports a loaded scene's map geometry into a GPU compute <see cref="Bvh"/> paired with per-triangle
/// linear albedo colors, and exposes the engine hook to disable baked map lightmaps live.
/// </summary>
public sealed class SoftRTBvh : IDisposable
{
	[ConVar( "r_rt_override", Help = "Disable baked map lightmaps/probes so SoftRT can replace lighting in real time." )]
	public static bool BakedOverride
	{
		get => MapGeometry.BakedLightingDisabled;
		set => MapGeometry.SetBakedLightingDisabled( value );
	}

	[ConVar( "r_rt_lod", Help = "BVH prop LOD bias (0 = full LOD0, 1 = balanced coarser prop LODs, 2 = fastest)." )]
	public static int PropLodBias { get; set; } = 1;

	public static void SetBakedLightingDisabled( bool disabled ) => MapGeometry.SetBakedLightingDisabled( disabled );

	static int? _savedSsrRatio;

	/// <summary>
	/// Temporarily disables s&amp;box's built-in screen-space reflection pass while SoftRT owns reflections,
	/// restoring the user's original setting without touching video.json.
	/// </summary>
	public static void SetEngineSsrDisabled( bool disabled )
	{
		if ( disabled )
		{
			if ( _savedSsrRatio is null && ScreenSpaceReflectionsPass.DownsampleRatio != 0 )
			{
				_savedSsrRatio = ScreenSpaceReflectionsPass.DownsampleRatio;
				ScreenSpaceReflectionsPass.DownsampleRatio = 0;
			}
		}
		else if ( _savedSsrRatio is { } prev )
		{
			ScreenSpaceReflectionsPass.DownsampleRatio = prev;
			_savedSsrRatio = null;
		}
	}

	static readonly HashSet<SceneLight> SuppressedLights = new();

	/// <summary>
	/// Returns the world-space direction pointing toward the active scene sun (<see cref="SceneDirectionalLight"/>), if any.
	/// </summary>
	public static Vector3? GetSceneSunDirection( Scene scene )
	{
		if ( scene?.SceneWorld is null ) return null;
		lock ( scene.SceneWorld.InternalSceneLights )
		{
			foreach ( var light in scene.SceneWorld.InternalSceneLights )
			{
				if ( light is not SceneDirectionalLight dir || !dir.IsValid() ) continue;
				if ( !dir.RenderingEnabled && !SuppressedLights.Contains( dir ) ) continue;
				var d = dir.Description.Direction;
				if ( d.LengthSquared > 1e-4f )
					return d.Normal;
			}
		}
		return null;
	}

	/// <summary>
	/// Restores <see cref="SceneObject.RenderingEnabled"/> on all scene lights suppressed by SoftRT.
	/// Never modifies component Enabled flags or LightColor so flashlights, weapons, and lamps keep ticking normally.
	/// </summary>
	public static void RestoreSuppressedLights()
	{
		foreach ( var light in SuppressedLights )
		{
			if ( light.IsValid() )
				light.RenderingEnabled = true;
		}
		SuppressedLights.Clear();
	}

	/// <summary>
	/// Suppresses active scene lights from the raster albedo pass and packs up to <paramref name="maxLights"/>
	/// point/spot lights (4 Vector4s per light: pos+radius, linearRgb+typeFlags, spotDir/atten0+trunc, cosInner+cosOuter+atten1+atten2)
	/// for real-time BVH ray-traced lighting and shadows. Always prioritizes non-baked dynamic lights (weapons, flashlight,
	/// physgun, spawned lamps) ahead of baked map lights so player lights are never evicted when walking around.
	/// </summary>
	public static int CollectAndSuppressDynamicLights( Scene scene, Vector3 cameraPos, List<Vector4> packed, int maxLights = 128 ) =>
		CollectAndSuppressDynamicLights( scene, cameraPos, packed, maxLights, out _, out _, out _ );

	public static int CollectAndSuppressDynamicLights( Scene scene, Vector3 cameraPos, List<Vector4> packed, int maxLights, out int totalCandidates, out int nonBakedCount, out int droppedCount )
	{
		packed.Clear();
		totalCandidates = 0;
		nonBakedCount = 0;
		droppedCount = 0;
		if ( scene?.SceneWorld is null || maxLights <= 0 ) return 0;

		var candidates = new List<(bool IsBaked, float Score, SceneLight Light)>();
		lock ( scene.SceneWorld.InternalSceneLights )
		{
			// Prune deleted lights from our suppression set.
			SuppressedLights.RemoveWhere( l => !l.IsValid() );

			foreach ( var light in scene.SceneWorld.InternalSceneLights )
			{
				if ( !light.IsValid() ) continue;

				// Hide from raster pass without touching gameplay component state.
				if ( light.RenderingEnabled )
				{
					light.RenderingEnabled = false;
					SuppressedLights.Add( light );
				}
				else if ( !SuppressedLights.Contains( light ) )
				{
					// Turned off by game logic — ignore it.
					continue;
				}

				if ( light is not (ScenePointLight or SceneSpotLight) )
					continue;

				ref readonly var ld = ref light.Description;
				bool isBaked = (ld.Flags & SceneLight.FlagBaked) != 0;
				// SoftRT replaces baked lightmaps directly, so do NOT multiply by BakeLightIndexScale
				// (BakedLightmap.NormalizeStrengths scales indexed lights down to ~0.0002 for lightmap storage).
				var col = ld.Color;
				float luma = MathF.Max( col.x, MathF.Max( col.y, col.z ) );
				float radius = ld.PrecomputedMaxRange > 0.0f ? ld.PrecomputedMaxRange : MathF.Max( light.Radius, 0f );
				if ( luma <= 0.001f || radius <= 1f )
					continue;

				float dist = MathF.Max( light.Position.Distance( cameraPos ), 1f );
				if ( isBaked && dist > radius + 12000f )
					continue;

				// Rank by actual attenuated irradiance at the camera so 30,000-cd (a2=1) lights and 12-cd (a2=0.0001)
				// lights compete fairly instead of raw luma evicting nearby weapon/room lights!
				float a0 = MathF.Max( ld.Attenuation0, 0.0f );
				float a1 = MathF.Max( ld.Attenuation1, 0.0f );
				float a2 = ld.Attenuation2 > 0.0f ? ld.Attenuation2 : ((a0 > 0.0f || a1 > 0.0f) ? 0.0f : 1.0f / (radius * radius));
				float effDist = MathF.Max( dist - MathF.Min( radius * 0.25f, 150.0f ), 16.0f );
				float denom = MathF.Max( a0 + effDist * a1 + effDist * effDist * a2, 1e-4f );
				float score = luma * Math.Clamp( 1.0f / denom - MathF.Max( ld.Truncation, 0.0f ), 0.0f, 4.0f );
				if ( !isBaked ) nonBakedCount++;
				candidates.Add( (isBaked, score, light) );
			}
		}

		totalCandidates = candidates.Count;
		// Always keep non-baked player/weapon/dynamic lights ahead of baked map lights!
		if ( candidates.Count > maxLights )
		{
			candidates.Sort( ( a, b ) =>
			{
				int tier = a.IsBaked.CompareTo( b.IsBaked );
				return tier != 0 ? tier : b.Score.CompareTo( a.Score );
			} );
		}

		int count = Math.Min( candidates.Count, maxLights );
		droppedCount = Math.Max( 0, candidates.Count - count );
		for ( int i = 0; i < count; i++ )
		{
			var light = candidates[i].Light;
			ref readonly var d = ref light.Description;
			var pos = light.Position;
			bool isBaked = candidates[i].IsBaked;
			var col = d.Color;
			float radius = d.PrecomputedMaxRange > 0.0f ? d.PrecomputedMaxRange : MathF.Max( light.Radius, 1.0f );
			float atten0 = MathF.Max( d.Attenuation0, 0.0f );
			float atten1 = MathF.Max( d.Attenuation1, 0.0f );
			float atten2 = d.Attenuation2 > 0.0f ? d.Attenuation2 : ((atten0 > 0.0f || atten1 > 0.0f) ? 0.0f : 1.0f / (radius * radius));
			float trunc = MathF.Max( d.Truncation, 0.0f );
			int castShadowsFlag = d.CastShadows != 0 ? 2 : 0;

			if ( light is SceneSpotLight spot )
			{
				var dir = d.Direction.LengthSquared > 1e-4f ? d.Direction.Normal : spot.Rotation.Forward.Normal;
				float cosInner = d.ThetaDot > d.PhiDot ? d.ThetaDot : MathF.Cos( Math.Clamp( spot.ConeInner, 0.5f, 89f ) * (MathF.PI / 180f) );
				float cosOuter = d.ThetaDot > d.PhiDot ? d.PhiDot : MathF.Cos( Math.Clamp( spot.ConeOuter, 1.0f, 89.5f ) * (MathF.PI / 180f) );
				if ( cosInner < cosOuter + 0.001f ) cosInner = cosOuter + 0.001f;

				packed.Add( new Vector4( pos.x, pos.y, pos.z, radius ) );
				packed.Add( new Vector4( col.x, col.y, col.z, 1 + castShadowsFlag ) );
				packed.Add( new Vector4( dir.x, dir.y, dir.z, trunc ) );
				packed.Add( new Vector4( cosInner, cosOuter, atten1, atten2 ) );
			}
			else
			{
				packed.Add( new Vector4( pos.x, pos.y, pos.z, radius ) );
				packed.Add( new Vector4( col.x, col.y, col.z, castShadowsFlag ) );
				packed.Add( new Vector4( atten0, 0.0f, 1.0f, trunc ) );
				packed.Add( new Vector4( -1.0f, -1.0f, atten1, atten2 ) );
			}
		}

		return count;
	}

	public int TriangleCount { get; }
	public int MaterialCount { get; }
	public string MapName { get; }

	Bvh _bvh;
	// 2 Vector4s per unique material (fits in L1 cache instead of 16 bytes/triangle):
	// [2*m + 0] = (linR, linG, linB, fallbackRoughness)
	// [2*m + 1] = (fallbackMetallic, emissiveScale, matMode [0=emScalar, 1=emMasked, 2=foliage], alphaCutout [0=opaque, >0=ref, -1=skip])
	Vector4[] _materialData;
	GpuBuffer<Vector4> _materialBuffer;
	// 1 Vector4 per material: (tileA, tileB, tileC, tileD) — -1 when layer absent
	Vector4[] _blendLayerData;
	GpuBuffer<Vector4> _blendLayerBuffer;
	// 1 Vector4 per atlas slot: (uvScaleX, uvScaleY, blendSoftness, hasBlendMask)
	Vector4[] _layerParamData;
	GpuBuffer<Vector4> _layerParamBuffer;
	// 2 Vector4s per detected water slab: [2*w + 0] = (minX, minY, maxX, maxY), [2*w + 1] = (waterZ, 1, wavePad, 0)
	Vector4[] _waterData;
	GpuBuffer<Vector4> _waterBuffer;
	// Real SAH BVH over map glass triangles (replaces linear 4096-tri loop in reflection pass).
	Bvh _glassBvh;
	Vector4 _glassBoundsMin, _glassBoundsMax;
	public int GlassTriCount { get; }
	byte[] _atlasBytes;
	byte[] _pbrAtlasBytes;
	byte[] _normalAtlasBytes;
	int _atlasWidth, _atlasHeight, _atlasGrid, _atlasTileSize;
	Texture _atlasTex;
	Texture _pbrAtlasTex;
	Texture _normalAtlasTex;
	List<(int MatIndex, Texture SrcTex)> _pendingAtlasBlits;
	List<PbrBlitJob> _pendingPbrBlits;
	int _atlasBlitCursor;
	int _pbrBlitCursor;
	bool _loggedNormalAtlasBind;
	ComputeShader _atlasBlitCs;
	ComputeShader _pbrBlitCs;
	public int WaterPlaneCount { get; }

	sealed class PbrBlitJob
	{
		public int Slot;
		public int PackMode; // 0=complex/simple, 1=generic, 2=blendableV1, 3=blendableV0, 4=foliage, 5=fallback
		public int SrcMask;  // 1=color, 2=normal, 4=rma, 8=metal, 16=rough, 32=ao, 64=emissive
		public int ExtraFlags; // 1=anisoGloss, 2=metalFromColorAlpha, 4=aoFromColorAlpha, 8=genericSpec, 16=useMetalTex
		public Vector4 Scalars; // defaultRough, defaultMetal, roughScale, minRoughFloor
		public Vector4 Ranges;  // glossScale, glossBias, metalMin, metalMax
		public Texture SrcColor, SrcNormal, SrcRma, SrcMetal, SrcRough, SrcAo, SrcEmissive;
	}

	SoftRTBvh( Bvh bvh, int triangleCount, Vector4[] materialData, Vector4[] blendLayerData, Vector4[] layerParamData, int materialCount, Vector4[] waterData, int waterCount, Bvh glassBvh, int glassTriCount, Vector4 glassMin, Vector4 glassMax, byte[] atlasBytes, byte[] pbrAtlasBytes, byte[] normalAtlasBytes, int atlasW, int atlasH, int atlasGrid, int atlasTileSize, List<(int MatIndex, Texture SrcTex)> pendingBlits, List<PbrBlitJob> pendingPbrBlits, string mapName )
	{
		_bvh = bvh;
		TriangleCount = triangleCount;
		_materialData = materialData;
		_blendLayerData = blendLayerData;
		_layerParamData = layerParamData;
		MaterialCount = materialCount;
		_waterData = waterData;
		WaterPlaneCount = waterCount;
		_glassBvh = glassBvh;
		GlassTriCount = glassTriCount;
		_glassBoundsMin = glassMin;
		_glassBoundsMax = glassMax;
		_atlasBytes = atlasBytes;
		_pbrAtlasBytes = pbrAtlasBytes;
		_normalAtlasBytes = normalAtlasBytes;
		_atlasWidth = atlasW;
		_atlasHeight = atlasH;
		_atlasGrid = atlasGrid;
		_atlasTileSize = atlasTileSize;
		_pendingAtlasBlits = pendingBlits;
		_pendingPbrBlits = pendingPbrBlits;
		MapName = mapName;
	}

	void EnsureMaterialsUploaded()
	{
		if ( _materialBuffer is not null ) return;

		_materialBuffer = new GpuBuffer<Vector4>( Math.Max( 2, _materialData.Length ), debugName: "BvhMaterials" );
		if ( _materialData.Length > 0 )
			_materialBuffer.SetData( _materialData.AsSpan() );

		_blendLayerBuffer = new GpuBuffer<Vector4>( Math.Max( 1, _blendLayerData?.Length ?? 0 ), debugName: "BvhBlendLayers" );
		if ( _blendLayerData is { Length: > 0 } )
			_blendLayerBuffer.SetData( _blendLayerData.AsSpan() );

		_layerParamBuffer = new GpuBuffer<Vector4>( Math.Max( 1, _layerParamData?.Length ?? 0 ), debugName: "BvhLayerParams" );
		if ( _layerParamData is { Length: > 0 } )
			_layerParamBuffer.SetData( _layerParamData.AsSpan() );

		_waterBuffer = new GpuBuffer<Vector4>( Math.Max( 2, _waterData.Length ), debugName: "SoftRTWaterPlanes" );
		if ( _waterData.Length > 0 )
			_waterBuffer.SetData( _waterData.AsSpan() );

		if ( _atlasBytes is { Length: > 0 } && _atlasWidth > 0 && _atlasHeight > 0 )
		{
			_atlasTex = Texture.Create( _atlasWidth, _atlasHeight, ImageFormat.RGBA8888 )
				.WithName( "SoftRT_AlbedoAtlas" )
				.WithUAVBinding()
				.WithData( _atlasBytes )
				.Finish();
			_atlasBytes = null; // Free CPU staging buffer once uploaded to GPU.
		}

		if ( _pbrAtlasBytes is { Length: > 0 } && _atlasWidth > 0 && _atlasHeight > 0 )
		{
			_pbrAtlasTex = Texture.Create( _atlasWidth, _atlasHeight, ImageFormat.RGBA8888 )
				.WithName( "SoftRT_PbrAtlas" )
				.WithUAVBinding()
				.WithData( _pbrAtlasBytes )
				.Finish();
			_pbrAtlasBytes = null;
		}

		if ( _normalAtlasBytes is { Length: > 0 } && _atlasWidth > 0 && _atlasHeight > 0 )
		{
			_normalAtlasTex = Texture.Create( _atlasWidth, _atlasHeight, ImageFormat.RGBA8888 )
				.WithName( "SoftRT_NormalAtlas" )
				.WithUAVBinding()
				.WithData( _normalAtlasBytes )
				.Finish();
			_normalAtlasBytes = null;
		}
	}

	/// <summary>
	/// Binds <c>BvhNodes</c>, <c>BvhTriangles</c>, <c>BvhMaterials</c>, and <c>WaterPlanes</c> for compute ray tracing.
	/// </summary>
	public void Bind( RenderAttributes attributes )
	{
		if ( _bvh is null || attributes is null ) return;

		_bvh.Bind( attributes );
		EnsureMaterialsUploaded();
		attributes.Set( "BvhMaterials", _materialBuffer );
		attributes.Set( "WaterPlanes", _waterBuffer );
		attributes.Set( "WaterPlaneCount", WaterPlaneCount );
	}

	/// <summary>
	/// Packs active scene <see cref="WaterBody"/> planes first (highest priority), then static map water slabs (up to 16 total).
	/// </summary>
	public int CollectWaterPlanes( Scene scene, Vector3 cameraPos, List<Vector4> packed, out int waterBodyCount )
	{
		packed.Clear();
		waterBodyCount = 0;

		if ( scene is not null )
		{
			foreach ( var wb in scene.GetAllComponents<WaterBody>() )
			{
				if ( !wb.IsValid() || !wb.Active ) continue;
				if ( packed.Count / 2 >= 16 ) break;

				var origin = wb.SurfaceOrigin;
				float minX, minY, maxX, maxY;
				if ( wb.Ocean )
				{
					minX = cameraPos.x - 65536f;
					maxX = cameraPos.x + 65536f;
					minY = cameraPos.y - 65536f;
					maxY = cameraPos.y + 65536f;
				}
				else
				{
					float hx = MathF.Max( wb.Size.x * 0.5f, 16f );
					float hy = MathF.Max( wb.Size.y * 0.5f, 16f );
					var f = wb.WorldRotation.Forward;
					var r = wb.WorldRotation.Right;
					float ex = MathF.Abs( f.x ) * hx + MathF.Abs( r.x ) * hy;
					float ey = MathF.Abs( f.y ) * hx + MathF.Abs( r.y ) * hy;
					minX = origin.x - ex;
					maxX = origin.x + ex;
					minY = origin.y - ey;
					maxY = origin.y + ey;
				}
				float wavePad = MathF.Max( wb.CaptureDisplacement, 6.0f ) + 6.0f;
				packed.Add( new Vector4( minX, minY, maxX, maxY ) );
				packed.Add( new Vector4( origin.z, 1.0f, wavePad, 0.0f ) );
				waterBodyCount++;
			}
		}

		if ( _waterData is not null )
		{
			for ( int i = 0; i + 1 < _waterData.Length && packed.Count / 2 < 16; i += 2 )
			{
				if ( _waterData[i + 1].y <= 0.5f ) continue;
				packed.Add( _waterData[i] );
				packed.Add( _waterData[i + 1] );
			}
		}

		return packed.Count / 2;
	}

	/// <summary>
	/// Records <c>BvhNodes</c>, <c>BvhTriangles</c>, <c>BvhMaterials</c>, and <c>WaterPlanes</c> onto a <see cref="CommandList"/>.
	/// </summary>
	public void Bind( CommandList commandList )
	{
		if ( _bvh is null || commandList is null ) return;

		var (nodes, tris, uvs, blends, normals) = _bvh.GetBuffers();
		EnsureMaterialsUploaded();
		commandList.Attributes.Set( "BvhNodes", nodes );
		commandList.Attributes.Set( "BvhTriangles", tris );
		commandList.Attributes.Set( "BvhTriUvs", uvs );
		commandList.Attributes.Set( "BvhTriBlends", blends );
		commandList.Attributes.Set( "BvhTriNormals", normals );
		commandList.Attributes.Set( "BvhMaterials", _materialBuffer );
		commandList.Attributes.Set( "BvhBlendLayers", _blendLayerBuffer );
		commandList.Attributes.Set( "BvhLayerParams", _layerParamBuffer );
		commandList.Attributes.Set( "WaterPlanes", _waterBuffer );
		commandList.Attributes.Set( "WaterPlaneCount", WaterPlaneCount );
		if ( _glassBvh is not null && GlassTriCount > 0 )
		{
			var (gNodes, gTris, _, _, _) = _glassBvh.GetBuffers();
			commandList.Attributes.Set( "GlassNodes", gNodes );
			commandList.Attributes.Set( "GlassBvhTris", gTris );
			commandList.Attributes.Set( "GlassNodeCount", _glassBvh.NodeCount );
		}
		else
		{
			commandList.Attributes.Set( "GlassNodeCount", 0 );
		}
		commandList.Attributes.Set( "GlassTriCount", GlassTriCount );
		commandList.Attributes.Set( "GlassBoundsMin", _glassBoundsMin );
		commandList.Attributes.Set( "GlassBoundsMax", _glassBoundsMax );
		if ( _atlasTex is not null )
		{
			// GPU-blit up to 32 BC7/BC1/BC3/RGBA8 albedo tiles per frame into SoftRT_AlbedoAtlas (zero CPU stall!).
			if ( _pendingAtlasBlits is { Count: > 0 } && _atlasBlitCursor < _pendingAtlasBlits.Count )
			{
				_atlasBlitCs ??= new ComputeShader( "postprocess/softrt/softrt_atlas_blit_cs" );
				int end = Math.Min( _atlasBlitCursor + 32, _pendingAtlasBlits.Count );
				int inner = Math.Max( 1, _atlasTileSize - 2 );
				commandList.ResourceBarrierTransition( _atlasTex, ResourceState.UnorderedAccess );
				commandList.Attributes.Set( "DstAtlas", _atlasTex );
				for ( int i = _atlasBlitCursor; i < end; i++ )
				{
					var (matIdx, srcTex) = _pendingAtlasBlits[i];
					int ox = (matIdx % _atlasGrid) * _atlasTileSize;
					int oy = (matIdx / _atlasGrid) * _atlasTileSize;
					commandList.Attributes.Set( "SrcTex", srcTex );
					commandList.Attributes.Set( "TileRect", new Vector4( ox, oy, _atlasTileSize, inner ) );
					commandList.DispatchCompute( _atlasBlitCs, _atlasTileSize, _atlasTileSize, 1 );
				}
				_atlasBlitCursor = end;
				if ( _atlasBlitCursor >= _pendingAtlasBlits.Count )
				{
					Log.Info( $"[SoftRTBvh] Finished GPU-blitting {_pendingAtlasBlits.Count} albedo textures into {_atlasWidth}x{_atlasHeight} atlas" );
					_pendingAtlasBlits = null;
				}
			}

			commandList.ResourceBarrierTransition( _atlasTex, ResourceState.NonPixelShaderResource );
			commandList.Attributes.Set( "BvhAtlas", _atlasTex );
			commandList.Attributes.Set( "BvhAtlasParams", new Vector4( _atlasGrid, _atlasTileSize, 1.0f / _atlasWidth, 1.0f / _atlasHeight ) );
			commandList.Attributes.Set( "HasBvhAtlas", 1 );
		}
		else
		{
			commandList.Attributes.Set( "HasBvhAtlas", 0 );
		}

		if ( _pbrAtlasTex is not null )
		{
			// GPU-pack up to 32 PBR (roughness, metalness, blendMask/AO, emissiveMask) tiles per frame.
			if ( _pendingPbrBlits is { Count: > 0 } && _pbrBlitCursor < _pendingPbrBlits.Count )
			{
				_pbrBlitCs ??= new ComputeShader( "postprocess/softrt/softrt_pbr_blit_cs" );
				int end = Math.Min( _pbrBlitCursor + 32, _pendingPbrBlits.Count );
				int inner = Math.Max( 1, _atlasTileSize - 2 );
				var white = Texture.White;
				commandList.ResourceBarrierTransition( _pbrAtlasTex, ResourceState.UnorderedAccess );
				if ( _normalAtlasTex is not null )
					commandList.ResourceBarrierTransition( _normalAtlasTex, ResourceState.UnorderedAccess );
				commandList.Attributes.Set( "DstPbrAtlas", _pbrAtlasTex );
				if ( _normalAtlasTex is not null )
					commandList.Attributes.Set( "DstNormalAtlas", _normalAtlasTex );
				for ( int i = _pbrBlitCursor; i < end; i++ )
				{
					var job = _pendingPbrBlits[i];
					int ox = (job.Slot % _atlasGrid) * _atlasTileSize;
					int oy = (job.Slot / _atlasGrid) * _atlasTileSize;
					commandList.Attributes.Set( "SrcColor", job.SrcColor ?? white );
					commandList.Attributes.Set( "SrcNormal", job.SrcNormal ?? white );
					commandList.Attributes.Set( "SrcRma", job.SrcRma ?? white );
					commandList.Attributes.Set( "SrcMetal", job.SrcMetal ?? white );
					commandList.Attributes.Set( "SrcRough", job.SrcRough ?? white );
					commandList.Attributes.Set( "SrcAo", job.SrcAo ?? white );
					commandList.Attributes.Set( "SrcEmissive", job.SrcEmissive ?? white );
					commandList.Attributes.Set( "TileRect", new Vector4( ox, oy, _atlasTileSize, inner ) );
					commandList.Attributes.Set( "PbrFlags", new Vector4( job.PackMode, job.SrcMask, job.ExtraFlags, 0 ) );
					commandList.Attributes.Set( "PbrScalars", job.Scalars );
					commandList.Attributes.Set( "PbrRanges", job.Ranges );
					commandList.DispatchCompute( _pbrBlitCs, _atlasTileSize, _atlasTileSize, 1 );
				}
				_pbrBlitCursor = end;
				if ( _pbrBlitCursor >= _pendingPbrBlits.Count )
				{
					Log.Info( $"[SoftRTBvh] Finished GPU-packing {_pendingPbrBlits.Count} PBR material tiles into {_atlasWidth}x{_atlasHeight} atlas" );
					_pendingPbrBlits = null;
				}
			}

			commandList.ResourceBarrierTransition( _pbrAtlasTex, ResourceState.NonPixelShaderResource );
			commandList.Attributes.Set( "BvhPbrAtlas", _pbrAtlasTex );
			commandList.Attributes.Set( "HasBvhPbrAtlas", 1 );
			if ( _normalAtlasTex is not null )
			{
				commandList.ResourceBarrierTransition( _normalAtlasTex, ResourceState.NonPixelShaderResource );
				commandList.Attributes.Set( "BvhNormalAtlas", _normalAtlasTex );
				commandList.Attributes.Set( "HasBvhNormalAtlas", 1 );
				if ( !_loggedNormalAtlasBind )
				{
					_loggedNormalAtlasBind = true;
					Log.Info( $"[SoftRTBvh] BvhNormalAtlas bound: {_normalAtlasTex.Width}x{_normalAtlasTex.Height} (HasBvhNormalAtlas=1)" );
				}
			}
			else
			{
				commandList.Attributes.Set( "HasBvhNormalAtlas", 0 );
				if ( !_loggedNormalAtlasBind )
				{
					_loggedNormalAtlasBind = true;
					Log.Info( "[SoftRTBvh] BvhNormalAtlas MISSING - HasBvhNormalAtlas=0 (normal mapping disabled!)" );
				}
			}
		}
		else
		{
			commandList.Attributes.Set( "HasBvhPbrAtlas", 0 );
			commandList.Attributes.Set( "HasBvhNormalAtlas", 0 );
		}
	}

	public void Dispose()
	{
		_bvh?.Dispose();
		_materialBuffer?.Dispose();
		_blendLayerBuffer?.Dispose();
		_layerParamBuffer?.Dispose();
		_waterBuffer?.Dispose();
		_glassBvh?.Dispose();
		_atlasTex?.Dispose();
		_pbrAtlasTex?.Dispose();
		_normalAtlasTex?.Dispose();
		_bvh = null;
		_materialBuffer = null;
		_blendLayerBuffer = null;
		_layerParamBuffer = null;
		_waterBuffer = null;
		_glassBvh = null;
		_atlasTex = null;
		_pbrAtlasTex = null;
		_normalAtlasTex = null;
		_materialData = null;
		_blendLayerData = null;
		_layerParamData = null;
		_waterData = null;
		_atlasBytes = null;
		_pbrAtlasBytes = null;
		_normalAtlasBytes = null;
		_pendingAtlasBlits = null;
		_pendingPbrBlits = null;
	}

	/// <summary>
	/// Builds a compact, LOD-reduced GPU compute BVH from static map geometry paired with a tiny PBR material table
	/// (linear albedo, roughness, metallic, emissive) and detected horizontal water bounds.
	/// </summary>
	public static async Task<SoftRTBvh> BuildForSceneAsync( Scene scene, CancellationToken ct = default )
	{
		if ( scene?.SceneWorld is null ) return null;

		SceneMap[] maps;
		lock ( scene.SceneWorld.InternalSceneMaps )
			maps = scene.SceneWorld.InternalSceneMaps.Where( x => x is { IsValid: true } ).ToArray();

		// Scene-only maps (flatgrass, sandbox scenes, hammer-less builds): no compiled world, so gather the scene's own static
		// ModelRenderers / MeshComponents on the main thread (ModelFile reads must start here), then build from those.
		List<SceneItem> sceneItems = null;
		ulong sceneHash = 0;
		if ( maps.Length == 0 )
		{
			sceneItems = CollectSceneStatics( scene, out sceneHash );
			if ( sceneItems.Count == 0 ) return null;
		}

		var sw = System.Diagnostics.Stopwatch.StartNew();
		var primaryName = sceneItems is not null ? (scene.Name ?? "scene") : (maps[0].MapName ?? maps[0].MapFolder ?? "map");
		var lodBias = Math.Clamp( PropLodBias, 0, 3 );
		var cachePath = sceneItems is not null ? null : GetCachePath( maps, primaryName, lodBias );

		// Try instant binary BVH disk cache first (skips 10-12s map extraction + SAH build!).
		Bvh bvh = null;
		int triCount = 0, blendTris = 0, skippedHelperTris = 0, microCulledTris = 0;
		List<string> materials = null;
		List<WaterSlab> waterBounds = null;
		List<Vector4> glassTris = null;
		bool cacheHit = false;

		if ( !string.IsNullOrEmpty( cachePath ) && File.Exists( cachePath ) )
		{
			var loaded = await Task.Run( () => TryLoadBvhCache( cachePath ), ct );
			ct.ThrowIfCancellationRequested();
			if ( loaded is { } c )
			{
				bvh = c.Bvh;
				triCount = c.TriCount;
				blendTris = c.BlendTris;
				skippedHelperTris = c.SkippedHelperTris;
				microCulledTris = c.MicroCulledTris;
				materials = c.Materials;
				waterBounds = c.WaterBounds;
				glassTris = c.GlassTris;
				cacheHit = true;
			}
		}

		if ( !cacheHit )
		{
			var extracted = await Task.Run( () => sceneItems is not null ? ExtractSceneItems( sceneItems, lodBias, ct ) : ExtractMaps( maps, lodBias, ct ), ct );
			ct.ThrowIfCancellationRequested();

			if ( extracted.Vertices.Count == 0 )
				return null;

			triCount = extracted.TriMaterial.Count;
			blendTris = extracted.BlendTris;
			skippedHelperTris = extracted.SkippedHelperTris;
			microCulledTris = extracted.MicroCulledTris;
			materials = extracted.Materials;
			waterBounds = extracted.WaterBounds;
			glassTris = extracted.GlassTris;

			bvh = await Task.Run( () => new Bvh( CollectionsMarshal.AsSpan( extracted.Vertices ), CollectionsMarshal.AsSpan( extracted.TriMaterial ), CollectionsMarshal.AsSpan( extracted.TriUvs ), CollectionsMarshal.AsSpan( extracted.TriBlends ), CollectionsMarshal.AsSpan( extracted.TriNormals ) ), ct );
			ct.ThrowIfCancellationRequested();

			if ( !string.IsNullOrEmpty( cachePath ) )
			{
				var saveBvh = bvh;
				var saveMats = materials;
				var saveWater = waterBounds;
				var saveGlass = glassTris;
				int sTri = triCount, sBl = blendTris, sSk = skippedHelperTris, sMi = microCulledTris;
				_ = Task.Run( () => SaveBvhCache( cachePath, saveBvh, sTri, sBl, sSk, sMi, saveMats, saveWater, saveGlass ) );
			}
		}

		// Build dynamic GPU atlas layout covering Layer A (0..matCount-1) PLUS extra blend layers B/C/D!
		int matCount = materials.Count;
		var matTable = new Vector4[matCount * 2];
		var blendLayers = new Vector4[matCount];
		var fallbackColors = new List<Vector3>( matCount + 64 );
		var fallbackPbr = new List<Vector4>( matCount + 64 );
		var layerParams = new List<Vector4>( matCount + 64 );
		var pendingBlits = new List<(int MatIndex, Texture SrcTex)>( matCount + 64 );
		var pendingPbrBlits = new List<PbrBlitJob>( matCount + 64 );
		int metallicCount = 0, emissiveCount = 0, extraLayerCount = 0;
		int mfCount = 0, pbrNormalCount = 0, pbrRmaCount = 0, pbrMetalCount = 0, pbrRoughCount = 0, pbrAoCount = 0, pbrEmissiveCount = 0;
		int modeComplex = 0, modeGeneric = 0, modeBlend = 0, modeFoliage = 0;
		int alphaTestCount = 0, skipNonSolidCount = 0;
		var backend = Graphics.EarlyDeviceIfReady;

		for ( int i = 0; i < matCount; i++ )
		{
			var path = materials[i];
			var (albedoRough, metalEmissive, srcTex, pbrJob, layerParam, stats) = ResolveMaterialFast( path, i, backend );
			matTable[i * 2 + 0] = albedoRough;
			matTable[i * 2 + 1] = metalEmissive;
			if ( metalEmissive.x >= 0.4f ) metallicCount++;
			if ( metalEmissive.y > 0.05f ) emissiveCount++;
			if ( metalEmissive.w > 0.01f ) alphaTestCount++;
			if ( metalEmissive.w < -0.5f ) skipNonSolidCount++;
			if ( stats.HasFile ) mfCount++;
			if ( stats.HasNormal ) pbrNormalCount++;
			if ( stats.HasRma ) pbrRmaCount++;
			if ( stats.HasMetal ) pbrMetalCount++;
			if ( stats.HasRough ) pbrRoughCount++;
			if ( stats.HasAo ) pbrAoCount++;
			if ( stats.HasEmissive ) pbrEmissiveCount++;
			if ( pbrJob is not null )
			{
				if ( pbrJob.PackMode == 0 ) modeComplex++;
				else if ( pbrJob.PackMode == 1 ) modeGeneric++;
				else if ( pbrJob.PackMode == 2 || pbrJob.PackMode == 3 ) modeBlend++;
				else if ( pbrJob.PackMode == 4 ) modeFoliage++;
				if ( pbrJob.SrcMask != 0 ) pendingPbrBlits.Add( pbrJob );
			}
			fallbackColors.Add( new Vector3( albedoRough.x, albedoRough.y, albedoRough.z ) );
			fallbackPbr.Add( new Vector4( albedoRough.w, metalEmissive.x, (pbrJob?.PackMode is 2 or 3) ? 0.5f : 1.0f, 0.0f ) );
			layerParams.Add( layerParam );
			if ( srcTex is not null )
				pendingBlits.Add( (i, srcTex) );
			blendLayers[i] = new Vector4( i, -1f, -1f, -1f );
		}

		// Append extra blendable layers (B, C, D) after the base materials so layered grass/dirt/grime trace seamlessly!
		if ( backend is not null )
		{
			string[][] extraColorNames =
			[
				["g_tColorB", "g_tColor2"],
				["g_tColorC", "g_tColor3"],
				["g_tColorD", "g_tColor4"]
			];
			string[][] extraNormalNames =
			[
				["g_tNormalB", "g_tNormal2"],
				["g_tNormalC", "g_tNormal3"],
				["g_tNormalD", "g_tNormal4"]
			];
			string[][] extraRmaNames =
			[
				["g_tRmaB", "g_tRma2"],
				["g_tRmaC", "g_tRma3"],
				["g_tRmaD", "g_tRma4"]
			];
			string[] letters = ["B", "C", "D"];
			string[] nums = ["2", "3", "4"];

			for ( int i = 0; i < matCount; i++ )
			{
				var path = materials[i];
				if ( string.IsNullOrEmpty( path ) ) continue;
				var matFile = backend.GetMaterialFile( path );
				int blendPack = (matFile is not null && matFile.ShaderVersion >= 1) ? 2 : 3;
				var bl = blendLayers[i];
				for ( int l = 0; l < 3; l++ )
				{
					if ( backend.FindMaterialColorParameter( path, extraColorNames[l] ) is { } extraParam )
					{
						int slot = fallbackColors.Count;
						var extraTex = Texture.FromDescription( $"softrt_mat_{i}_l{l + 1}", Guid.Empty, false );
						Texture.MaterialOrigins.AddOrUpdate( extraTex, new Texture.MaterialOrigin( path, extraParam ) );
						fallbackColors.Add( new Vector3( 0.25f, 0.22f, 0.18f ) );
						fallbackPbr.Add( new Vector4( 0.85f, 0.0f, 0.5f, 0.0f ) );
						pendingBlits.Add( (slot, extraTex) );

						Texture nTex = MakeMaterialOriginTex( backend, path, extraNormalNames[l], slot, "n" );
						Texture rmaTex = MakeMaterialOriginTex( backend, path, extraRmaNames[l], slot, "rma" );
						int mask = (nTex is not null ? 2 : 0) | (rmaTex is not null ? 4 : 0);
						if ( nTex is not null ) pbrNormalCount++;
						if ( rmaTex is not null ) pbrRmaCount++;
						if ( mask != 0 )
						{
							pendingPbrBlits.Add( new PbrBlitJob
							{
								Slot = slot,
								PackMode = blendPack,
								SrcMask = mask,
								ExtraFlags = 0,
								Scalars = new Vector4( 0.85f, 0.0f, 1.0f, 0.04f ),
								Ranges = new Vector4( 1.0f, 0.0f, 0.0f, 1.0f ),
								SrcNormal = nTex,
								SrcRma = rmaTex
							} );
						}

						var uvScale = ReadVec2( matFile, $"g_vTexCoordScale{nums[l]}", new Vector2( 1f, 1f ) );
						float softness = Math.Clamp( ReadFloat( matFile, $"g_flBlendSoftness{letters[l]}", 0.5f ), 0.1f, 1.0f );
						layerParams.Add( new Vector4( uvScale.x, uvScale.y, softness, rmaTex is not null ? 1.0f : 0.0f ) );

						if ( l == 0 ) bl.y = slot;
						else if ( l == 1 ) bl.z = slot;
						else bl.w = slot;
						extraLayerCount++;
					}
				}
				blendLayers[i] = bl;
			}
		}

		int totalSlots = Math.Max( 1, fallbackColors.Count );
		int atlasGrid = Math.Max( 1, (int)Math.Ceiling( Math.Sqrt( totalSlots ) ) );
		int tileSize = atlasGrid <= 24 ? 128 : (atlasGrid <= 32 ? 96 : 64);
		int atlasRows = Math.Max( 1, (totalSlots + atlasGrid - 1) / atlasGrid );
		int atlasW = atlasGrid * tileSize;
		int atlasH = atlasRows * tileSize;
		var atlasBytes = new byte[atlasW * atlasH * 4];
		var pbrAtlasBytes = new byte[atlasW * atlasH * 4];
		var normalAtlasBytes = new byte[atlasW * atlasH * 4];
		// Default every normal tile to hemi-oct (128, 128) = exactly +Z, so slots without a normal map decode flat.
		MemoryMarshal.Cast<byte, uint>( normalAtlasBytes.AsSpan() ).Fill( 0xFFFF8080u );
		for ( int s = 0; s < fallbackColors.Count; s++ )
		{
			FillSolidAtlasTile( fallbackColors[s], atlasBytes, atlasW, atlasGrid, tileSize, s );
			FillLinearAtlasTile( fallbackPbr[s], pbrAtlasBytes, atlasW, atlasGrid, tileSize, s );
		}

		// Sort water slabs by XY surface area (largest first!) and pack up to 16 so big lakes/pools are never evicted by puddles.
		waterBounds.Sort( ( a, b ) => ((b.MaxX - b.MinX) * (b.MaxY - b.MinY)).CompareTo( (a.MaxX - a.MinX) * (a.MaxY - a.MinY) ) );
		int waterCount = Math.Min( waterBounds.Count, 16 );
		var waterTable = new Vector4[Math.Max( 1, waterCount ) * 2];
		for ( int i = 0; i < waterCount; i++ )
		{
			var wb = waterBounds[i];
			waterTable[i * 2 + 0] = new Vector4( wb.MinX, wb.MinY, wb.MaxX, wb.MaxY );
			waterTable[i * 2 + 1] = new Vector4( wb.MaxZ, 1.0f, 8.0f, 0.0f );
		}

		// Pack alpha/skip traversal flags into tri.Id bits 30..31 so opaque hits skip g_BvhMaterials completely!
		var matFlags = new uint[matCount];
		for ( int i = 0; i < matCount; i++ )
		{
			float ac = matTable[i * 2 + 1].w;
			matFlags[i] = ac < -0.5f ? 2u : (ac > 0.01f ? 1u : 0u);
		}
		bvh.PatchMaterialFlags( matFlags );

		// Build tiny SAH BVH over glass triangles (up to 4096 tris) replacing the linear 4096-tri loop!
		int glassTriCount = Math.Min( glassTris.Count / 3, 4096 );
		Bvh glassBvh = null;
		Vector3 gMin = new( float.MaxValue ), gMax = new( float.MinValue );
		if ( glassTriCount > 0 )
		{
			var gVerts = new Vector3[glassTriCount * 3];
			for ( int i = 0; i < glassTriCount; i++ )
			{
				var ga = glassTris[i * 3 + 0];
				var gab = glassTris[i * 3 + 1];
				var gac = glassTris[i * 3 + 2];
				Vector3 a = new( ga.x, ga.y, ga.z );
				Vector3 b = a + new Vector3( gab.x, gab.y, gab.z );
				Vector3 c = a + new Vector3( gac.x, gac.y, gac.z );
				gVerts[i * 3 + 0] = a;
				gVerts[i * 3 + 1] = b;
				gVerts[i * 3 + 2] = c;
				gMin = Vector3.Min( gMin, Vector3.Min( a, Vector3.Min( b, c ) ) );
				gMax = Vector3.Max( gMax, Vector3.Max( a, Vector3.Max( b, c ) ) );
			}
			glassBvh = new Bvh( gVerts );
		}
		Vector4 glassBoundsMin = glassTriCount > 0 ? new Vector4( gMin.x - 2f, gMin.y - 2f, gMin.z - 2f, 0f ) : default;
		Vector4 glassBoundsMax = glassTriCount > 0 ? new Vector4( gMax.x + 2f, gMax.y + 2f, gMax.z + 2f, 0f ) : default;

		Log.Info( $"[SoftRTBvh] {(cacheHit ? "Loaded cached" : "Built")} BVH for {primaryName}: {triCount:N0} tris ({blendTris:N0} blended, {skippedHelperTris:N0} helper skipped, {microCulledTris:N0} micro-culled, lodBias={lodBias}), {matCount} materials + {extraLayerCount} blend layers ({pendingBlits.Count} albedo + {pendingPbrBlits.Count} PBR tiles queued, {atlasW}x{atlasH} [{(atlasBytes.Length * 2) / (1024.0 * 1024.0):F1} MB], MaterialFile={mfCount}/{matCount} [complex={modeComplex} generic={modeGeneric} blend={modeBlend} foliage={modeFoliage}], alphaTest={alphaTestCount}, skipNonSolid={skipNonSolidCount}, maps: N={pbrNormalCount} RMA={pbrRmaCount} M={pbrMetalCount} R={pbrRoughCount} AO={pbrAoCount} E={pbrEmissiveCount}, {metallicCount} metallic, {emissiveCount} emissive, {waterCount} water planes, {glassTriCount} glass tris [{(glassBvh?.NodeCount ?? 0)} nodes]) in {sw.Elapsed.TotalMilliseconds:F0} ms" );
		for ( int i = 0; i < Math.Min( waterCount, 4 ); i++ )
		{
			var wb = waterBounds[i];
			Log.Info( $"[SoftRTBvh]   water[{i}]: XY=[{wb.MinX:F0}..{wb.MaxX:F0}, {wb.MinY:F0}..{wb.MaxY:F0}] Z={wb.MaxZ:F1}" );
		}
		var built = new SoftRTBvh( bvh, triCount, matTable, blendLayers, layerParams.ToArray(), matCount, waterTable, waterCount, glassBvh, glassTriCount, glassBoundsMin, glassBoundsMax, atlasBytes, pbrAtlasBytes, normalAtlasBytes, atlasW, atlasH, atlasGrid, tileSize, pendingBlits, pendingPbrBlits, primaryName );
		built.IsSceneBuilt = sceneItems is not null;
		built.SceneHash = sceneHash;
		return built;
	}

	// ---- Scene-only map support (no compiled world): static ModelRenderers / MeshComponents become the BVH ----

	/// <summary>True when this BVH was built from scene components instead of a compiled map world.</summary>
	public bool IsSceneBuilt { get; private set; }

	/// <summary>Hash of the static scene geometry this BVH was built from (scene-built BVHs rebuild when it changes).</summary>
	public ulong SceneHash { get; private set; }

	static readonly HashSet<Component> SceneStaticRenderers = new();

	/// <summary>True for renderers already baked into a scene-built BVH, so the dynamic TLAS skips them.</summary>
	public static bool IsInSceneBvh( Component c ) => SceneStaticRenderers.Contains( c );

	sealed class SceneItem
	{
		public NMatrix World;
		public string ModelPath;
		public Task<ModelFile> File;
		public Vertex[] Vertices;
		public uint[] Indices;
		public string Material;
	}

	static bool IsFileModel( Model m ) => !string.IsNullOrEmpty( m?.Name ) && m.Name.EndsWith( ".vmdl", StringComparison.OrdinalIgnoreCase );

	static bool IsSceneStatic( GameObject go )
	{
		if ( !go.IsValid() ) return false;
		if ( go.Tags.Has( "viewmodel" ) || go.Tags.Has( "player" ) ) return false;
		if ( go.GetComponentInParent<Rigidbody>( true ) is not null ) return false;
		if ( go.Components.GetInAncestorsOrSelf<CameraComponent>() is not null ) return false;
		return true;
	}

	static NMatrix ToMatrix( Transform tx )
	{
		var s = new System.Numerics.Vector3( tx.Scale.x, tx.Scale.y, tx.Scale.z );
		var q = new System.Numerics.Quaternion( tx.Rotation.x, tx.Rotation.y, tx.Rotation.z, tx.Rotation.w );
		return NMatrix.CreateScale( s ) * NMatrix.CreateFromQuaternion( q ) * NMatrix.CreateTranslation( tx.Position.x, tx.Position.y, tx.Position.z );
	}

	/// <summary>Cheap hash of the static scene geometry (renderer count + quantized transforms) for change detection.</summary>
	public static ulong ComputeSceneStaticHash( Scene scene )
	{
		ulong h = 14695981039346656037ul;
		if ( !scene.IsValid() ) return h;
		foreach ( var r in scene.GetAllComponents<ModelRenderer>() )
		{
			if ( !r.IsValid() || !r.Enabled || r is SkinnedModelRenderer || r.Model is null || r.Model.IsError ) continue;
			if ( !IsSceneStatic( r.GameObject ) ) continue;
			var p = r.WorldPosition;
			h = (h ^ (ulong)(long)(p.x * 0.5f)) * 1099511628211ul;
			h = (h ^ (ulong)(long)(p.y * 0.5f)) * 1099511628211ul;
			h = (h ^ (ulong)(long)(p.z * 0.5f)) * 1099511628211ul;
			h = (h ^ (ulong)(r.Model.Name?.GetHashCode() ?? 0)) * 1099511628211ul;
		}
		foreach ( var m in scene.GetAllComponents<MeshComponent>() )
		{
			if ( !m.IsValid() || !m.Enabled || m.Model is null ) continue;
			var p = m.WorldPosition;
			h = (h ^ (ulong)(long)(p.x * 0.5f)) * 1099511628211ul;
			h = (h ^ (ulong)(long)(p.y * 0.5f)) * 1099511628211ul;
			h = (h ^ (ulong)(long)(p.z * 0.5f)) * 1099511628211ul;
		}
		return h;
	}

	static List<SceneItem> CollectSceneStatics( Scene scene, out ulong hash )
	{
		var items = new List<SceneItem>( 256 );
		SceneStaticRenderers.Clear();
		var backend = Graphics.EarlyDeviceIfReady;
		const int MaxItems = 4096;
		const int MaxProceduralTris = 400_000;
		int proceduralTris = 0;

		foreach ( var r in scene.GetAllComponents<ModelRenderer>() )
		{
			if ( items.Count >= MaxItems ) break;
			if ( !r.IsValid() || !r.Enabled || r is SkinnedModelRenderer || r.Model is null || r.Model.IsError ) continue;
			if ( r.RenderType == ModelRenderer.ShadowRenderType.ShadowsOnly ) continue;
			if ( !IsSceneStatic( r.GameObject ) ) continue;
			if ( !IsFileModel( r.Model ) ) continue;
			var task = backend?.ReadModelAsync( r.Model.Name );
			if ( task is null ) continue;
			items.Add( new SceneItem { World = ToMatrix( r.WorldTransform ), ModelPath = r.Model.Name, File = task } );
			SceneStaticRenderers.Add( r );
		}

		foreach ( var m in scene.GetAllComponents<MeshComponent>() )
		{
			if ( items.Count >= MaxItems ) break;
			if ( !m.IsValid() || !m.Enabled || m.Model is null || m.Model.IsError ) continue;
			if ( !IsSceneStatic( m.GameObject ) ) continue;
			try
			{
				var verts = m.Model.GetVertices();
				var idx = m.Model.GetIndices();
				if ( verts is null || idx is null || idx.Length < 3 ) continue;
				if ( proceduralTris + idx.Length / 3 > MaxProceduralTris ) continue;
				proceduralTris += idx.Length / 3;
				var mats = m.Model.Materials;
				items.Add( new SceneItem { World = ToMatrix( m.WorldTransform ), Vertices = verts, Indices = idx, Material = mats.Length > 0 ? mats[0]?.Name : null } );
				SceneStaticRenderers.Add( m );
			}
			catch { /* model not readable yet */ }
		}

		hash = ComputeSceneStaticHash( scene );
		return items;
	}

	static Extraction ExtractSceneItems( List<SceneItem> items, int lodBias, CancellationToken ct )
	{
		var output = new Extraction();

		foreach ( var item in items )
		{
			ct.ThrowIfCancellationRequested();

			if ( item.File is not null )
			{
				ModelFile model = null;
				try { model = item.File.GetAwaiter().GetResult(); } catch { }
				if ( model is null ) continue;
				int maxLod = Math.Max( 0, model.LodCount - 1 );
				bool foliage = IsFoliagePath( item.ModelPath );
				int lod = Math.Min( maxLod, lodBias > 0 ? lodBias - 1 : 0 );
				AppendModel( output, model, item.World, lod, foliage ? 0.5f : 0.01f );
				continue;
			}

			if ( item.Vertices is null || item.Indices is null ) continue;
			uint matId = output.InternMaterial( item.Material );
			var verts = item.Vertices;
			var idx = item.Indices;
			for ( int i = 0; i + 2 < idx.Length; i += 3 )
			{
				int i0 = (int)idx[i], i1 = (int)idx[i + 1], i2 = (int)idx[i + 2];
				if ( i0 >= verts.Length || i1 >= verts.Length || i2 >= verts.Length ) continue;
				var p0 = System.Numerics.Vector3.Transform( new System.Numerics.Vector3( verts[i0].Position.x, verts[i0].Position.y, verts[i0].Position.z ), item.World );
				var p1 = System.Numerics.Vector3.Transform( new System.Numerics.Vector3( verts[i1].Position.x, verts[i1].Position.y, verts[i1].Position.z ), item.World );
				var p2 = System.Numerics.Vector3.Transform( new System.Numerics.Vector3( verts[i2].Position.x, verts[i2].Position.y, verts[i2].Position.z ), item.World );
				var a = new Vector3( p0.X, p0.Y, p0.Z );
				var b = new Vector3( p1.X, p1.Y, p1.Z );
				var c = new Vector3( p2.X, p2.Y, p2.Z );
				if ( Vector3.Cross( b - a, c - a ).LengthSquared < 0.01f ) { output.MicroCulledTris++; continue; }
				var uv0 = new Vector2( verts[i0].TexCoord0.x, verts[i0].TexCoord0.y );
				var uv1 = new Vector2( verts[i1].TexCoord0.x, verts[i1].TexCoord0.y );
				var uv2 = new Vector2( verts[i2].TexCoord0.x, verts[i2].TexCoord0.y );
				float baseU = MathF.Floor( MathF.Min( uv0.x, MathF.Min( uv1.x, uv2.x ) ) );
				float baseV = MathF.Floor( MathF.Min( uv0.y, MathF.Min( uv1.y, uv2.y ) ) );
				output.Vertices.Add( a );
				output.Vertices.Add( b );
				output.Vertices.Add( c );
				output.TriMaterial.Add( matId );
				output.TriUvs.Add( new Bvh.TriUv
				{
					Uv0 = PackHalf2( uv0.x - baseU, uv0.y - baseV ),
					Uv1 = PackHalf2( uv1.x - baseU, uv1.y - baseV ),
					Uv2 = PackHalf2( uv2.x - baseU, uv2.y - baseV )
				} );
				output.TriBlends.Add( default );
				var faceN = Vector3.Cross( b - a, c - a ).Normal;
				output.TriNormals.Add( new Bvh.TriNormal
				{
					N0 = PackNormalHalf2( ValidOrFaceNormal( TransformSceneNormal( verts[i0].Normal, item.World ), faceN ) ),
					N1 = PackNormalHalf2( ValidOrFaceNormal( TransformSceneNormal( verts[i1].Normal, item.World ), faceN ) ),
					N2 = PackNormalHalf2( ValidOrFaceNormal( TransformSceneNormal( verts[i2].Normal, item.World ), faceN ) )
				} );
			}
		}

		return output;
	}

	const uint CacheMagic = 0x31485642u; // "BVH1"
	const int CacheVersion = 5;

	sealed class LoadedCache
	{
		public Bvh Bvh;
		public int TriCount, BlendTris, SkippedHelperTris, MicroCulledTris;
		public List<string> Materials;
		public List<WaterSlab> WaterBounds;
		public List<Vector4> GlassTris;
	}

	static string GetCachePath( SceneMap[] maps, string primaryName, int lodBias )
	{
		try
		{
			ulong hash = 14695981039346656037ul;
			hash = (hash ^ (ulong)maps.Length) * 1099511628211ul;
			hash = (hash ^ (ulong)lodBias) * 1099511628211ul;
			foreach ( var m in maps )
			{
				var nodes = m.Geometry?.World?.Nodes;
				if ( nodes is null ) continue;
				hash = (hash ^ (ulong)nodes.Count) * 1099511628211ul;
				foreach ( var n in nodes )
				{
					hash = (hash ^ (ulong)n.SceneObjects.Count) * 1099511628211ul;
					hash = (hash ^ (ulong)n.Aggregates.Count) * 1099511628211ul;
				}
			}
			var safe = string.Concat( primaryName.Select( ch => char.IsLetterOrDigit( ch ) || ch == '_' || ch == '-' ? ch : '_' ) );
			if ( safe.Length > 48 ) safe = safe[..48];
			var dir = Path.Combine( Environment.GetFolderPath( Environment.SpecialFolder.LocalApplicationData ), "sbox-softrt-cache" );
			Directory.CreateDirectory( dir );
			return Path.Combine( dir, $"{safe}_lod{lodBias}_{hash:X16}.srtbvh" );
		}
		catch
		{
			return null;
		}
	}

	static LoadedCache TryLoadBvhCache( string path )
	{
		try
		{
			using var fs = new FileStream( path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20 );
			using var r = new BinaryReader( fs );
			if ( r.ReadUInt32() != CacheMagic || r.ReadInt32() != CacheVersion )
				return null;
			int triCount = r.ReadInt32();
			int blendTris = r.ReadInt32();
			int skippedHelper = r.ReadInt32();
			int microCulled = r.ReadInt32();
			int matCount = r.ReadInt32();
			if ( matCount < 0 || matCount > 65536 ) return null;
			var mats = new List<string>( matCount );
			for ( int i = 0; i < matCount; i++ ) mats.Add( r.ReadString() );
			int waterCount = r.ReadInt32();
			if ( waterCount < 0 || waterCount > 256 ) return null;
			var water = new List<WaterSlab>( waterCount );
			for ( int i = 0; i < waterCount; i++ )
				water.Add( new WaterSlab { MinX = r.ReadSingle(), MinY = r.ReadSingle(), MaxX = r.ReadSingle(), MaxY = r.ReadSingle(), MaxZ = r.ReadSingle() } );
			int glassCount = r.ReadInt32();
			if ( glassCount < 0 || glassCount > 4096 * 3 ) return null;
			var glass = new List<Vector4>( glassCount );
			for ( int i = 0; i < glassCount; i++ )
				glass.Add( new Vector4( r.ReadSingle(), r.ReadSingle(), r.ReadSingle(), r.ReadSingle() ) );
			var bvh = Bvh.ReadFrom( r );
			if ( bvh is null ) return null;
			return new LoadedCache { Bvh = bvh, TriCount = triCount, BlendTris = blendTris, SkippedHelperTris = skippedHelper, MicroCulledTris = microCulled, Materials = mats, WaterBounds = water, GlassTris = glass };
		}
		catch
		{
			return null;
		}
	}

	static void SaveBvhCache( string path, Bvh bvh, int triCount, int blendTris, int skippedHelper, int microCulled, List<string> mats, List<WaterSlab> water, List<Vector4> glass )
	{
		var tmp = path + ".tmp";
		try
		{
			using ( var fs = new FileStream( tmp, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20 ) )
			using ( var w = new BinaryWriter( fs ) )
			{
				w.Write( CacheMagic );
				w.Write( CacheVersion );
				w.Write( triCount );
				w.Write( blendTris );
				w.Write( skippedHelper );
				w.Write( microCulled );
				w.Write( mats.Count );
				for ( int i = 0; i < mats.Count; i++ ) w.Write( mats[i] ?? "" );
				w.Write( water.Count );
				for ( int i = 0; i < water.Count; i++ )
				{
					var wb = water[i];
					w.Write( wb.MinX ); w.Write( wb.MinY ); w.Write( wb.MaxX ); w.Write( wb.MaxY ); w.Write( wb.MaxZ );
				}
				w.Write( glass.Count );
				for ( int i = 0; i < glass.Count; i++ )
				{
					var g = glass[i];
					w.Write( g.x ); w.Write( g.y ); w.Write( g.z ); w.Write( g.w );
				}
				bvh.WriteTo( w );
			}
			File.Move( tmp, path, true );
			Log.Info( $"[SoftRTBvh] Saved BVH disk cache: {Path.GetFileName( path )}" );
		}
		catch ( Exception ex )
		{
			try { if ( File.Exists( tmp ) ) File.Delete( tmp ); } catch { }
			Log.Warning( $"[SoftRTBvh] Failed saving BVH cache: {ex.Message}" );
		}
	}

	struct WaterSlab
	{
		public float MinX, MinY, MaxX, MaxY, MaxZ;
	}

	sealed class Extraction
	{
		public readonly List<Vector3> Vertices = new();
		public readonly List<uint> TriMaterial = new();
		public readonly List<Bvh.TriUv> TriUvs = new();
		public readonly List<Bvh.TriBlend> TriBlends = new();
		public readonly List<Bvh.TriNormal> TriNormals = new();
		public readonly List<string> Materials = new();
		public readonly Dictionary<string, uint> MaterialIndex = new( StringComparer.OrdinalIgnoreCase );
		public readonly List<WaterSlab> WaterBounds = new();
		public readonly List<Vector4> GlassTris = new();
		public int SkippedHelperTris;
		public int MicroCulledTris;
		public int BlendTris;

		public void AddWaterPoint( float x, float y, float z )
		{
			for ( int i = 0; i < WaterBounds.Count; i++ )
			{
				var wb = WaterBounds[i];
				if ( MathF.Abs( wb.MaxZ - z ) <= 12.0f && x >= wb.MinX - 128f && x <= wb.MaxX + 128f && y >= wb.MinY - 128f && y <= wb.MaxY + 128f )
				{
					wb.MinX = MathF.Min( wb.MinX, x );
					wb.MinY = MathF.Min( wb.MinY, y );
					wb.MaxX = MathF.Max( wb.MaxX, x );
					wb.MaxY = MathF.Max( wb.MaxY, y );
					wb.MaxZ = MathF.Max( wb.MaxZ, z );
					WaterBounds[i] = wb;
					return;
				}
			}
			if ( WaterBounds.Count < 32 )
				WaterBounds.Add( new WaterSlab { MinX = x, MinY = y, MaxX = x, MaxY = y, MaxZ = z } );
		}

		public uint InternMaterial( string path )
		{
			var key = path ?? "";
			if ( MaterialIndex.TryGetValue( key, out var idx ) ) return idx;
			idx = (uint)Materials.Count;
			Materials.Add( key );
			MaterialIndex[key] = idx;
			return idx;
		}
	}

	static bool ShouldSkipMaterial( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		return p.Contains( "toolsskybox" )
			|| p.Contains( "toolsnodraw" )
			|| p.Contains( "toolsclip" )
			|| p.Contains( "toolsplayerclip" )
			|| p.Contains( "toolstrigger" )
			|| p.Contains( "toolsinvisible" )
			|| p.Contains( "toolsblocklight" )
			|| p.Contains( "toolshint" )
			|| p.Contains( "toolsskip" )
			|| p.Contains( "toolsareaportal" )
			|| p.Contains( "toolsoccluder" )
			|| p.Contains( "skybox/" )
			|| p.Contains( "/sky_" )
			|| IsWaterMaterial( path )
			|| p.Contains( "glass" )
			|| p.Contains( "window" )
			|| p.Contains( "decal" );
	}

	static Extraction ExtractMaps( SceneMap[] maps, int lodBias, CancellationToken ct )
	{
		var output = new Extraction();
		var modelCache = new Dictionary<string, ModelFile>( StringComparer.OrdinalIgnoreCase );

		foreach ( var sceneMap in maps )
		{
			ct.ThrowIfCancellationRequested();
			var geo = sceneMap.Geometry;
			if ( geo?.World?.Nodes is null ) continue;

			var origin = NMatrix.CreateTranslation( geo.Origin.x, geo.Origin.y, geo.Origin.z );

			ModelFile ReadCached( string path )
			{
				if ( string.IsNullOrEmpty( path ) ) return null;
				if ( modelCache.TryGetValue( path, out var cached ) ) return cached;
				ModelFile loaded = null;
				try { loaded = geo.ReadModel( path ); }
				catch { /* missing/unreadable model */ }
				modelCache[path] = loaded;
				return loaded;
			}

			foreach ( var node in geo.World.Nodes )
			{
				foreach ( var obj in node.SceneObjects )
				{
					ct.ThrowIfCancellationRequested();
					if ( (obj.Flags & ObjectTypeFlags.Decal) != 0 ) continue;
					var model = ReadCached( obj.Model );
					if ( model is null ) continue;
					var world = obj.Transform * origin;
					var isFoliage = IsFoliagePath( obj.Model );
					// Avoid forcing lodBias+1 on foliage: Source 2 LOD2 bushes collapse into giant flat cards that cast triangular artifacts.
					int maxLod = Math.Max( 0, model.LodCount - 1 );
					int lod = Math.Min( maxLod, lodBias );
					float minAreaSq = isFoliage ? 0.5f : (lodBias > 0 ? 0.25f : 0.01f);
					AppendModel( output, model, world, lod, minAreaSq );
				}

				foreach ( var agg in node.Aggregates )
				{
					ct.ThrowIfCancellationRequested();
					var model = ReadCached( agg.Model );
					if ( model is null ) continue;
					var isFoliage = IsFoliagePath( agg.Model );
					int maxLod = Math.Max( 0, model.LodCount - 1 );
					int lod = isFoliage ? Math.Min( maxLod, lodBias ) : 0;
					float minAreaSq = isFoliage ? 0.5f : 0.01f;
					AppendModel( output, model, origin, lod, minAreaSq );
				}
			}
		}

		return output;
	}

	static bool IsWaterMaterial( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		if ( p.Contains( "waterproof" ) || p.Contains( "drain" ) || p.Contains( "pipe" )
			|| p.Contains( "bottle" ) || p.Contains( "tank" ) || p.Contains( "pump" )
			|| p.Contains( "hydrant" ) || p.Contains( "decal" ) || p.Contains( "stain" )
			|| p.Contains( "sand" ) || p.Contains( "mud" ) || p.Contains( "tower" )
			|| p.Contains( "sign" ) || p.Contains( "wood" ) || p.Contains( "concrete" ) )
			return false;
		return p.Contains( "water" ) || p.Contains( "liquid" );
	}

	static bool IsMirrorOrPolished( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		return p.Contains( "chrome" ) || p.Contains( "mirror" ) || p.Contains( "stainless" )
			|| p.Contains( "polished" ) || p.Contains( "marble" ) || p.Contains( "gloss" )
			|| p.Contains( "wet" );
	}

	static bool IsPaintedOrRoughMetal( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		return p.Contains( "corrugated" ) || p.Contains( "sheetmetal" ) || p.Contains( "siding" )
			|| p.Contains( "rust" ) || p.Contains( "weathered" ) || p.Contains( "paint" )
			|| p.Contains( "grate" ) || p.Contains( "galvanized" ) || p.Contains( "trim" )
			|| p.Contains( "door" ) || p.Contains( "shutter" ) || p.Contains( "panel" );
	}

	static bool IsExplicitlyMatte( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		bool hasGloss = p.Contains( "polished" ) || p.Contains( "wet" ) || p.Contains( "gloss" )
			|| p.Contains( "tile" ) || p.Contains( "marble" ) || p.Contains( "ceramic" )
			|| p.Contains( "chrome" ) || p.Contains( "mirror" ) || p.Contains( "metal" )
			|| p.Contains( "steel" ) || p.Contains( "iron" ) || p.Contains( "copper" )
			|| p.Contains( "brass" ) || p.Contains( "gold" ) || p.Contains( "aluminum" );
		if ( hasGloss ) return false;
		return p.Contains( "concrete" ) || p.Contains( "brick" ) || p.Contains( "plaster" )
			|| p.Contains( "wood" ) || p.Contains( "plank" ) || p.Contains( "dirt" )
			|| p.Contains( "soil" ) || p.Contains( "sand" ) || p.Contains( "grass" )
			|| p.Contains( "foliage" ) || p.Contains( "leaf" ) || p.Contains( "tree" )
			|| p.Contains( "asphalt" ) || p.Contains( "stone" ) || p.Contains( "stucco" )
			|| p.Contains( "drywall" ) || p.Contains( "carpet" ) || p.Contains( "fabric" )
			|| p.Contains( "ceiling" ) || p.Contains( "wall" );
	}

	static bool IsFoliagePath( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		return p.Contains( "tree" ) || p.Contains( "bush" ) || p.Contains( "foliage" )
			|| p.Contains( "grass" ) || p.Contains( "leaf" ) || p.Contains( "hedge" )
			|| p.Contains( "fern" ) || p.Contains( "plant" ) || p.Contains( "vine" )
			|| p.Contains( "shrub" ) || p.Contains( "weed" );
	}

	static bool IsGlassMaterial( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		if ( p.Contains( "frame" ) || p.Contains( "trim" ) || p.Contains( "sill" ) || p.Contains( "wood" ) || p.Contains( "metal" ) || p.Contains( "concrete" ) )
			return false;
		return p.Contains( "glass" ) || p.Contains( "window" );
	}

	static void AppendModel( Extraction output, ModelFile file, NMatrix world, int targetLod, float minAreaSq )
	{
		// Fall back to LOD 0 if a mesh has no draw entries at targetLod.
		int chosenLod = targetLod;
		bool anyAtLod = false;
		for ( int m = 0; m < file.Meshes.Count; m++ )
		{
			if ( file.DrawsAtLod( m, chosenLod ) ) { anyAtLod = true; break; }
		}
		if ( !anyAtLod ) chosenLod = 0;

		for ( int m = 0; m < file.Meshes.Count; m++ )
		{
			if ( !file.DrawsAtLod( m, chosenLod ) ) continue;
			var mesh = file.Meshes[m];
			foreach ( var call in mesh.DrawCalls )
			{
				if ( call.Primitive != PrimitiveKind.Triangles || call.IndexCount < 3 || call.VertexBuffers.Count == 0 )
					continue;

				var matPath = file.MaterialFor( call.Material, 0 );
				if ( ShouldSkipMaterial( matPath ) )
				{
					output.SkippedHelperTris += call.IndexCount / 3;
					if ( IsWaterMaterial( matPath ) )
					{
						var (wvbIndex, wvbOffset) = call.VertexBuffers[0];
						var (wibIndex, wibOffset) = call.IndexBuffer;
						if ( wvbIndex < mesh.VertexBuffers.Count && wibIndex < mesh.IndexBuffers.Count )
						{
							var wverts = mesh.VertexBuffers[wvbIndex];
							var windices = mesh.IndexBuffers[wibIndex];
							if ( wverts.Find( "POSITION" ) is { } wpos )
							{
								var wstride = Math.Max( wverts.Stride, 1 );
								var wfirst = wvbOffset / wstride + call.BaseVertex;
								var wsize = Math.Max( windices.Size, 1 );
								var wdata = windices.Data;
								int step = Math.Max( 1, (call.IndexCount / 3 / 64) * 3 );
								for ( int i = 0; i < call.IndexCount; i += Math.Max( 1, step ) )
								{
									var at = wibOffset + (call.StartIndex + i) * wsize;
									var idx = wsize == 2 ? BitConverter.ToUInt16( wdata, at ) : (int)BitConverter.ToUInt32( wdata, at );
									var p = wverts.Read( wpos, wfirst + idx );
									var wp = System.Numerics.Vector3.Transform( new System.Numerics.Vector3( p.X, p.Y, p.Z ), world );
									output.AddWaterPoint( wp.X, wp.Y, wp.Z );
								}
							}
						}
					}
					else if ( IsGlassMaterial( matPath ) && output.GlassTris.Count < 4096 * 3 )
					{
						var (gvbIndex, gvbOffset) = call.VertexBuffers[0];
						var (gibIndex, gibOffset) = call.IndexBuffer;
						if ( gvbIndex < mesh.VertexBuffers.Count && gibIndex < mesh.IndexBuffers.Count )
						{
							var gverts = mesh.VertexBuffers[gvbIndex];
							var gindices = mesh.IndexBuffers[gibIndex];
							if ( gverts.Find( "POSITION" ) is { } gpos )
							{
								var gstride = Math.Max( gverts.Stride, 1 );
								var gfirst = gvbOffset / gstride + call.BaseVertex;
								var gsize = Math.Max( gindices.Size, 1 );
								var gdata = gindices.Data;
								for ( int i = 0; i + 2 < call.IndexCount && output.GlassTris.Count < 4096 * 3; i += 3 )
								{
									Vector3 ga = default, gb = default, gc = default;
									for ( int k = 0; k < 3; k++ )
									{
										var at = gibOffset + (call.StartIndex + i + k) * gsize;
										var idx = gsize == 2 ? BitConverter.ToUInt16( gdata, at ) : (int)BitConverter.ToUInt32( gdata, at );
										var p = gverts.Read( gpos, gfirst + idx );
										var wp = System.Numerics.Vector3.Transform( new System.Numerics.Vector3( p.X, p.Y, p.Z ), world );
										var gv = new Vector3( wp.X, wp.Y, wp.Z );
										if ( k == 0 ) ga = gv; else if ( k == 1 ) gb = gv; else gc = gv;
									}
									var gab = gb - ga;
									var gac = gc - ga;
									if ( Vector3.Cross( gab, gac ).LengthSquared < 16.0f ) continue;
									output.GlassTris.Add( new Vector4( ga.x, ga.y, ga.z, 0f ) );
									output.GlassTris.Add( new Vector4( gab.x, gab.y, gab.z, 0f ) );
									output.GlassTris.Add( new Vector4( gac.x, gac.y, gac.z, 0f ) );
								}
							}
						}
					}
					continue;
				}

				var (vbIndex, vbOffset) = call.VertexBuffers[0];
				var (ibIndex, ibOffset) = call.IndexBuffer;
				if ( vbIndex >= mesh.VertexBuffers.Count || ibIndex >= mesh.IndexBuffers.Count )
					continue;

				var vertices = mesh.VertexBuffers[vbIndex];
				var indices = mesh.IndexBuffers[ibIndex];
				if ( vertices.Find( "POSITION" ) is not { } position )
					continue;

				var matId = output.InternMaterial( matPath );
				var stride = Math.Max( vertices.Stride, 1 );
				var firstVertex = vbOffset / stride + call.BaseVertex;
				var size = Math.Max( indices.Size, 1 );
				var data = indices.Data;

				// Locate TEXCOORD0 and TEXCOORD4 (VertexPaintBlendParams: B/C/D layer blend weights) across all vertex streams.
				VertexField? texField = null;
				MeshVertexBuffer texVerts = null;
				int texFirstVertex = 0;
				VertexField? blendField = null;
				MeshVertexBuffer blendVerts = null;
				int blendFirstVertex = 0;
				VertexField? normField = null;
				MeshVertexBuffer normVerts = null;
				int normFirstVertex = 0;
				for ( int s = 0; s < call.VertexBuffers.Count; s++ )
				{
					var (uvbIdx, uvbOff) = call.VertexBuffers[s];
					if ( uvbIdx >= mesh.VertexBuffers.Count ) continue;
					var vb = mesh.VertexBuffers[uvbIdx];
					int firstV = uvbOff / Math.Max( vb.Stride, 1 ) + call.BaseVertex;
					if ( texVerts is null && vb.Find( "TEXCOORD", 0 ) is { } tf )
					{
						texField = tf;
						texVerts = vb;
						texFirstVertex = firstV;
					}
					if ( blendVerts is null && vb.Find( "TEXCOORD", 4 ) is { } bf )
					{
						blendField = bf;
						blendVerts = vb;
						blendFirstVertex = firstV;
					}
					if ( normVerts is null && vb.Find( "NORMAL" ) is { } nf )
					{
						normField = nf;
						normVerts = vb;
						normFirstVertex = firstV;
					}
				}

				for ( int i = 0; i + 2 < call.IndexCount; i += 3 )
				{
					Vector3 a = default, b = default, c = default;
					Vector2 uv0 = default, uv1 = default, uv2 = default;
					uint bl0 = 0, bl1 = 0, bl2 = 0;
					bool anyBlend = false;
					System.Numerics.Vector3? vn0 = null, vn1 = null, vn2 = null;
					for ( int k = 0; k < 3; k++ )
					{
						var at = ibOffset + (call.StartIndex + i + k) * size;
						var index = size == 2 ? BitConverter.ToUInt16( data, at ) : (int)BitConverter.ToUInt32( data, at );
						var p = vertices.Read( position, firstVertex + index );
						var wp = System.Numerics.Vector3.Transform( new System.Numerics.Vector3( p.X, p.Y, p.Z ), world );
						var v = new Vector3( wp.X, wp.Y, wp.Z );
						if ( k == 0 ) a = v;
						else if ( k == 1 ) b = v;
						else c = v;

						if ( texVerts is not null && texField is { } tf )
						{
							var tv = texVerts.Read( tf, texFirstVertex + index );
							float u = float.IsFinite( tv.X ) ? tv.X : 0f;
							float vv = float.IsFinite( tv.Y ) ? tv.Y : 0f;
							var uv = new Vector2( u, vv );
							if ( k == 0 ) uv0 = uv;
							else if ( k == 1 ) uv1 = uv;
							else uv2 = uv;
						}

						if ( blendVerts is not null && blendField is { } bf )
						{
							var bv = blendVerts.Read( bf, blendFirstVertex + index );
							uint packed = PackRgb8( bv.X, bv.Y, bv.Z );
							if ( packed != 0 ) anyBlend = true;
							if ( k == 0 ) bl0 = packed;
							else if ( k == 1 ) bl1 = packed;
							else bl2 = packed;
						}

						if ( normVerts is not null && normField is { } nfd )
						{
							// Uniform-scale instance rotation of the object-space vertex normal (map/prop instances).
							var wn = System.Numerics.Vector3.TransformNormal( ReadVertexNormal( normVerts, nfd, normFirstVertex + index ), world );
							if ( k == 0 ) vn0 = wn;
							else if ( k == 1 ) vn1 = wn;
							else vn2 = wn;
						}
					}

					// Cull degenerate slivers and sub-pixel micro-triangles (bolts, rivets, thin grass blades).
					if ( Vector3.Cross( b - a, c - a ).LengthSquared < minAreaSq )
					{
						output.MicroCulledTris++;
						continue;
					}

					// Rebase UVs to near [0, 1] per triangle so half-float storage keeps full sub-pixel precision on huge tiled walls.
					float baseU = MathF.Floor( MathF.Min( uv0.x, MathF.Min( uv1.x, uv2.x ) ) );
					float baseV = MathF.Floor( MathF.Min( uv0.y, MathF.Min( uv1.y, uv2.y ) ) );
					output.Vertices.Add( a );
					output.Vertices.Add( b );
					output.Vertices.Add( c );
					output.TriMaterial.Add( matId );
					output.TriUvs.Add( new Bvh.TriUv
					{
						Uv0 = PackHalf2( uv0.x - baseU, uv0.y - baseV ),
						Uv1 = PackHalf2( uv1.x - baseU, uv1.y - baseV ),
						Uv2 = PackHalf2( uv2.x - baseU, uv2.y - baseV )
					} );
					output.TriBlends.Add( new Bvh.TriBlend { B0 = bl0, B1 = bl1, B2 = bl2 } );
					var faceN = Vector3.Cross( b - a, c - a ).Normal;
					output.TriNormals.Add( new Bvh.TriNormal
					{
						N0 = PackNormalHalf2( ValidOrFaceNormal( vn0, faceN ) ),
						N1 = PackNormalHalf2( ValidOrFaceNormal( vn1, faceN ) ),
						N2 = PackNormalHalf2( ValidOrFaceNormal( vn2, faceN ) )
					} );
					if ( anyBlend ) output.BlendTris++;
				}
			}
		}
	}

	static uint PackHalf2( float x, float y )
	{
		uint lo = BitConverter.HalfToUInt16Bits( (Half)Math.Clamp( x, -512f, 512f ) );
		uint hi = BitConverter.HalfToUInt16Bits( (Half)Math.Clamp( y, -512f, 512f ) );
		return lo | (hi << 16);
	}

	static uint PackRgb8( float r, float g, float b )
	{
		uint br = (uint)Math.Clamp( (int)((float.IsFinite( r ) ? r : 0f) * 255f + 0.5f), 0, 255 );
		uint bg = (uint)Math.Clamp( (int)((float.IsFinite( g ) ? g : 0f) * 255f + 0.5f), 0, 255 );
		uint bb = (uint)Math.Clamp( (int)((float.IsFinite( b ) ? b : 0f) * 255f + 0.5f), 0, 255 );
		return br | (bg << 8) | (bb << 16);
	}

	/// <summary>
	/// Reads one vertex's object-space normal from a Source 2 vertex buffer, decoding the packed tangent-frame
	/// formats (<c>PackNormalTangent_OctDiamond</c>, <c>PackNormal_UBYTE4</c>) that <c>VertexField.Read</c> can't.
	/// Zero when the format isn't decodable here, so the caller falls back to the triangle's face normal.
	/// </summary>
	static System.Numerics.Vector3 ReadVertexNormal( MeshVertexBuffer verts, VertexField field, int vertex )
	{
		var at = vertex * verts.Stride + field.Offset;
		switch ( field.Format )
		{
			case ColorFormat.R10G10B10A2_UNORM:
				return TangentFrame.UnpackOctDiamond( BitConverter.ToUInt32( verts.Data, at ) ).Normal;
			case ColorFormat.R8G8B8A8_UNORM:
				return TangentFrame.UnpackLegacy( BitConverter.ToUInt32( verts.Data, at ) ).Normal;
			case ColorFormat.R32_UINT:
				return TangentFrame.UnpackOctAngle( BitConverter.ToUInt32( verts.Data, at ) ).Normal;
			default:
				var v = verts.Read( field, vertex );
				return new System.Numerics.Vector3( v.X, v.Y, v.Z );
		}
	}

	/// <summary>A scene mesh vertex normal rotated into world space, or null when the mesh left it zero.</summary>
	static System.Numerics.Vector3? TransformSceneNormal( Vector3 n, NMatrix world )
	{
		if ( n.LengthSquared < 1e-8f ) return null;
		return System.Numerics.Vector3.TransformNormal( new System.Numerics.Vector3( n.x, n.y, n.z ), world );
	}

	/// <summary>Normalizes a transformed vertex normal, or substitutes the triangle's face normal when it's absent or degenerate.</summary>
	static Vector3 ValidOrFaceNormal( System.Numerics.Vector3? n, Vector3 fallback )
	{
		if ( n is { } v && v.X * v.X + v.Y * v.Y + v.Z * v.Z > 1e-8f )
		{
			var l = MathF.Sqrt( v.X * v.X + v.Y * v.Y + v.Z * v.Z );
			return new Vector3( v.X / l, v.Y / l, v.Z / l );
		}
		return fallback;
	}

	/// <summary>Packs a unit normal as a signed octahedral pair of halfs, decoded by SoftRtDecodeOctSigned in shaders.</summary>
	static uint PackNormalHalf2( Vector3 n )
	{
		n = n.Normal;
		var inverse = 1f / MathF.Max( MathF.Abs( n.x ) + MathF.Abs( n.y ) + MathF.Abs( n.z ), 1e-6f );
		var ox = n.x * inverse;
		var oy = n.y * inverse;
		if ( n.z < 0 )
		{
			var wrapX = ( 1f - MathF.Abs( oy ) ) * ( ox >= 0 ? 1f : -1f );
			var wrapY = ( 1f - MathF.Abs( ox ) ) * ( oy >= 0 ? 1f : -1f );
			ox = wrapX;
			oy = wrapY;
		}
		return PackHalf2( ox, oy );
	}

	static readonly string[] ColorTextureNames =
	[
		"g_tColor", "g_tColorA", "g_tColor1", "g_tAlbedo", "Color", "ColorTexture"
	];

	static Texture FindColorTexture( Material mat )
	{
		for ( int i = 0; i < ColorTextureNames.Length; i++ )
		{
			var t = mat.GetTexture( ColorTextureNames[i] );
			if ( t is { IsError: false, Width: > 0, Height: > 0 } )
				return t;
		}
		return null;
	}

	struct MaterialStats
	{
		public bool HasFile, HasNormal, HasRma, HasMetal, HasRough, HasAo, HasEmissive;
	}

	static Texture MakeMaterialOriginTex( BorealisVulkanRenderBackend backend, string path, ReadOnlySpan<string> candidates, int slot, string tag )
	{
		if ( backend?.FindMaterialColorParameter( path, candidates ) is not { } param )
			return null;
		var tex = Texture.FromDescription( $"softrt_pbr_{slot}_{tag}", Guid.Empty, false );
		Texture.MaterialOrigins.AddOrUpdate( tex, new Texture.MaterialOrigin( path, param ) );
		return tex;
	}

	static float ReadFloat( Borealis.Source2.Materials.MaterialFile f, string key, float fallback )
	{
		if ( f is null ) return fallback;
		if ( f.Floats is not null && f.Floats.TryGetValue( key, out var fv ) && float.IsFinite( fv ) ) return fv;
		if ( f.Ints is not null && f.Ints.TryGetValue( key, out var iv ) ) return iv;
		if ( f.Vectors is not null && f.Vectors.TryGetValue( key, out var vv ) && vv is { Length: > 0 } && float.IsFinite( vv[0] ) ) return vv[0];
		return fallback;
	}

	static int ReadInt( Borealis.Source2.Materials.MaterialFile f, string key, int fallback )
	{
		if ( f is null ) return fallback;
		if ( f.Ints is not null && f.Ints.TryGetValue( key, out var iv ) ) return iv;
		if ( f.Floats is not null && f.Floats.TryGetValue( key, out var fv ) && float.IsFinite( fv ) ) return (int)fv;
		return fallback;
	}

	static Vector3 ReadVec3( Borealis.Source2.Materials.MaterialFile f, string key, Vector3 fallback )
	{
		if ( f?.Vectors is not null && f.Vectors.TryGetValue( key, out var v ) && v is { Length: >= 3 } && float.IsFinite( v[0] ) && float.IsFinite( v[1] ) && float.IsFinite( v[2] ) )
			return new Vector3( v[0], v[1], v[2] );
		return fallback;
	}

	static bool IsEmissiveMaterialName( string path )
	{
		if ( string.IsNullOrEmpty( path ) ) return false;
		var p = path.ToLowerInvariant();
		return p.Contains( "emissive" ) || p.Contains( "neon" ) || p.Contains( "lamp" )
			|| p.Contains( "bulb" ) || p.Contains( "fluorescent" ) || p.Contains( "light_fixture" )
			|| p.Contains( "exit_sign" ) || p.Contains( "sconce" ) || p.Contains( "lantern" )
			|| p.Contains( "beacon" ) || p.Contains( "fire" ) || p.Contains( "flame" )
			|| p.Contains( "lava" ) || p.Contains( "magma" ) || p.Contains( "ember" )
			|| p.Contains( "torch" ) || p.Contains( "campfire" ) || p.Contains( "candle" )
			|| p.Contains( "spark" ) || p.Contains( "laser" ) || p.Contains( "plasma" )
			|| p.Contains( "hologram" ) || p.Contains( "glow" ) || p.Contains( "led" )
			|| p.Contains( "screen" ) || p.Contains( "monitor" );
	}

	/// <summary>
	/// Fast zero-readback PBR/emissive summary for dynamic <see cref="Model"/> proxies (off-screen entity reflections
	/// and player clothing colors). Uses compiled MaterialFile scalars + tint without calling Texture.GetPixels.
	/// </summary>
	public static bool TrySampleModelProxyMaterial( Model model, Color tint, out Vector3 linAlbedo, out float roughness, out float metallic, out float emissive )
	{
		linAlbedo = new Vector3( 0.42f, 0.42f, 0.42f );
		roughness = 0.65f;
		metallic = 0.0f;
		emissive = 0.0f;
		if ( model is null || model.IsError )
			return false;

		var tintLin = tint.ToLinear();
		var tintVec = new Vector3( Math.Clamp( tintLin.r, 0.02f, 2f ), Math.Clamp( tintLin.g, 0.02f, 2f ), Math.Clamp( tintLin.b, 0.02f, 2f ) );
		var backend = Graphics.EarlyDeviceIfReady;

		try
		{
			var mats = model.Materials;
			if ( mats.Length == 0 )
			{
				var h = HeuristicMaterial( model.Name ?? "" );
				linAlbedo = new Vector3( h.AlbedoRough.x, h.AlbedoRough.y, h.AlbedoRough.z ) * tintVec;
				roughness = h.AlbedoRough.w;
				metallic = h.MetalEmissive.x;
				emissive = h.MetalEmissive.y;
				return true;
			}

			Vector3 colSum = default;
			float rSum = 0, mSum = 0, eMax = 0;
			int count = 0;
			int limit = Math.Min( mats.Length, 4 );
			for ( int i = 0; i < limit; i++ )
			{
				var mat = mats[i];
				if ( mat is null ) continue;
				var path = mat.Name ?? "";
				var h = HeuristicMaterial( path );
				var c = new Vector3( h.AlbedoRough.x, h.AlbedoRough.y, h.AlbedoRough.z );
				float r = h.AlbedoRough.w;
				float m = h.MetalEmissive.x;
				float e = h.MetalEmissive.y;

				var mf = !string.IsNullOrEmpty( path ) ? backend?.GetMaterialFile( path ) : null;
				if ( mf is not null )
				{
					var cTint = ReadVec3( mf, "g_vColorTint", Vector3.One );
					var cLin = new Color( Math.Clamp( cTint.x, 0f, 1f ), Math.Clamp( cTint.y, 0f, 1f ), Math.Clamp( cTint.z, 0f, 1f ) ).ToLinear();
					// Only multiply by color tint when it is meaningfully colored (not default white).
					if ( cLin.r < 0.96f || cLin.g < 0.96f || cLin.b < 0.96f )
						c = new Vector3( MathF.Max( cLin.r, 0.03f ), MathF.Max( cLin.g, 0.03f ), MathF.Max( cLin.b, 0.03f ) );

					float mScalar = ReadFloat( mf, "g_flMetalness", -1.0f );
					if ( mScalar >= 0.0f ) m = Math.Clamp( mScalar, 0f, 1f );

					float rScale = ReadFloat( mf, "g_flRoughnessScaleFactor", -1.0f );
					if ( rScale > 0.05f ) r = Math.Clamp( r * rScale, 0.08f, 0.98f );

					var sh = (mf.Shader ?? "").ToLowerInvariant();
					if ( ReadInt( mf, "F_UNLIT", 0 ) != 0 || sh.Contains( "unlit" ) )
						e = MathF.Max( e, 1.8f );

					if ( ReadInt( mf, "F_SELF_ILLUM", 0 ) != 0 )
					{
						float siScale = Math.Clamp( ReadFloat( mf, "g_flSelfIllumScale", 1.0f ), 0f, 16f );
						float siBright = Math.Clamp( ReadFloat( mf, "g_flSelfIllumBrightness", 0.0f ), -4f, 4f );
						var siTint = ReadVec3( mf, "g_vSelfIllumTint", Vector3.One );
						float siVal = MathF.Pow( 2f, siBright ) * siScale;
						e = MathF.Max( e, Math.Clamp( siVal, 0f, 6.0f ) );
						if ( siVal > 0.25f && (siTint.x < 0.95f || siTint.y < 0.95f || siTint.z < 0.95f) )
						{
							var stl = new Color( siTint.x, siTint.y, siTint.z ).ToLinear();
							c = new Vector3( MathF.Max( stl.r, 0.04f ), MathF.Max( stl.g, 0.04f ), MathF.Max( stl.b, 0.04f ) );
						}
					}
				}

				colSum += c;
				rSum += r;
				mSum += m;
				eMax = MathF.Max( eMax, e );
				count++;
			}

			if ( count > 0 )
			{
				linAlbedo = (colSum / count) * tintVec;
				roughness = Math.Clamp( rSum / count, 0.08f, 0.98f );
				metallic = Math.Clamp( mSum / count, 0.0f, 1.0f );
				emissive = eMax;
				return true;
			}
		}
		catch
		{
			// Fall back to model name heuristic.
		}

		var mh = HeuristicMaterial( model.Name ?? "" );
		linAlbedo = new Vector3( mh.AlbedoRough.x, mh.AlbedoRough.y, mh.AlbedoRough.z ) * tintVec;
		roughness = mh.AlbedoRough.w;
		metallic = mh.MetalEmissive.x;
		emissive = mh.MetalEmissive.y;
		return true;
	}

	static Vector2 ReadVec2( Borealis.Source2.Materials.MaterialFile f, string key, Vector2 fallback )
	{
		if ( f?.Vectors is not null && f.Vectors.TryGetValue( key, out var v ) && v is { Length: >= 2 } && float.IsFinite( v[0] ) && float.IsFinite( v[1] ) )
			return new Vector2( v[0], v[1] );
		return fallback;
	}

	// Zero-readback GPU atlas material resolver: reads compiled MaterialFile directly from Borealis (including all
	// Workshop VPK materials where Material.Load returns null!) and queues exact per-texel albedo + PBR packing jobs.
	static (Vector4 AlbedoRough, Vector4 MetalEmissive, Texture SrcTex, PbrBlitJob PbrJob, Vector4 LayerParam, MaterialStats Stats) ResolveMaterialFast( string path, int slot, BorealisVulkanRenderBackend backend )
	{
		var fallback = HeuristicMaterial( path );
		Vector3 albedo = new( fallback.AlbedoRough.x, fallback.AlbedoRough.y, fallback.AlbedoRough.z );
		float roughness = fallback.AlbedoRough.w;
		float metallic = fallback.MetalEmissive.x;
		float emissiveScale = fallback.MetalEmissive.y;
		float emissiveMaskMode = 0.0f; // 0=scalar emissive, 1=masked emissive, 2=foliage/translucent two-sided
		float alphaCutout = 0.0f;      // 0=opaque, 0.05..0.95=F_ALPHA_TEST ref, -1=skip translucent/overlay/additive
		Texture srcTex = null;
		PbrBlitJob pbrJob = null;
		Vector4 layerParam = new( 1f, 1f, 0.5f, 0f );
		MaterialStats stats = default;
		bool hasRealRoughMap = false;

		if ( !string.IsNullOrEmpty( path ) )
		{
			// 1. Bind live Borealis GPU color texture (also ensures the material is cached in Borealis for GetMaterialFile!).
			if ( backend is not null && backend.FindMaterialColorParameter( path, ColorTextureNames ) is { } paramName )
			{
				srcTex = Texture.FromDescription( $"softrt_mat_{slot}_c", Guid.Empty, false );
				Texture.MaterialOrigins.AddOrUpdate( srcTex, new Texture.MaterialOrigin( path, paramName ) );
			}

			// 2. Read exact compiled MaterialFile parameters & bind PBR maps straight from Borealis's GPU cache.
			var mf = backend?.GetMaterialFile( path );
			if ( mf is not null )
			{
				stats.HasFile = true;
				var sh = (mf.Shader ?? "").Replace( '\\', '/' ).ToLowerInvariant();
				int packMode = 0; // complex / simple default
				if ( sh.Contains( "blendable" ) ) packMode = mf.ShaderVersion >= 1 ? 2 : 3;
				else if ( sh.Contains( "foliage" ) || sh.Contains( "bark" ) ) packMode = 4;
				else if ( sh.Contains( "generic" ) ) packMode = 1;

				bool isFoliageLeaf = sh.Contains( "foliage" ) && !sh.Contains( "bark" );
				bool isAlphaTest = ReadInt( mf, "F_ALPHA_TEST", 0 ) != 0 || ReadInt( mf, "UseAlphaTest", 0 ) != 0;
				bool isTranslucent = ReadInt( mf, "F_TRANSLUCENT", 0 ) != 0;
				bool isAdditive = ReadInt( mf, "F_ADDITIVE_BLEND", 0 ) != 0;
				bool isOverlay = sh.Contains( "static_overlay" ) || sh.Contains( "overlay" );
				if ( isOverlay || isAdditive || (isTranslucent && !isAlphaTest) )
				{
					alphaCutout = -1.0f;
				}
				else if ( isAlphaTest )
				{
					float aRef = ReadFloat( mf, "g_flAlphaTestReference", ReadFloat( mf, "AlphaTestReference", 0.5f ) );
					alphaCutout = Math.Clamp( isFoliageLeaf ? aRef : aRef * 0.85f, 0.08f, 0.85f );
				}
				if ( isFoliageLeaf )
				{
					emissiveMaskMode = 2.0f;
					emissiveScale = 0.0f;
				}

				float roughScale = Math.Clamp( ReadFloat( mf, "g_flRoughnessScaleFactor", 1.0f ), 0.1f, 3.0f );
				float minFloor = packMode == 4 ? Math.Clamp( ReadFloat( mf, "g_flMinRoughness", 0.5f ), 0.04f, 0.98f ) : 0.04f;
				float mScalar = ReadFloat( mf, "g_flMetalness", -1.0f );
				if ( mScalar >= 0.0f ) metallic = Math.Clamp( mScalar, 0.0f, 1.0f );

				if ( packMode != 2 && packMode != 3 )
				{
					var uvScale = ReadVec2( mf, "g_vTexCoordScale", new Vector2( 1f, 1f ) );
					layerParam = new Vector4( uvScale.x, uvScale.y, 0.5f, 0f );
				}

				int srcMask = srcTex is not null ? 1 : 0;
				int extra = 0;
				Texture nTex = null, rmaTex = null, mTex = null, rTex = null, aoTex = null, eTex = null;
				Vector4 ranges = new( 1f, 0f, 0f, 1f );

				if ( packMode == 0 ) // standard.shader: complex / simple
				{
					bool isSimple = sh.Contains( "simple" );
					bool useAniso = ReadInt( mf, "F_ANISOTROPIC_GLOSS", 0 ) != 0;
					bool useMetalTex = ReadInt( mf, "F_METALNESS_TEXTURE", 0 ) != 0 && ReadInt( mf, "F_CLOTH_SHADING", 0 ) == 0;
					bool useAlpha = ReadInt( mf, "F_ALPHA_TEST", 0 ) != 0 || ReadInt( mf, "F_TRANSLUCENT", 0 ) != 0;
					bool useSelfIllum = ReadInt( mf, "F_SELF_ILLUM", 0 ) != 0;

					nTex = MakeMaterialOriginTex( backend, path, ["g_tNormal", "g_tNormalA"], slot, "n" );
					if ( nTex is not null ) { srcMask |= 2; stats.HasNormal = true; hasRealRoughMap = true; }

					if ( useAniso )
					{
						extra |= 1;
						rTex = MakeMaterialOriginTex( backend, path, ["g_tAnisoGloss"], slot, "ag" );
						if ( rTex is not null ) { srcMask |= 16; stats.HasRough = true; hasRealRoughMap = true; }
					}

					if ( useMetalTex )
					{
						extra |= 16;
						if ( !useAlpha && srcTex is not null )
						{
							extra |= 2; // metalness packed in color.a
							stats.HasMetal = true;
						}
						else
						{
							mTex = MakeMaterialOriginTex( backend, path, ["g_tMetalness"], slot, "m" );
							if ( mTex is not null ) { srcMask |= 8; stats.HasMetal = true; }
						}
					}

					aoTex = MakeMaterialOriginTex( backend, path, ["g_tAmbientOcclusion"], slot, "ao" );
					if ( aoTex is not null ) { srcMask |= 32; stats.HasAo = true; }
					else if ( isSimple && !useMetalTex && srcTex is not null ) { extra |= 4; stats.HasAo = true; }

					if ( ReadInt( mf, "F_UNLIT", 0 ) != 0 || sh.Contains( "unlit" ) )
					{
						emissiveScale = MathF.Max( emissiveScale, 1.6f );
						emissiveMaskMode = 0.0f;
					}

					if ( useSelfIllum )
					{
						eTex = MakeMaterialOriginTex( backend, path, ["g_tSelfIllumMask"], slot, "e" );
						if ( eTex is not null )
						{
							srcMask |= 64;
							stats.HasEmissive = true;
							float siScale = Math.Clamp( ReadFloat( mf, "g_flSelfIllumScale", 1.0f ), 0f, 16f );
							float siBright = Math.Clamp( ReadFloat( mf, "g_flSelfIllumBrightness", 0.0f ), -4f, 4f );
							var siTint = ReadVec3( mf, "g_vSelfIllumTint", Vector3.One );
							float tintLuma = Math.Clamp( MathF.Max( siTint.x, MathF.Max( siTint.y, siTint.z ) ), 0.1f, 2.0f );
							emissiveScale = Math.Clamp( MathF.Pow( 2f, siBright ) * siScale * tintLuma, 0f, 6.0f );
							emissiveMaskMode = 1.0f;
						}
					}
					else if ( IsEmissiveMaterialName( path ) )
					{
						emissiveScale = MathF.Max( emissiveScale, 1.6f );
					}
				}
				else if ( packMode == 1 ) // standard.shader: generic (Packing == 2)
				{
					bool useSpec = ReadInt( mf, "F_SPECULAR", 1 ) != 0;
					if ( useSpec )
					{
						extra |= 8;
						rTex = MakeMaterialOriginTex( backend, path, ["g_tRoughness"], slot, "r" );
						if ( rTex is not null ) { srcMask |= 16; stats.HasRough = true; hasRealRoughMap = true; }
						mTex = MakeMaterialOriginTex( backend, path, ["g_tMetalnessReflectanceFresnel", "g_tMetalness"], slot, "m" );
						if ( mTex is not null ) { srcMask |= 8; stats.HasMetal = true; }

						var gRange = ReadVec2( mf, "g_vGlossinessRange", new Vector2( 0f, 1f ) );
						float g0 = 1f - gRange.x, g1 = 1f - gRange.y;
						float gScale = MathF.Max( g0, g1 ) - g1;
						var mRange = ReadVec2( mf, "g_vMetalnessRange", new Vector2( 0f, 1f ) );
						ranges = new Vector4( gScale, g1, mRange.x, MathF.Max( mRange.x, mRange.y ) );
					}
					else
					{
						roughness = 0.95f;
						metallic = 0.0f;
						hasRealRoughMap = true;
					}

					if ( ReadInt( mf, "F_UNLIT", 0 ) != 0 || sh.Contains( "unlit" ) )
					{
						emissiveScale = MathF.Max( emissiveScale, 1.6f );
						emissiveMaskMode = 0.0f;
					}

					if ( ReadInt( mf, "F_SELF_ILLUM", 0 ) != 0 )
					{
						eTex = MakeMaterialOriginTex( backend, path, ["g_tSelfIllumMask"], slot, "e" );
						if ( eTex is not null )
						{
							srcMask |= 64;
							stats.HasEmissive = true;
							float siScale = Math.Clamp( ReadFloat( mf, "g_flSelfIllumScale", 1.0f ), 0f, 16f );
							float siBright = Math.Clamp( ReadFloat( mf, "g_flSelfIllumBrightness", 0.0f ), -4f, 4f );
							var siTint = ReadVec3( mf, "g_vSelfIllumTint", Vector3.One );
							float tintLuma = Math.Clamp( MathF.Max( siTint.x, MathF.Max( siTint.y, siTint.z ) ), 0.1f, 2.0f );
							emissiveScale = Math.Clamp( MathF.Pow( 2f, siBright ) * siScale * tintLuma, 0f, 6.0f );
							emissiveMaskMode = 1.0f;
						}
					}
					else if ( IsEmissiveMaterialName( path ) )
					{
						emissiveScale = MathF.Max( emissiveScale, 1.6f );
					}
				}
				else if ( packMode == 2 || packMode == 3 ) // blendable.shader (v1 & v0)
				{
					nTex = MakeMaterialOriginTex( backend, path, ["g_tNormalA", "g_tNormal1", "g_tNormal"], slot, "n" );
					if ( nTex is not null ) { srcMask |= 2; stats.HasNormal = true; if ( packMode == 2 ) hasRealRoughMap = true; }
					rmaTex = MakeMaterialOriginTex( backend, path, ["g_tRmaA", "g_tRma1", "g_tRma"], slot, "rma" );
					if ( rmaTex is not null ) { srcMask |= 4; stats.HasRma = true; if ( packMode == 3 ) hasRealRoughMap = true; }
					layerParam = new Vector4( 1f, 1f, 0.5f, rmaTex is not null ? 1.0f : 0.0f );
				}
				else if ( packMode == 4 ) // foliage.shader
				{
					rmaTex = MakeMaterialOriginTex( backend, path, ["g_tRma", "g_tRmaA"], slot, "rma" );
					if ( rmaTex is not null ) { srcMask |= 4; stats.HasRma = true; hasRealRoughMap = true; }
				}

				pbrJob = new PbrBlitJob
				{
					Slot = slot,
					PackMode = packMode,
					SrcMask = srcMask,
					ExtraFlags = extra,
					Scalars = new Vector4( Math.Clamp( roughness, 0.04f, 0.98f ), Math.Clamp( metallic, 0f, 1f ), roughScale, minFloor ),
					Ranges = ranges,
					SrcColor = srcTex,
					SrcNormal = nTex,
					SrcRma = rmaTex,
					SrcMetal = mTex,
					SrcRough = rTex,
					SrcAo = aoTex,
					SrcEmissive = eTex
				};
			}

			// 3. Opportunistically sample tiny 1x1 mips for GI fallback average albedo (and scalar fallback if no GPU map).
			try
			{
				var mat = Material.Load( path );
				if ( mat is not null )
				{
					var colorTex = FindColorTexture( mat );
					if ( SampleAverageRgb( colorTex ) is { } rgb )
					{
						var lin = new Color( rgb.x, rgb.y, rgb.z ).ToLinear();
						float luma = lin.r * 0.2126f + lin.g * 0.7152f + lin.b * 0.0722f;
						if ( luma > 0.005f && float.IsFinite( luma ) )
							albedo = new Vector3( lin.r, lin.g, lin.b );
					}

					if ( !hasRealRoughMap )
					{
						var normalTex = mat.GetTexture( "g_tNormal" ) ?? mat.GetTexture( "g_tNormalA" );
						var roughScale = mat.Attributes?.GetFloat( "g_flRoughnessScaleFactor", 1.0f ) ?? 1.0f;
						if ( SampleAverageRgb( normalTex ) is { } nRgb && nRgb.z > 0.01f && nRgb.z < 0.999f )
							roughness = Math.Clamp( MathF.Pow( nRgb.z, Math.Clamp( roughScale, 0.25f, 2.5f ) ), 0.06f, 0.98f );
						else if ( mat.GetTexture( "g_tRma" ) is { } rmaTex && SampleAverageRgb( rmaTex ) is { } rma && rma.y > 0.01f )
							roughness = Math.Clamp( rma.y, 0.06f, 0.98f );
					}

					if ( !stats.HasMetal )
					{
						var metalTex = mat.GetTexture( "g_tMetalness" );
						if ( SampleAverageRgb( metalTex ) is { } mRgb )
							metallic = Math.Clamp( mRgb.y, 0.0f, 1.0f );
						else if ( mat.Attributes is not null && mat.Attributes.GetFloat( "g_flMetalness", -1.0f ) is var mFloat && mFloat >= 0.0f )
							metallic = Math.Clamp( mFloat, 0.0f, 1.0f );
					}

					if ( !stats.HasEmissive && mat.Attributes is not null && mat.Attributes.GetFloat( "g_flSelfIllumScale", 0.0f ) is var si && si > 0.1f && mat.GetTexture( "g_tSelfIllumMask" ) is not null )
						emissiveScale = MathF.Max( emissiveScale, Math.Clamp( si * 0.5f, 0.2f, 3.0f ) );
				}
			}
			catch
			{
				// Keep heuristic fallback.
			}
		}

		// Only apply filename matte floor when NO real GPU roughness map was found.
		if ( !hasRealRoughMap && !IsMirrorOrPolished( path ) && (IsExplicitlyMatte( path ) || IsPaintedOrRoughMetal( path )) )
			roughness = MathF.Max( roughness, 0.65f );

		// Only lift pure conductors (bare steel/chrome) out of near-black diffuse.
		if ( metallic >= 0.7f )
		{
			float luma = albedo.x * 0.2126f + albedo.y * 0.7152f + albedo.z * 0.0722f;
			if ( luma < 0.08f )
				albedo = new Vector3( 0.24f, 0.25f, 0.27f );
		}

		return (
			new Vector4( Math.Clamp( albedo.x, 0.01f, 1.0f ), Math.Clamp( albedo.y, 0.01f, 1.0f ), Math.Clamp( albedo.z, 0.01f, 1.0f ), Math.Clamp( roughness, 0.04f, 0.98f ) ),
			new Vector4( Math.Clamp( metallic, 0.0f, 1.0f ), Math.Clamp( emissiveScale, 0.0f, 4.0f ), emissiveMaskMode, alphaCutout ),
			srcTex,
			pbrJob,
			layerParam,
			stats
		);
	}

	static void FillLinearAtlasTile( Vector4 pbr, byte[] atlasBytes, int atlasW, int atlasGrid, int tileSize, int matIndex )
	{
		byte r = (byte)Math.Clamp( (int)(pbr.x * 255f + 0.5f), 0, 255 );
		byte g = (byte)Math.Clamp( (int)(pbr.y * 255f + 0.5f), 0, 255 );
		byte b = (byte)Math.Clamp( (int)(pbr.z * 255f + 0.5f), 0, 255 );
		byte a = (byte)Math.Clamp( (int)(pbr.w * 255f + 0.5f), 0, 255 );
		int ox = (matIndex % atlasGrid) * tileSize;
		int oy = (matIndex / atlasGrid) * tileSize;
		for ( int y = 0; y < tileSize; y++ )
		{
			int row = (oy + y) * atlasW;
			for ( int x = 0; x < tileSize; x++ )
			{
				int p = (row + ox + x) * 4;
				atlasBytes[p + 0] = r;
				atlasBytes[p + 1] = g;
				atlasBytes[p + 2] = b;
				atlasBytes[p + 3] = a;
			}
		}
	}

	static void FillSolidAtlasTile( Vector3 linAlbedo, byte[] atlasBytes, int atlasW, int atlasGrid, int tileSize, int matIndex )
	{
		static byte ToSrgbByte( float lin )
		{
			float c = Math.Clamp( lin, 0f, 1f );
			float s = c <= 0.0031308f ? c * 12.92f : 1.055f * MathF.Pow( c, 1f / 2.4f ) - 0.055f;
			return (byte)Math.Clamp( (int)(s * 255f + 0.5f), 0, 255 );
		}
		byte r = ToSrgbByte( linAlbedo.x );
		byte g = ToSrgbByte( linAlbedo.y );
		byte b = ToSrgbByte( linAlbedo.z );
		int ox = (matIndex % atlasGrid) * tileSize;
		int oy = (matIndex / atlasGrid) * tileSize;
		for ( int y = 0; y < tileSize; y++ )
		{
			int row = (oy + y) * atlasW;
			for ( int x = 0; x < tileSize; x++ )
			{
				int p = (row + ox + x) * 4;
				atlasBytes[p + 0] = r;
				atlasBytes[p + 1] = g;
				atlasBytes[p + 2] = b;
				atlasBytes[p + 3] = 255;
			}
		}
	}

	static Vector3? SampleAverageRgb( Texture tex )
	{
		if ( tex is null || tex.IsError || tex.Width <= 0 || tex.Height <= 0 )
			return null;

		var mip = Math.Max( 0, tex.Mips - 1 );
		var pixels = tex.GetPixels( mip );
		if ( pixels is not { Length: > 0 } && mip != 0 )
		{
			mip = Math.Max( 0, tex.Mips - 1 );
			pixels = tex.GetPixels( mip );
		}
		if ( pixels is not { Length: > 0 } )
			return null;

		double r = 0, g = 0, b = 0;
		for ( int i = 0; i < pixels.Length; i++ )
		{
			r += pixels[i].r;
			g += pixels[i].g;
			b += pixels[i].b;
		}
		float inv = 1.0f / (pixels.Length * 255.0f);
		return new Vector3( (float)(r * inv), (float)(g * inv), (float)(b * inv) );
	}

	static (Vector4 AlbedoRough, Vector4 MetalEmissive) HeuristicMaterial( string path )
	{
		if ( string.IsNullOrEmpty( path ) )
			return (new Vector4( 0.35f, 0.35f, 0.35f, 0.78f ), new Vector4( 0.0f, 0.0f, 0.0f, 0.0f ));

		var p = path.ToLowerInvariant();
		float emissive = IsEmissiveMaterialName( path ) ? 1.8f : 0.0f;

		if ( p.Contains( "chrome" ) || p.Contains( "mirror" ) || p.Contains( "stainless" ) )
			return (new Vector4( 0.72f, 0.74f, 0.76f, 0.14f ), new Vector4( 0.95f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "brass" ) || p.Contains( "gold" ) )
			return (new Vector4( 0.68f, 0.50f, 0.20f, 0.30f ), new Vector4( 0.85f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "copper" ) )
			return (new Vector4( 0.66f, 0.36f, 0.24f, 0.34f ), new Vector4( 0.85f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "corrugated" ) || p.Contains( "sheetmetal" ) || p.Contains( "siding" ) || p.Contains( "rust" ) )
			return (new Vector4( 0.30f, 0.32f, 0.34f, 0.72f ), new Vector4( 0.15f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "steel" ) || p.Contains( "iron" ) || p.Contains( "grate" ) || p.Contains( "railing" ) || p.Contains( "pipe" ) || p.Contains( "girder" ) || p.Contains( "aluminum" ) || p.Contains( "metal" ) )
			return (new Vector4( 0.32f, 0.34f, 0.36f, 0.56f ), new Vector4( 0.45f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "polished" ) || p.Contains( "marble" ) || p.Contains( "ceramic" ) || p.Contains( "tile" ) || p.Contains( "linoleum" ) || p.Contains( "gloss" ) )
			return (new Vector4( 0.42f, 0.41f, 0.39f, 0.22f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "grass" ) || p.Contains( "foliage" ) || p.Contains( "leaf" ) || p.Contains( "tree" ) || p.Contains( "bush" ) )
			return (new Vector4( 0.14f, 0.24f, 0.08f, 0.92f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "brick" ) || p.Contains( "terracotta" ) )
			return (new Vector4( 0.32f, 0.16f, 0.12f, 0.88f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "dirt" ) || p.Contains( "soil" ) || p.Contains( "mud" ) )
			return (new Vector4( 0.18f, 0.13f, 0.09f, 0.95f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "sand" ) )
			return (new Vector4( 0.42f, 0.35f, 0.24f, 0.94f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "wood" ) || p.Contains( "plank" ) || p.Contains( "timber" ) )
			return (new Vector4( 0.28f, 0.19f, 0.11f, 0.80f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "yellow" ) )
			return (new Vector4( 0.55f, 0.42f, 0.09f, 0.68f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "blue" ) )
			return (new Vector4( 0.10f, 0.20f, 0.38f, 0.68f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "red" ) )
			return (new Vector4( 0.40f, 0.10f, 0.09f, 0.68f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "asphalt" ) || p.Contains( "road" ) || p.Contains( "tar" ) )
			return (new Vector4( 0.11f, 0.11f, 0.12f, 0.86f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "concrete" ) || p.Contains( "floor" ) )
			return (new Vector4( 0.34f, 0.33f, 0.31f, 0.78f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		if ( p.Contains( "plaster" ) || p.Contains( "white" ) || p.Contains( "ceiling" ) )
			return (new Vector4( 0.52f, 0.50f, 0.47f, 0.86f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
		return (new Vector4( 0.30f, 0.29f, 0.27f, 0.80f ), new Vector4( 0.0f, emissive, 0.0f, 0.0f ));
	}
}
