using Borealis.Source2.Models;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using NMatrix = System.Numerics.Matrix4x4;
using NVec3 = System.Numerics.Vector3;

namespace Sandbox.Rendering;

/// <summary>
/// Real-time full-detail textured dynamic reflection scene (zero capsules/boxes!):
/// - Maintains a GPU-blitted 2048x2048 (16x16 x 128px) texture atlas (<c>SoftRT_DynAtlas</c>) using the existing zero-readback atlas blitter.
/// - Caches rigid prop/entity BLASes (<c>SoftRT_DynRigidNodes/Tris/Uvs</c>) once per unique <see cref="Model"/> and uploads up to 64 world-to-local TLAS instances per frame.
/// - Skins the live player (1st &amp; 3rd person, body + merged clothing + held weapon) plus up to 10 closest NPCs/ragdolls/remote players into <c>SoftRT_DynSkinNodes/Tris/Uvs</c> using a zero-alloc flat BVH builder.
/// </summary>
public sealed class SoftRTDynScene : IDisposable
{
	[StructLayout( LayoutKind.Sequential )]
	struct BvhNodeGpu
	{
		public Vector3 Mins;
		public int Skip;
		public Vector3 Maxs;
		public int Leaf;
	}

	[StructLayout( LayoutKind.Sequential )]
	struct BvhTriGpu
	{
		public Vector3 A;
		public uint MatId;
		public Vector3 AB;
		public uint Pad0;
		public Vector3 AC;
		public uint Pad1;
	}

	[StructLayout( LayoutKind.Sequential )]
	struct BvhUvGpu
	{
		public uint Uv0;
		public uint Uv1;
		public uint Uv2;
	}

	[StructLayout( LayoutKind.Sequential )]
	struct DynInstanceGpu
	{
		public Vector4 InvRow0;  // world->local row 0 (xyz + tx)
		public Vector4 InvRow1;  // world->local row 1 (xyz + ty)
		public Vector4 InvRow2;  // world->local row 2 (xyz + tz)
		public Vector4 Meta;     // x=nodeOffset, y=triOffset, z=nodeCount, w=1
		public Vector4 Tint;     // rgb=linear tint, w=1
		public Vector4 WorldMin; // world AABB min for fast ray early-out
		public Vector4 WorldMax; // world AABB max for fast ray early-out
	}

	sealed class SkinnedSubMesh
	{
		public NVec3[] Positions;
		public Vector2[] Uvs;
		public int[] Indices;
		public uint MatId;
		public ulong MeshGroupMask;
		public bool IsSkinned;
		public byte[] BoneIdx;    // 4 per vertex
		public float[] BoneW;     // 4 per vertex
		public string[] BoneNames;
		public NMatrix[] InvBind;
		public NMatrix[] SkinMats;
	}

	sealed class CachedModel
	{
		public Task<ModelFile> LoadTask;
		public ModelFile File;
		public bool Failed;
		public bool HasSkinned;
		public bool RigidBuilt;
		public int RigidNodeOffset, RigidTriOffset, RigidNodeCount;
		public Vector3 RigidLocalMin, RigidLocalMax;
		public List<SkinnedSubMesh> SkinMeshes;
		public int SkinTriCount;
		public int LastMaterialGroup = -1;
	}

	sealed class MatEntry
	{
		public uint Slot;
		public Vector4 Mat0; // linR, linG, linB, alphaCutout (-1 skip, >0 alphaTest)
		public Vector4 Mat1; // rough, metal, emissive, hasTex (0 until blitted, 1 once blitted)
		public Vector4 UvScale; // xy=uvScale, zw=0
		public Texture SrcTex;
		public bool Blitted;
	}

	const int AtlasGrid = 16;
	const int AtlasTileSize = 64;
	const int AtlasWidth = AtlasGrid * AtlasTileSize; // 1024 (4 MB vs 16 MB)
	const int MaxMats = AtlasGrid * AtlasGrid;        // 256
	const int MaxInstances = 192;
	const int MaxSkinTris = 28000;
	const int MaxSkinNodes = 56000;
	const int MaxRigidTris = 260000;
	const int MaxRigidNodes = 520000;
	const int InitSkinTris = 8192;
	const int InitSkinNodes = 16384;
	const int InitRigidTris = 16384;
	const int InitRigidNodes = 32768;
	const int MaxSkinRenderers = 16;

	static readonly string[] ColorTextureNames =
	[
		"g_tColor", "g_tColorA", "g_tColor1", "g_tAlbedo", "Color", "ColorTexture"
	];

	readonly Dictionary<string, CachedModel> _models = new( StringComparer.OrdinalIgnoreCase );
	readonly Dictionary<string, uint> _matIndex = new( StringComparer.OrdinalIgnoreCase );
	readonly List<MatEntry> _mats = new( 64 );
	readonly List<MatEntry> _pendingBlits = new( 32 );

	// CPU staging for per-frame skinned BVH (zero GC after warmup)
	readonly List<BvhTriGpu> _skinTris = new( 16384 );
	readonly List<BvhUvGpu> _skinUvs = new( 16384 );
	readonly List<BvhNodeGpu> _skinNodes = new( 32768 );
	Vector3[] _buildMins = new Vector3[16384];
	Vector3[] _buildMaxs = new Vector3[16384];
	Vector3[] _buildCenters = new Vector3[16384];
	int[] _buildOrder = new int[16384];
	BvhTriGpu[] _sortedTris = new BvhTriGpu[16384];
	BvhUvGpu[] _sortedUvs = new BvhUvGpu[16384];

	// CPU append-only backing for cached rigid prop BLASes
	readonly List<BvhNodeGpu> _rigidNodes = new( 8192 );
	readonly List<BvhTriGpu> _rigidTris = new( 4096 );
	readonly List<BvhUvGpu> _rigidUvs = new( 4096 );
	bool _rigidDirty;
	bool _matsDirty;

	readonly List<DynInstanceGpu> _instances = new( MaxInstances );
	readonly List<SkinnedModelRenderer> _skinTargets = new( MaxSkinRenderers );
	readonly List<(float Dist, ModelRenderer Renderer)> _rigidCands = new( 64 );
	readonly List<(float Dist, SkinnedModelRenderer Renderer)> _otherSkinCands = new( 16 );
	readonly HashSet<SkinnedModelRenderer> _seenSkin = new();

	sealed class SkinPoseCache
	{
		public ulong PoseHash;
		public int MaterialGroup;
		public readonly List<BvhTriGpu> Tris = new();
		public readonly List<BvhUvGpu> Uvs = new();
	}

	readonly Dictionary<SkinnedModelRenderer, SkinPoseCache> _skinCache = new();
	readonly List<SkinnedModelRenderer> _staleSkinKeys = new();
	int _lastSkinTargetCount;
	ulong _lastCombinedSkinHash;
	int _skinCacheFrame;

	// GPU resources
	Texture _atlasTex;
	ComputeShader _atlasBlitCs;
	GpuBuffer<Vector4> _matBuffer;
	GpuBuffer<BvhNodeGpu> _skinNodeBuf;
	GpuBuffer<BvhTriGpu> _skinTriBuf;
	GpuBuffer<BvhUvGpu> _skinUvBuf;
	GpuBuffer<BvhNodeGpu> _rigidNodeBuf;
	GpuBuffer<BvhTriGpu> _rigidTriBuf;
	GpuBuffer<BvhUvGpu> _rigidUvBuf;
	GpuBuffer<DynInstanceGpu> _instanceBuf;

	int _skinNodeCap, _skinTriCap, _rigidNodeCap, _rigidTriCap;

	int _lastSkinNodeCount;
	Vector4 _skinBoundsMin, _skinBoundsMax;
	int _lastInstanceCount;
	int _loggedSkinTris;
	int _loggedRigidModels;

