using Sandbox.Rendering;
using System.Threading;
using System.Threading.Tasks;

/// <summary>
/// Diagnostic and output modes for SoftRT BVH ray-traced lighting override.
/// </summary>
public enum SoftRTViewMode
{
	Combined = 0,
	Original = 1,
	DirectSunShadow = 2,
	IndirectGI = 3,
	SkyOcclusion = 4,
	Reflections = 5,
	BvhAlbedo = 6,
	AmbientOcclusion = 7
}

/// <summary>
/// One-click quality presets for SoftRT. Selecting Custom preserves manual slider adjustments.
/// </summary>
public enum SoftRTQualityPreset
{
	Custom = 0,
	Performance = 1,
	Balanced = 2,
	High = 3,
	Ultra = 4
}

/// <summary>
/// Sun &amp; sky lighting presets (MapDefault follows the loaded map's directional light).
/// </summary>
public enum SoftRTTimeOfDay
{
	MapDefault = 0,
	Noon = 1,
	GoldenHour = 2,
	Sunset = 3,
	Night = 4,
	Overcast = 5
}

/// <summary>
/// Full compute BVH ray-traced PBR lighting override for any loaded s&amp;box map (no hardware RayQuery required).
/// Strips baked lightmaps/probes/envmaps to expose pure unlit PBR albedo, then lights the scene with
/// LOD-optimized GPU BVH sun shadows, exact Source 2 dynamic lights (flashlight, physgun, weapons, lamps),
/// 2-bounce colored GI, per-material roughness/metallic/emissive shading, and a 3-pass SVGF A-Trous denoiser.
/// </summary>
[Title( "SoftRT" ), Icon( "flare" ), ClassName( "softrt" )]
public sealed class SoftRT : PostProcessPass
{
	[Property, Title( "Override Lighting" )]
	public bool OverrideLighting { get; set; } = true;

	[Property, Title( "View Mode" )]
	public SoftRTViewMode ViewMode { get; set; } = SoftRTViewMode.Combined;


	[Property, Category( "Presets" ), Title( "Quality Preset" )]
	public SoftRTQualityPreset QualityPreset { get; set; } = SoftRTQualityPreset.Balanced;

	[Property, Category( "Presets" ), Title( "Time of Day" )]
	public SoftRTTimeOfDay TimeOfDay { get; set; } = SoftRTTimeOfDay.MapDefault;

	[Property, Category( "Ambient Occlusion" ), Title( "Enable RTAO" )]
	public bool EnableRTAO { get; set; } = true;

	[Property, Category( "Ambient Occlusion" ), Range( 0, 1 ), Title( "AO Strength" )]
	public float AoStrength { get; set; } = 0.85f;

	[Property, Category( "Ambient Occlusion" ), Range( 16, 256 ), Title( "AO Radius" )]
	public float AoRadius { get; set; } = 96.0f;

	[Property, Category( "Ambient Occlusion" ), Range( 1, 4 ), Title( "AO Rays" )]
	public int AoRays { get; set; } = 2;

	[Property, Category( "Materials" ), Title( "Subsurface Scattering" )]
	public bool EnableSSS { get; set; } = true;

	[Property, Category( "Materials" ), Range( 0, 2 ), Title( "SSS Strength" )]
	public float SssStrength { get; set; } = 0.65f;

	[Property, Category( "Sun" ), Title( "Follow Scene Sun" )]
	public bool FollowSceneSun { get; set; } = true;

	[Property, Category( "Sun" ), Range( 5, 85 ), Title( "Sun Elevation" )]
	public float SunElevation { get; set; } = 48.0f;

	[Property, Category( "Sun" ), Range( 0, 360 ), Title( "Sun Azimuth" )]
	public float SunAzimuth { get; set; } = 38.0f;

	[Property, Category( "Sun" ), Title( "Sun Color" )]
	public Color SunColor { get; set; } = Color.White;

	[Property, Category( "Sun" ), Range( 0, 8 ), Title( "Sun Intensity" )]
	public float SunIntensity { get; set; } = 1.0f;

	[Property, Category( "Sun" ), Range( 0, 0.08f ), Title( "Sun Softness" )]
	public float SunRadius { get; set; } = 0.02f;

	[Property, Category( "Sun" ), Title( "Contact-Hardening Shadows" )]
	public bool ContactHardening { get; set; } = true;

	[Property, Category( "Dynamic Lights" ), Title( "Ray-Trace Dynamic Lights" )]
	public bool EnableDynamicLights { get; set; } = true;

	[Property, Category( "Dynamic Lights" ), Range( 0.25f, 6.0f ), Title( "Dynamic Light Scale" )]
	public float DynamicLightScale { get; set; } = 1.2f;

	[Property, Category( "Dynamic Lights" ), Title( "Viewmodel Lighting" )]
	public bool ViewmodelLighting { get; set; } = true;

	[Property, Category( "Materials" ), Title( "PBR Materials" )]
	public bool EnablePbrMaterials { get; set; } = true;

	[Property, Category( "Materials" ), Range( 0.25f, 2.0f ), Title( "Roughness Scale" )]
	public float RoughnessScale { get; set; } = 1.0f;

	[Property, Category( "Materials" ), Range( 0, 2.5f ), Title( "Specular Strength" )]
	public float SpecularStrength { get; set; } = 1.0f;

	[Property, Category( "Indirect GI" ), Range( 1, 4 ), Title( "GI Bounces" )]
	public int GiBounces { get; set; } = 1;

	[Property, Category( "Indirect GI" ), Range( 1, 12 ), Title( "GI Rays (non-ReSTIR)" )]
	public int GiRays { get; set; } = 2;

	[Property, Category( "ReSTIR GI" ), Title( "Enable ReSTIR GI" )]
	public bool EnableReSTIR { get; set; } = true;

	[Property, Category( "ReSTIR GI" ), Range( 4, 28 ), Title( "Temporal History (M)" )]
	public int MaxTemporalM { get; set; } = 20;

	[Property, Category( "ReSTIR GI" ), Range( 0, 8 ), Title( "Spatial Neighbors" )]
	public int SpatialSamples { get; set; } = 8;

	[Property, Category( "ReSTIR GI" ), Range( 4, 24 ), Title( "Spatial Radius" )]
	public float SpatialRadius { get; set; } = 16.0f;

	[Property, Category( "ReSTIR GI" ), Title( "Spatial Visibility Check" )]
	public bool SpatialVisibilityCheck { get; set; } = true;

	[Property, Category( "Indirect GI" ), Range( 256, 8192 ), Title( "GI Distance" )]
	public float GiMaxDist { get; set; } = 2560.0f;

	[Property, Category( "Indirect GI" ), Range( 0, 4 ), Title( "GI Intensity" )]
	public float GiIntensity { get; set; } = 0.95f;

	[Property, Category( "Indirect GI" ), Range( 0, 1 ), Title( "Sky Fill" )]
	public float AmbientStrength { get; set; } = 0.12f;

	[Property, Category( "Reflections" ), Title( "Hybrid SSR + BVH" )]
	public bool EnableHybridSsr { get; set; } = true;

	[Property, Category( "Reflections" ), Title( "Textured BVH Reflections" )]
	public bool EnableTexturedRefl { get; set; } = true;

	/// <summary> Scales per-texel normal-map tilt on top of the smooth BVH normal. 0 = flat (vertex normals only), 1 = authored strength, 2 = exaggerated relief. </summary>
	[Property, Category( "Materials" ), Range( 0, 2 ), Title( "Normal Map Strength" )]
	public float NormalStrength { get; set; } = 1.0f;

	/// <summary> Parallax Occlusion Mapping depth on textured BVH surfaces (primary + reflection hits). 0 = off, 1 = realistic brick/groove depth, higher = exaggerated. </summary>
	[Property, Category( "Materials" ), Range( 0, 1.5f ), Title( "Parallax Strength" )]
	public float ParallaxStrength { get; set; } = 0.5f;

	[Property, Category( "Reflections" ), Title( "Entity & Player Reflections" )]
	public bool EnableEntityReflections { get; set; } = true;

	[Property, Category( "Reflections" ), Title( "Glass Fresnel Reflections" )]
	public bool EnableGlassReflections { get; set; } = true;

	[Property, Category( "Reflections" ), Range( 0, 2 ), Title( "Glass Reflectivity" )]
	public float GlassReflectivity { get; set; } = 1.0f;

	[Property, Category( "Reflections" ), Range( 0, 2 ), Title( "Reflection Strength" )]
	public float ReflectionStrength { get; set; } = 1.0f;

	[Property, Category( "Reflections" ), Range( 0.05f, 1 ), Title( "Roughness Cutoff" )]
	public float RoughnessCutoff { get; set; } = 0.42f;

