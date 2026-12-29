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
	AmbientOcclusion = 7,
	/// <summary> Research: color-codes which relief-chain stage fails per pixel (red = no BVH surface identity, yellow = UV-reconstruction failed, magenta = atlas/gate disabled, uniform lavender = flat atlas data, varied color = live normal-map relief). </summary>
	ReliefDebug = 8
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
	Overcast = 5,
	Custom = 6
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

	[Property, Category( "Sun" ), Range( 0, 24 ), Title( "Custom Hour (0–24)" )]
	public float TimeHour { get; set; } = 14.5f;

	[Property, Category( "Sun" ), Range( 0, 1 ), Title( "Cloudiness" )]
	public float SkyCloudiness { get; set; } = 0.35f;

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

	[Property, Category( "Sun" ), Title( "Custom Sun Angle" )]
	public bool CustomSunAngle { get; set; } = false;

	[Property, Category( "Sun" ), Range( -15, 89 ), Title( "Sun Elevation" )]
	public float SunElevation { get; set; } = 48.0f;

	[Property, Category( "Sun" ), Range( 0, 360 ), Title( "Sun Azimuth" )]
	public float SunAzimuth { get; set; } = 38.0f;

	[Property, Category( "Sun" ), Title( "Sun Color" )]
	public Color SunColor { get; set; } = Color.White;

	[Property, Category( "Sun" ), Range( 0, 8 ), Title( "Sun Intensity" )]
	public float SunIntensity { get; set; } = 1.0f;

	[Property, Category( "Sun" ), Range( 0, 0.08f ), Title( "Sun Softness" )]
	public float SunRadius { get; set; } = 0.008f;

	[Property, Category( "Sun" ), Title( "Contact-Hardening Shadows" )]
	public bool ContactHardening { get; set; } = true;

	[Property, Category( "Dynamic Lights" ), Title( "Ray-Trace Dynamic Lights" )]
	public bool EnableDynamicLights { get; set; } = true;

	[Property, Category( "Dynamic Lights" ), Range( 0.25f, 6.0f ), Title( "Dynamic Light Scale" )]
	public float DynamicLightScale { get; set; } = 1.0f;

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
	public int GiRays { get; set; } = 1;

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
	public float GiIntensity { get; set; } = 1.35f;

	[Property, Category( "Indirect GI" ), Range( 0, 1 ), Title( "Sky Fill" )]
	public float AmbientStrength { get; set; } = 0.18f;

	[Property, Category( "Reflections" ), Title( "Hybrid SSR + BVH" )]
	public bool EnableHybridSsr { get; set; } = true;

	[Property, Category( "Reflections" ), Title( "Textured BVH Reflections" )]
	public bool EnableTexturedRefl { get; set; } = true;

	/// <summary> Scales per-texel normal-map tilt on top of the smooth BVH normal. 0 = flat (vertex normals only), 1 = authored strength, 2 = exaggerated relief. </summary>
	[Property, Category( "Materials" ), Range( 0, 2 ), Title( "Normal Map Strength" )]
	public float NormalStrength { get; set; } = 1.0f;

	/// <summary> Subtle centered parallax offset depth on static BVH surfaces (0 = off, default). Source 2 materials ship AO rather than true height maps, so this uses a gentle bounded offset instead of deep raymarching to prevent tearing and darkening. </summary>
	[Property, Category( "Materials" ), Range( 0, 1.5f ), Title( "Parallax Strength" )]
	public float ParallaxStrength { get; set; } = 0.0f;

	[Property, Category( "Reflections" ), Title( "Entity & Player Reflections" )]
	public bool EnableEntityReflections { get; set; } = true;

	[Property, Category( "Reflections" ), Title( "Glass Fresnel Reflections" )]
	public bool EnableGlassReflections { get; set; } = true;

	[Property, Category( "Reflections" ), Range( 0, 2 ), Title( "Glass Reflectivity" )]
	public float GlassReflectivity { get; set; } = 1.0f;

	[Property, Category( "Reflections" ), Title( "Water & Glass Refraction" )]
	public bool EnableRefraction { get; set; } = true;

	[Property, Category( "Reflections" ), Range( 0, 2 ), Title( "Refraction Strength" )]
	public float RefractionStrength { get; set; } = 1.0f;

	[Property, Category( "Reflections" ), Range( 1.01f, 2.0f ), Title( "Water IOR" )]
	public float WaterIor { get; set; } = 1.333f;

	[Property, Category( "Reflections" ), Range( 1.01f, 2.2f ), Title( "Glass IOR" )]
	public float GlassIor { get; set; } = 1.52f;

	[Property, Category( "Reflections" ), Range( 0, 3 ), Title( "Water Absorption" )]
	public float WaterAbsorption { get; set; } = 1.0f;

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

	[Property, Category( "Materials" ), Title( "Emissive Texture Lighting" )]
	public bool EnableEmissiveLights { get; set; } = true;

	[Property, Category( "Materials" ), Range( 0, 4 ), Title( "Emissive Strength" )]
	public float EmissiveStrength { get; set; } = 1.0f;

	[Property, Category( "Volumetrics" ), Title( "Volumetric Lighting" )]
	public bool EnableVolumetrics { get; set; } = true;

	[Property, Category( "Volumetrics" ), Range( 0, 3 ), Title( "Volumetric Intensity" )]
	public float VolumetricIntensity { get; set; } = 1.0f;

	[Property, Category( "Volumetrics" ), Range( 0, 0.01f ), Title( "Haze Density" )]
	public float VolumetricDensity { get; set; } = 0.00035f;

	[Property, Category( "Volumetrics" ), Range( 0, 0.88f ), Title( "Scatter Anisotropy" )]
	public float VolumetricAnisotropy { get; set; } = 0.62f;

	[Property, Category( "Volumetrics" ), Range( 256, 4000 ), Title( "Volumetric Distance" )]
	public float VolumetricDistance { get; set; } = 1400.0f;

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

	/// <summary> Independent GI (ReSTIR + ReBLUR-lite) trace resolution. Diffuse bounce light is low-frequency, so it runs at quarter-res by default — 4x-16x fewer BVH rays — while sun shadows, dynamic lights, and reflections keep the full RT Resolution Scale. </summary>
	[Property, Category( "Quality" ), Range( 0.25f, 1.0f ), Title( "GI Resolution Scale" )]
	public float GiResolutionScale { get; set; } = 0.25f;

	[Property, Category( "Quality" ), Range( 0.25f, 3.0f ), Title( "Exposure" )]
	public float Exposure { get; set; } = 1.0f;

	[Property, Category( "Quality" ), Range( 0.5f, 12.0f ), Title( "Firefly Clamp" )]
	public float MaxBounceLuminance { get; set; } = 3.5f;

	readonly ComputeShader _emissiveExtractCs = new( "postprocess/softrt/softrt_emissive_extract_cs" );
	readonly ComputeShader _lightTileCs = new( "postprocess/softrt/softrt_light_tile_cs" );
	readonly ComputeShader _traceCs = new( "postprocess/softrt/softrt_bvh_trace_cs" );
	readonly ComputeShader _rtaoCs = new( "postprocess/softrt/softrt_rtao_cs" );
	readonly ComputeShader _restirTemporalCs = new( "postprocess/softrt/softrt_restir_temporal_cs" );
	readonly ComputeShader _restirSpatialCs = new( "postprocess/softrt/softrt_restir_spatial_cs" );
	readonly ComputeShader _reblurCs = new( "postprocess/softrt/softrt_reblur_cs" );
	readonly ComputeShader _giUpsampleCs = new( "postprocess/softrt/softrt_gi_upsample_cs" );
	readonly ComputeShader _reflCs = new( "postprocess/softrt/softrt_bvh_refl_cs" );
	readonly ComputeShader _reliefCs = new( "postprocess/softrt/softrt_relief_cs" );
	readonly ComputeShader _denoiseCs = new( "postprocess/softrt/softrt_bvh_denoise_cs" );
	readonly ComputeShader _volCs = new( "postprocess/softrt/softrt_volumetric_cs" );
	readonly ComputeShader _copyCs = new( "postprocess/softrt/softrt_copy_cs" );
	readonly Material _compositeMat = Material.FromShader( "postprocess/softrt/softrt.shader" );
	CommandList _cl;

	const int MaxDynamicLights = 96;
	const int MaxFogVolumes = 16;
	const int MaxPlayerCapsules = 48;
	const int MaxFireSpheres = 16;
	const int MaxEmissiveLights = 16;
	const int MaxParticleLights = 32;
	const int MaxBeamSegments = 16;
	struct BulletLightEvent { public Vector3 Start; public Vector3 End; public bool Hit; public float Age; public float Duration; }
	static readonly List<BulletLightEvent> _bulletEvents = new( 16 );
	static int _bulletEventsSceneHash;

	public static void RecordBulletShot( Vector3 muzzle, Vector3 end, bool hit )
	{
		var scene = Game.ActiveScene;
		int hash = scene?.GetHashCode() ?? 0;
		if ( hash != _bulletEventsSceneHash )
		{
			_bulletEvents.Clear();
			_bulletEventsSceneHash = hash;
		}
		if ( _bulletEvents.Count >= 16 )
			_bulletEvents.RemoveAt( 0 );
		_bulletEvents.Add( new BulletLightEvent { Start = muzzle, End = end, Hit = hit, Age = 0f, Duration = 0.075f } );
	}
	readonly List<Vector4> _lightData = new( MaxDynamicLights * 4 );
	readonly List<Vector4> _capsuleData = new( MaxPlayerCapsules * 2 );
	readonly List<Vector4> _fireSphereData = new( MaxFireSpheres * 2 );
	readonly List<Vector4> _particleLightData = new( MaxParticleLights * 2 );
	readonly List<Vector4> _beamSegmentData = new( MaxBeamSegments * 3 );
	readonly List<Vector4> _fogVolumeData = new( MaxFogVolumes * 3 );
	readonly List<Vector4> _waterLiveData = new( 32 );
	readonly List<(float Dist, Vector3 Min, Vector3 Max, float Strength, float Falloff, Vector3 Color)> _fogCands = new( 16 );
	readonly List<Vector3> _beamPts = new( 16 );
	readonly List<(float Score, Vector3 Pos, float Radius, Vector3 Color, bool IsOverlay)> _particleCands = new( 32 );
	readonly List<Vector3> _particlePicked = new( 6 );
	readonly List<(float Power, Vector3 Pos, Vector3 Col)> _particleLocal = new( 16 );
	readonly List<(float Dist, Vector3 Center, float Radius, Vector3 Color)> _fireCands = new( 16 );
	readonly List<(BoneCollection.Bone Bone, Vector3 Pos, float Radius, float PartId)> _boneKept = new( 24 );
	readonly Dictionary<int, int> _boneKeptByIdx = new( 24 );
	Player _cachedPlayer;
	double _nextPlayerLookupAt;
	double _nextLightLogAt;
	GpuBuffer<Vector4> _lightBuffer;
	GpuBuffer<Vector4> _playerCapsuleBuffer;
	GpuBuffer<Vector4> _fireSphereBuffer;
	GpuBuffer<Vector4> _emissiveLightBuffer;
	GpuBuffer<Vector4> _particleLightBuffer;
	GpuBuffer<Vector4> _beamSegmentBuffer;
	GpuBuffer<Vector4> _fogVolumeBuffer;
	GpuBuffer<Vector4> _waterLiveBuffer;
	GpuBuffer<uint> _tileLightBuffer;
	int _tileLightCapacity;
	GpuBuffer<uint> _sharcBuffer;
	int _sharcEpoch = 1;
	const int SharcSlots = 65536;
	const int SharcStride = 5;
	SoftRTDynScene _dynScene;
	int _lastLoggedWaterCount = -1;
	int _lastLoggedDynCount = -1;
	int _lastBeamSegmentCount = 0;
	float _lastMaxOverlayParticlePower = 0f;
	bool _emissiveHistValid = false;
	SoftRTQualityPreset _lastAppliedPreset = SoftRTQualityPreset.Balanced;
	SoftRTTimeOfDay _lastTimeOfDay = SoftRTTimeOfDay.MapDefault;
	float _lastTimeHour = 14.5f;
	float _lastSkyCloudiness = 0.35f;
	bool _lastCustomSunAngle;
	bool _lastFollowSceneSun = true;
	Vector3 _lastSunDir = new Vector3( 0.45f, 0.35f, 0.82f ).Normal;
	int _lastGiBounces = 1;
	bool _lastEnableReSTIR = true;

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
		TimeHour = 14.5f;
		SkyCloudiness = 0.35f;
		FollowSceneSun = true;
		CustomSunAngle = false;
		SunElevation = 48.0f;
		SunAzimuth = 38.0f;
		SunColor = Color.White;
		SunIntensity = 1.0f;
		SunRadius = 0.008f;
		ContactHardening = true;
		EnableDynamicLights = true;
		DynamicLightScale = 1.0f;
		EnableVolumetrics = true;
		VolumetricIntensity = 1.0f;
		VolumetricDensity = 0.00035f;
		VolumetricAnisotropy = 0.62f;
		VolumetricDistance = 1400.0f;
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
		GiRays = 1;
		EnableReSTIR = true;
		MaxTemporalM = 20;
		SpatialSamples = 8;
		SpatialRadius = 16.0f;
		SpatialVisibilityCheck = true;
		GiMaxDist = 2560.0f;
		GiIntensity = 1.35f;
		AmbientStrength = 0.18f;
		EnableHybridSsr = true;
		EnableTexturedRefl = true;
		NormalStrength = 1.0f;
		ParallaxStrength = 0.0f;
		EnableEntityReflections = true;
		EnableGlassReflections = true;
		GlassReflectivity = 1.0f;
		EnableRefraction = true;
		RefractionStrength = 1.0f;
		WaterIor = 1.333f;
		GlassIor = 1.52f;
		WaterAbsorption = 1.0f;
		ReflectionStrength = 1.0f;
		RoughnessCutoff = 0.42f;
		ForceGloss = 0.0f;
		Denoise = true;
		DenoiseStrength = 1.0f;
		TemporalAccumulation = true;
		TemporalAlpha = 0.10f;
		AnimateJitter = true;
		ResolutionScale = 0.5f;
		GiResolutionScale = 0.25f;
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
	readonly Texture[] _giQuart = new Texture[2];   // ReBLUR final recurrent GI (GI-res ping-pong)
	readonly Texture[] _momQuart = new Texture[2];  // ReBLUR moments alongside _giQuart (GI-res ping-pong)
	readonly Texture[] _volHist = new Texture[2];   // Quarter-res ray-marched volumetrics (rgb=scatter, a=transmittance)
	Texture _giQuartTmp, _giQuartA, _momQuartTmp;
	int _histIdx;
	bool _histValid;
	Vector3 _lastCamPos;
	uint _frameCounter;

	Texture _matTex;
	Texture _albedoTex;
	Texture _shadowPenumbraTex;
	Texture _domLightTex;
	Texture _specTex;
	Texture _reliefNTex;
	Texture _reliefPomTex;
	Texture _reliefAuxTex;
	Texture _vmLightTex;
	Texture _vmTraceTex;
	Texture _reprojTex;
	Texture _prevLitTex;
	bool _hasPrevLit;
	Texture _giA, _giB; // Lazily allocated only when EnableReSTIR == false
	Texture _sunA;
	Texture _directA;
	Texture _reflRaw, _reflA, _refrRaw;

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
	readonly List<(DirectionalLight Light, Color SkyColor)> _savedDirSkyColors = new();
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
				GiResolutionScale = 0.25f;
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
				GiResolutionScale = 0.25f;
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
				GiResolutionScale = 0.5f;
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
				GiResolutionScale = 0.5f;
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

		// EXPERIMENTAL REWRITE: the ReSTIR GI chain (reservoirs, spatial gather, EMA history,
		// reprojection) runs at an independent GI resolution — quarter-res by default. Diffuse
		// bounce light is low-frequency; SVGF + the depth-aware upsample pass reconstruct it
		// while GI BVH rays drop 4x-16x. Sun/direct/reflections keep the full RT resolution.
		float giScale = Math.Clamp( GiResolutionScale, 0.25f, 1.0f );
		int giW = Math.Max( 1, (int)MathF.Round( width * giScale ) );
		int giH = Math.Max( 1, (int)MathF.Round( height * giScale ) );

		if ( _giHist[0] is not null && _giHist[0].Width == halfW && _giHist[0].Height == halfH
			&& _giQuart[0] is not null && _giQuart[0].Width == giW && _giQuart[0].Height == giH
			&& _reliefNTex is not null && _reliefNTex.Width == width && _reliefNTex.Height == height )
			return;

		DisposeTargets();

		int volW = Math.Max( 1, halfW / 2 );
		int volH = Math.Max( 1, halfH / 2 );
		for ( int i = 0; i < 2; i++ )
		{
			_giHist[i] = MakeUav( halfW, halfH, $"SoftRT_GiHist{i}" );
			_sunHist[i] = MakeUav( halfW, halfH, $"SoftRT_SunHist{i}" );
			_directHist[i] = MakeUav( halfW, halfH, $"SoftRT_DirectHist{i}" );
			_normalHist[i] = MakeUav( halfW, halfH, $"SoftRT_NormalHist{i}" );
			_momentsHist[i] = MakeUav( halfW, halfH, $"SoftRT_MomentsHist{i}" );

			// ReSTIR reservoir + GI-res EMA history (ping-pong at the GI resolution).
			_resPosHist[i] = MakeUav32( giW, giH, $"SoftRT_ResPosHist{i}" );
			_resRadHist[i] = MakeUav( giW, giH, $"SoftRT_ResRadHist{i}" );
			_resNormHist[i] = MakeUav( giW, giH, $"SoftRT_ResNormHist{i}" );
			_giQuart[i] = MakeUav( giW, giH, $"SoftRT_GiQuart{i}" );
			_momQuart[i] = MakeUav( giW, giH, $"SoftRT_MomQuart{i}" );
			_volHist[i] = MakeUav( volW, volH, $"SoftRT_VolHist{i}" );
		}
		_matTex = MakeUav( halfW, halfH, "SoftRT_Mat" );
		_albedoTex = MakeUavRgba8( halfW, halfH, "SoftRT_Albedo" );
		_shadowPenumbraTex = MakeUav( halfW, halfH, "SoftRT_ShadowPenumbra" );
		_domLightTex = MakeUav( halfW, halfH, "SoftRT_DomLight" );
		_specTex = MakeUavR11G11B10F( halfW, halfH, "SoftRT_Spec" );
		_reliefNTex = MakeUav( width, height, "SoftRT_ReliefN" );
		_reliefPomTex = MakeUav( width, height, "SoftRT_ReliefPom" );
		_reliefAuxTex = MakeUav( width, height, "SoftRT_ReliefAux" );
		_vmLightTex = MakeUav( 4, 1, "SoftRT_VmLight" );
		_vmTraceTex = MakeUav( halfW, halfH, "SoftRT_VmTrace" );
		_reprojTex = MakeUav( giW, giH, "SoftRT_Reproj" );
		_giQuartTmp = MakeUav( giW, giH, "SoftRT_GiQuartTmp" );
		_giQuartA = MakeUav( giW, giH, "SoftRT_GiQuartA" );
		_momQuartTmp = MakeUav( giW, giH, "SoftRT_MomQuartTmp" );
		_prevLitTex = MakeUavR11G11B10F( halfW, halfH, "SoftRT_PrevLit" );
		_hasPrevLit = false;
		// Decoupled denoiser ping-pongs in-place with sunCur/dirCur/_reflRaw — drops 5 half-res RGBA16F targets!
		_sunA = MakeUav( halfW, halfH, "SoftRT_SunA" );
		_directA = MakeUav( halfW, halfH, "SoftRT_DirectA" );
		_reflRaw = MakeUav( halfW, halfH, "SoftRT_ReflRaw" );
		_reflA = MakeUav( halfW, halfH, "SoftRT_ReflA" );
		_refrRaw = MakeUav( halfW, halfH, "SoftRT_RefrRaw" );
		_histValid = false;
	}

	static Texture MakeUav( int w, int h, string name ) =>
		Texture.CreateRenderTarget()
			.WithSize( w, h )
			.WithFormat( ImageFormat.RGBA16161616F )
			.WithUAVBinding()
			.Create( name );

	static Texture MakeUavRgba8( int w, int h, string name ) =>
		Texture.CreateRenderTarget()
			.WithSize( w, h )
			.WithFormat( ImageFormat.RGBA8888 )
			.WithUAVBinding()
			.Create( name );

	static Texture MakeUavR11G11B10F( int w, int h, string name ) =>
		Texture.CreateRenderTarget()
			.WithSize( w, h )
			.WithFormat( ImageFormat.R11G11B10F )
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
			_giQuart[i]?.Dispose(); _giQuart[i] = null;
			_momQuart[i]?.Dispose(); _momQuart[i] = null;
			_volHist[i]?.Dispose(); _volHist[i] = null;
		}
		_matTex?.Dispose(); _matTex = null;
		_albedoTex?.Dispose(); _albedoTex = null;
		_shadowPenumbraTex?.Dispose(); _shadowPenumbraTex = null;
		_domLightTex?.Dispose(); _domLightTex = null;
		_specTex?.Dispose(); _specTex = null;
		_reliefNTex?.Dispose(); _reliefNTex = null;
		_reliefPomTex?.Dispose(); _reliefPomTex = null;
		_reliefAuxTex?.Dispose(); _reliefAuxTex = null;
		_vmLightTex?.Dispose(); _vmLightTex = null;
		_vmTraceTex?.Dispose(); _vmTraceTex = null;
		_reprojTex?.Dispose(); _reprojTex = null;
		_giQuartTmp?.Dispose(); _giQuartTmp = null;
		_giQuartA?.Dispose(); _giQuartA = null;
		_momQuartTmp?.Dispose(); _momQuartTmp = null;
		_prevLitTex?.Dispose(); _prevLitTex = null;
		_hasPrevLit = false;
		_giA?.Dispose(); _giB?.Dispose();
		_sunA?.Dispose();
		_directA?.Dispose();
		_reflRaw?.Dispose(); _reflA?.Dispose(); _refrRaw?.Dispose();
		_giA = _giB = _sunA = _directA = _reflRaw = _reflA = _refrRaw = null;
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

		if ( _bvh is not null && _bvhTask is null && Time.NowDouble >= _sceneCheckAt )
		{
			// Universally detect static world changes (scene-only, hybrid, Terrain, Clutter, or streaming maps) and rebuild debounced.
			_sceneCheckAt = Time.NowDouble + 1.5;
			var h = SoftRTBvh.ComputeSceneStaticHash( scene );
			if ( h != _bvh.SceneHash )
			{
				double debounce = _bvh.TriangleCount < 10_000 ? 1.5 : 3.0;
				double cooldown = _bvh.TriangleCount < 10_000 ? 2.5 : 8.0;
				if ( h != _pendingSceneHash ) { _pendingSceneHash = h; _sceneChangedAt = Time.NowDouble; }
				else if ( Time.NowDouble - _sceneChangedAt >= debounce && Time.NowDouble - _bvhBuiltAt >= cooldown )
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

			// Zero DirectionalLight.SkyColor while SoftRT_PureAlbedoAmbient supplies (1,1,1,1):
			// Scene.cs sums every DirectionalLight.SkyColor + AmbientLight.Color into SceneWorld.AmbientLightColor,
			// so leaving SkyColor=(1,1,1,1) doubled ColorBuffer to 2.0 * albedo (triggering HDR >1.5 blowout on white crates!).
			_savedDirSkyColors.Clear();
			foreach ( var dl in scene.GetAllComponents<DirectionalLight>() )
			{
				if ( !dl.IsValid() || !dl.Enabled ) continue;
				_savedDirSkyColors.Add( (dl, dl.SkyColor) );
				dl.SkyColor = Color.Transparent;
			}

			// Leave PointLight / SpotLight / DirectionalLight components Enabled so flashlights, physgun,
			// weapon muzzle flashes, and lamps keep ticking; SoftRTBvh suppresses their raster SceneLight draw.
			// Save scene ambient before disabling AmbientLights so TranslucentLayer (water/ocean/foam) keeps real sky ambient.
			Color transAmb = Color.Transparent;
			bool hasTransAmb = false;
			foreach ( var al in scene.GetAllComponents<AmbientLight>() )
			{
				if ( !al.IsValid() || !al.Enabled || al.GameObject == _ambientGo ) continue;
				transAmb = new Color( transAmb.r + al.Color.r, transAmb.g + al.Color.g, transAmb.b + al.Color.b, 1.0f );
				hasTransAmb = true;
			}
			foreach ( var (_, skyCol) in _savedDirSkyColors )
			{
				if ( skyCol.r > 0f || skyCol.g > 0f || skyCol.b > 0f )
				{
					transAmb = new Color( transAmb.r + skyCol.r, transAmb.g + skyCol.g, transAmb.b + skyCol.b, 1.0f );
					hasTransAmb = true;
				}
			}
			SoftRTBvh.SetTranslucentSunOverride( true, hasTransAmb ? transAmb : null );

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
		SoftRTBvh.SetTranslucentSunOverride( false );
		SoftRTBvh.RestoreSuppressedLights();

		if ( _overrideScene.IsValid() )
		{
			if ( _overrideScene.Lightmap is not null )
				_overrideScene.Lightmap.PreviewEnabled = _savedPreviewEnabled;
			if ( _ownsDepthNormals )
				_overrideScene.RenderAttributes.Set( "NeedsDepthNormals", false );
		}

		foreach ( var (dl, skyCol) in _savedDirSkyColors )
		{
			if ( dl.IsValid() )
				dl.SkyColor = skyCol;
		}
		_savedDirSkyColors.Clear();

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
		_emissiveHistValid = false;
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
		_emissiveLightBuffer?.Dispose();
		_emissiveLightBuffer = null;
		_particleLightBuffer?.Dispose();
		_particleLightBuffer = null;
		_beamSegmentBuffer?.Dispose();
		_beamSegmentBuffer = null;
		_fogVolumeBuffer?.Dispose();
		_fogVolumeBuffer = null;
		_dynScene?.Dispose();
		_dynScene = null;
		_waterLiveBuffer?.Dispose();
		_waterLiveBuffer = null;
		_tileLightBuffer?.Dispose();
		_tileLightBuffer = null;
		_tileLightCapacity = 0;
		_sharcBuffer?.Dispose();
		_sharcBuffer = null;
		base.OnDestroy();
	}

	static Vector3 DirFromAngles( float elevDeg, float azDeg )
	{
		float el = elevDeg * (MathF.PI / 180f);
		float az = azDeg * (MathF.PI / 180f);
		float cosEl = MathF.Cos( el );
		return new Vector3( MathF.Cos( az ) * cosEl, MathF.Sin( az ) * cosEl, MathF.Sin( el ) ).Normal;
	}

	static void SunAnglesFromHour( float hour, out float elevDeg, out float azDeg )
	{
		float t = ((hour % 24f) + 24f) % 24f;
		float dayAngle = (t - 6f) / 12f * MathF.PI; // 0=sunrise(06:00), PI/2=noon(12:00), PI=sunset(18:00)
		const float rad2Deg = 180f / MathF.PI;
		const float maxSin = 0.92718385f; // sin(68 deg)
		elevDeg = MathF.Asin( Math.Clamp( MathF.Sin( dayAngle ) * maxSin, -1f, 1f ) ) * rad2Deg;
		azDeg = (t * 15f) % 360f; // 90=East, 180=South, 270=West, 0=North
	}

	static void EvaluateSkyFromElevation(
		float sunElevDeg,
		Vector3 sunTint,
		float sunIntensity,
		float cloudiness,
		out Vector3 sunVec,
		out Vector3 skyZenith,
		out Vector3 skyHorizon,
		out float skyStars )
	{
		static float Smooth( float t )
		{
			t = Math.Clamp( t, 0f, 1f );
			return t * t * (3f - 2f * t);
		}
		static Vector3 LerpKey( float x, (float E, Vector3 V)[] keys )
		{
			if ( x <= keys[0].E ) return keys[0].V;
			for ( int i = 1; i < keys.Length; i++ )
			{
				if ( x <= keys[i].E )
					return Vector3.Lerp( keys[i - 1].V, keys[i].V, Smooth( (x - keys[i - 1].E) / (keys[i].E - keys[i - 1].E) ) );
			}
			return keys[^1].V;
		}
		static float LerpScalar( float x, (float E, float V)[] keys )
		{
			if ( x <= keys[0].E ) return keys[0].V;
			for ( int i = 1; i < keys.Length; i++ )
			{
				if ( x <= keys[i].E )
					return MathX.LerpTo( keys[i - 1].V, keys[i].V, Smooth( (x - keys[i - 1].E) / (keys[i].E - keys[i - 1].E) ) );
			}
			return keys[^1].V;
		}

		// Piecewise smooth sky/sun stops matching the tuned Noon / GoldenHour / Sunset / Night presets.
		Vector3 sunBase = LerpKey( sunElevDeg,
		[
			(-12f, new Vector3( 0.38f, 0.50f, 0.85f ) * 0.10f),
			( -5f, new Vector3( 0.60f, 0.45f, 0.65f ) * 0.20f),
			(  4f, new Vector3( 1.00f, 0.34f, 0.15f ) * 2.20f),
			( 15f, new Vector3( 1.00f, 0.58f, 0.26f ) * 2.90f),
			( 38f, new Vector3( 1.00f, 0.86f, 0.72f ) * 3.10f),
			( 65f, new Vector3( 1.00f, 0.96f, 0.88f ) * 3.20f),
		] );
		skyZenith = LerpKey( sunElevDeg,
		[
			(-12f, new Vector3( 0.0025f, 0.0055f, 0.018f )),
			( -5f, new Vector3( 0.025f,  0.040f,  0.120f )),
			(  4f, new Vector3( 0.100f,  0.130f,  0.340f )),
			( 15f, new Vector3( 0.180f,  0.290f,  0.580f )),
			( 38f, new Vector3( 0.170f,  0.380f,  0.820f )),
			( 65f, new Vector3( 0.160f,  0.400f,  0.880f )),
		] );
		skyHorizon = LerpKey( sunElevDeg,
		[
			(-12f, new Vector3( 0.008f, 0.014f, 0.032f )),
			( -5f, new Vector3( 0.280f, 0.160f, 0.220f )),
			(  4f, new Vector3( 0.920f, 0.360f, 0.170f )),
			( 15f, new Vector3( 0.960f, 0.590f, 0.310f )),
			( 38f, new Vector3( 0.720f, 0.760f, 0.860f )),
			( 65f, new Vector3( 0.660f, 0.780f, 0.940f )),
		] );
		skyStars = LerpScalar( sunElevDeg,
		[
			(-12f, 1.00f),
			( -5f, 0.55f),
			(  4f, 0.12f),
			( 12f, 0.00f),
		] );

		// Blend gently toward overcast lighting as cloudiness rises past 0.55.
		float overcast = Smooth( (Math.Clamp( cloudiness, 0f, 1f ) - 0.55f) / 0.45f );
		if ( overcast > 0.001f )
		{
			float dayFade = 1.0f - skyStars;
			float sunLuma = sunBase.x * 0.2126f + sunBase.y * 0.7152f + sunBase.z * 0.0722f;
			Vector3 ocSun = new Vector3( 0.85f, 0.88f, 0.92f ) * MathF.Min( sunLuma * 0.45f, 1.15f );
			Vector3 ocZenith = Vector3.Lerp( new Vector3( 0.006f, 0.008f, 0.014f ), new Vector3( 0.34f, 0.38f, 0.43f ), dayFade );
			Vector3 ocHorizon = Vector3.Lerp( new Vector3( 0.012f, 0.015f, 0.024f ), new Vector3( 0.58f, 0.62f, 0.67f ), dayFade );
			sunBase = Vector3.Lerp( sunBase, ocSun, overcast * 0.85f );
			skyZenith = Vector3.Lerp( skyZenith, ocZenith, overcast * 0.88f );
			skyHorizon = Vector3.Lerp( skyHorizon, ocHorizon, overcast * 0.88f );
			skyStars *= 1.0f - overcast * 0.9f;
		}

		sunVec = sunBase * sunTint * sunIntensity;
	}

	Vector3 ResolveLightDir( float elevDeg, float azDeg, bool useMoonWhenBelow )
	{
		if ( useMoonWhenBelow && elevDeg < -4f )
			return DirFromAngles( MathF.Max( 16f, -elevDeg * 0.72f + 12f ), (azDeg + 180f) % 360f );
		return DirFromAngles( MathF.Max( 0.25f, elevDeg ), azDeg );
	}

	Vector3 ResolveSunDirection()
	{
		if ( FollowSceneSun && _savedSunDir.LengthSquared > 1e-4f )
			return _savedSunDir.Normal;

		return DirFromAngles( MathF.Max( 0.25f, SunElevation ), SunAzimuth );
	}

	void ResolveLightingRig( out Vector3 sunDir, out Vector3 sunVec, out Vector3 skyZenith, out Vector3 skyHorizon, out int skyOverride, out float skyCloudiness, out float skyStars )
	{
		static float SrgbToLinear( float c ) => c <= 0.04045f ? c / 12.92f : MathF.Pow( (c + 0.055f) / 1.055f, 2.4f );

		var sunTint = new Vector3( SrgbToLinear( SunColor.r ), SrgbToLinear( SunColor.g ), SrgbToLinear( SunColor.b ) );
		float userClouds = Math.Clamp( SkyCloudiness, 0f, 1f );
		Vector3 AngleOr( float defElev, float defAz, bool moonFlip = false ) =>
			CustomSunAngle
				? ResolveLightDir( SunElevation, SunAzimuth, moonFlip )
				: DirFromAngles( defElev, defAz );

		switch ( TimeOfDay )
		{
			case SoftRTTimeOfDay.Noon:
				sunDir = AngleOr( 72f, 25f );
				sunVec = new Vector3( 1.0f, 0.96f, 0.88f ) * sunTint * (3.2f * SunIntensity);
				skyZenith = new Vector3( 0.16f, 0.40f, 0.88f );
				skyHorizon = new Vector3( 0.66f, 0.78f, 0.94f );
				skyOverride = 1;
				skyCloudiness = 0.30f;
				skyStars = 0.0f;
				return;
			case SoftRTTimeOfDay.GoldenHour:
				sunDir = AngleOr( 15f, 215f );
				sunVec = new Vector3( 1.0f, 0.56f, 0.24f ) * sunTint * (2.9f * SunIntensity);
				skyZenith = new Vector3( 0.18f, 0.28f, 0.58f );
				skyHorizon = new Vector3( 0.96f, 0.58f, 0.30f );
				skyOverride = 1;
				skyCloudiness = 0.42f;
				skyStars = 0.0f;
				return;
			case SoftRTTimeOfDay.Sunset:
				sunDir = AngleOr( 6f, 240f );
				sunVec = new Vector3( 1.0f, 0.32f, 0.14f ) * sunTint * (2.2f * SunIntensity);
				skyZenith = new Vector3( 0.10f, 0.12f, 0.34f );
				skyHorizon = new Vector3( 0.92f, 0.34f, 0.16f );
				skyOverride = 1;
				skyCloudiness = 0.48f;
				skyStars = 0.15f;
				return;
			case SoftRTTimeOfDay.Night:
				sunDir = AngleOr( 42f, 130f, moonFlip: false );
				sunVec = new Vector3( 0.38f, 0.50f, 0.85f ) * sunTint * (0.10f * SunIntensity);
				skyZenith = new Vector3( 0.0025f, 0.0055f, 0.018f );
				skyHorizon = new Vector3( 0.008f, 0.014f, 0.032f );
				skyOverride = 1;
				skyCloudiness = 0.22f;
				skyStars = 1.0f;
				return;
			case SoftRTTimeOfDay.Overcast:
				sunDir = AngleOr( 55f, 45f );
				sunVec = new Vector3( 0.85f, 0.88f, 0.92f ) * sunTint * (1.15f * SunIntensity);
				skyZenith = new Vector3( 0.34f, 0.38f, 0.43f );
				skyHorizon = new Vector3( 0.58f, 0.62f, 0.67f );
				skyOverride = 1;
				skyCloudiness = 0.92f;
				skyStars = 0.0f;
				return;
			case SoftRTTimeOfDay.Custom:
				SunAnglesFromHour( TimeHour, out float hourElev, out float hourAz );
				EvaluateSkyFromElevation( hourElev, sunTint, SunIntensity, userClouds, out sunVec, out skyZenith, out skyHorizon, out skyStars );
				sunDir = CustomSunAngle
					? ResolveLightDir( SunElevation, SunAzimuth, useMoonWhenBelow: skyStars > 0.5f )
					: ResolveLightDir( hourElev, hourAz, useMoonWhenBelow: skyStars > 0.5f );
				skyOverride = 1;
				skyCloudiness = userClouds;
				return;
			default:
				if ( !FollowSceneSun )
				{
					EvaluateSkyFromElevation( SunElevation, sunTint, SunIntensity, userClouds, out sunVec, out skyZenith, out skyHorizon, out skyStars );
					sunDir = ResolveLightDir( SunElevation, SunAzimuth, useMoonWhenBelow: skyStars > 0.5f );
					skyOverride = 1;
					skyCloudiness = userClouds;
					return;
				}

				sunDir = ResolveSunDirection();
				if ( _hasSavedSunLinear )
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
					// Source 2's skyambientbounce is much dimmer after sRGB->linear than the visible sky dome's radiance
					// (e.g. 0.45 sRGB -> 0.168 linear vs ~0.51 linear overcast sky). Calibrated at true 1x albedo.
					var amb = _savedSkyAmbientLinear * _savedSkyTintLinear * (3.2f * _mapSkyGain);
					skyHorizon = amb;
					skyZenith = amb * 1.12f;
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
		{
			_emissiveHistValid = false;
			return;
		}

		var viewport = Camera.CustomSize ?? Camera.ScreenRect.Size;
		int w = Math.Max( 2, (int)viewport.x );
		int h = Math.Max( 2, (int)viewport.y );
		EnsureTargets( w, h );

		int halfW = _giHist[0].Width;
		int halfH = _giHist[0].Height;
		ResolveLightingRig( out var sunDir, out var sunVec, out var skyZenith, out var skyHorizon, out int skyOverride, out float skyCloudiness, out float skyStars );
		float skyTime = (float)Time.NowDouble;

		bool sunRigChanged = TimeOfDay != _lastTimeOfDay
			|| CustomSunAngle != _lastCustomSunAngle
			|| FollowSceneSun != _lastFollowSceneSun
			|| MathF.Abs( TimeHour - _lastTimeHour ) > 0.01f
			|| MathF.Abs( skyCloudiness - _lastSkyCloudiness ) > 0.01f
			|| sunDir.Dot( _lastSunDir ) < 0.9999f;
		if ( sunRigChanged || GiBounces != _lastGiBounces || EnableReSTIR != _lastEnableReSTIR )
		{
			if ( sunRigChanged )
			{
				_hasPrevLit = false;
				_sharcEpoch = (_sharcEpoch + 1) & 0xFFFF;
				if ( _sharcEpoch == 0 ) _sharcEpoch = 1;
			}
			else if ( GiBounces != _lastGiBounces )
			{
				_sharcEpoch = (_sharcEpoch + 1) & 0xFFFF;
				if ( _sharcEpoch == 0 ) _sharcEpoch = 1;
			}
			_lastTimeOfDay = TimeOfDay;
			_lastTimeHour = TimeHour;
			_lastSkyCloudiness = skyCloudiness;
			_lastCustomSunAngle = CustomSunAngle;
			_lastFollowSceneSun = FollowSceneSun;
			_lastSunDir = sunDir;
			_lastGiBounces = GiBounces;
			_lastEnableReSTIR = EnableReSTIR;
			_histValid = false;
		}

		int dynCount = 0;
		Texture lightCookie = null;
		Vector3 cookieLeft = Vector3.Left;
		Vector3 cookieUp = Vector3.Up;
		_lightBuffer ??= new GpuBuffer<Vector4>( MaxDynamicLights * 4, debugName: "SoftRT_DynamicLights" );
		if ( wantOverride )
		{
			dynCount = SoftRTBvh.CollectAndSuppressDynamicLights( scene, Camera.WorldPosition, _lightData, EnableDynamicLights ? MaxDynamicLights : 0, out int totalCands, out int nonBakedCands, out int droppedCands, out lightCookie, out cookieLeft, out cookieUp );
			if ( dynCount > 0 )
				_lightBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _lightData ) );
			if ( dynCount != _lastLoggedDynCount && (_lastLoggedDynCount < 0 || (Math.Abs( dynCount - _lastLoggedDynCount ) >= 8 && Time.NowDouble >= _nextLightLogAt)) )
			{
				_lastLoggedDynCount = dynCount;
				_nextLightLogAt = Time.NowDouble + 2.0;
				Log.Info( $"[SoftRT] Active lights: {dynCount} (total={totalCands}, dynamic={nonBakedCands}, dropped={droppedCands})" );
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
		_cl.Attributes.Set( "HasLightCookie", lightCookie is not null ? 1 : 0 );
		_cl.Attributes.Set( "LightCookie", lightCookie ?? Texture.White );
		_cl.Attributes.Set( "LightCookieLeft", cookieLeft );
		_cl.Attributes.Set( "LightCookieUp", cookieUp );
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
		if ( !_cachedPlayer.IsValid() || _cachedPlayer.IsProxy || _cachedPlayer.Scene != scene || Time.NowDouble >= _nextPlayerLookupAt )
		{
			_cachedPlayer = scene.GetAllComponents<Player>().FirstOrDefault( p => p.IsValid() && !p.IsProxy );
			_nextPlayerLookupAt = Time.NowDouble + 0.25;
		}
		Player localPlayer = _cachedPlayer;
		_playerCapsuleBuffer ??= new GpuBuffer<Vector4>( MaxPlayerCapsules * 2, debugName: "SoftRT_PlayerCapsules" );
		if ( EnablePlayerShadow && wantOverride && localPlayer is not null )
		{
			var bp = localPlayer.WorldPosition;
			var right = localPlayer.WorldRotation.Right.Normal;
			capBase = new Vector4( bp.x, bp.y, bp.z, 1.0f );
			capTop = new Vector4( right.x, right.y, right.z, 1.0f );

			capsuleCount = CollectPlayerBoneCapsules( localPlayer, _capsuleData, _boneKept, _boneKeptByIdx, out playerBounds );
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
		_cl.Attributes.Set( "EnableTexturedRefl", EnableTexturedRefl ? 1 : 0 );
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
		_cl.Attributes.SetValue( "D_MSAA_NORMALS", RenderValue.MsaaCombo );

		// Pass 0: live screen-space HDR emissive light extraction from pre-composite ColorBuffer (zero artificial lights!).
		_emissiveLightBuffer ??= new GpuBuffer<Vector4>( MaxEmissiveLights * 2 + 1, debugName: "SoftRT_EmissiveLights" );
		_particleLightBuffer ??= new GpuBuffer<Vector4>( MaxParticleLights * 2, debugName: "SoftRT_ParticleLights" );
		_beamSegmentBuffer ??= new GpuBuffer<Vector4>( MaxBeamSegments * 3, debugName: "SoftRT_BeamSegments" );
		bool useEmissiveLights = wantOverride && EnableEmissiveLights && EmissiveStrength > 0.001f && ViewMode != SoftRTViewMode.BvhAlbedo;
		bool resetEmissiveHist = !_emissiveHistValid || !_histValid || camCut;
		int particleLightCount = 0;
		int beamSegmentCount = 0;
		if ( useEmissiveLights )
		{
			beamSegmentCount = CollectBeamSegments( scene, Camera.WorldPosition, _beamSegmentData );
			particleLightCount = CollectParticleLights( scene, Camera.WorldPosition, _particleLightData );
			float maxOverlayPL = 0f;
			for ( int pi = 0; pi < particleLightCount; pi++ )
			{
				var pc = _particleLightData[pi * 2 + 1];
				if ( pc.w > 0.5f )
					maxOverlayPL = MathF.Max( maxOverlayPL, MathF.Max( pc.x, MathF.Max( pc.y, pc.z ) ) );
			}
			// Flush emissive, OutDirect, and ReSTIR GI history immediately when a beam or bright weapon glow shuts off (0-frame linger!).
			bool beamEnded = beamSegmentCount == 0 && _lastBeamSegmentCount > 0;
			bool overlayGlowEnded = _lastMaxOverlayParticlePower > 0.5f && maxOverlayPL < _lastMaxOverlayParticlePower * 0.45f;
			if ( beamEnded || overlayGlowEnded )
			{
				resetEmissiveHist = true;
				useTemporal = false;
				_histValid = false;
				_hasPrevLit = false;
				_cl.Attributes.Set( "UseTemporal", 0 );
			}
			_lastBeamSegmentCount = beamSegmentCount;
			_lastMaxOverlayParticlePower = maxOverlayPL;
			if ( beamSegmentCount > 0 )
				_beamSegmentBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _beamSegmentData ) );
			if ( particleLightCount > 0 )
				_particleLightBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _particleLightData ) );
			_cl.ResourceBarrierTransition( _beamSegmentBuffer, ResourceState.NonPixelShaderResource );
			_cl.Attributes.Set( "BeamSegments", _beamSegmentBuffer );
			_cl.Attributes.Set( "BeamSegmentCount", beamSegmentCount );

			_cl.Attributes.GrabFrameTexture( "ColorBuffer" );
			_cl.ResourceBarrierTransition( _emissiveLightBuffer, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "OutEmissiveLights", _emissiveLightBuffer );
			_cl.Attributes.Set( "EmissiveThreshold", 1.35f );
			_cl.Attributes.Set( "CamZNear", MathF.Max( 0.1f, Camera.ZNear ) );
			_cl.Attributes.Set( "ResetEmissiveHist", resetEmissiveHist ? 1 : 0 );
			_cl.DispatchCompute( _emissiveExtractCs, 24, 14, 1 );
			_emissiveHistValid = true;
		}
		else
		{
			_lastBeamSegmentCount = 0;
			_lastMaxOverlayParticlePower = 0f;
			_emissiveHistValid = false;
			_cl.ResourceBarrierTransition( _beamSegmentBuffer, ResourceState.NonPixelShaderResource );
			_cl.Attributes.Set( "BeamSegments", _beamSegmentBuffer );
			_cl.Attributes.Set( "BeamSegmentCount", 0 );
		}
		_cl.ResourceBarrierTransition( _emissiveLightBuffer, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( _particleLightBuffer, ResourceState.NonPixelShaderResource );
		_cl.Attributes.Set( "EmissiveLights", _emissiveLightBuffer );
		_cl.Attributes.Set( "ParticleLights", _particleLightBuffer );
		_cl.Attributes.Set( "ParticleLightCount", particleLightCount );
		_cl.Attributes.Set( "EnableEmissiveLights", useEmissiveLights ? 1 : 0 );
		_cl.Attributes.Set( "EmissiveStrength", Math.Clamp( EmissiveStrength, 0f, 4f ) );

		// Pass 0b: 16x16 half-res tiled dynamic light culling (eliminates scanning all 96 lights per pixel).
		int tilesX = Math.Max( 1, (halfW + 15) / 16 );
		int tilesY = Math.Max( 1, (halfH + 15) / 16 );
		int neededTileUints = tilesX * tilesY * 32;
		if ( _tileLightBuffer is null || _tileLightCapacity < neededTileUints )
		{
			_tileLightBuffer?.Dispose();
			_tileLightCapacity = neededTileUints;
			_tileLightBuffer = new GpuBuffer<uint>( _tileLightCapacity, debugName: "SoftRT_TileLights" );
		}
		_cl.Attributes.Set( "TileParams", new Vector4( halfW, halfH, tilesX, tilesY ) );
		if ( dynCount > 8 )
		{
			_cl.ResourceBarrierTransition( _tileLightBuffer, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "OutTileLights", _tileLightBuffer );
			_cl.DispatchCompute( _lightTileCs, tilesX * 8, tilesY * 8, 1 );
			_cl.ResourceBarrierTransition( _tileLightBuffer, ResourceState.NonPixelShaderResource );
			_cl.Attributes.Set( "TileLights", _tileLightBuffer );
			_cl.Attributes.Set( "HasTileLights", 1 );
		}
		else
		{
			_cl.ResourceBarrierTransition( _tileLightBuffer, ResourceState.NonPixelShaderResource );
			_cl.Attributes.Set( "TileLights", _tileLightBuffer );
			_cl.Attributes.Set( "HasTileLights", 0 );
		}

		// Pass 1: half-res PBR BVH sun shadows, dynamic lights, GGX specular (plus raw GI when ReSTIR is off).
		_cl.ResourceBarrierTransition( giPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( sunPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( dirPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( normPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( momPrev, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( giCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( sunCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( dirCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _directA, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( normCur, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _matTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _albedoTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _shadowPenumbraTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _domLightTex, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _specTex, ResourceState.UnorderedAccess );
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
		_cl.Attributes.Set( "OutDirect", ViewMode == SoftRTViewMode.BvhAlbedo ? dirCur : _directA );
		_cl.Attributes.Set( "OutNormal", normCur );
		_cl.Attributes.Set( "OutMat", _matTex );
		_cl.Attributes.Set( "OutAlbedo", _albedoTex );
		_cl.Attributes.Set( "OutShadowPenumbra", _shadowPenumbraTex );
		_cl.Attributes.Set( "OutDomLight", _domLightTex );
		_cl.Attributes.Set( "OutSpec", _specTex );
		_cl.Attributes.Set( "OutVmLight", _vmLightTex );
		_cl.Attributes.Set( "OutVmTrace", _vmTraceTex );
		_cl.Attributes.Set( "OutMoments", momCur );
		_cl.DispatchCompute( _traceCs, halfW, halfH, 1 );

		_cl.ResourceBarrierTransition( normCur, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( _matTex, ResourceState.NonPixelShaderResource );
		_cl.Attributes.Set( "InNormal", normCur );
		_cl.Attributes.Set( "InMat", _matTex );

		// Pass 1a2: standalone lean checkerboard RTAO (reads directDyn.rgb + pAo from _directA, writes dirCur).
		if ( ViewMode != SoftRTViewMode.BvhAlbedo )
		{
			_cl.ResourceBarrierTransition( _directA, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( dirCur, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "InDirect", _directA );
			_cl.Attributes.Set( "OutDirect", dirCur );
			_cl.DispatchCompute( _rtaoCs, halfW, halfH, 1 );
		}

		// Pass 1b & 1c: ReSTIR GI at the independent GI resolution (default quarter-res):
		// 1-ray candidate + temporal reservoir reuse -> multi-neighbor Jacobian spatial gather,
		// then a depth-keyed upsample lifts the low-frequency GI + moments back to half-res.
		// Every attribute is bound explicitly per dispatch — the old code inherited OutGi /
		// OutMoments / PrevGi / PrevMoments from earlier dispatches on the shared command-list
		// attribute bag, which worked by accident and broke silently if dispatch order changed.
		if ( useRestir )
		{
			_sharcBuffer ??= new GpuBuffer<uint>( SharcSlots * SharcStride, debugName: "SoftRT_SharcCache" );
			Texture resPosCur = _resPosHist[cur], resPosPrev = _resPosHist[prev];
			Texture resRadCur = _resRadHist[cur], resRadPrev = _resRadHist[prev];
			Texture resNormCur = _resNormHist[cur], resNormPrev = _resNormHist[prev];
			Texture giQuartCur = _giQuart[cur], giQuartPrev = _giQuart[prev];
			Texture momQuartCur = _momQuart[cur], momQuartPrev = _momQuart[prev];
			int giW = resPosCur.Width;
			int giH = resPosCur.Height;

			// --- Pass 1b: temporal reservoir + SHARC radiance cache (GI-res dispatch, UV-samples half-res inputs) ---
			_cl.ResourceBarrierTransition( dirCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resPosPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resRadPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resNormPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( momQuartPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resPosCur, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( resRadCur, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( resNormCur, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( _reprojTex, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( _sharcBuffer, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "InDirect", dirCur );
			_cl.Attributes.Set( "PrevResPos", resPosPrev );
			_cl.Attributes.Set( "PrevResRad", resRadPrev );
			_cl.Attributes.Set( "PrevResNorm", resNormPrev );
			_cl.Attributes.Set( "PrevMoments", momQuartPrev );
			_cl.Attributes.Set( "OutResPos", resPosCur );
			_cl.Attributes.Set( "OutResRad", resRadCur );
			_cl.Attributes.Set( "OutResNorm", resNormCur );
			_cl.Attributes.Set( "OutReproj", _reprojTex );
			_cl.Attributes.Set( "SharcCache", _sharcBuffer );
			_cl.Attributes.Set( "SharcEnabled", 1 );
			_cl.Attributes.Set( "SharcEpoch", _sharcEpoch );
			_cl.Attributes.Set( "MaxTemporalM", Math.Clamp( MaxTemporalM, 4, 28 ) );
			_cl.DispatchCompute( _restirTemporalCs, giW, giH, 1 );

			// --- Pass 1c: spatial gather (GI-res dispatch; raw spatial GI -> _giQuartTmp for ReBLUR-lite) ---
			_cl.ResourceBarrierTransition( resPosCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resRadCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( resNormCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _reprojTex, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( giQuartPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _giQuartTmp, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( momQuartCur, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "InResPos", resPosCur );
			_cl.Attributes.Set( "InResRad", resRadCur );
			_cl.Attributes.Set( "InResNorm", resNormCur );
			_cl.Attributes.Set( "InReproj", _reprojTex );
			_cl.Attributes.Set( "PrevNormal", normPrev );
			_cl.Attributes.Set( "PrevGi", giQuartPrev );
			_cl.Attributes.Set( "PrevMoments", momQuartPrev );
			_cl.Attributes.Set( "OutGi", _giQuartTmp );
			_cl.Attributes.Set( "OutMoments", momQuartCur );
			_cl.Attributes.Set( "SpatialRadius", Math.Clamp( SpatialRadius, 4.0f, 24.0f ) );
			_cl.Attributes.Set( "SpatialSamples", Math.Clamp( SpatialSamples, 0, 8 ) );
			_cl.Attributes.Set( "SpatialVisibilityCheck", SpatialVisibilityCheck ? 1 : 0 );
			_cl.Attributes.Set( "TemporalAlpha", Math.Clamp( TemporalAlpha, 0.04f, 0.5f ) );
			_cl.Attributes.Set( "SkipTemporal", Denoise ? 1 : 0 );
			_cl.DispatchCompute( _restirSpatialCs, giW, giH, 1 );

			Texture upsampleGi = _giQuartTmp;
			Texture upsampleMom = momQuartCur;
			if ( Denoise )
			{
				// --- Pass 1c2: ReBLUR-lite Pass 0 (anti-firefly + tight rotated Poisson + fast/slow temporal feedback) ---
				_cl.ResourceBarrierTransition( _giQuartTmp, ResourceState.NonPixelShaderResource );
				_cl.ResourceBarrierTransition( momQuartCur, ResourceState.NonPixelShaderResource );
				_cl.ResourceBarrierTransition( _giQuartA, ResourceState.UnorderedAccess );
				_cl.ResourceBarrierTransition( _momQuartTmp, ResourceState.UnorderedAccess );
				_cl.Attributes.Set( "InGi", _giQuartTmp );
				_cl.Attributes.Set( "InMoments", momQuartCur );
				_cl.Attributes.Set( "OutGi", _giQuartA );
				_cl.Attributes.Set( "OutMoments", _momQuartTmp );
				_cl.Attributes.Set( "BlurPass", 0 );
				_cl.Attributes.Set( "DenoiseStrength", Math.Clamp( DenoiseStrength, 0.25f, 2.5f ) );
				_cl.DispatchCompute( _reblurCs, giW, giH, 1 );

				// --- Pass 1c3: ReBLUR-lite Pass 1 (wide golden-rotated recurrent Poisson stabilizer -> _giQuart[cur]) ---
				_cl.ResourceBarrierTransition( _giQuartA, ResourceState.NonPixelShaderResource );
				_cl.ResourceBarrierTransition( _momQuartTmp, ResourceState.NonPixelShaderResource );
				_cl.ResourceBarrierTransition( giQuartCur, ResourceState.UnorderedAccess );
				_cl.ResourceBarrierTransition( momQuartCur, ResourceState.UnorderedAccess );
				_cl.Attributes.Set( "InGi", _giQuartA );
				_cl.Attributes.Set( "InMoments", _momQuartTmp );
				_cl.Attributes.Set( "OutGi", giQuartCur );
				_cl.Attributes.Set( "OutMoments", momQuartCur );
				_cl.Attributes.Set( "BlurPass", 1 );
				_cl.DispatchCompute( _reblurCs, giW, giH, 1 );
				upsampleGi = giQuartCur;
				upsampleMom = momQuartCur;
			}

			// --- Pass 1d: depth-keyed GI-res -> half-res upsample into the shared pipeline ---
			_cl.ResourceBarrierTransition( upsampleGi, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( upsampleMom, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( normCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( giCur, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( momCur, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "InGiQuart", upsampleGi );
			_cl.Attributes.Set( "InMomentsQuart", upsampleMom );
			_cl.Attributes.Set( "InNormal", normCur );
			_cl.Attributes.Set( "OutGi", giCur );
			_cl.Attributes.Set( "OutMoments", momCur );
			_cl.DispatchCompute( _giUpsampleCs, halfW, halfH, 1 );

			// Restore the trace-pass bindings the later stages read (explicit, no inheritance).
			_cl.Attributes.Set( "PrevMoments", momPrev );
			_cl.Attributes.Set( "OutMoments", momCur );
		}

		_histValid = ViewMode != SoftRTViewMode.BvhAlbedo;

		// Pass 2: Hybrid SSR + static BVH + dynamic skinned/rigid TLAS (already bound above) + glass Fresnel + water/glass refraction + fire spheres!
		_cl.ResourceBarrierTransition( _shadowPenumbraTex, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( _prevLitTex, ResourceState.NonPixelShaderResource );
		_cl.ResourceBarrierTransition( _reflRaw, ResourceState.UnorderedAccess );
		_cl.ResourceBarrierTransition( _refrRaw, ResourceState.UnorderedAccess );
		_cl.Attributes.Set( "InShadowPenumbra", _shadowPenumbraTex );
		_cl.Attributes.Set( "PrevLitColor", _prevLitTex );
		_cl.Attributes.Set( "HasPrevLit", _hasPrevLit ? 1 : 0 );
		_cl.Attributes.Set( "EnableHybridSsr", EnableHybridSsr ? 1 : 0 );
		_cl.Attributes.Set( "EnableTexturedRefl", EnableTexturedRefl ? 1 : 0 );
		_cl.Attributes.Set( "EnableEntityReflections", EnableEntityReflections ? 1 : 0 );
		_cl.Attributes.Set( "EnableGlassReflections", EnableGlassReflections ? 1 : 0 );
		_cl.Attributes.Set( "GlassReflectivity", Math.Clamp( GlassReflectivity, 0f, 2f ) );
		_cl.Attributes.Set( "EnableRefraction", EnableRefraction ? 1 : 0 );
		_cl.Attributes.Set( "RefractionStrength", Math.Clamp( RefractionStrength, 0f, 2f ) );
		_cl.Attributes.Set( "WaterIor", Math.Clamp( WaterIor, 1.01f, 2.0f ) );
		_cl.Attributes.Set( "GlassIor", Math.Clamp( GlassIor, 1.01f, 2.2f ) );
		_cl.Attributes.Set( "WaterAbsorption", Math.Clamp( WaterAbsorption, 0f, 3f ) );
		_cl.Attributes.Set( "FireSpheres", _fireSphereBuffer );
		_cl.Attributes.Set( "FireSphereCount", fireSphereCount );
		_cl.Attributes.Set( "OutRefl", _reflRaw );
		_cl.Attributes.Set( "OutRefr", _refrRaw );
		_cl.Attributes.Set( "RoughnessCutoff", Math.Clamp( RoughnessCutoff, 0.05f, 1.0f ) );
		_cl.Attributes.Set( "ForceGloss", Math.Clamp( ForceGloss, 0.0f, 1.0f ) );
		_cl.DispatchCompute( _reflCs, halfW, halfH, 1 );

		// Pass 3: decoupled Direct/Sun/AO/Refl filter (ReBLUR-lite already stabilized GI at GI-res!).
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

			if ( useRestir )
			{
				// GI already denoised by ReBLUR-lite: skip GI completely, filter Sun/Direct/AO/Refl in 2 passes + optional Sun step 4!
				_cl.Attributes.Set( "SkipGi", 1 );
				_cl.Attributes.Set( "SunOnly", 0 );
				DispatchATrous( giCur, sunCur, dirCur, _reflRaw, _giQuartTmp, _sunA, _directA, _reflA, 1, halfW, halfH );
				DispatchATrous( giCur, _sunA, _directA, _reflA, _giQuartTmp, sunCur, dirCur, _reflRaw, 2, halfW, halfH );
				if ( ContactHardening )
				{
					_cl.Attributes.Set( "SunOnly", 1 );
					DispatchATrous( giCur, sunCur, dirCur, _reflRaw, _giQuartTmp, _sunA, _directA, _reflA, 4, halfW, halfH );
					sunFinal = _sunA;
				}
				_cl.Attributes.Set( "SkipGi", 0 );
				_cl.Attributes.Set( "SunOnly", 0 );
			}
			else
			{
				_giA ??= MakeUav( halfW, halfH, "SoftRT_GiA" );
				_giB ??= MakeUav( halfW, halfH, "SoftRT_GiB" );
				_cl.Attributes.Set( "SkipGi", 0 );
				_cl.Attributes.Set( "SunOnly", 0 );
				DispatchATrous( giCur, sunCur, dirCur, _reflRaw, _giA, _sunA, _directA, _reflA, 1, halfW, halfH );
				DispatchATrous( _giA, _sunA, _directA, _reflA, _giB, sunCur, dirCur, _reflRaw, 2, halfW, halfH );
				DispatchATrous( _giB, sunCur, dirCur, _reflRaw, _giA, _sunA, _directA, _reflA, 4, halfW, halfH );
				giFinal = _giA;
				sunFinal = _sunA;
				dirFinal = _directA;
				reflFinal = _reflA;
			}
		}

		// Pass 3b: Full-resolution native bindless 4K relief (normal, roughness, AO, POM & self-shadowing).
		if ( ViewMode != SoftRTViewMode.BvhAlbedo )
		{
			_cl.ResourceBarrierTransition( sunCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _matTex, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( normCur, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _shadowPenumbraTex, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _domLightTex, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( _reliefNTex, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( _reliefPomTex, ResourceState.UnorderedAccess );
			_cl.ResourceBarrierTransition( _reliefAuxTex, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "InSun", sunCur );
			_cl.Attributes.Set( "InMat", _matTex );
			_cl.Attributes.Set( "InNormal", normCur );
			_cl.Attributes.Set( "InShadowPenumbra", _shadowPenumbraTex );
			_cl.Attributes.Set( "InDomLight", _domLightTex );
			_cl.Attributes.Set( "OutReliefN", _reliefNTex );
			_cl.Attributes.Set( "OutReliefPom", _reliefPomTex );
			_cl.Attributes.Set( "OutReliefAux", _reliefAuxTex );
			_cl.Attributes.Set( "EnableTexturedRefl", EnableTexturedRefl ? 1 : 0 );
			_cl.DispatchCompute( _reliefCs, w, h, 1 );
		}

		// Pass 3c: Half-res ray-marched volumetric lighting & god rays (sun, spotlights/flashlight, point lamps, beams, VolumetricFogVolumes).
		Texture volCur = _volHist[cur], volPrev = _volHist[prev];
		bool useVol = wantOverride && EnableVolumetrics && VolumetricIntensity > 0.001f && ViewMode == SoftRTViewMode.Combined;
		_fogVolumeBuffer ??= new GpuBuffer<Vector4>( MaxFogVolumes * 3, debugName: "SoftRT_FogVolumes" );
		if ( useVol )
		{
			int fvCount = CollectFogVolumes( scene, Camera.WorldPosition, _fogVolumeData );
			if ( fvCount > 0 )
				_fogVolumeBuffer.SetData( System.Runtime.InteropServices.CollectionsMarshal.AsSpan( _fogVolumeData ) );
			_cl.ResourceBarrierTransition( _fogVolumeBuffer, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( volPrev, ResourceState.NonPixelShaderResource );
			_cl.ResourceBarrierTransition( volCur, ResourceState.UnorderedAccess );
			_cl.Attributes.Set( "FogVolumes", _fogVolumeBuffer );
			_cl.Attributes.Set( "FogVolumeCount", fvCount );
			_cl.Attributes.Set( "PrevVol", volPrev );
			_cl.Attributes.Set( "OutVol", volCur );
			_cl.Attributes.Set( "VolumetricDensity", Math.Clamp( VolumetricDensity, 0f, 0.01f ) );
			_cl.Attributes.Set( "VolumetricAnisotropy", Math.Clamp( VolumetricAnisotropy, 0f, 0.88f ) );
			_cl.Attributes.Set( "VolumetricDistance", Math.Clamp( VolumetricDistance, 256f, 4000f ) );
			_cl.DispatchCompute( _volCs, volCur.Width, volCur.Height, 1 );
		}

		// Pass 4: PBR composite over pure unlit albedo (+ viewmodel lighting adaptation + volumetrics).
		_cl.ResourceBarrierTransition( volCur, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( giFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( sunFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( dirFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( reflFinal, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _refrRaw, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _matTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _albedoTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _shadowPenumbraTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _domLightTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _specTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _reliefNTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _reliefPomTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _reliefAuxTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _vmLightTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( _vmTraceTex, ResourceState.PixelShaderResource );
		_cl.ResourceBarrierTransition( normCur, ResourceState.PixelShaderResource );
		_cl.Attributes.GrabFrameTexture( "ColorBuffer" );
		_cl.Attributes.Set( "SoftRTGi", giFinal );
		_cl.Attributes.Set( "SoftRTSun", sunFinal );
		_cl.Attributes.Set( "SoftRTDirect", dirFinal );
		_cl.Attributes.Set( "SoftRTRefl", reflFinal );
		_cl.Attributes.Set( "SoftRTRefr", _refrRaw );
		_cl.Attributes.Set( "EnableRefraction", EnableRefraction ? 1 : 0 );
		_cl.Attributes.Set( "SoftRTMat", _matTex );
		_cl.Attributes.Set( "SoftRTAlbedo", _albedoTex );
		_cl.Attributes.Set( "SoftRTAmbShade", _shadowPenumbraTex );
		_cl.Attributes.Set( "SoftRTDomLight", _domLightTex );
		_cl.Attributes.Set( "SoftRTSpec", _specTex );
		_cl.Attributes.Set( "SoftRTVol", volCur );
		_cl.Attributes.Set( "EnableVolumetrics", useVol ? 1 : 0 );
		_cl.Attributes.Set( "VolumetricIntensity", Math.Clamp( VolumetricIntensity, 0f, 3f ) );
		_cl.Attributes.Set( "SoftRTReliefN", _reliefNTex );
		_cl.Attributes.Set( "SoftRTReliefPom", _reliefPomTex );
		_cl.Attributes.Set( "SoftRTReliefAux", _reliefAuxTex );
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

	// Collects continuous emissive LineRenderer beams (physgun, toolgun, laser/workshop beams)
	// as analytic 3D segments so SoftRT lights scenes with one seamless ribbon per beam instead of beaded point dots.
	int CollectFogVolumes( Scene scene, Vector3 camPos, List<Vector4> outVols )
	{
		outVols.Clear();
		if ( !scene.IsValid() ) return 0;
		float globalScale = scene.Get<VolumetricFogController>()?.GlobalScale ?? 1.0f;
		var cands = _fogCands;
		cands.Clear();
		foreach ( var fv in scene.GetAllComponents<VolumetricFogVolume>() )
		{
			if ( !fv.IsValid() || !fv.Enabled ) continue;
			float strength = MathF.Max( fv.Strength * globalScale, 0f );
			if ( strength <= 0.001f ) continue;
			var worldBox = fv.Bounds.Transform( fv.WorldTransform );
			var center = worldBox.Center;
			float d = center.Distance( camPos );
			if ( d > 6000f ) continue;
			var col = ToLinearRgb( fv.Color );
			cands.Add( (d, worldBox.Mins, worldBox.Maxs, strength, Math.Clamp( fv.FalloffExponent, 0.15f, 4f ), col) );
		}
		if ( cands.Count > MaxFogVolumes )
			cands.Sort( ( a, b ) => a.Dist.CompareTo( b.Dist ) );
		int n = Math.Min( cands.Count, MaxFogVolumes );
		for ( int i = 0; i < n; i++ )
		{
			var v = cands[i];
			outVols.Add( new Vector4( v.Min.x, v.Min.y, v.Min.z, v.Strength ) );
			outVols.Add( new Vector4( v.Max.x, v.Max.y, v.Max.z, v.Falloff ) );
			outVols.Add( new Vector4( v.Color.x, v.Color.y, v.Color.z, 0f ) );
		}
		return n;
	}

	int CollectBeamSegments( Scene scene, Vector3 camPos, List<Vector4> outSegs )
	{
		outSegs.Clear();
		int segCount = 0;
		int beamId = 0;
		var pts = _beamPts;
		pts.Clear();

		foreach ( var lr in scene.GetAllComponents<LineRenderer>() )
		{
			if ( !lr.IsValid() || !lr.Enabled || lr.Lighting ) continue;
			var c = lr.Color.Evaluate( 0.5f );
			var rgb = new Vector3( MathF.Max( c.r, 0f ), MathF.Max( c.g, 0f ), MathF.Max( c.b, 0f ) );
			float maxC = MathF.Max( rgb.x, MathF.Max( rgb.y, rgb.z ) );
			if ( !lr.Additive && maxC < 1.08f ) continue;
			if ( maxC < 0.05f ) continue;

			pts.Clear();
			if ( lr.UseVectorPoints && lr.VectorPoints is { Count: >= 2 } vp )
			{
				for ( int i = 0; i < vp.Count; i++ )
					pts.Add( vp[i] );
			}
			else if ( !lr.UseVectorPoints && lr.Points is { Count: >= 2 } op )
			{
				for ( int i = 0; i < op.Count; i++ )
				{
					if ( op[i].IsValid() )
						pts.Add( op[i].WorldPosition );
				}
			}
			else if ( lr.VectorPoints is { Count: >= 2 } vpFallback )
			{
				for ( int i = 0; i < vpFallback.Count; i++ )
					pts.Add( vpFallback[i] );
			}
			if ( pts.Count < 2 ) continue;

			if ( pts[0].Distance( camPos ) > 4000f && pts[^1].Distance( camPos ) > 4000f )
				continue;

			// Normalize overly-hot HDR gradients softly while preserving exact beam hue.
			float targetMax = Math.Clamp( maxC * 0.42f, 0.35f, 1.85f );
			var emitRgb = rgb * (targetMax / maxC);
			float radius = Math.Clamp( 130.0f + targetMax * 55.0f, 130.0f, 230.0f );

			int added = 0;
			for ( int i = 0; i < pts.Count - 1 && segCount < MaxBeamSegments; i++ )
			{
				var a = pts[i];
				var b = pts[i + 1];
				float len = a.Distance( b );
				if ( len < 0.5f ) continue;
				outSegs.Add( new Vector4( a.x, a.y, a.z, radius ) );
				outSegs.Add( new Vector4( b.x, b.y, b.z, len ) );
				outSegs.Add( new Vector4( emitRgb.x, emitRgb.y, emitRgb.z, beamId ) );
				segCount++;
				added++;
			}
			if ( added > 0 )
				beamId++;
			if ( segCount >= MaxBeamSegments )
				break;
		}
		return segCount;
	}

	static bool IsLightCookieSprite( ParticleSpriteRenderer sprite )
	{
		var texPath = sprite?.Sprite?.Animations?.FirstOrDefault()?.Frames?.FirstOrDefault()?.Texture?.ResourcePath;
		if ( string.IsNullOrEmpty( texPath ) ) return false;
		var p = texPath.ToLowerInvariant();
		return p.Contains( "lightcookie" ) || p.Contains( "cookie" );
	}

	static bool IsSoftFlareSprite( ParticleSpriteRenderer sprite )
	{
		var texPath = sprite?.Sprite?.Animations?.FirstOrDefault()?.Frames?.FirstOrDefault()?.Texture?.ResourcePath;
		if ( string.IsNullOrEmpty( texPath ) ) return false;
		var p = texPath.ToLowerInvariant();
		return p.Contains( "flare" ) || p.Contains( "light_glow" ) || p.Contains( "lightcookie" ) || p.Contains( "cookie" ) || p.Contains( "halo" ) || p.Contains( "corona" );
	}

	static bool IsEmissiveParticleEffect( ParticleEffect pe, ParticleSpriteRenderer sprite )
	{
		var goName = (pe.GameObject.Name ?? "").ToLowerInvariant();
		return (sprite is not null && (sprite.Additive || !sprite.Lighting))
			|| pe.Components.Get<ParticleLightRenderer>() is not null
			|| goName.Contains( "fire" ) || goName.Contains( "flame" ) || goName.Contains( "explod" )
			|| goName.Contains( "spark" ) || goName.Contains( "muzzle" ) || goName.Contains( "glow" )
			|| goName.Contains( "plasma" ) || goName.Contains( "laser" ) || goName.Contains( "ember" )
			|| goName.Contains( "arc" ) || goName.Contains( "orb" ) || goName.Contains( "energy" )
			|| goName.Contains( "physgun" ) || goName.Contains( "gravity" );
	}

	// Collects real 3D world positions of live glowing particles (orbiting blue particles around weapons,
	// sparks, fire, plasma wisps, muzzle flashes) so each emitter lights the scene from its actual position
	// instead of collapsing into a single fake circle around the player.
	int CollectParticleLights( Scene scene, Vector3 camPos, List<Vector4> outLights )
	{
		outLights.Clear();
		var cands = _particleCands;
		cands.Clear();
		var pickedInEffect = _particlePicked;

		foreach ( var pe in scene.GetAllComponents<ParticleEffect>() )
		{
			if ( !pe.IsValid() || !pe.Enabled || pe.Particles is not { Count: > 0 } parts ) continue;
			var sprite = pe.Components.Get<ParticleSpriteRenderer>();
			if ( !IsEmissiveParticleEffect( pe, sprite ) ) continue;

			bool isOverlay = sprite is not null && sprite.RenderOptions.Overlay;
			var goName = (pe.GameObject.Name ?? "").ToLowerInvariant();
			bool hasLightRenderer = pe.Components.Get<ParticleLightRenderer>() is not null;
			// Skip soft lightcookie billboard bursts (e.g. physgun TurnOnSparks / wm-glow Burst) unless they explicitly carry a ParticleLightRenderer.
			if ( !hasLightRenderer && IsLightCookieSprite( sprite ) ) continue;
			bool isBurstFlash = hasLightRenderer || goName.Contains( "muzzle" ) || goName.Contains( "flash" ) || goName.Contains( "explod" );
			bool weaponScale = !isBurstFlash && (isOverlay || pe.WorldPosition.Distance( camPos ) < 72f);
			int stride = Math.Max( 1, parts.Count / 24 );
			var local = _particleLocal;
			local.Clear();
			for ( int i = 0; i < parts.Count; i += stride )
			{
				var p = parts[i];
				if ( p is null || p.LifeDelta >= 1.0f || p.Alpha <= 0.04f ) continue;
				// Particle colors are already HDR/linear in s&box; avoid double-gamma via ToLinearRgb!
				var col = new Vector3( MathF.Max( p.Color.r, 0f ), MathF.Max( p.Color.g, 0f ), MathF.Max( p.Color.b, 0f ) );
				float maxC = MathF.Max( col.x, MathF.Max( col.y, col.z ) );
				float power = maxC * Math.Clamp( p.Alpha, 0f, 1.5f );
				float minP = weaponScale ? 0.015f : 0.06f;
				if ( power < minP ) continue;
				float d = p.Position.Distance( camPos );
				if ( d > 2400f ) continue;
				local.Add( (power, p.Position, col * Math.Clamp( p.Alpha, 0f, 1.5f )) );
			}
			if ( local.Count == 0 ) continue;

			local.Sort( ( a, b ) => b.Power.CompareTo( a.Power ) );
			pickedInEffect.Clear();
			float minSep = isBurstFlash ? 24.0f : (weaponScale ? 1.8f : 10.0f);
			int maxPerEffect = isBurstFlash ? 2 : 4;
			for ( int i = 0; i < local.Count && pickedInEffect.Count < maxPerEffect; i++ )
			{
				var lp = local[i];
				bool tooClose = false;
				for ( int j = 0; j < pickedInEffect.Count; j++ )
				{
					if ( lp.Pos.Distance( pickedInEffect[j] ) < minSep )
					{
						tooClose = true;
						break;
					}
				}
				if ( tooClose ) continue;
				pickedInEffect.Add( lp.Pos );

				float d = MathF.Max( lp.Pos.Distance( camPos ), 4f );
				bool nearWeapon = !isBurstFlash && (isOverlay || d < 48f);
				float rawMax = MathF.Max( lp.Col.x, MathF.Max( lp.Col.y, lp.Col.z ) );
				// Never promote overlay weapon particles to giant 220-440u explosion/flash floodlights unless they carry a ParticleLightRenderer or flash name.
				bool brightBurst = isBurstFlash || ( !isOverlay && rawMax > 4.0f );
				float gain = brightBurst ? 1.0f : (nearWeapon ? 4.8f : 1.8f);
				var rgb = lp.Col * gain;
				float rgbMax = MathF.Max( rgb.x, MathF.Max( rgb.y, rgb.z ) );
				float clampedMax = brightBurst ? 18.0f : (nearWeapon ? 3.5f : 6.0f);
				if ( rgbMax > clampedMax )
					rgb *= clampedMax / rgbMax;

				float rad = brightBurst
					? Math.Clamp( 220.0f + MathF.Sqrt( MathF.Min( rgbMax, 18.0f ) ) * 48.0f, 220.0f, 440.0f )
					: (nearWeapon
						? Math.Clamp( 42.0f + MathF.Sqrt( rgbMax ) * 42.0f, 42.0f, 115.0f )
						: Math.Clamp( 85.0f + MathF.Sqrt( rgbMax ) * 68.0f, 85.0f, 220.0f ));
				float score = (brightBurst ? 50.0f : lp.Power) * (nearWeapon ? 6.0f : 1.0f) / (1.0f + d * 0.005f);
				cands.Add( (score, lp.Pos, rad, rgb, nearWeapon) );
			}
		}

		// Per-shot BaseBulletWeapon muzzle flash only (no bullet trail or tracer lights).
		int curHash = scene.GetHashCode();
		if ( curHash != _bulletEventsSceneHash )
		{
			_bulletEvents.Clear();
			_bulletEventsSceneHash = curHash;
		}
		float dt = Math.Clamp( Time.Delta, 0f, 0.05f );
		for ( int bi = _bulletEvents.Count - 1; bi >= 0; bi-- )
		{
			var ev = _bulletEvents[bi];
			ev.Age += dt;
			if ( ev.Age >= ev.Duration )
			{
				_bulletEvents.RemoveAt( bi );
				continue;
			}
			_bulletEvents[bi] = ev;

			var travel = ev.End - ev.Start;
			var dir = travel.LengthSquared > 1f ? travel.Normal : Vector3.Forward;
			float mfFade = 1.0f - ev.Age / ev.Duration;
			mfFade *= mfFade;
			var mfPos = ev.Start + dir * 10f;
			cands.Add( (60.0f * mfFade, mfPos, 360.0f, new Vector3( 1.0f, 0.70f, 0.30f ) * (16.0f * mfFade), false) );
		}

		if ( cands.Count > MaxParticleLights )
			cands.Sort( ( a, b ) => b.Score.CompareTo( a.Score ) );
		int n = Math.Min( cands.Count, MaxParticleLights );
		for ( int i = 0; i < n; i++ )
		{
			var c = cands[i];
			outLights.Add( new Vector4( c.Pos.x, c.Pos.y, c.Pos.z, c.Radius ) );
			outLights.Add( new Vector4( c.Color.x, c.Color.y, c.Color.z, c.IsOverlay ? 1.0f : 0.0f ) );
		}
		return n;
	}

	int CollectFireSpheres( Scene scene, Vector3 camPos, List<Vector4> outSpheres )
	{
		outSpheres.Clear();
		var cands = _fireCands;
		cands.Clear();
		foreach ( var pe in scene.GetAllComponents<ParticleEffect>() )
		{
			if ( !pe.IsValid() || !pe.Enabled || pe.Particles is not { Count: > 0 } parts ) continue;
			var sprite = pe.Components.Get<ParticleSpriteRenderer>();
			// Skip soft flare/glow/cookie billboards (e.g. weapon glow sprites) so reflections don't draw giant solid circles!
			if ( IsSoftFlareSprite( sprite ) ) continue;
			if ( !IsEmissiveParticleEffect( pe, sprite ) ) continue;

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

	static int CollectPlayerBoneCapsules( Player player, List<Vector4> outCapsules, List<(BoneCollection.Bone Bone, Vector3 Pos, float Radius, float PartId)> kept, Dictionary<int, int> keptByIdx, out Vector4 outBounds )
	{
		outCapsules.Clear();
		outBounds = default;

		var renderer = player.Components.GetAll<SkinnedModelRenderer>( FindMode.EverythingInSelfAndDescendants )
			.FirstOrDefault( r => r.IsValid() && r.Enabled && r.Model is not null && r.BoneMergeTarget is null && !r.GameObject.Tags.Has( "clothing" ) && r.Model.Bones.AllBones.Count >= 8 );
		if ( renderer is null )
			return 0;

		var allBones = renderer.Model.Bones.AllBones;
		kept.Clear();
		keptByIdx.Clear();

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