	void EnsureGpu()
	{
		if ( _atlasTex is null )
		{
			_atlasTex = Texture.CreateRenderTarget()
				.WithSize( AtlasWidth, AtlasWidth )
				.WithFormat( ImageFormat.RGBA8888 )
				.WithUAVBinding()
				.Create( "SoftRT_DynAtlas" );
			_atlasBlitCs ??= new ComputeShader( "postprocess/softrt/softrt_atlas_blit_cs" );
		}
		_matBuffer ??= new GpuBuffer<Vector4>( MaxMats * 3, debugName: "SoftRT_DynMats" );
		if ( _skinNodeBuf is null ) { _skinNodeCap = InitSkinNodes; _skinNodeBuf = new GpuBuffer<BvhNodeGpu>( _skinNodeCap, debugName: "SoftRT_DynSkinNodes" ); }
		if ( _skinTriBuf is null ) { _skinTriCap = InitSkinTris; _skinTriBuf = new GpuBuffer<BvhTriGpu>( _skinTriCap, debugName: "SoftRT_DynSkinTris" ); }
		_skinUvBuf ??= new GpuBuffer<BvhUvGpu>( _skinTriCap, debugName: "SoftRT_DynSkinUvs" );
		if ( _rigidNodeBuf is null ) { _rigidNodeCap = InitRigidNodes; _rigidNodeBuf = new GpuBuffer<BvhNodeGpu>( _rigidNodeCap, debugName: "SoftRT_DynRigidNodes" ); }
		if ( _rigidTriBuf is null ) { _rigidTriCap = InitRigidTris; _rigidTriBuf = new GpuBuffer<BvhTriGpu>( _rigidTriCap, debugName: "SoftRT_DynRigidTris" ); }
		_rigidUvBuf ??= new GpuBuffer<BvhUvGpu>( _rigidTriCap, debugName: "SoftRT_DynRigidUvs" );
		_instanceBuf ??= new GpuBuffer<DynInstanceGpu>( MaxInstances, debugName: "SoftRT_DynInstances" );
	}

	static int NextCap( int needed, int cur, int max )
	{
		int cap = Math.Max( cur, 1 );
		while ( cap < needed && cap < max ) cap = Math.Min( cap * 2, max );
		return cap;
	}

	void EnsureSkinCapacity( int nodeCount, int triCount )
	{
		if ( nodeCount > _skinNodeCap )
		{
			_skinNodeCap = NextCap( nodeCount, _skinNodeCap, MaxSkinNodes );
			_skinNodeBuf?.Dispose();
			_skinNodeBuf = new GpuBuffer<BvhNodeGpu>( _skinNodeCap, debugName: "SoftRT_DynSkinNodes" );
		}
		if ( triCount > _skinTriCap )
		{
			_skinTriCap = NextCap( triCount, _skinTriCap, MaxSkinTris );
			_skinTriBuf?.Dispose();
			_skinUvBuf?.Dispose();
			_skinTriBuf = new GpuBuffer<BvhTriGpu>( _skinTriCap, debugName: "SoftRT_DynSkinTris" );
			_skinUvBuf = new GpuBuffer<BvhUvGpu>( _skinTriCap, debugName: "SoftRT_DynSkinUvs" );
		}
	}

	void EnsureRigidCapacity( int nodeCount, int triCount )
	{
		if ( nodeCount > _rigidNodeCap )
		{
			_rigidNodeCap = NextCap( nodeCount, _rigidNodeCap, MaxRigidNodes );
			_rigidNodeBuf?.Dispose();
			_rigidNodeBuf = new GpuBuffer<BvhNodeGpu>( _rigidNodeCap, debugName: "SoftRT_DynRigidNodes" );
		}
		if ( triCount > _rigidTriCap )
		{
			_rigidTriCap = NextCap( triCount, _rigidTriCap, MaxRigidTris );
			_rigidTriBuf?.Dispose();
			_rigidUvBuf?.Dispose();
			_rigidTriBuf = new GpuBuffer<BvhTriGpu>( _rigidTriCap, debugName: "SoftRT_DynRigidTris" );
			_rigidUvBuf = new GpuBuffer<BvhUvGpu>( _rigidTriCap, debugName: "SoftRT_DynRigidUvs" );
		}
	}

	uint InternMaterial( string path, BorealisVulkanRenderBackend backend )
	{
		var key = string.IsNullOrEmpty( path ) ? "__default__" : path;
		if ( _matIndex.TryGetValue( key, out var existing ) )
			return existing;
		if ( _mats.Count >= MaxMats )
			return 0;

		uint slot = (uint)_mats.Count;
		var (ar, me) = HeuristicColor( key );
		float alphaCut = 0.0f;
		float emissive = me.y;
		Vector4 uvScale = new( 1f, 1f, 0f, 0f );
		Texture srcTex = null;

		if ( backend is not null && !string.IsNullOrEmpty( path ) )
		{
			if ( backend.FindMaterialColorParameter( path, ColorTextureNames ) is { } paramName )
			{
				srcTex = Texture.FromDescription( $"softrt_dyn_{slot}_c", Guid.Empty, false );
				Texture.MaterialOrigins.AddOrUpdate( srcTex, new Texture.MaterialOrigin( path, paramName ) );
			}

			var mf = backend.GetMaterialFile( path );
			if ( mf is not null )
			{
				var sh = (mf.Shader ?? "").ToLowerInvariant();
				bool isAlphaTest = ReadInt( mf, "F_ALPHA_TEST", 0 ) != 0;
				bool isTranslucent = ReadInt( mf, "F_TRANSLUCENT", 0 ) != 0;
				bool isAdditive = ReadInt( mf, "F_ADDITIVE_BLEND", 0 ) != 0;
				bool isOverlay = sh.Contains( "static_overlay" ) || sh.Contains( "overlay" );

				if ( isOverlay || isAdditive || (isTranslucent && !isAlphaTest) )
					alphaCut = -1.0f;
				else if ( isAlphaTest )
					alphaCut = Math.Clamp( ReadFloat( mf, "g_flAlphaTestReference", 0.5f ) * 0.85f, 0.08f, 0.85f );

				float mScalar = ReadFloat( mf, "g_flMetalness", -1.0f );
				if ( mScalar >= 0.0f ) me.x = Math.Clamp( mScalar, 0f, 1f );

				bool metalFromColorAlpha = ReadInt( mf, "F_METALNESS_TEXTURE", 0 ) != 0
					&& ReadInt( mf, "F_CLOTH_SHADING", 0 ) == 0
					&& !isAlphaTest && !isTranslucent;

				var uv = ReadVec2( mf, "g_vTexCoordScale", Vector2.One );
				uvScale = new Vector4( uv.x, uv.y, metalFromColorAlpha ? 1f : 0f, 0f );

				// Do not leak name-heuristic emission (e.g. "fire" pipes) onto authored non-emissive materials.
				emissive = 0.0f;
				bool isUnlitOrEmissiveShader = ReadInt( mf, "F_UNLIT", 0 ) != 0
					|| sh.Contains( "unlit" ) || sh.Contains( "emissive" );
				bool hasEmMask = mf.Textures is not null && (
					mf.Textures.ContainsKey( "g_tSelfIllumMask" )
					|| mf.Textures.ContainsKey( "g_tEmission" )
					|| mf.Textures.ContainsKey( "g_tEmissive" )
					|| mf.Textures.ContainsKey( "g_tEmissionMap" )
					|| mf.Textures.ContainsKey( "g_tEmissiveMap" )
					|| mf.Textures.ContainsKey( "g_tSelfIllum" ) );
				bool hasFullEmissive = isUnlitOrEmissiveShader
					|| (!hasEmMask && (ReadInt( mf, "F_SELF_ILLUM", 0 ) != 0 || ReadInt( mf, "F_EMISSIVE", 0 ) != 0 || ReadInt( mf, "F_EMISSION", 0 ) != 0));
				if ( hasFullEmissive )
				{
					float siScale = Math.Clamp( ReadFloat( mf, "g_flSelfIllumScale", ReadFloat( mf, "g_flEmissionPower", ReadFloat( mf, "g_flEmissionStrength", ReadFloat( mf, "g_flEmissionEnergy", 1.0f ) ) ) ), 0f, 16f );
					float siBright = Math.Clamp( ReadFloat( mf, "g_flSelfIllumBrightness", 0.0f ), -4f, 4f );
					emissive = Math.Clamp( MathF.Max( isUnlitOrEmissiveShader ? 1.6f : 1.0f, MathF.Pow( 2f, siBright ) * siScale ), 0.1f, 6.0f );
				}
				// Masked F_SELF_ILLUM / g_tEmission workshop props & weapons emit per-pixel via softrt_emissive_extract_cs
				// directly from ColorBuffer so dark metal housings never turn into whole-body glowing bulbs!
			}
		}

		var entry = new MatEntry
		{
			Slot = slot,
			Mat0 = new Vector4( ar.x, ar.y, ar.z, alphaCut ),
			Mat1 = new Vector4( ar.w, me.x, emissive, 0f ),
			UvScale = uvScale,
			SrcTex = srcTex
		};
		_mats.Add( entry );
		_matIndex[key] = slot;
		if ( srcTex is not null )
			_pendingBlits.Add( entry );
		_matsDirty = true;
		return slot;
	}