	[Property, Category( "Reflections" ), Range( 0, 1 ), Title( "Force Gloss" )]
	public float ForceGloss { get; set; } = 0.0f;

	[Property, Category( "Dynamic Lights" ), Title( "Player Capsule Shadow" )]
	public bool EnablePlayerShadow { get; set; } = true;

	[Property, Category( "Dynamic Lights" ), Title( "Dynamic Mesh Shadows" )]
	public bool EnableDynamicShadows { get; set; } = true;

	[Property, Category( "Denoiser" ), Title( "SVGF Denoiser" )]
	public bool Denoise { get; set; } = true;

	[Property, Category( "Denoiser" ), Range( 0.25f, 2.5f ), Title( "Denoise Strength" )]
	public float DenoiseStrength { get; set; } = 1.0f;

	[Property, Category( "Denoiser" ), Title( "Temporal Accumulation" )]
	public bool TemporalAccumulation { get; set; } = true;

	[Property, Category( "Denoiser" ), Range( 0.04f, 0.5f ), Title( "Temporal Blend" )]
	public float TemporalAlpha { get; set; } = 0.10f;

	[Property, Category( "Denoiser" ), Title( "Animate Jitter" )]
	public bool AnimateJitter { get; set; } = true;

	[Property, Category( "Quality" ), Range( 0.25f, 1.0f ), Title( "RT Resolution Scale" )]
	public float ResolutionScale { get; set; } = 0.5f;

	[Property, Category( "Quality" ), Range( 0.25f, 3.0f ), Title( "Exposure" )]
	public float Exposure { get; set; } = 1.0f;

	[Property, Category( "Quality" ), Range( 0.5f, 12.0f ), Title( "Firefly Clamp" )]
	public float MaxBounceLuminance { get; set; } = 3.5f;

	readonly ComputeShader _traceCs = new( "postprocess/softrt/softrt_bvh_trace_cs" );
	readonly ComputeShader _restirTemporalCs = new( "postprocess/softrt/softrt_restir_temporal_cs" );
	readonly ComputeShader _restirSpatialCs = new( "postprocess/softrt/softrt_restir_spatial_cs" );
	readonly ComputeShader _reflCs = new( "postprocess/softrt/softrt_bvh_refl_cs" );
	readonly ComputeShader _denoiseCs = new( "postprocess/softrt/softrt_bvh_denoise_cs" );
	readonly ComputeShader _copyCs = new( "postprocess/softrt/softrt_copy_cs" );
	readonly Material _compositeMat = Material.FromShader( "postprocess/softrt/softrt.shader" );
	CommandList _cl;

	const int MaxDynamicLights = 128;
	const int MaxPlayerCapsules = 48;
	const int MaxFireSpheres = 16;
	readonly List<Vector4> _lightData = new( MaxDynamicLights * 4 );
	readonly List<Vector4> _capsuleData = new( MaxPlayerCapsules * 2 );
	readonly List<Vector4> _fireSphereData = new( MaxFireSpheres * 2 );
	readonly List<Vector4> _waterLiveData = new( 32 );
	GpuBuffer<Vector4> _lightBuffer;
	GpuBuffer<Vector4> _playerCapsuleBuffer;
	GpuBuffer<Vector4> _fireSphereBuffer;
	GpuBuffer<Vector4> _waterLiveBuffer;
	SoftRTDynScene _dynScene;
	int _lastLoggedWaterCount = -1;
	int _lastLoggedDynCount = -1;
	SoftRTQualityPreset _lastAppliedPreset = SoftRTQualityPreset.Balanced;
	SoftRTTimeOfDay _lastTimeOfDay = SoftRTTimeOfDay.MapDefault;
	int _lastGiBounces = 1;

	// MapDefault calibration gains on top of the map's authored light_environment sun / sky-ambient values.
	float _mapSunGain = 1.0f;
	float _mapSkyGain = 1.0f;

	[ConCmd( "softrt_map_gain" )]
	public static void SetMapRigGainCommand( float sunGain, float skyGain )
	{
		if ( Game.ActiveScene?.GetSystem<SoftRTSystem>()?.Effect is { } fx )
		{
			fx._mapSunGain = sunGain;
			fx._mapSkyGain = skyGain;
			Log.Info( $"[SoftRT] MapDefault rig gains: sun={sunGain:F3} sky={skyGain:F3}" );
		}
	}

	public bool IsBvhReady => _bvh is not null;
	public bool IsBvhLoading => _bvhTask is not null;

	public void ResetDefaults()
	{
		OverrideLighting = true;
		ViewMode = SoftRTViewMode.Combined;
		QualityPreset = SoftRTQualityPreset.Balanced;
		_lastAppliedPreset = SoftRTQualityPreset.Balanced;
		TimeOfDay = SoftRTTimeOfDay.MapDefault;
		FollowSceneSun = true;
		SunElevation = 48.0f;
		SunAzimuth = 38.0f;
		SunColor = Color.White;
		SunIntensity = 1.0f;
		SunRadius = 0.02f;
		ContactHardening = true;
		EnableDynamicLights = true;
		DynamicLightScale = 1.2f;
		ViewmodelLighting = true;
		EnablePlayerShadow = true;
		EnableDynamicShadows = true;
		EnablePbrMaterials = true;
		RoughnessScale = 1.0f;
		SpecularStrength = 1.0f;
		EnableSSS = true;
		SssStrength = 0.65f;
		EnableRTAO = true;
		AoStrength = 0.85f;
		AoRadius = 96.0f;
		AoRays = 2;
		GiBounces = 1;
		GiRays = 2;
		EnableReSTIR = true;
		MaxTemporalM = 20;
		SpatialSamples = 8;
		SpatialRadius = 16.0f;
		SpatialVisibilityCheck = true;
		GiMaxDist = 2560.0f;
		GiIntensity = 0.95f;
		AmbientStrength = 0.12f;
		EnableHybridSsr = true;
		EnableTexturedRefl = true;
		NormalStrength = 1.0f;
		ParallaxStrength = 0.5f;
		EnableEntityReflections = true;
		EnableGlassReflections = true;
		GlassReflectivity = 1.0f;
		ReflectionStrength = 1.0f;
		RoughnessCutoff = 0.42f;
		ForceGloss = 0.0f;
		Denoise = true;
		DenoiseStrength = 1.0f;
		TemporalAccumulation = true;
		TemporalAlpha = 0.10f;
		AnimateJitter = true;
		ResolutionScale = 0.5f;
		Exposure = 1.0f;
		MaxBounceLuminance = 3.5f;
		_histValid = false;
		_hasPrevLit = false;
	}

	readonly Texture[] _giHist = new Texture[2];
	readonly Texture[] _sunHist = new Texture[2];
	readonly Texture[] _directHist = new Texture[2];
	readonly Texture[] _normalHist = new Texture[2];
	readonly Texture[] _momentsHist = new Texture[2];
	readonly Texture[] _resPosHist = new Texture[2];
	readonly Texture[] _resRadHist = new Texture[2];
	readonly Texture[] _resNormHist = new Texture[2];
	int _histIdx;
	bool _histValid;
	Vector3 _lastCamPos;
	uint _frameCounter;

	Texture _matTex;
	Texture _albedoTex;
	Texture _shadowPenumbraTex;
	Texture _vmLightTex;
	Texture _vmTraceTex;
	Texture _reprojTex;
	Texture _prevLitTex;
	bool _hasPrevLit;
	Texture _giA, _giB;
	Texture _sunA, _sunB;
	Texture _directA, _directB;
	Texture _reflRaw, _reflA, _reflB;

	SoftRTBvh _bvh;
	int _bvhFailures;
	double _bvhRetryAt, _sceneCheckAt, _sceneChangedAt, _bvhBuiltAt;
	ulong _pendingSceneHash;
	Task<SoftRTBvh> _bvhTask;
	CancellationTokenSource _bvhCts;
	Scene _bvhScene;

	bool _overrideActive;
	Scene _overrideScene;
	bool _savedPreviewEnabled = true;
	bool _ownsDepthNormals;
	Vector3 _savedSunDir = new Vector3( 0.45f, 0.35f, 0.82f ).Normal;
	Vector3 _savedSunLinear;
	bool _hasSavedSunLinear;
	Vector3 _savedSkyAmbientLinear;
	Vector3 _savedSkyTintLinear = Vector3.One;
	bool _hasSavedSkyAmbient;
	GameObject _ambientGo;
	readonly List<Component> _disabledComponents = new();