	CachedModel GetOrQueueModel( Model model, BorealisVulkanRenderBackend backend )
	{
		if ( model is null || model.IsError || string.IsNullOrEmpty( model.Name ) )
			return null;

		var path = model.Name;
		if ( _models.TryGetValue( path, out var cached ) )
		{
			if ( !cached.Failed && cached.File is null && cached.LoadTask is { IsCompleted: true } task )
			{
				cached.LoadTask = null;
				if ( task.IsCompletedSuccessfully && task.Result is { } file )
				{
					cached.File = file;
					cached.HasSkinned = file.Meshes.Any( m => m.IsSkinned );
				}
				else
				{
					cached.Failed = true;
				}
			}
			return cached.File is not null ? cached : null;
		}

		var t = backend?.ReadModelAsync( path );
		if ( t is null ) return null;

		var entry = new CachedModel { LoadTask = t };
		if ( t.IsCompleted )
		{
			entry.LoadTask = null;
			if ( t.IsCompletedSuccessfully && t.Result is { } file )
			{
				entry.File = file;
				entry.HasSkinned = file.Meshes.Any( m => m.IsSkinned );
			}
			else
			{
				entry.Failed = true;
			}
		}
		_models[path] = entry;
		return entry.File is not null ? entry : null;
	}

	/// <summary>
	/// Updates the per-frame skinned BVH (player body, merged clothing, held weapon, closest NPCs/ragdolls)
	/// and cached rigid prop TLAS, GPU-blits any new material tiles, and binds all buffers to <paramref name="cl"/>.
	/// </summary>
	public void UpdateAndBind( Scene scene, Vector3 camPos, GameObject localPlayer, CommandList cl )
	{
		var backend = Graphics.EarlyDeviceIfReady;
		if ( backend is null || scene is null || cl is null )
		{
			cl?.Attributes.Set( "HasDynScene", 0 );
			return;
		}

		EnsureGpu();

		// 1. Gather skinned targets: localPlayer (body + ALL merged clothing + held weapon!), then up to 3 closest NPCs/ragdolls/remote players.
		_skinTargets.Clear();
		_seenSkin.Clear();
		_otherSkinCands.Clear();
		_rigidCands.Clear();

		if ( localPlayer is not null && localPlayer.IsValid() )
		{
			foreach ( var sk in localPlayer.Components.GetAll<SkinnedModelRenderer>( FindMode.EverythingInSelfAndDescendants ) )
			{
				if ( !sk.IsValid() || !sk.Enabled || sk.Model is null || sk.Model.IsError ) continue;
				if ( sk.GameObject.Tags.Has( "viewmodel" ) ) continue;
				if ( _seenSkin.Add( sk ) )
					_skinTargets.Add( sk );
			}
		}

		foreach ( var r in scene.GetAllComponents<ModelRenderer>() )
		{
			if ( !r.IsValid() || !r.Enabled || r.Model is null || r.Model.IsError ) continue;
			if ( r.RenderType == ModelRenderer.ShadowRenderType.ShadowsOnly ) continue;
			if ( r.GameObject.Tags.Has( "viewmodel" ) ) continue;
			if ( SoftRTBvh.IsInSceneBvh( r ) || SoftRTBvh.IsSceneObjectInBvh( r.SceneObject ) ) continue; // already baked into the static BVH
			if ( r.GameObject.Components.GetInAncestorsOrSelf<CameraComponent>() is not null ) continue;

			// Local player's non-skinned attached items (e.g., world-model held weapon) go into rigid TLAS;
			// local player's skinned body & clothing are already added above!
			bool isLocalDesc = localPlayer is not null && localPlayer.IsDescendant( r.GameObject );
			if ( r is SkinnedModelRenderer sk )
			{
				if ( isLocalDesc ) continue;
				float d = r.WorldPosition.Distance( camPos );
				if ( d > 2500f ) continue;
				_otherSkinCands.Add( (d, sk) );
				continue;
			}

			var b = r.Model.Bounds;
			var half = b.Size * 0.5f;
			if ( half.LengthSquared < 1.5f ) continue;
			if ( half.x > 2500f || half.y > 2500f || half.z > 2500f ) continue;

			float dist = r.WorldPosition.Distance( camPos );
			if ( dist > 5000f ) continue;
			// Rank by angular importance (distance / bounding radius) so large shadow casters
			// (doors, tables, chandeliers, benches) never get evicted by tiny silverware close to the eye.
			float boundRad = MathF.Max( half.Length, 12.0f );
			float sortKey = dist / boundRad;
			_rigidCands.Add( (sortKey, r) );
		}

		if ( _otherSkinCands.Count > 0 )
		{
			_otherSkinCands.Sort( ( a, b ) => a.Dist.CompareTo( b.Dist ) );
			int take = Math.Min( _otherSkinCands.Count, 10 );
			for ( int i = 0; i < take && _skinTargets.Count < MaxSkinRenderers; i++ )
			{
				var sk = _otherSkinCands[i].Renderer;
				if ( _seenSkin.Add( sk ) )
					_skinTargets.Add( sk );
			}
		}

		// 2. Skin live meshes only when their pose/transform/bodygroup changed; skip flat BVH rebuild when unchanged!
		bool skinDirty = _skinTargets.Count != _lastSkinTargetCount || _lastSkinNodeCount == 0;
		ulong combinedHash = 14695981039346656037ul;
		_skinTris.Clear();
		_skinUvs.Clear();
		for ( int i = 0; i < _skinTargets.Count; i++ )
		{
			var sk = _skinTargets[i];
			var cm = GetOrQueueModel( sk.Model, backend );
			if ( cm is null ) continue;

			if ( cm.SkinMeshes is null )
				BuildSkinTemplate( cm, sk.MaterialGroup, backend );

			ulong poseHash = ComputeSkinPoseHash( cm, sk );
			combinedHash = (combinedHash ^ (poseHash + (ulong)(i + 1) * 0x9e3779b97f4a7c15ul)) * 1099511628211ul;

			if ( !_skinCache.TryGetValue( sk, out var cache ) )
			{
				cache = new SkinPoseCache();
				_skinCache[sk] = cache;
			}

			int matGroup = cm.LastMaterialGroup;
			if ( cache.PoseHash != poseHash || cache.MaterialGroup != matGroup || cache.Tris.Count == 0 )
			{
				skinDirty = true;
				cache.PoseHash = poseHash;
				cache.MaterialGroup = matGroup;
				cache.Tris.Clear();
				cache.Uvs.Clear();
				int prevCount = _skinTris.Count;
				AppendSkinnedTriangles( cm, sk );
				int added = _skinTris.Count - prevCount;
				for ( int k = 0; k < added; k++ )
				{
					cache.Tris.Add( _skinTris[prevCount + k] );
					cache.Uvs.Add( _skinUvs[prevCount + k] );
				}
			}
			else
			{
				int remain = MaxSkinTris - _skinTris.Count;
				int copy = Math.Min( cache.Tris.Count, remain );
				for ( int k = 0; k < copy; k++ )
				{
					_skinTris.Add( cache.Tris[k] );
					_skinUvs.Add( cache.Uvs[k] );
				}
			}
		}

		if ( (++_skinCacheFrame & 127) == 0 && _skinCache.Count > 0 )
		{
			_staleSkinKeys.Clear();
			foreach ( var kv in _skinCache )
			{
				if ( !kv.Key.IsValid() || !_seenSkin.Contains( kv.Key ) )
					_staleSkinKeys.Add( kv.Key );
			}
			for ( int i = 0; i < _staleSkinKeys.Count; i++ )
				_skinCache.Remove( _staleSkinKeys[i] );
		}

		if ( skinDirty || combinedHash != _lastCombinedSkinHash )
		{
			_lastSkinTargetCount = _skinTargets.Count;
			_lastCombinedSkinHash = combinedHash;
			_lastSkinNodeCount = 0;
			if ( _skinTris.Count > 0 )
			{
				_lastSkinNodeCount = BuildFlatBvh( _skinTris, _skinUvs, _skinNodes );
				_skinBoundsMin = new Vector4( _skinNodes[0].Mins.x - 1f, _skinNodes[0].Mins.y - 1f, _skinNodes[0].Mins.z - 1f, 0f );
				_skinBoundsMax = new Vector4( _skinNodes[0].Maxs.x + 1f, _skinNodes[0].Maxs.y + 1f, _skinNodes[0].Maxs.z + 1f, 0f );
				EnsureSkinCapacity( _skinNodes.Count, _skinTris.Count );
				_skinNodeBuf.SetData( CollectionsMarshal.AsSpan( _skinNodes ) );
				_skinTriBuf.SetData( CollectionsMarshal.AsSpan( _skinTris ) );
				_skinUvBuf.SetData( CollectionsMarshal.AsSpan( _skinUvs ) );
				if ( Math.Abs( _skinTris.Count - _loggedSkinTris ) > 2000 )
				{
					_loggedSkinTris = _skinTris.Count;
					Log.Info( $"[SoftRTDynScene] Skinned dynamic BVH active: {_skinTris.Count} tris, {_lastSkinNodeCount} nodes, {_mats.Count} dyn mats" );
				}
			}
		}

		// 3. Build/reuse cached rigid prop BLASes & pack up to 64 TLAS instances per frame.
		_instances.Clear();
		if ( _rigidCands.Count > MaxInstances )
			_rigidCands.Sort( ( a, b ) => a.Dist.CompareTo( b.Dist ) );

		int rigidLimit = Math.Min( _rigidCands.Count, MaxInstances );
		for ( int i = 0; i < rigidLimit; i++ )
		{
			var r = _rigidCands[i].Renderer;
			var cm = GetOrQueueModel( r.Model, backend );
			if ( cm is null ) continue;

			if ( !cm.RigidBuilt )
				BuildRigidBlas( cm, r.MaterialGroup, backend );
			if ( cm.RigidNodeCount <= 0 ) continue;

			var tx = r.WorldTransform;
			var s = new NVec3( MathF.Max( MathF.Abs( tx.Scale.x ), 0.01f ), MathF.Max( MathF.Abs( tx.Scale.y ), 0.01f ), MathF.Max( MathF.Abs( tx.Scale.z ), 0.01f ) );
			var q = new System.Numerics.Quaternion( tx.Rotation.x, tx.Rotation.y, tx.Rotation.z, tx.Rotation.w );
			var mat = NMatrix.CreateScale( s ) * NMatrix.CreateFromQuaternion( q ) * NMatrix.CreateTranslation( tx.Position.x, tx.Position.y, tx.Position.z );
			if ( !NMatrix.Invert( mat, out var inv ) ) continue;

			var tl = r.Tint.ToLinear();
			var lMin = cm.RigidLocalMin;
			var lMax = cm.RigidLocalMax;
			Vector3 wMin = new( float.MaxValue ), wMax = new( float.MinValue );
			for ( int c = 0; c < 8; c++ )
			{
				var lc = new NVec3( (c & 1) == 0 ? lMin.x : lMax.x, (c & 2) == 0 ? lMin.y : lMax.y, (c & 4) == 0 ? lMin.z : lMax.z );
				var wc = NVec3.Transform( lc, mat );
				var v = new Vector3( wc.X, wc.Y, wc.Z );
				wMin = Vector3.Min( wMin, v );
				wMax = Vector3.Max( wMax, v );
			}
			_instances.Add( new DynInstanceGpu
			{
				InvRow0 = new Vector4( inv.M11, inv.M21, inv.M31, inv.M41 ),
				InvRow1 = new Vector4( inv.M12, inv.M22, inv.M32, inv.M42 ),
				InvRow2 = new Vector4( inv.M13, inv.M23, inv.M33, inv.M43 ),
				Meta = new Vector4( cm.RigidNodeOffset, cm.RigidTriOffset, cm.RigidNodeCount, (localPlayer is not null && localPlayer.IsDescendant( r.GameObject )) ? 0f : 1f ),
				Tint = new Vector4( Math.Clamp( tl.r, 0.02f, 2f ), Math.Clamp( tl.g, 0.02f, 2f ), Math.Clamp( tl.b, 0.02f, 2f ), 1f ),
				WorldMin = new Vector4( wMin.x - 1f, wMin.y - 1f, wMin.z - 1f, 0f ),
				WorldMax = new Vector4( wMax.x + 1f, wMax.y + 1f, wMax.z + 1f, 0f )
			} );
		}

		if ( _rigidDirty && _rigidNodes.Count > 0 )
		{
			_rigidDirty = false;
			EnsureRigidCapacity( _rigidNodes.Count, _rigidTris.Count );
			_rigidNodeBuf.SetData( CollectionsMarshal.AsSpan( _rigidNodes ) );
			_rigidTriBuf.SetData( CollectionsMarshal.AsSpan( _rigidTris ) );
			_rigidUvBuf.SetData( CollectionsMarshal.AsSpan( _rigidUvs ) );
			if ( _models.Count != _loggedRigidModels )
			{
				_loggedRigidModels = _models.Count;
				Log.Info( $"[SoftRTDynScene] Rigid BLAS cache: {_rigidTris.Count} tris, {_rigidNodes.Count} nodes across {_models.Count} models" );
			}
		}

		_lastInstanceCount = _instances.Count;
		if ( _lastInstanceCount > 0 )
			_instanceBuf.SetData( CollectionsMarshal.AsSpan( _instances ) );

		// 4. GPU-blit up to 16 newly discovered dynamic material textures into SoftRT_DynAtlas!
		if ( _pendingBlits.Count > 0 )
		{
			int inner = AtlasTileSize - 2;
			int n = Math.Min( _pendingBlits.Count, 16 );
			cl.ResourceBarrierTransition( _atlasTex, ResourceState.UnorderedAccess );
			cl.Attributes.Set( "DstAtlas", _atlasTex );
			for ( int i = 0; i < n; i++ )
			{
				var entry = _pendingBlits[i];
				int ox = ((int)entry.Slot % AtlasGrid) * AtlasTileSize;
				int oy = ((int)entry.Slot / AtlasGrid) * AtlasTileSize;
				cl.Attributes.Set( "SrcTex", entry.SrcTex );
				cl.Attributes.Set( "TileRect", new Vector4( ox, oy, AtlasTileSize, inner ) );
				cl.DispatchCompute( _atlasBlitCs, AtlasTileSize, AtlasTileSize, 1 );
				entry.Blitted = true;
				entry.Mat1.w = 1.0f;
			}
			_pendingBlits.RemoveRange( 0, n );
			_matsDirty = true;
		}

		if ( _matsDirty && _mats.Count > 0 )
		{
			_matsDirty = false;
			var packed = new Vector4[_mats.Count * 3];
			for ( int i = 0; i < _mats.Count; i++ )
			{
				packed[i * 3 + 0] = _mats[i].Mat0;
				packed[i * 3 + 1] = _mats[i].Mat1;
				packed[i * 3 + 2] = _mats[i].UvScale;
			}
			_matBuffer.SetData( packed );
		}

		cl.ResourceBarrierTransition( _atlasTex, ResourceState.NonPixelShaderResource );
		cl.Attributes.Set( "DynAtlas", _atlasTex );
		cl.Attributes.Set( "DynAtlasParams", new Vector4( AtlasGrid, AtlasTileSize, 1f / AtlasWidth, 1f / AtlasWidth ) );
		cl.Attributes.Set( "DynMats", _matBuffer );
		cl.Attributes.Set( "DynMatCount", _mats.Count );
		cl.Attributes.Set( "DynSkinNodes", _skinNodeBuf );
		cl.Attributes.Set( "DynSkinTris", _skinTriBuf );
		cl.Attributes.Set( "DynSkinUvs", _skinUvBuf );
		cl.Attributes.Set( "DynSkinNodeCount", _lastSkinNodeCount );
		cl.Attributes.Set( "DynSkinBoundsMin", _skinBoundsMin );
		cl.Attributes.Set( "DynSkinBoundsMax", _skinBoundsMax );
		cl.Attributes.Set( "DynRigidNodes", _rigidNodeBuf );
		cl.Attributes.Set( "DynRigidTris", _rigidTriBuf );
		cl.Attributes.Set( "DynRigidUvs", _rigidUvBuf );
		cl.Attributes.Set( "DynInstances", _instanceBuf );
		cl.Attributes.Set( "DynInstanceCount", _lastInstanceCount );
		cl.Attributes.Set( "HasDynScene", (_lastSkinNodeCount > 0 || _lastInstanceCount > 0) ? 1 : 0 );
	}