	void ApplyQualityPresetIfChanged()
	{
		if ( QualityPreset == _lastAppliedPreset ) return;
		_lastAppliedPreset = QualityPreset;
		switch ( QualityPreset )
		{
			case SoftRTQualityPreset.Performance:
				ResolutionScale = 0.35f;
				GiBounces = 1;
				AoRays = 1;
				SpatialSamples = 4;
				SpatialVisibilityCheck = false;
				EnableDynamicShadows = false;
				EnableGlassReflections = false;
				RoughnessCutoff = 0.32f;
				break;
			case SoftRTQualityPreset.Balanced:
				ResolutionScale = 0.5f;
				GiBounces = 1;
				AoRays = 2;
				SpatialSamples = 8;
				SpatialVisibilityCheck = true;
				EnableDynamicShadows = true;
				EnableGlassReflections = true;
				RoughnessCutoff = 0.42f;
				break;
			case SoftRTQualityPreset.High:
				ResolutionScale = 0.75f;
				GiBounces = 2;
				AoRays = 3;
				SpatialSamples = 8;
				SpatialVisibilityCheck = true;
				EnableDynamicShadows = true;
				EnableGlassReflections = true;
				RoughnessCutoff = 0.50f;
				break;
			case SoftRTQualityPreset.Ultra:
				ResolutionScale = 1.0f;
				GiBounces = 3;
				AoRays = 4;
				SpatialSamples = 8;
				SpatialVisibilityCheck = true;
				EnableDynamicShadows = true;
				EnableGlassReflections = true;
				RoughnessCutoff = 0.60f;
				break;
		}
	}

	void EnsureTargets( int width, int height )
	{
		float scale = Math.Clamp( ResolutionScale, 0.25f, 1.0f );
		int halfW = Math.Max( 1, (int)MathF.Round( width * scale ) );
		int halfH = Math.Max( 1, (int)MathF.Round( height * scale ) );
		if ( _giHist[0] is not null && _giHist[0].Width == halfW && _giHist[0].Height == halfH )
			return;

		DisposeTargets();

		for ( int i = 0; i < 2; i++ )
		{
			_giHist[i] = MakeUav( halfW, halfH, $"SoftRT_GiHist{i}" );
			_sunHist[i] = MakeUav( halfW, halfH, $"SoftRT_SunHist{i}" );
			_directHist[i] = MakeUav( halfW, halfH, $"SoftRT_DirectHist{i}" );
			_normalHist[i] = MakeUav( halfW, halfH, $"SoftRT_NormalHist{i}" );
			_momentsHist[i] = MakeUav( halfW, halfH, $"SoftRT_MomentsHist{i}" );
			_resPosHist[i] = MakeUav32( halfW, halfH, $"SoftRT_ResPosHist{i}" );
			_resRadHist[i] = MakeUav( halfW, halfH, $"SoftRT_ResRadHist{i}" );
			_resNormHist[i] = MakeUav( halfW, halfH, $"SoftRT_ResNormHist{i}" );
		}
		_matTex = MakeUav( halfW, halfH, "SoftRT_Mat" );
		_albedoTex = MakeUav( halfW, halfH, "SoftRT_Albedo" );
		_shadowPenumbraTex = MakeUav( halfW, halfH, "SoftRT_ShadowPenumbra" );
		_vmLightTex = MakeUav( 4, 1, "SoftRT_VmLight" );
		_vmTraceTex = MakeUav( halfW, halfH, "SoftRT_VmTrace" );
		_reprojTex = MakeUav( halfW, halfH, "SoftRT_Reproj" );
		_prevLitTex = MakeUav( halfW, halfH, "SoftRT_PrevLit" );
		_hasPrevLit = false;
		_giA = MakeUav( halfW, halfH, "SoftRT_GiA" );
		_giB = MakeUav( halfW, halfH, "SoftRT_GiB" );
		_sunA = MakeUav( halfW, halfH, "SoftRT_SunA" );
		_sunB = MakeUav( halfW, halfH, "SoftRT_SunB" );
		_directA = MakeUav( halfW, halfH, "SoftRT_DirectA" );
		_directB = MakeUav( halfW, halfH, "SoftRT_DirectB" );
		_reflRaw = MakeUav( halfW, halfH, "SoftRT_ReflRaw" );
		_reflA = MakeUav( halfW, halfH, "SoftRT_ReflA" );
		_reflB = MakeUav( halfW, halfH, "SoftRT_ReflB" );
		_histValid = false;
	}

	static Texture MakeUav( int w, int h, string name ) =>
		Texture.CreateRenderTarget()
			.WithSize( w, h )
			.WithFormat( ImageFormat.RGBA16161616F )
			.WithUAVBinding()
			.Create( name );

	static Texture MakeUav32( int w, int h, string name ) =>
		Texture.CreateRenderTarget()
			.WithSize( w, h )
			.WithFormat( ImageFormat.RGBA32323232F )
			.WithUAVBinding()
			.Create( name );

	void DisposeTargets()
	{
		for ( int i = 0; i < 2; i++ )
		{
			_giHist[i]?.Dispose(); _giHist[i] = null;
			_sunHist[i]?.Dispose(); _sunHist[i] = null;
			_directHist[i]?.Dispose(); _directHist[i] = null;
			_normalHist[i]?.Dispose(); _normalHist[i] = null;
			_momentsHist[i]?.Dispose(); _momentsHist[i] = null;
			_resPosHist[i]?.Dispose(); _resPosHist[i] = null;
			_resRadHist[i]?.Dispose(); _resRadHist[i] = null;
			_resNormHist[i]?.Dispose(); _resNormHist[i] = null;
		}
		_matTex?.Dispose(); _matTex = null;
		_albedoTex?.Dispose(); _albedoTex = null;
		_shadowPenumbraTex?.Dispose(); _shadowPenumbraTex = null;
		_vmLightTex?.Dispose(); _vmLightTex = null;
		_vmTraceTex?.Dispose(); _vmTraceTex = null;
		_reprojTex?.Dispose(); _reprojTex = null;
		_prevLitTex?.Dispose(); _prevLitTex = null;
		_hasPrevLit = false;
		_giA?.Dispose(); _giB?.Dispose();
		_sunA?.Dispose(); _sunB?.Dispose();
		_directA?.Dispose(); _directB?.Dispose();
		_reflRaw?.Dispose(); _reflA?.Dispose(); _reflB?.Dispose();
		_giA = _giB = _sunA = _sunB = _directA = _directB = _reflRaw = _reflA = _reflB = null;
		_histValid = false;
	}

	void EnsureBvh( Scene scene )
	{
		if ( !scene.IsValid() ) return;
		if ( _bvhScene != scene )
		{
			DisposeBvh();
			_bvhFailures = 0;
			_bvhRetryAt = 0;
			_bvhScene = scene;
		}

		if ( _bvhTask is { IsCompleted: true } task )
		{
			_bvhTask = null;
			if ( task.IsCompletedSuccessfully && task.Result is not null )
			{
				_bvh = task.Result;
				_bvhFailures = 0;
				_bvhBuiltAt = Time.NowDouble;
			}
			else
			{
				// Empty/failed build (no map geometry yet, or models still streaming): back off instead of re-extracting the whole map every frame.
				_bvhFailures++;
				_bvhRetryAt = Time.NowDouble + Math.Min( 5.0 * _bvhFailures, 30.0 );
				if ( task.IsFaulted )
					Log.Warning( $"[SoftRT] BVH build failed: {task.Exception?.GetBaseException().Message}" );
				else if ( !task.IsCanceled )
					Log.Warning( $"[SoftRT] No map geometry found to build a BVH (attempt {_bvhFailures}); retrying in {Math.Min( 5.0 * _bvhFailures, 30.0 ):F0}s. Scene-only maps without a compiled world and without static models/meshes have nothing to build from." );
			}
		}

		if ( _bvh is not null && _bvh.IsSceneBuilt && _bvhTask is null && Time.NowDouble >= _sceneCheckAt )
		{
			// Scene-only maps have no baked world: rebuild the static BVH (debounced) once props are added/moved/removed.
			_sceneCheckAt = Time.NowDouble + 1.0;
			var h = SoftRTBvh.ComputeSceneStaticHash( scene );
			if ( h != _bvh.SceneHash )
			{
				if ( h != _pendingSceneHash ) { _pendingSceneHash = h; _sceneChangedAt = Time.NowDouble; }
				else if ( Time.NowDouble - _sceneChangedAt >= 3.0 && Time.NowDouble - _bvhBuiltAt >= 8.0 )
				{
					Log.Info( "[SoftRT] Scene geometry changed; rebuilding BVH." );
					DisposeBvh();
					_bvhScene = scene;
				}
			}
		}

		if ( _bvh is null && _bvhTask is null && Time.NowDouble >= _bvhRetryAt && _bvhFailures < 6 )
		{
			_bvhCts = new CancellationTokenSource();
			_bvhTask = SoftRTBvh.BuildForSceneAsync( scene, _bvhCts.Token );
		}
	}