	int ResolveMaterialGroup( ModelFile file, string groupName )
	{
		if ( string.IsNullOrEmpty( groupName ) || file.MaterialGroups.Count == 0 ) return 0;
		for ( int i = 0; i < file.MaterialGroups.Count; i++ )
			if ( string.Equals( file.MaterialGroups[i].Name, groupName, StringComparison.OrdinalIgnoreCase ) ) return i;
		return 0;
	}

	int PickLod( ModelFile file, int maxPreferredTris )
	{
		int bestLod = 0;
		for ( int lod = 0; lod < Math.Min( file.LodCount, 3 ); lod++ )
		{
			int tris = 0;
			for ( int m = 0; m < file.Meshes.Count; m++ )
			{
				if ( !file.DrawsAtLod( m, lod ) ) continue;
				foreach ( var c in file.Meshes[m].DrawCalls )
					if ( c.Primitive == PrimitiveKind.Triangles ) tris += c.IndexCount / 3;
			}
			if ( tris > 0 )
			{
				bestLod = lod;
				if ( tris <= maxPreferredTris )
					return lod;
			}
		}
		return bestLod;
	}

	void BuildSkinTemplate( CachedModel cm, string matGroupName, BorealisVulkanRenderBackend backend )
	{
		var file = cm.File;
		int groupIdx = ResolveMaterialGroup( file, matGroupName );
		int lod = PickLod( file, 6000 );
		var list = new List<SkinnedSubMesh>( file.Meshes.Count * 2 );
		int totalTris = 0;

		for ( int m = 0; m < file.Meshes.Count; m++ )
		{
			if ( !file.DrawsAtLod( m, lod ) ) continue;
			var mesh = file.Meshes[m];
			bool isSkinned = mesh.IsSkinned;
			string[] boneNames = isSkinned ? mesh.Bones.Select( b => b.Name ).ToArray() : null;
			NMatrix[] invBind = isSkinned ? mesh.Bones.Select( b => b.InverseBindPose ).ToArray() : null;

			foreach ( var call in mesh.DrawCalls )
			{
				if ( call.Primitive != PrimitiveKind.Triangles || call.IndexCount < 3 || call.VertexBuffers.Count == 0 )
					continue;
				var matPath = file.MaterialFor( call.Material, groupIdx );
				uint matId = InternMaterial( matPath, backend );
				if ( _mats[(int)matId].Mat0.w < -0.5f )
					continue;

				var (vbIdx, vbOff) = call.VertexBuffers[0];
				var (ibIdx, ibOff) = call.IndexBuffer;
				if ( vbIdx >= mesh.VertexBuffers.Count || ibIdx >= mesh.IndexBuffers.Count )
					continue;

				var vb = mesh.VertexBuffers[vbIdx];
				var ib = mesh.IndexBuffers[ibIdx];
				if ( vb.Find( "POSITION" ) is not { } posF )
					continue;

				int firstV = vbOff / Math.Max( vb.Stride, 1 ) + call.BaseVertex;
				var ibReader = ib.GetReader();
				var vbReader = vb.GetReader();
				int idxCount = (call.IndexCount / 3) * 3;
				if ( idxCount < 3 ) continue;

				// Locate TEXCOORD0, BLENDINDICES, BLENDWEIGHT across all bound vertex streams.
				VertexField? uvF = null, biF = null, bwF = null;
				MeshVertexBuffer uvVb = null, biVb = null, bwVb = null;
				int uvFirst = 0, biFirst = 0, bwFirst = 0;
				for ( int s = 0; s < call.VertexBuffers.Count; s++ )
				{
					var (svbIdx, svbOff) = call.VertexBuffers[s];
					if ( svbIdx >= mesh.VertexBuffers.Count ) continue;
					var svb = mesh.VertexBuffers[svbIdx];
					int sf = svbOff / Math.Max( svb.Stride, 1 ) + call.BaseVertex;
					if ( uvVb is null && svb.Find( "TEXCOORD", 0 ) is { } uf ) { uvF = uf; uvVb = svb; uvFirst = sf; }
					if ( biVb is null && svb.Find( "BLENDINDICES", 0 ) is { } bif ) { biF = bif; biVb = svb; biFirst = sf; }
					if ( bwVb is null && svb.Find( "BLENDWEIGHT", 0 ) is { } bwf ) { bwF = bwf; bwVb = svb; bwFirst = sf; }
				}

				bool hasWeights = isSkinned && biVb is not null && biF is not null && bwVb is not null && bwF is not null;
				var biReader = biVb?.GetReader() ?? default;
				var bwReader = bwVb?.GetReader() ?? default;
				var uvReader = uvVb?.GetReader() ?? default;

				// Remap referenced indices densely so each vertex is skinned ONCE instead of 3-6x!
				var remap = new Dictionary<int, int>( Math.Min( call.VertexCount + 16, 4096 ) );
				var positions = new List<NVec3>( Math.Min( call.VertexCount + 16, 4096 ) );
				var uvs = new List<Vector2>( Math.Min( call.VertexCount + 16, 4096 ) );
				var bIdx = hasWeights ? new List<byte>( Math.Min( call.VertexCount * 4 + 64, 16384 ) ) : null;
				var bW = hasWeights ? new List<float>( Math.Min( call.VertexCount * 4 + 64, 16384 ) ) : null;
				var outIdx = new int[idxCount];

				for ( int i = 0; i < idxCount; i++ )
				{
					int orig = (int)ibReader[call.StartIndex + i];
					if ( !remap.TryGetValue( orig, out int dense ) )
					{
						dense = positions.Count;
						remap[orig] = dense;
						var p = vbReader.Read( posF, firstV + orig );
						positions.Add( new NVec3( p.X, p.Y, p.Z ) );

						if ( uvVb is not null && uvF is { } uf )
						{
							var uv = uvReader.Read( uf, uvFirst + orig );
							uvs.Add( new Vector2( float.IsFinite( uv.X ) ? uv.X : 0f, float.IsFinite( uv.Y ) ? uv.Y : 0f ) );
						}
						else
						{
							uvs.Add( Vector2.Zero );
						}

						if ( hasWeights )
						{
							var iv = biReader.Read( biF.Value, biFirst + orig );
							var wv = bwReader.Read( bwF.Value, bwFirst + orig );
							float ws = wv.X + wv.Y + wv.Z + wv.W;
							float invW = ws > 1e-4f ? 1f / ws : 0f;
							bIdx.Add( (byte)Math.Clamp( (int)iv.X, 0, Math.Max( boneNames.Length - 1, 0 ) ) );
							bIdx.Add( (byte)Math.Clamp( (int)iv.Y, 0, Math.Max( boneNames.Length - 1, 0 ) ) );
							bIdx.Add( (byte)Math.Clamp( (int)iv.Z, 0, Math.Max( boneNames.Length - 1, 0 ) ) );
							bIdx.Add( (byte)Math.Clamp( (int)iv.W, 0, Math.Max( boneNames.Length - 1, 0 ) ) );
							bW.Add( ws > 1e-4f ? wv.X * invW : 1f );
							bW.Add( ws > 1e-4f ? wv.Y * invW : 0f );
							bW.Add( ws > 1e-4f ? wv.Z * invW : 0f );
							bW.Add( ws > 1e-4f ? wv.W * invW : 0f );
						}
					}
					outIdx[i] = dense;
				}

				list.Add( new SkinnedSubMesh
				{
					Positions = positions.ToArray(),
					Uvs = uvs.ToArray(),
					Indices = outIdx,
					MatId = matId,
					MeshGroupMask = mesh.MeshGroupMask,
					IsSkinned = hasWeights,
					BoneIdx = bIdx?.ToArray(),
					BoneW = bW?.ToArray(),
					BoneNames = boneNames,
					InvBind = invBind,
					SkinMats = hasWeights ? new NMatrix[boneNames.Length] : null
				} );
				totalTris += idxCount / 3;
			}
		}

		cm.SkinMeshes = list;
		cm.SkinTriCount = totalTris;
		cm.LastMaterialGroup = groupIdx;
	}

	static ulong MixHash( ulong h, float v )
	{
		int q = (int)MathF.Round( float.IsFinite( v ) ? v * 256f : 0f );
		return (h ^ (uint)q) * 1099511628211ul;
	}

	static ulong ComputeSkinPoseHash( CachedModel cm, SkinnedModelRenderer sk )
	{
		ulong h = 14695981039346656037ul;
		var tx = sk.WorldTransform;
		h = MixHash( h, tx.Position.x );
		h = MixHash( h, tx.Position.y );
		h = MixHash( h, tx.Position.z );
		h = MixHash( h, tx.Rotation.x );
		h = MixHash( h, tx.Rotation.y );
		h = MixHash( h, tx.Rotation.z );
		h = MixHash( h, tx.Rotation.w );
		h = MixHash( h, tx.Scale.x );
		h = (h ^ sk.BodyGroups) * 1099511628211ul;

		if ( cm.SkinMeshes is { Count: > 0 } )
		{
			var boneSrc = sk.BoneMergeTarget ?? sk;
			var sm = cm.SkinMeshes[0];
			if ( sm.IsSkinned && sm.BoneNames is { Length: > 0 } names )
			{
				int step = Math.Max( 1, names.Length / 16 );
				for ( int i = 0; i < names.Length; i += step )
				{
					if ( boneSrc.TryGetBoneTransform( names[i], out var btx ) )
					{
						h = MixHash( h, btx.Position.x );
						h = MixHash( h, btx.Position.y );
						h = MixHash( h, btx.Position.z );
						h = MixHash( h, btx.Rotation.x );
						h = MixHash( h, btx.Rotation.y );
						h = MixHash( h, btx.Rotation.z );
						h = MixHash( h, btx.Rotation.w );
					}
				}
			}
		}
		return h;
	}