	void DisposeBvh()
	{
		_bvhCts?.Cancel();
		_bvhCts?.Dispose();
		_bvhCts = null;
		_bvhTask = null;
		_bvh?.Dispose();
		_bvh = null;
		_bvhScene = null;
	}

	void ApplyLightingOverride( Scene scene, bool enable )
	{
		if ( !scene.IsValid() )
		{
			RestoreLightingOverride();
			return;
		}

		if ( enable && (!_overrideActive || _overrideScene != scene) )
		{
			RestoreLightingOverride();
			_overrideScene = scene;
			_overrideActive = true;

			if ( scene.Lightmap is not null )
			{
				_savedPreviewEnabled = scene.Lightmap.PreviewEnabled;
				scene.Lightmap.PreviewEnabled = false;
			}

			SoftRTBvh.SetBakedLightingDisabled( true );
			SoftRTBvh.SetEngineSsrDisabled( true );

			if ( !scene.RenderAttributes.GetBool( "NeedsDepthNormals" ) )
			{
				scene.RenderAttributes.Set( "NeedsDepthNormals", true );
				_ownsDepthNormals = true;
			}

			var sun = scene.GetAllComponents<DirectionalLight>().FirstOrDefault( x => x.IsValid() && x.Active );
			if ( sun is not null )
			{
				if ( sun.WorldRotation.Forward.LengthSquared > 1e-4f )
					_savedSunDir = (-sun.WorldRotation.Forward).Normal;

				// MapDefault rig: remember the map's authored light_environment values (light_environment.color is an
				// sRGB colour that Source 2 bakes as linear radiance; brightness is already folded into LightColor).
				var sunLinear = ToLinearRgb( sun.LightColor ) * MathF.Max( sun.Intensity, 0f );
				_hasSavedSunLinear = sunLinear.LengthSquared > 1e-8f;
				_savedSunLinear = sunLinear;

				_savedSkyAmbientLinear = ToLinearRgb( sun.SkyAmbientBounce );
				_hasSavedSkyAmbient = _savedSkyAmbientLinear.LengthSquared > 1e-8f;
				var skyTint = ToLinearRgb( sun.SkyColor );
				_savedSkyTintLinear = skyTint.LengthSquared > 1e-6f ? skyTint : Vector3.One;
			}
			else
			{
				_hasSavedSunLinear = false;
				_hasSavedSkyAmbient = false;
				if ( SoftRTBvh.GetSceneSunDirection( scene ) is { } mapSun )
					_savedSunDir = mapSun;
			}

			// Leave PointLight / SpotLight / DirectionalLight components Enabled so flashlights, physgun,
			// weapon muzzle flashes, and lamps keep ticking; SoftRTBvh suppresses their raster SceneLight draw.
			DisableAll<LightProbeVolume>( scene );
			DisableAll<EnvmapProbe>( scene );
			DisableAll<AmbientLight>( scene );

			_ambientGo = new GameObject( scene, true, "SoftRT_PureAlbedoAmbient" );
			_ambientGo.Flags |= GameObjectFlags.NotNetworked | GameObjectFlags.NotSaved;
			var amb = _ambientGo.Components.Create<AmbientLight>();
			amb.Color = Color.White;
			_histValid = false;
		}
		else if ( !enable && _overrideActive )
		{
			RestoreLightingOverride();
		}
	}

	void DisableAll<T>( Scene scene ) where T : Component
	{
		foreach ( var c in scene.GetAllComponents<T>() )
		{
			if ( !c.IsValid() || !c.Enabled ) continue;
			if ( c.GameObject == _ambientGo ) continue;
			c.Enabled = false;
			_disabledComponents.Add( c );
		}
	}

	void RestoreLightingOverride()
	{
		if ( !_overrideActive ) return;
		_overrideActive = false;

		SoftRTBvh.SetBakedLightingDisabled( false );
		SoftRTBvh.SetEngineSsrDisabled( false );
		SoftRTBvh.RestoreSuppressedLights();

		if ( _overrideScene.IsValid() )
		{
			if ( _overrideScene.Lightmap is not null )
				_overrideScene.Lightmap.PreviewEnabled = _savedPreviewEnabled;
			if ( _ownsDepthNormals )
				_overrideScene.RenderAttributes.Set( "NeedsDepthNormals", false );
		}

		foreach ( var c in _disabledComponents )
		{
			if ( c.IsValid() )
				c.Enabled = true;
		}
		_disabledComponents.Clear();

		if ( _ambientGo.IsValid() )
			_ambientGo.Destroy();
		_ambientGo = null;
		_ownsDepthNormals = false;
		_overrideScene = null;
	}

	protected override void OnDisabled()
	{
		RestoreLightingOverride();
		base.OnDisabled();
	}

	protected override void OnDestroy()
	{
		RestoreLightingOverride();
		DisposeBvh();
		DisposeTargets();
		_lightBuffer?.Dispose();
		_lightBuffer = null;
		_playerCapsuleBuffer?.Dispose();
		_playerCapsuleBuffer = null;
		_fireSphereBuffer?.Dispose();
		_fireSphereBuffer = null;
		_dynScene?.Dispose();
		_dynScene = null;
		_waterLiveBuffer?.Dispose();
		_waterLiveBuffer = null;
		base.OnDestroy();
	}

	Vector3 ResolveSunDirection()
	{
		if ( FollowSceneSun && _savedSunDir.LengthSquared > 1e-4f )
			return _savedSunDir.Normal;

		float el = SunElevation * (MathF.PI / 180f);
		float az = SunAzimuth * (MathF.PI / 180f);
		float cosEl = MathF.Cos( el );
		return new Vector3( MathF.Cos( az ) * cosEl, MathF.Sin( az ) * cosEl, MathF.Sin( el ) ).Normal;
	}

	void ResolveLightingRig( out Vector3 sunDir, out Vector3 sunVec, out Vector3 skyZenith, out Vector3 skyHorizon, out int skyOverride, out float skyCloudiness, out float skyStars )
	{
		static float SrgbToLinear( float c ) => c <= 0.04045f ? c / 12.92f : MathF.Pow( (c + 0.055f) / 1.055f, 2.4f );
		static Vector3 DirFromAngles( float elevDeg, float azDeg )
		{
			float el = elevDeg * (MathF.PI / 180f);
			float az = azDeg * (MathF.PI / 180f);
			float cosEl = MathF.Cos( el );
			return new Vector3( MathF.Cos( az ) * cosEl, MathF.Sin( az ) * cosEl, MathF.Sin( el ) ).Normal;
		}

		switch ( TimeOfDay )
		{
			case SoftRTTimeOfDay.Noon:
				sunDir = DirFromAngles( 72f, 25f );
				sunVec = new Vector3( 1.0f, 0.96f, 0.88f ) * 3.2f;
				skyZenith = new Vector3( 0.16f, 0.40f, 0.88f );
				skyHorizon = new Vector3( 0.66f, 0.78f, 0.94f );
				skyOverride = 1;
				skyCloudiness = 0.30f;
				skyStars = 0.0f;
				return;
			case SoftRTTimeOfDay.GoldenHour:
				sunDir = DirFromAngles( 15f, 215f );
				sunVec = new Vector3( 1.0f, 0.56f, 0.24f ) * 2.9f;
				skyZenith = new Vector3( 0.18f, 0.28f, 0.58f );
				skyHorizon = new Vector3( 0.96f, 0.58f, 0.30f );
				skyOverride = 1;
				skyCloudiness = 0.42f;
				skyStars = 0.0f;
				return;
			case SoftRTTimeOfDay.Sunset:
				sunDir = DirFromAngles( 6f, 240f );
				sunVec = new Vector3( 1.0f, 0.32f, 0.14f ) * 2.2f;
				skyZenith = new Vector3( 0.10f, 0.12f, 0.34f );
				skyHorizon = new Vector3( 0.92f, 0.34f, 0.16f );
				skyOverride = 1;
				skyCloudiness = 0.48f;
				skyStars = 0.15f;
				return;
			case SoftRTTimeOfDay.Night:
				sunDir = DirFromAngles( 42f, 130f );
				sunVec = new Vector3( 0.38f, 0.50f, 0.85f ) * 0.10f;
				skyZenith = new Vector3( 0.0025f, 0.0055f, 0.018f );
				skyHorizon = new Vector3( 0.008f, 0.014f, 0.032f );
				skyOverride = 1;
				skyCloudiness = 0.22f;
				skyStars = 1.0f;
				return;
			case SoftRTTimeOfDay.Overcast:
				sunDir = DirFromAngles( 55f, 45f );
				sunVec = new Vector3( 0.85f, 0.88f, 0.92f ) * 1.15f;
				skyZenith = new Vector3( 0.34f, 0.38f, 0.43f );
				skyHorizon = new Vector3( 0.58f, 0.62f, 0.67f );
				skyOverride = 1;
				skyCloudiness = 0.92f;
				skyStars = 0.0f;
				return;
			default:
				sunDir = ResolveSunDirection();
				var sunTint = new Vector3( SrgbToLinear( SunColor.r ), SrgbToLinear( SunColor.g ), SrgbToLinear( SunColor.b ) );
				if ( FollowSceneSun && _hasSavedSunLinear )
				{
					// Calibrated to the map's authored light_environment (not the old hard-coded 2.8x white sun):
					// SunColor / SunIntensity now act as an optional tint and relative scale on top of the map sun.
					sunVec = _savedSunLinear * sunTint * SunIntensity * _mapSunGain;
				}
				else
				{
					sunVec = sunTint * (SunIntensity * 2.8f);
				}

				if ( _hasSavedSkyAmbient )
				{
					// Map sky ambient comes from light_environment.skyambientbounce (sRGB -> linear), tinted by
					// SkyColor * SkyIntensity. The old hard-coded blue sky (~0.5-0.65 radiance) was several times
					// brighter than the map's baked sky lighting and washed exterior shadows out.
					var amb = _savedSkyAmbientLinear * _savedSkyTintLinear * _mapSkyGain;
					skyHorizon = amb;
					skyZenith = amb * 1.08f;
				}
				else
				{
					skyZenith = new Vector3( 0.28f, 0.42f, 0.65f );
					skyHorizon = new Vector3( 0.62f, 0.66f, 0.70f );
				}
				skyOverride = 0;
				skyCloudiness = 0.35f;
				skyStars = 0.0f;
				return;
		}
	}