	NVec3[] _tmpVerts = new NVec3[4096];

	void AppendSkinnedTriangles( CachedModel cm, SkinnedModelRenderer sk )
	{
		if ( cm.SkinMeshes is null || cm.SkinMeshes.Count == 0 ) return;
		if ( _skinTris.Count >= MaxSkinTris ) return;

		var boneSrc = sk.BoneMergeTarget ?? sk;
		var worldTx = sk.WorldTransform;
		var worldScale = new NVec3( worldTx.Scale.x, worldTx.Scale.y, worldTx.Scale.z );
		var worldRot = new System.Numerics.Quaternion( worldTx.Rotation.x, worldTx.Rotation.y, worldTx.Rotation.z, worldTx.Rotation.w );
		var worldMat = NMatrix.CreateScale( worldScale ) * NMatrix.CreateFromQuaternion( worldRot ) * NMatrix.CreateTranslation( worldTx.Position.x, worldTx.Position.y, worldTx.Position.z );
		ulong mask = sk.BodyGroups;

		foreach ( var sm in cm.SkinMeshes )
		{
			if ( mask != ulong.MaxValue && sm.MeshGroupMask != 0 && (sm.MeshGroupMask & mask) == 0 )
				continue;

			int vCount = sm.Positions.Length;
			if ( _tmpVerts.Length < vCount )
				Array.Resize( ref _tmpVerts, Math.Max( vCount, _tmpVerts.Length * 2 ) );

			if ( sm.IsSkinned )
			{
				var names = sm.BoneNames;
				var inv = sm.InvBind;
				var mats = sm.SkinMats;
				for ( int b = 0; b < names.Length; b++ )
				{
					if ( boneSrc.TryGetBoneTransform( names[b], out var btx ) )
					{
						var bs = new NVec3( btx.Scale.x, btx.Scale.y, btx.Scale.z );
						var bq = new System.Numerics.Quaternion( btx.Rotation.x, btx.Rotation.y, btx.Rotation.z, btx.Rotation.w );
						var bw = NMatrix.CreateScale( bs ) * NMatrix.CreateFromQuaternion( bq ) * NMatrix.CreateTranslation( btx.Position.x, btx.Position.y, btx.Position.z );
						mats[b] = inv[b] * bw;
					}
					else
					{
						mats[b] = worldMat;
					}
				}

				for ( int v = 0; v < vCount; v++ )
				{
					var p = sm.Positions[v];
					int o = v * 4;
					float w0 = sm.BoneW[o + 0], w1 = sm.BoneW[o + 1], w2 = sm.BoneW[o + 2], w3 = sm.BoneW[o + 3];
					var acc = NVec3.Transform( p, mats[sm.BoneIdx[o + 0]] ) * w0;
					if ( w1 > 0.001f ) acc += NVec3.Transform( p, mats[sm.BoneIdx[o + 1]] ) * w1;
					if ( w2 > 0.001f ) acc += NVec3.Transform( p, mats[sm.BoneIdx[o + 2]] ) * w2;
					if ( w3 > 0.001f ) acc += NVec3.Transform( p, mats[sm.BoneIdx[o + 3]] ) * w3;
					_tmpVerts[v] = acc;
				}
			}
			else
			{
				for ( int v = 0; v < vCount; v++ )
					_tmpVerts[v] = NVec3.Transform( sm.Positions[v], worldMat );
			}

			var idx = sm.Indices;
			var uvs = sm.Uvs;
			uint matId = sm.MatId;
			for ( int i = 0; i + 2 < idx.Length && _skinTris.Count < MaxSkinTris; i += 3 )
			{
				int i0 = idx[i], i1 = idx[i + 1], i2 = idx[i + 2];
				var p0 = _tmpVerts[i0];
				var p1 = _tmpVerts[i1];
				var p2 = _tmpVerts[i2];
				Vector3 a = new( p0.X, p0.Y, p0.Z );
				Vector3 ab = new( p1.X - p0.X, p1.Y - p0.Y, p1.Z - p0.Z );
				Vector3 ac = new( p2.X - p0.X, p2.Y - p0.Y, p2.Z - p0.Z );
				if ( Vector3.Cross( ab, ac ).LengthSquared < 0.01f )
					continue;

				var uv0 = uvs[i0];
				var uv1 = uvs[i1];
				var uv2 = uvs[i2];
				float bu = MathF.Floor( MathF.Min( uv0.x, MathF.Min( uv1.x, uv2.x ) ) );
				float bv = MathF.Floor( MathF.Min( uv0.y, MathF.Min( uv1.y, uv2.y ) ) );

				_skinTris.Add( new BvhTriGpu { A = a, MatId = matId, AB = ab, AC = ac } );
				_skinUvs.Add( new BvhUvGpu
				{
					Uv0 = PackHalf2( uv0.x - bu, uv0.y - bv ),
					Uv1 = PackHalf2( uv1.x - bu, uv1.y - bv ),
					Uv2 = PackHalf2( uv2.x - bu, uv2.y - bv )
				} );
			}
		}
	}

	void BuildRigidBlas( CachedModel cm, string matGroupName, BorealisVulkanRenderBackend backend )
	{
		cm.RigidBuilt = true;
		var file = cm.File;
		int groupIdx = ResolveMaterialGroup( file, matGroupName );
		int lod = PickLod( file, 10000 );

		var localTris = new List<BvhTriGpu>( 1024 );
		var localUvs = new List<BvhUvGpu>( 1024 );
		for ( int m = 0; m < file.Meshes.Count; m++ )
		{
			if ( !file.DrawsAtLod( m, lod ) ) continue;
			var mesh = file.Meshes[m];
			foreach ( var call in mesh.DrawCalls )
			{
				if ( call.Primitive != PrimitiveKind.Triangles || call.IndexCount < 3 || call.VertexBuffers.Count == 0 )
					continue;
				var matPath = file.MaterialFor( call.Material, groupIdx );
				uint matId = InternMaterial( matPath, backend );
				if ( _mats[(int)matId].Mat0.w < -0.5f )
					continue;

				var (vbIdx, vbOff) = call.VertexBuffers[0];
				var (ibIdx, ibOff) = call.IndexBuffer;
				if ( vbIdx >= mesh.VertexBuffers.Count || ibIdx >= mesh.IndexBuffers.Count )
					continue;

				var vb = mesh.VertexBuffers[vbIdx];
				var ib = mesh.IndexBuffers[ibIdx];
				if ( vb.Find( "POSITION" ) is not { } posF )
					continue;

				int firstV = vbOff / Math.Max( vb.Stride, 1 ) + call.BaseVertex;
				var ibReader = ib.GetReader();
				var vbReader = vb.GetReader();
				VertexField? uvF = null;
				MeshVertexBuffer uvVb = null;
				int uvFirst = 0;
				for ( int s = 0; s < call.VertexBuffers.Count; s++ )
				{
					var (svbIdx, svbOff) = call.VertexBuffers[s];
					if ( svbIdx >= mesh.VertexBuffers.Count ) continue;
					var svb = mesh.VertexBuffers[svbIdx];
					if ( svb.Find( "TEXCOORD", 0 ) is { } uf )
					{
						uvF = uf; uvVb = svb; uvFirst = svbOff / Math.Max( svb.Stride, 1 ) + call.BaseVertex; break;
					}
				}
				var uvReader = uvVb?.GetReader() ?? default;

				for ( int i = 0; i + 2 < call.IndexCount && _rigidTris.Count + localTris.Count < MaxRigidTris; i += 3 )
				{
					int i0 = (int)ibReader[call.StartIndex + i];
					int i1 = (int)ibReader[call.StartIndex + i + 1];
					int i2 = (int)ibReader[call.StartIndex + i + 2];
					var v0 = vbReader.Read( posF, firstV + i0 );
					var v1 = vbReader.Read( posF, firstV + i1 );
					var v2 = vbReader.Read( posF, firstV + i2 );
					Vector3 a = new( v0.X, v0.Y, v0.Z );
					Vector3 ab = new( v1.X - v0.X, v1.Y - v0.Y, v1.Z - v0.Z );
					Vector3 ac = new( v2.X - v0.X, v2.Y - v0.Y, v2.Z - v0.Z );
					if ( Vector3.Cross( ab, ac ).LengthSquared < 0.01f )
						continue;

					Vector2 uv0 = default, uv1 = default, uv2 = default;
					if ( uvVb is not null && uvF is { } uf )
					{
						var t0 = uvReader.Read( uf, uvFirst + i0 );
						var t1 = uvReader.Read( uf, uvFirst + i1 );
						var t2 = uvReader.Read( uf, uvFirst + i2 );
						uv0 = new Vector2( float.IsFinite( t0.X ) ? t0.X : 0f, float.IsFinite( t0.Y ) ? t0.Y : 0f );
						uv1 = new Vector2( float.IsFinite( t1.X ) ? t1.X : 0f, float.IsFinite( t1.Y ) ? t1.Y : 0f );
						uv2 = new Vector2( float.IsFinite( t2.X ) ? t2.X : 0f, float.IsFinite( t2.Y ) ? t2.Y : 0f );
					}
					float bu = MathF.Floor( MathF.Min( uv0.x, MathF.Min( uv1.x, uv2.x ) ) );
					float bv = MathF.Floor( MathF.Min( uv0.y, MathF.Min( uv1.y, uv2.y ) ) );

					localTris.Add( new BvhTriGpu { A = a, MatId = matId, AB = ab, AC = ac } );
					localUvs.Add( new BvhUvGpu
					{
						Uv0 = PackHalf2( uv0.x - bu, uv0.y - bv ),
						Uv1 = PackHalf2( uv1.x - bu, uv1.y - bv ),
						Uv2 = PackHalf2( uv2.x - bu, uv2.y - bv )
					} );
				}
			}
		}

		if ( localTris.Count == 0 ) return;
		var localNodes = new List<BvhNodeGpu>( localTris.Count * 2 );
		int nCount = BuildFlatBvh( localTris, localUvs, localNodes );
		if ( nCount <= 0 || _rigidNodes.Count + nCount > MaxRigidNodes || _rigidTris.Count + localTris.Count > MaxRigidTris )
			return;

		cm.RigidNodeOffset = _rigidNodes.Count;
		cm.RigidTriOffset = _rigidTris.Count;
		cm.RigidNodeCount = nCount;
		cm.RigidLocalMin = localNodes[0].Mins;
		cm.RigidLocalMax = localNodes[0].Maxs;
		_rigidNodes.AddRange( localNodes );
		_rigidTris.AddRange( localTris );
		_rigidUvs.AddRange( localUvs );
		_rigidDirty = true;
	}