	public override void Render()
	{
		var scene = Scene;
		if ( !scene.IsValid() ) return;

		ApplyQualityPresetIfChanged();
		EnsureBvh( scene );
		bool wantOverride = OverrideLighting && ViewMode != SoftRTViewMode.Original && _bvh is not null;
		ApplyLightingOverride( scene, wantOverride );

		if ( _bvh is null || ViewMode == SoftRTViewMode.Original )
			return;

		var viewport = Camera.CustomSize ?? Camera.ScreenRect.Size;
		int w = Math.Max( 2, (int)viewport.x );
		int h = Math.Max( 2, (int)viewport.y );
		EnsureTargets( w, h );

		int halfW = _giHist[0].Width;
		int halfH = _giHist[0].Height;
		ResolveLightingRig( out var sunDir, out var sunVec, out var skyZenith, out var skyHorizon, out int skyOverride, out float skyCloudiness, out float skyStars );
		float skyTime = (float)Time.NowDouble;

		if ( TimeOfDay != _lastTimeOfDay || GiBounces != _lastGiBounces )
		{
			if ( TimeOfDay != _lastTimeOfDay )
				_hasPrevLit = false;
			_lastTimeOfDay = TimeOfDay;
			_lastGiBounces = GiBounces;
			_histValid = false;
		}

		int dynCount = 0;
		_lightBuffer ??= new GpuBuffer<Vector4>( MaxDynamicLights * 4, debugName: "SoftRT_DynamicLights" );
		if ( wantOverride )
		{
			dynCount = SoftRTBvh.CollectAndSuppressDynamicLights( scene, Camera.WorldPosition, _lightData, EnableDynamicLights ? MaxDynamicLights : 0, out int totalCands, out int nonBakedCands, out int droppedCands );
			if ( dynCount > 0 )
				_lightBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _lightData ) );
			if ( dynCount != _lastLoggedDynCount )
			{
				_lastLoggedDynCount = dynCount;
				Log.Info( $"[SoftRT] Active lights: {dynCount} (total={totalCands}, dynamic={nonBakedCands}, dropped={droppedCands})" );
				for ( int li = Math.Max( 0, dynCount - 8 ); li < dynCount; li++ )
				{
					var v0 = _lightData[li * 4 + 0];
					var v1 = _lightData[li * 4 + 1];
					var v2 = _lightData[li * 4 + 2];
					var v3 = _lightData[li * 4 + 3];
					int fl = (int)(v1.w + 0.5f);
					float ldist = new Vector3( v0.x, v0.y, v0.z ).Distance( Camera.WorldPosition );
					Log.Info( $"[SoftRT]   light[{li}]: {((fl & 1) != 0 ? "Spot" : "Point")} sh={((fl & 2) != 0 ? 1 : 0)} dist={ldist:F0} rgb=({v1.x:F2},{v1.y:F2},{v1.z:F2}) r={v0.w:F0} a1={v3.z:F5} a2={v3.w:F6} tr={v2.w:F4}" );
				}
			}
		}

		int cur = _histIdx;
		int prev = _histIdx ^ 1;
		_histIdx = prev;

		Texture giCur = _giHist[cur], giPrev = _giHist[prev];
		Texture sunCur = _sunHist[cur], sunPrev = _sunHist[prev];
		Texture dirCur = _directHist[cur], dirPrev = _directHist[prev];
		Texture normCur = _normalHist[cur], normPrev = _normalHist[prev];
		Texture momCur = _momentsHist[cur], momPrev = _momentsHist[prev];

		bool camCut = _histValid && Camera.WorldPosition.Distance( _lastCamPos ) > 128f;
		_lastCamPos = Camera.WorldPosition;
		bool useTemporal = TemporalAccumulation && _histValid && !camCut && ViewMode != SoftRTViewMode.BvhAlbedo;
		_frameCounter = (_frameCounter + 1) & 63u;
		float framePhase = AnimateJitter ? (_frameCounter / 64.0f) : 0f;

		_cl ??= new CommandList( "SoftRT" );
		_cl.Reset();

		// Bind LOD-optimized BVH + L1-cached PBR material table + live WaterBody planes + dynamic lights.
		_bvh.Bind( _cl );
		_waterLiveBuffer ??= new GpuBuffer<Vector4>( 32, debugName: "SoftRT_LiveWaterPlanes" );
		int liveWaterCount = _bvh.CollectWaterPlanes( scene, Camera.WorldPosition, _waterLiveData, out int waterBodyCount );
		if ( liveWaterCount > 0 )
			_waterLiveBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _waterLiveData ) );
		if ( liveWaterCount != _lastLoggedWaterCount )
		{
			_lastLoggedWaterCount = liveWaterCount;
			Log.Info( $"[SoftRT] Active water planes: {liveWaterCount} ({waterBodyCount} WaterBody components)" );
			for ( int wi = 0; wi < Math.Min( liveWaterCount, 4 ); wi++ )
			{
				var b = _waterLiveData[wi * 2];
				var z = _waterLiveData[wi * 2 + 1].x;
				Log.Info( $"[SoftRT]   liveWater[{wi}]: XY=[{b.x:F0}..{b.z:F0}, {b.y:F0}..{b.w:F0}] Z={z:F1}" );
			}
		}
		_cl.Attributes.Set( "WaterPlanes", _waterLiveBuffer );
		_cl.Attributes.Set( "WaterPlaneCount", liveWaterCount );

		_cl.Attributes.Set( "DynamicLights", _lightBuffer );
		_cl.Attributes.Set( "DynamicLightCount", dynCount );
		_cl.Attributes.Set( "DynamicLightScale", MathF.Max( 0.1f, DynamicLightScale ) );
		_cl.Attributes.Set( "SunDirection", sunDir );
		_cl.Attributes.Set( "SunColor", sunVec );
		_cl.Attributes.Set( "SkyZenith", skyZenith );
		_cl.Attributes.Set( "SkyHorizon", skyHorizon );
		_cl.Attributes.Set( "SkyOverride", skyOverride );
		_cl.Attributes.Set( "SkyCloudiness", skyCloudiness );
		_cl.Attributes.Set( "SkyStars", skyStars );
		_cl.Attributes.Set( "SkyTime", skyTime );
		_cl.Attributes.Set( "SunRadius", MathF.Max( 0f, SunRadius ) );
		_cl.Attributes.Set( "GiRays", Math.Clamp( GiRays, 1, 12 ) );
		_cl.Attributes.Set( "GiBounces", Math.Clamp( GiBounces, 1, 4 ) );
		_cl.Attributes.Set( "GiMaxDist", MathF.Max( 256f, GiMaxDist ) );
		_cl.Attributes.Set( "MaxBounceLuminance", MathF.Max( 0.5f, MaxBounceLuminance ) );
		_cl.Attributes.Set( "RoughnessScale", Math.Clamp( RoughnessScale, 0.25f, 2.0f ) );
		_cl.Attributes.Set( "NormalStrength", Math.Clamp( NormalStrength, 0.0f, 2.0f ) );
		_cl.Attributes.Set( "ParallaxStrength", Math.Clamp( ParallaxStrength, 0.0f, 1.5f ) );
		_cl.Attributes.Set( "SpecularStrength", Math.Clamp( SpecularStrength, 0.0f, 2.5f ) );
		bool useRestir = EnableReSTIR && ViewMode != SoftRTViewMode.BvhAlbedo;

		// Locate local player and extract live animated bone capsules for fast player sun shadows.
		Vector4 capBase = default, capTop = default, playerBounds = default;
		int capsuleCount = 0;
		Player localPlayer = scene.GetAllComponents<Player>().FirstOrDefault( p => p.IsValid() && !p.IsProxy );
		_playerCapsuleBuffer ??= new GpuBuffer<Vector4>( MaxPlayerCapsules * 2, debugName: "SoftRT_PlayerCapsules" );
		if ( EnablePlayerShadow && wantOverride && localPlayer is not null )
		{
			var bp = localPlayer.WorldPosition;
			var right = localPlayer.WorldRotation.Right.Normal;
			capBase = new Vector4( bp.x, bp.y, bp.z, 1.0f );
			capTop = new Vector4( right.x, right.y, right.z, 1.0f );

			capsuleCount = CollectPlayerBoneCapsules( localPlayer, _capsuleData, out playerBounds );
			if ( capsuleCount > 0 )
				_playerCapsuleBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _capsuleData ) );
		}

		// Collect live emissive particle clusters (fire, flames, explosions, sparks, muzzle glows) for glowing off-screen reflections.
		int fireSphereCount = 0;
		_fireSphereBuffer ??= new GpuBuffer<Vector4>( MaxFireSpheres * 2, debugName: "SoftRT_FireSpheres" );
		if ( EnableEntityReflections && wantOverride )
		{
			fireSphereCount = CollectFireSpheres( scene, Camera.WorldPosition, _fireSphereData );
			if ( fireSphereCount > 0 )
				_fireSphereBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _fireSphereData ) );
		}

		// Update real-time dynamic skinned/rigid TLAS ONCE before Pass 1 so shadows, RTAO, AND reflections all share it!
		if ( (EnableEntityReflections || EnableDynamicShadows) && wantOverride )
		{
			_dynScene ??= new SoftRTDynScene();
			_dynScene.UpdateAndBind( scene, Camera.WorldPosition, localPlayer?.GameObject, _cl );
		}
		else
		{
			_cl.Attributes.Set( "HasDynScene", 0 );
		}

		_cl.Attributes.Set( "EnablePbrMaterials", EnablePbrMaterials ? 1 : 0 );
		_cl.Attributes.Set( "EnableReSTIR", useRestir ? 1 : 0 );
		_cl.Attributes.Set( "EnableRTAO", EnableRTAO ? 1 : 0 );
		_cl.Attributes.Set( "AoRadius", Math.Clamp( AoRadius, 16f, 256f ) );
		_cl.Attributes.Set( "AoRays", Math.Clamp( AoRays, 1, 4 ) );
		_cl.Attributes.Set( "EnableSSS", EnableSSS ? 1 : 0 );
		_cl.Attributes.Set( "SssStrength", Math.Clamp( SssStrength, 0f, 2f ) );
		_cl.Attributes.Set( "EnableDynamicShadows", EnableDynamicShadows ? 1 : 0 );
		_cl.Attributes.Set( "ContactHardening", ContactHardening ? 1 : 0 );
		_cl.Attributes.Set( "WaterTime", (float)Time.NowDouble );
		_cl.Attributes.Set( "PlayerCapsuleBase", capBase );
		_cl.Attributes.Set( "PlayerCapsuleTop", capTop );
		_cl.Attributes.Set( "PlayerBounds", playerBounds );
		_cl.Attributes.Set( "PlayerCapsuleCount", capsuleCount );
		_cl.Attributes.Set( "PlayerCapsules", _playerCapsuleBuffer );
		_cl.Attributes.Set( "FramePhase", framePhase );
		_cl.Attributes.Set( "UseTemporal", useTemporal ? 1 : 0 );
		_cl.Attributes.Set( "TemporalAlpha", Math.Clamp( TemporalAlpha, 0.04f, 0.5f ) );
		_cl.Attributes.Set( "DebugPrimaryBvh", ViewMode == SoftRTViewMode.BvhAlbedo ? 1 : 0 );

		// Pass 1: half-res PBR BVH sun shadows, dynamic lights, GGX specular (plus raw GI when ReSTIR is off).
		_cl.ResourceBarrierTransition( giPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( sunPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( dirPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( normPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( momPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( giCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( sunCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( dirCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( normCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _matTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _albedoTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _shadowPenumbraTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _vmLightTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _vmTraceTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( momCur, ResourceState.UnorderedAccess );
		_cl.Attributes.Set( "PrevGi", giPrev );
		_cl.Attributes.Set( "PrevSun", sunPrev );
		_cl.Attributes.Set( "PrevDirect", dirPrev );
		_cl.Attributes.Set( "PrevNormal", normPrev );
		_cl.Attributes.Set( "PrevMoments", momPrev );
		_cl.Attributes.Set( "OutGi", giCur );
		_cl.Attributes.Set( "OutSun", sunCur );
		_cl.Attributes.Set( "OutDirect", dirCur );
		_cl.Attributes.Set( "OutNormal", normCur );
		_cl.Attributes.Set( "OutMat", _matTex );
		_cl.Attributes.Set( "OutAlbedo", _albedoTex );
		_cl.Attributes.Set( "OutShadowPenumbra", _shadowPenumbraTex );
		_cl.Attributes.Set( "OutVmLight", _vmLightTex );
		_cl.Attributes.Set( "OutVmTrace", _vmTraceTex );
		_cl.Attributes.Set( "OutMoments", momCur );
		_cl.DispatchCompute( _traceCs, halfW, halfH, 1 );

		_cl.ResourceBarrierTransition( normCur, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( _matTex, ResourceState.NonPixelShaderResource );
		_cl.Attributes.Set( "InNormal", normCur );
		_cl.Attributes.Set( "InMat", _matTex );

		// Pass 1b & 1c: ReSTIR GI (1-ray candidate + temporal reservoir reuse -> 5-neighbor Jacobian spatial reuse).
		if ( useRestir )
		{
			Texture resPosCur = _resPosHist[cur], resPosPrev = _resPosHist[prev];
			Texture resRadCur = _resRadHist[cur], resRadPrev = _resRadHist[prev];
			Texture resNormCur = _resNormHist[cur], resNormPrev = _resNormHist[prev];

			_cl.ResourceBarrierTransition( dirCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resPosPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resRadPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resNormPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resPosCur, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( resRadCur, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( resNormCur, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( _reprojTex, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "InDirect", dirCur );
			_cl.Attributes.Set( "PrevResPos", resPosPrev );
			_cl.Attributes.Set( "PrevResRad", resRadPrev );
			_cl.Attributes.Set( "PrevResNorm", resNormPrev );
			_cl.Attributes.Set( "OutResPos", resPosCur );
			_cl.Attributes.Set( "OutResRad", resRadCur );
			_cl.Attributes.Set( "OutResNorm", resNormCur );
			_cl.Attributes.Set( "OutReproj", _reprojTex );
			_cl.Attributes.Set( "MaxTemporalM", Math.Clamp( MaxTemporalM, 4, 28 ) );
			_cl.DispatchCompute( _restirTemporalCs, halfW, halfH, 1 );

			_cl.ResourceBarrierTransition( resPosCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resRadCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resNormCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _reprojTex, ResourceState.NonPixelShaderResource );
			_cl.Attributes.Set( "InResPos", resPosCur );
			_cl.Attributes.Set( "InResRad", resRadCur );
			_cl.Attributes.Set( "InResNorm", resNormCur );
			_cl.Attributes.Set( "InReproj", _reprojTex );
			_cl.Attributes.Set( "SpatialRadius", Math.Clamp( SpatialRadius, 4.0f, 24.0f ) );
			_cl.Attributes.Set( "SpatialSamples", Math.Clamp( SpatialSamples, 0, 8 ) );
			_cl.Attributes.Set( "SpatialVisibilityCheck", SpatialVisibilityCheck ? 1 : 0 );
			_cl.DispatchCompute( _restirSpatialCs, halfW, halfH, 1 );
		}

		_histValid = ViewMode != SoftRTViewMode.BvhAlbedo;

		// Pass 2: Hybrid SSR + static BVH + dynamic skinned/rigid TLAS (already bound above) + glass Fresnel + fire spheres!
		_cl.ResourceBarrierTransition( _prevLitTex, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( _reflRaw, ResourceState.UnorderedAccess );
		_cl.Attributes.Set( "PrevLitColor", _prevLitTex );
		_cl.Attributes.Set( "HasPrevLit", _hasPrevLit ? 1 : 0 );
		_cl.Attributes.Set( "EnableHybridSsr", EnableHybridSsr ? 1 : 0 );
		_cl.Attributes.Set( "EnableTexturedRefl", EnableTexturedRefl ? 1 : 0 );
		_cl.Attributes.Set( "EnableEntityReflections", EnableEntityReflections ? 1 : 0 );
		_cl.Attributes.Set( "EnableGlassReflections", EnableGlassReflections ? 1 : 0 );
		_cl.Attributes.Set( "GlassReflectivity", Math.Clamp( GlassReflectivity, 0f, 2f ) );
		_cl.Attributes.Set( "FireSpheres", _fireSphereBuffer );
		_cl.Attributes.Set( "FireSphereCount", fireSphereCount );
		_cl.Attributes.Set( "OutRefl", _reflRaw );
		_cl.Attributes.Set( "RoughnessCutoff", Math.Clamp( RoughnessCutoff, 0.05f, 1.0f ) );
		_cl.Attributes.Set( "ForceGloss", Math.Clamp( ForceGloss, 0.0f, 1.0f ) );
		_cl.DispatchCompute( _reflCs, halfW, halfH, 1 );

		// Pass 3: 3-dispatch SVGF variance-guided 3x3 A-Trous denoiser (step 1, 2, 4 — 2x fewer passes!).
		Texture giFinal = giCur;
		Texture sunFinal = sunCur;
		Texture dirFinal = dirCur;
		Texture reflFinal = _reflRaw;
		if ( Denoise && ViewMode != SoftRTViewMode.BvhAlbedo )
		{
			_cl.ResourceBarrierTransition( momCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _shadowPenumbraTex, ResourceState.NonPixelShaderResource );
			_cl.Attributes.Set( "InMoments", momCur );
			_cl.Attributes.Set( "InShadowPenumbra", _shadowPenumbraTex );
			_cl.Attributes.Set( "DenoiseStrength", Math.Clamp( DenoiseStrength, 0.25f, 2.5f ) );
			DispatchATrous( giCur, sunCur, dirCur, _reflRaw, _giA, _sunA, _directA, _reflA, 1, halfW, halfH );
			DispatchATrous( _giA, _sunA, _directA, _reflA, _giB, _sunB, _directB, _reflB, 2, halfW, halfH );
			DispatchATrous( _giB, _sunB, _directB, _reflB, _giA, _sunA, _directA, _reflA, 4, halfW, halfH );
			DispatchATrous( _giA, _sunA, _directA, _reflA, _giB, _sunB, _directB, _reflB, 8, halfW, halfH );
			giFinal = _giB;
			sunFinal = _sunB;
			dirFinal = _directB;
			reflFinal = _reflB;
		}

		// Pass 4: PBR composite over pure unlit albedo (+ viewmodel lighting adaptation).
		_cl.ResourceBarrierTransition( giFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( sunFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( dirFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( reflFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _matTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _albedoTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _shadowPenumbraTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _vmLightTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _vmTraceTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( normCur, ResourceState.PixelShaderResource );
		_cl.Attributes.GrabFrameTexture( "ColorBuffer" );
		_cl.Attributes.Set( "SoftRTGi", giFinal );
		_cl.Attributes.Set( "SoftRTSun", sunFinal );
		_cl.Attributes.Set( "SoftRTDirect", dirFinal );
		_cl.Attributes.Set( "SoftRTRefl", reflFinal );
		_cl.Attributes.Set( "SoftRTMat", _matTex );
		_cl.Attributes.Set( "SoftRTAlbedo", _albedoTex );
		_cl.Attributes.Set( "SoftRTAmbShade", _shadowPenumbraTex );
		_cl.Attributes.Set( "SoftRTNormalW", normCur );
		_cl.Attributes.Set( "SoftRTVmLight", _vmLightTex );
		_cl.Attributes.Set( "SoftRTVmTrace", _vmTraceTex );
		_cl.Attributes.Set( "OverrideLighting", wantOverride ? 1 : 0 );
		_cl.Attributes.Set( "ViewmodelLighting", ViewmodelLighting ? 1 : 0 );
		_cl.Attributes.Set( "EnablePbrMaterials", EnablePbrMaterials ? 1 : 0 );
		_cl.Attributes.Set( "EnableRTAO", EnableRTAO ? 1 : 0 );
		_cl.Attributes.Set( "AoStrength", Math.Clamp( AoStrength, 0f, 1f ) );
		_cl.Attributes.Set( "EnableSSS", EnableSSS ? 1 : 0 );
		_cl.Attributes.Set( "SssStrength", Math.Clamp( SssStrength, 0f, 2f ) );
		_cl.Attributes.Set( "ViewMode", (int)ViewMode );		_cl.Attributes.Set( "SunColor", sunVec );
		_cl.Attributes.Set( "SunIntensity", 1.0f );
		_cl.Attributes.Set( "GiIntensity", GiIntensity );
		_cl.Attributes.Set( "AmbientStrength", AmbientStrength );
		_cl.Attributes.Set( "NormalStrength", Math.Clamp( NormalStrength, 0.0f, 2.0f ) );
		_cl.Attributes.Set( "ReflectionStrength", ReflectionStrength );
		_cl.Attributes.Set( "SpecularStrength", SpecularStrength );
		_cl.Attributes.Set( "Exposure", Exposure );
		_cl.Blit( _compositeMat );

		// Pass 4b: capture final lit frame at half-res via compute (no SetRenderTarget switch inside BeforePostProcess!).
		if ( EnableHybridSsr && ViewMode == SoftRTViewMode.Combined )
		{
			_cl.Attributes.GrabFrameTexture( "ColorBuffer" );
			_cl.ResourceBarrierTransition( _prevLitTex, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "OutPrevLit", _prevLitTex );
			_cl.DispatchCompute( _copyCs, halfW, halfH, 1 );
			_hasPrevLit = true;
		}

		InsertCommandList( _cl, Stage.BeforePostProcess, 50, "SoftRT" );
	}

	static Vector3 ToLinearRgb( Color c )
	{
		static float S( float x ) => x <= 0.04045f ? x / 12.92f : MathF.Pow( (x + 0.055f) / 1.055f, 2.4f );
		return new Vector3( S( Math.Clamp( c.r, 0f, 1f ) ), S( Math.Clamp( c.g, 0f, 1f ) ), S( Math.Clamp( c.b, 0f, 1f ) ) );
	}

	int CollectFireSpheres( Scene scene, Vector3 camPos, List<Vector4> outSpheres )
	{
		outSpheres.Clear();
		var cands = new List<(float Dist, Vector3 Center, float Radius, Vector3 Color)>( 16 );
		foreach ( var pe in scene.GetAllComponents<ParticleEffect>() )
		{
			if ( !pe.IsValid() || !pe.Enabled || pe.Particles is not { Count: > 0 } parts ) continue;
			var sprite = pe.Components.Get<ParticleSpriteRenderer>();
			var goName = (pe.GameObject.Name ?? "").ToLowerInvariant();
			bool looksEmissive = (sprite is not null && (sprite.Additive || !sprite.Lighting))
				|| goName.Contains( "fire" ) || goName.Contains( "flame" ) || goName.Contains( "explod" )
				|| goName.Contains( "spark" ) || goName.Contains( "muzzle" ) || goName.Contains( "glow" )
				|| goName.Contains( "plasma" ) || goName.Contains( "laser" ) || goName.Contains( "ember" );
			if ( !looksEmissive ) continue;

			int stride = Math.Max( 1, parts.Count / 16 );
			Vector3 posSum = default, colSum = default;
			float radSum = 0, wSum = 0;
			for ( int i = 0; i < parts.Count; i += stride )
			{
				var p = parts[i];
				if ( p is null || p.LifeDelta >= 1.0f || p.Alpha <= 0.05f ) continue;
				float pr = MathF.Max( p.Radius, MathF.Max( p.Size.x, p.Size.y ) * 0.5f );
				if ( pr < 0.5f ) continue;
				var cl = ToLinearRgb( p.Color );
				float luma = MathF.Max( cl.x, MathF.Max( cl.y, cl.z ) ) * p.Alpha;
				if ( luma < 0.10f ) continue;
				posSum += p.Position * luma;
				colSum += cl * p.Alpha;
				radSum += pr * luma;
				wSum += luma;
			}
			if ( wSum <= 0.05f ) continue;

			var center = posSum / wSum;
			float dist = center.Distance( camPos );
			if ( dist > 5000f ) continue;
			float rad = Math.Clamp( radSum / wSum, 3.0f, 160.0f );
			cands.Add( (dist, center, rad, colSum / MathF.Max( wSum, 0.25f )) );
		}

		if ( cands.Count > MaxFireSpheres )
			cands.Sort( ( a, b ) => a.Dist.CompareTo( b.Dist ) );
		int n = Math.Min( cands.Count, MaxFireSpheres );
		for ( int i = 0; i < n; i++ )
		{
			var c = cands[i];
			outSpheres.Add( new Vector4( c.Center.x, c.Center.y, c.Center.z, c.Radius ) );
			outSpheres.Add( new Vector4( c.Color.x, c.Color.y, c.Color.z, 2.8f ) );
		}
		return n;
	}

	static int CollectPlayerBoneCapsules( Player player, List<Vector4> outCapsules, out Vector4 outBounds )
	{
		outCapsules.Clear();
		outBounds = default;

		var renderer = player.Components.GetAll<SkinnedModelRenderer>( FindMode.EverythingInSelfAndDescendants )
			.FirstOrDefault( r => r.IsValid() && r.Enabled && r.Model is not null && r.BoneMergeTarget is null && !r.GameObject.Tags.Has( "clothing" ) && r.Model.Bones.AllBones.Count >= 8 );
		if ( renderer is null )
			return 0;

		var allBones = renderer.Model.Bones.AllBones;
		var kept = new List<(BoneCollection.Bone Bone, Vector3 Pos, float Radius, float PartId)>( 24 );
		var keptByIdx = new Dictionary<int, int>( 24 );

		static bool IsBodyBone( string name, out float radius, out bool isHead, out float partId )
		{
			radius = 3.5f;
			isHead = false;
			partId = 2.0f;
			if ( string.IsNullOrEmpty( name ) ) return false;
			var n = name.ToLowerInvariant();
			if ( n.Contains( "finger" ) || n.Contains( "thumb" ) || n.Contains( "index" ) || n.Contains( "middle" )
				|| n.Contains( "ring" ) || n.Contains( "pinky" ) || n.Contains( "twist" ) || n.Contains( "helper" )
				|| n.Contains( "attach" ) || n.Contains( "hold" ) || n.Contains( "eye" ) || n.Contains( "jaw" )
				|| n.Contains( "tongue" ) || n.Contains( "brow" ) || n.Contains( "lid" ) || n.Contains( "lip" )
				|| n.Contains( "cheek" ) || n.Contains( "ear" ) || n.Contains( "toe" ) || n.Contains( "prop" )
				|| n.Contains( "weapon" ) || n.Contains( "camera" ) || n.Contains( "ik" ) || n.Contains( "target" )
				|| n.Contains( "cloth" ) || n.Contains( "jiggle" ) || n.Contains( "cape" ) || n.Contains( "hair" ) )
				return false;

			if ( n.Contains( "head" ) ) { radius = 5.6f; isHead = true; partId = 1.0f; return true; }
			if ( n.Contains( "pelvis" ) || n.Contains( "spine" ) || n.Contains( "chest" ) ) { radius = 6.8f; partId = 2.0f; return true; }
			if ( n.Contains( "neck" ) || n.Contains( "clavicle" ) || n.Contains( "shoulder" ) ) { radius = 4.6f; partId = 2.0f; return true; }
			if ( n.Contains( "thigh" ) || n.Contains( "leg_upper" ) || n.Contains( "hip" ) ) { radius = 4.3f; partId = 4.0f; return true; }
			if ( n.Contains( "ankle" ) || n.Contains( "foot" ) ) { radius = 3.5f; partId = 5.0f; return true; }
			if ( n.Contains( "knee" ) || n.Contains( "shin" ) || n.Contains( "calf" ) || n.Contains( "leg_lower" ) ) { radius = 3.5f; partId = 4.0f; return true; }
			if ( n.Contains( "hand" ) || n.Contains( "wrist" ) ) { radius = 2.7f; partId = 1.0f; return true; }
			if ( n.Contains( "arm_upper" ) || n.Contains( "upperarm" ) || n.Contains( "arm_lower" ) || n.Contains( "forearm" ) || n.Contains( "elbow" ) ) { radius = 3.0f; partId = 3.0f; return true; }
			return false;
		}

		Vector3 minP = new( float.MaxValue, float.MaxValue, float.MaxValue );
		Vector3 maxP = new( float.MinValue, float.MinValue, float.MinValue );

		foreach ( var bone in allBones )
		{
			if ( !IsBodyBone( bone.Name, out var radius, out var isHead, out var partId ) )
				continue;
			if ( !renderer.TryGetBoneTransform( bone, out var tx ) )
				continue;

			var pos = tx.Position;
			if ( !float.IsFinite( pos.x ) || !float.IsFinite( pos.y ) || !float.IsFinite( pos.z ) )
				continue;

			keptByIdx[bone.Index] = kept.Count;
			kept.Add( (bone, pos, radius, partId) );
			minP = Vector3.Min( minP, pos );
			maxP = Vector3.Max( maxP, pos );

			if ( isHead && outCapsules.Count / 2 < MaxPlayerCapsules )
			{
				var headTop = pos + Vector3.Up * 4.5f;
				outCapsules.Add( new Vector4( pos.x, pos.y, pos.z, radius ) );
				outCapsules.Add( new Vector4( headTop.x, headTop.y, headTop.z, 1.0f ) );
			}
			// Extend ankle/foot bones down to the boot sole so the shadow and reflection connect cleanly to the ground.
			var bl = bone.Name?.ToLowerInvariant() ?? "";
			if ( (bl.Contains( "ankle" ) || bl.Contains( "foot" )) && outCapsules.Count / 2 < MaxPlayerCapsules )
			{
				var sole = pos + Vector3.Down * 4.0f;
				outCapsules.Add( new Vector4( pos.x, pos.y, pos.z, 3.2f ) );
				outCapsules.Add( new Vector4( sole.x, sole.y, sole.z, 5.0f ) );
			}
		}

		for ( int i = 0; i < kept.Count && outCapsules.Count / 2 < MaxPlayerCapsules; i++ )
		{
			var (bone, pos, radius, partId) = kept[i];
			var parent = bone.Parent;
			while ( parent is not null )
			{
				if ( keptByIdx.TryGetValue( parent.Index, out var pListIdx ) )
				{
					var pPos = kept[pListIdx].Pos;
					float segLen = pos.Distance( pPos );
					if ( segLen >= 2.5f && segLen <= 45.0f )
					{
						float segRad = MathF.Min( radius, kept[pListIdx].Radius );
						outCapsules.Add( new Vector4( pPos.x, pPos.y, pPos.z, segRad ) );
						outCapsules.Add( new Vector4( pos.x, pos.y, pos.z, partId ) );
					}
					break;
				}
				parent = parent.Parent;
			}
		}

		int count = outCapsules.Count / 2;
		if ( count <= 0 )
			return 0;

		var center = (minP + maxP) * 0.5f;
		var boundR = MathF.Max( 32.0f, (maxP - minP).Length * 0.5f + 12.0f );
		outBounds = new Vector4( center.x, center.y, center.z, boundR );
		return count;
	}

	void DispatchATrous( Texture inGi, Texture inSun, Texture inDir, Texture inRefl, Texture outGi, Texture outSun, Texture outDir, Texture outRefl, int step, int w, int h )
	{
		_cl.ResourceBarrierTransition( inGi, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( inSun, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( inDir, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( inRefl, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( outGi, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( outSun, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( outDir, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( outRefl, ResourceState.UnorderedAccess );
		_cl.Attributes.Set( "InGi", inGi );
		_cl.Attributes.Set( "InSun", inSun );
		_cl.Attributes.Set( "InDirect", inDir );
		_cl.Attributes.Set( "InRefl", inRefl );
		_cl.Attributes.Set( "OutGi", outGi );
		_cl.Attributes.Set( "OutSun", outSun );
		_cl.Attributes.Set( "OutDirect", outDir );
		_cl.Attributes.Set( "OutRefl", outRefl );
		_cl.Attributes.Set( "DenoiseStep", step );
		_cl.DispatchCompute( _denoiseCs, w, h, 1 );
	}
}