	// Zero-allocation iterative depth-first midpoint BVH builder (exact same node/leaf encoding as Bvh.cs).
	int BuildFlatBvh( List<BvhTriGpu> tris, List<BvhUvGpu> uvs, List<BvhNodeGpu> outNodes )
	{
		outNodes.Clear();
		int count = tris.Count;
		if ( count == 0 ) return 0;

		if ( _buildOrder.Length < count )
		{
			int cap = Math.Max( count, _buildOrder.Length * 2 );
			_buildMins = new Vector3[cap];
			_buildMaxs = new Vector3[cap];
			_buildCenters = new Vector3[cap];
			_buildOrder = new int[cap];
			_sortedTris = new BvhTriGpu[cap];
			_sortedUvs = new BvhUvGpu[cap];
		}

		for ( int i = 0; i < count; i++ )
		{
			var t = tris[i];
			Vector3 b = t.A + t.AB;
			Vector3 c = t.A + t.AC;
			Vector3 mn = Vector3.Min( t.A, Vector3.Min( b, c ) );
			Vector3 mx = Vector3.Max( t.A, Vector3.Max( b, c ) );
			_buildMins[i] = mn;
			_buildMaxs[i] = mx;
			_buildCenters[i] = (mn + mx) * 0.5f;
			_buildOrder[i] = i;
		}

		BuildRecursive( 0, count, 0, outNodes );

		for ( int i = 0; i < count; i++ )
		{
			_sortedTris[i] = tris[_buildOrder[i]];
			_sortedUvs[i] = uvs[_buildOrder[i]];
		}
		tris.Clear();
		uvs.Clear();
		for ( int i = 0; i < count; i++ )
		{
			tris.Add( _sortedTris[i] );
			uvs.Add( _sortedUvs[i] );
		}
		return outNodes.Count;
	}

	void BuildRecursive( int start, int end, int depth, List<BvhNodeGpu> outNodes )
	{
		Vector3 bMin = new( float.MaxValue ), bMax = new( float.MinValue );
		Vector3 cMin = new( float.MaxValue ), cMax = new( float.MinValue );
		for ( int i = start; i < end; i++ )
		{
			int id = _buildOrder[i];
			bMin = Vector3.Min( bMin, _buildMins[id] );
			bMax = Vector3.Max( bMax, _buildMaxs[id] );
			cMin = Vector3.Min( cMin, _buildCenters[id] );
			cMax = Vector3.Max( cMax, _buildCenters[id] );
		}

		int nodeIdx = outNodes.Count;
		int n = end - start;
		if ( n <= 4 || (depth >= 24 && n <= 7) )
		{
			outNodes.Add( new BvhNodeGpu { Mins = bMin, Maxs = bMax, Leaf = (start << 3) | n, Skip = nodeIdx + 1 } );
			return;
		}

		outNodes.Add( default );
		Vector3 ext = cMax - cMin;
		int axis = ext.x >= ext.y && ext.x >= ext.z ? 0 : (ext.y >= ext.z ? 1 : 2);
		float split = 0.5f * ((axis == 0 ? cMin.x + cMax.x : axis == 1 ? cMin.y + cMax.y : cMin.z + cMax.z));

		int l = start, r = end - 1;
		while ( l <= r )
		{
			float cv = axis == 0 ? _buildCenters[_buildOrder[l]].x : axis == 1 ? _buildCenters[_buildOrder[l]].y : _buildCenters[_buildOrder[l]].z;
			if ( cv < split ) l++;
			else
			{
				(_buildOrder[l], _buildOrder[r]) = (_buildOrder[r], _buildOrder[l]);
				r--;
			}
		}
		int mid = (l > start && l < end) ? l : (start + n / 2);

		BuildRecursive( start, mid, depth + 1, outNodes );
		BuildRecursive( mid, end, depth + 1, outNodes );
		outNodes[nodeIdx] = new BvhNodeGpu { Mins = bMin, Maxs = bMax, Leaf = -1, Skip = outNodes.Count };
	}

	static uint PackHalf2( float x, float y )
	{
		uint lo = BitConverter.HalfToUInt16Bits( (Half)Math.Clamp( x, -512f, 512f ) );
		uint hi = BitConverter.HalfToUInt16Bits( (Half)Math.Clamp( y, -512f, 512f ) );
		return lo | (hi << 16);
	}

	static float ReadFloat( Borealis.Source2.Materials.MaterialFile f, string key, float fallback )
	{
		if ( f is null ) return fallback;
		if ( f.Floats is not null && f.Floats.TryGetValue( key, out var fv ) && float.IsFinite( fv ) ) return fv;
		if ( f.Ints is not null && f.Ints.TryGetValue( key, out var iv ) ) return iv;
		return fallback;
	}

	static int ReadInt( Borealis.Source2.Materials.MaterialFile f, string key, int fallback )
	{
		if ( f is null ) return fallback;
		if ( f.Ints is not null && f.Ints.TryGetValue( key, out var iv ) ) return iv;
		if ( f.Floats is not null && f.Floats.TryGetValue( key, out var fv ) && float.IsFinite( fv ) ) return (int)fv;
		return fallback;
	}

	static Vector2 ReadVec2( Borealis.Source2.Materials.MaterialFile f, string key, Vector2 fallback )
	{
		if ( f?.Vectors is not null && f.Vectors.TryGetValue( key, out var v ) && v is { Length: >= 2 } && float.IsFinite( v[0] ) && float.IsFinite( v[1] ) )
			return new Vector2( v[0], v[1] );
		return fallback;
	}

	static (Vector4 AlbedoRough, Vector4 MetalEmissive) HeuristicColor( string path )
	{
		var p = path.ToLowerInvariant();
		float em = (p.Contains( "emissive" ) || p.Contains( "neon" ) || p.Contains( "fire" ) || p.Contains( "flame" )) ? 1.8f : 0.0f;
		if ( p.Contains( "skin" ) || p.Contains( "head" ) || p.Contains( "body" ) ) return (new Vector4( 0.54f, 0.34f, 0.24f, 0.55f ), new Vector4( 0f, em, 0f, 0f ));
		if ( p.Contains( "chrome" ) || p.Contains( "mirror" ) || p.Contains( "metal" ) || p.Contains( "steel" ) ) return (new Vector4( 0.45f, 0.46f, 0.48f, 0.35f ), new Vector4( 0.85f, em, 0f, 0f ));
		if ( p.Contains( "wood" ) || p.Contains( "crate" ) ) return (new Vector4( 0.32f, 0.22f, 0.13f, 0.78f ), new Vector4( 0f, em, 0f, 0f ));
		return (new Vector4( 0.38f, 0.38f, 0.38f, 0.65f ), new Vector4( 0f, em, 0f, 0f ));
	}

	public void Dispose()
	{
		_atlasTex?.Dispose(); _atlasTex = null;
		_matBuffer?.Dispose(); _matBuffer = null;
		_skinNodeBuf?.Dispose(); _skinNodeBuf = null;
		_skinTriBuf?.Dispose(); _skinTriBuf = null;
		_skinUvBuf?.Dispose(); _skinUvBuf = null;
		_rigidNodeBuf?.Dispose(); _rigidNodeBuf = null;
		_rigidTriBuf?.Dispose(); _rigidTriBuf = null;
		_rigidUvBuf?.Dispose(); _rigidUvBuf = null;
		_instanceBuf?.Dispose(); _instanceBuf = null;
		_models.Clear();
		_mats.Clear();
		_matIndex.Clear();
		_pendingBlits.Clear();
		_skinCache.Clear();
		_staleSkinKeys.Clear();
	}
}
