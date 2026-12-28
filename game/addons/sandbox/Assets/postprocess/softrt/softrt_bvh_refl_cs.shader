// SoftRT Hybrid SSR + BVH reflections (half-res):
// 1. Marches screen-space against DepthChain + previous frame's lit ColorBuffer for crisp, textured
//    self-reflections (player, weapons, physgun beam, props, brickwork, signs, and real sky clouds).
// 2. Seamlessly falls back to the 3D map BVH for off-screen geometry and sky.
// 3. Supports detected horizontal water slabs with physical Fresnel (f0=0.02) and animated ripples.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT hybrid SSR + BVH reflections";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"
#include "sbox/classes/normals.slangh"
#include "sbox/classes/bvh.slangh"
#include "softrt_bvh_common.slangh"
#include "softrt_dyn_common.slangh"
#include "softrt_sky_common.slangh"

StructuredBuffer<float4> g_DynamicLights < Attribute( "DynamicLights" ); >;
StructuredBuffer<float4> g_FireSpheres < Attribute( "FireSpheres" ); >; // 2 float4s/sphere: (pos, radius), (rgb, emissive)
StructuredBuffer<BvhNode> g_GlassNodes < Attribute( "GlassNodes" ); >;
StructuredBuffer<BvhTriangle> g_GlassBvhTris < Attribute( "GlassBvhTris" ); >;

Texture2D<float4> InNormal < Attribute( "InNormal" ); >;
Texture2D<float4> InMat < Attribute( "InMat" ); >;
Texture2D<float4> PrevLitColor < Attribute( "PrevLitColor" ); >;
RWTexture2D<float4> OutRefl < Attribute( "OutRefl" ); >;

float3 SunDirection < Attribute( "SunDirection" ); Default3( 0.45, 0.35, 0.82 ); >;
float3 SunColor < Attribute( "SunColor" ); Default3( 2.8, 2.6, 2.25 ); >;
float3 SkyZenith < Attribute( "SkyZenith" ); Default3( 0.28, 0.42, 0.65 ); >;
float3 SkyHorizon < Attribute( "SkyHorizon" ); Default3( 0.62, 0.66, 0.70 ); >;
int SkyOverride < Attribute( "SkyOverride" ); Default( 0 ); >;
float SkyCloudiness < Attribute( "SkyCloudiness" ); Default( 0.35 ); >;
float SkyStars < Attribute( "SkyStars" ); Default( 0.0 ); >;
float SkyTime < Attribute( "SkyTime" ); Default( 0.0 ); >;
float RoughnessCutoff < Attribute( "RoughnessCutoff" ); Default( 0.42 ); >;
float ForceGloss < Attribute( "ForceGloss" ); Default( 0.0 ); >;
float FramePhase < Attribute( "FramePhase" ); Default( 0.0 ); >;
int EnablePbrMaterials < Attribute( "EnablePbrMaterials" ); Default( 1 ); >;
int EnableHybridSsr < Attribute( "EnableHybridSsr" ); Default( 1 ); >;
int EnableEntityReflections < Attribute( "EnableEntityReflections" ); Default( 1 ); >;
int HasPrevLit < Attribute( "HasPrevLit" ); Default( 0 ); >;
int DynamicLightCount < Attribute( "DynamicLightCount" ); Default( 0 ); >;
float DynamicLightScale < Attribute( "DynamicLightScale" ); Default( 1.2 ); >;
int FireSphereCount < Attribute( "FireSphereCount" ); Default( 0 ); >;
int EnableGlassReflections < Attribute( "EnableGlassReflections" ); Default( 1 ); >;
float GlassReflectivity < Attribute( "GlassReflectivity" ); Default( 1.0 ); >;
int GlassTriCount < Attribute( "GlassTriCount" ); Default( 0 ); >;
int GlassNodeCount < Attribute( "GlassNodeCount" ); Default( 0 ); >;
float4 GlassBoundsMin < Attribute( "GlassBoundsMin" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;
float4 GlassBoundsMax < Attribute( "GlassBoundsMax" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;

static const float SOFTRT_PI = 3.14159265;

float Hash01( uint2 p, uint seed )
{
	uint h = p.x * 1664525u ^ p.y * 1013904223u ^ seed * 374761393u;
	h = ( h ^ ( h >> 15 ) ) * 2246822519u;
	h = ( h ^ ( h >> 13 ) ) * 3266489917u;
	h = h ^ ( h >> 16 );
	return float( h & 0x00FFFFFFu ) / 16777216.0;
}

void BuildBasis( float3 n, out float3 t, out float3 b )
{
	float3 up = abs( n.z ) < 0.999 ? float3( 0, 0, 1 ) : float3( 1, 0, 0 );
	t = normalize( cross( up, n ) );
	b = cross( n, t );
}

float3 EvalSky( float3 dir, float3 sunDir )
{
	if ( SkyOverride != 0 )
		return SoftRtEvalProceduralSky( dir, sunDir, SunColor, SkyZenith, SkyHorizon, SkyCloudiness, SkyStars, SkyTime, true );
	float up = saturate( dir.z );
	float3 sky = lerp( SkyHorizon, SkyZenith, pow( up, 0.55 ) );
	float sunDot = saturate( dot( dir, sunDir ) );
	sky += SunColor * ( pow( sunDot, 512.0 ) * 6.0 + pow( sunDot, 24.0 ) * 0.25 );
	return sky;
}

float3 DecodeOctahedral( float2 enc )
{
	float2 e = enc * 2.0 - 1.0;
	float3 n = float3( e, 1.0 - abs( e.x ) - abs( e.y ) );
	float t = saturate( -n.z );
	n.xy += float2( n.x >= 0.0 ? -t : t, n.y >= 0.0 ? -t : t );
	return normalize( n );
}

float EvalReflGgxSpec( float3 n, float3 v, float3 l, float roughness )
{
	float ndotl = saturate( dot( n, l ) );
	float ndotv = max( saturate( dot( n, v ) ), 1e-4 );
	if ( ndotl <= 0.0 )
		return 0.0;
	float3 h = normalize( l + v );
	float ndoth = saturate( dot( n, h ) );
	float a = max( roughness * roughness, 0.004 );
	float a2 = a * a;
	float denom = ndoth * ndoth * ( a2 - 1.0 ) + 1.0;
	float D = a2 / max( SOFTRT_PI * denom * denom, 1e-5 );
	return min( D * ndotl * 0.25, 4.0 );
}

bool IntersectGlassTris( float3 ro, float3 rd, float maxT, out float outT, out float3 outNormal )
{
	outT = maxT;
	outNormal = float3( 0.0, 0.0, 1.0 );
	if ( EnableGlassReflections == 0 || GlassNodeCount <= 0 )
		return false;

	float3 invD = 1.0 / rd;
	if ( !RayHitsAabb( ro, invD, GlassBoundsMin.xyz, GlassBoundsMax.xyz, 1.0, maxT ) )
		return false;

	bool found = false;
	int i = 0;
	while ( i < GlassNodeCount )
	{
		BvhNode node = g_GlassNodes[i];
		if ( !RayHitsAabb( ro, invD, node.Mins, node.Maxs, 1.0, outT ) )
		{
			i = node.Skip;
			continue;
		}
		if ( node.Leaf < 0 )
		{
			i++;
			continue;
		}
		int nEnd = ( node.Leaf >> 3 ) + ( node.Leaf & 7 );
		for ( int t = node.Leaf >> 3; t < nEnd; t++ )
		{
			BvhTriangle tri = g_GlassBvhTris[t];
			float3 p = cross( rd, tri.AC );
			float det = dot( tri.AB, p );
			if ( abs( det ) < 1e-10 )
				continue;
			float3 s = ro - tri.A;
			float u = dot( s, p ) / det;
			float3 q = cross( s, tri.AB );
			float v = dot( rd, q ) / det;
			float dist = dot( tri.AC, q ) / det;
			if ( u < 0.0 || v < 0.0 || u + v > 1.0 || dist <= 2.0 || dist >= outT )
				continue;
			outT = dist;
			outNormal = normalize( cross( tri.AB, tri.AC ) );
			found = true;
		}
		i = node.Skip;
	}
	return found;
}

bool HitSphereRefl( float3 ro, float3 rd, float3 center, float r, float minT, inout float bestT, inout float3 outN )
{
	float3 oc = ro - center;
	float b = dot( oc, rd );
	float c = dot( oc, oc ) - r * r;
	float disc = b * b - c;
	if ( disc < 0.0 )
		return false;
	float t = -b - sqrt( disc );
	if ( t <= minT || t >= bestT )
		return false;
	bestT = t;
	outN = normalize( ( ro + rd * t ) - center );
	return true;
}

float3 EvalReflDynamicLights( float3 pos, float3 origin, float3 normalWs )
{
	int count = clamp( DynamicLightCount, 0, 128 );
	if ( count <= 0 )
		return 0.0;

	float3 accum = 0.0;
	[loop]
	for ( int i = 0; i < count; i++ )
	{
		int baseIdx = i * 4;
		float4 v0 = g_DynamicLights[baseIdx + 0];
		float4 v1 = g_DynamicLights[baseIdx + 1];
		float4 v2 = g_DynamicLights[baseIdx + 2];
		float4 v3 = g_DynamicLights[baseIdx + 3];

		float3 toLight = v0.xyz - pos;
		float dist = length( toLight );
		float radius = max( v0.w, 1.0 );
		if ( dist <= 0.001 || dist >= radius )
			continue;

		float3 lDir = toLight / dist;
		float ndotl = saturate( dot( normalWs, lDir ) );
		if ( ndotl <= 0.001 )
			continue;

		int flags = (int)( v1.w + 0.5 );
		bool isSpot = ( flags & 1 ) != 0;
		bool lightCastsShadows = ( flags & 2 ) != 0;

		float distSq = max( dist * dist, 1.0 );
		float atten0 = isSpot ? 0.0 : max( v2.x, 0.0 );
		float denom = max( atten0 + dist * v3.z + distSq * v3.w, 1e-4 );
		float atten = saturate( 1.0 / denom - v2.w );

		if ( isSpot )
		{
			float cosAng = dot( -lDir, normalize( v2.xyz ) );
			float cone = saturate( ( cosAng - v3.y ) / max( v3.x - v3.y, 0.005 ) );
			if ( cone <= 0.001 )
				continue;
			atten *= cone;
		}

		if ( max( v1.r, max( v1.g, v1.b ) ) * atten <= 0.002 )
			continue;

		if ( lightCastsShadows )
		{
			float pull = min( 6.0, dist * 0.2 );
			if ( TraceBvhAnyHitAlpha( origin, lDir, max( dist - pull, 0.5 ) ) )
				continue;
		}

		accum += v1.rgb * ( atten * ndotl * DynamicLightScale );
	}
	return min( accum, 6.0 );
}

// Sample real on-screen skybox clouds/atmosphere from PrevLitColor when a reflection ray escapes to sky.
bool SampleScreenSky( float3 dir, out float3 outColor, out float outConf )
{
	outColor = 0.0;
	outConf = 0.0;
	if ( EnableHybridSsr == 0 || HasPrevLit == 0 )
		return false;

	float4 clip = Position4WsToPs( float4( dir, 0.0 ) );
	if ( clip.w <= 0.05 )
		return false;

	float2 ndc = clip.xy / clip.w;
	float2 uv = float2( ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5 );
	if ( any( uv < 0.0 ) || any( uv > 1.0 ) )
		return false;

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	if ( dW == 0 || dH == 0 )
		return false;

	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
	float rawZ = g_tDepthChain.Load( int3( px, 0 ) ).r;
	// Only sample actual skybox pixels (rawZ == 0) so foreground buildings/weapons never smear into the sky.
	if ( rawZ > 0.0001 )
		return false;

	float3 col = PrevLitColor.SampleLevel( g_sBilinearClamp, uv, 0 ).rgb;
	if ( !all( isfinite( col ) ) )
		return false;

	float2 edge = min( uv, 1.0 - uv );
	outConf = smoothstep( 0.0, 0.10, min( edge.x, edge.y ) );
	outColor = max( col, 0.0 );
	return outConf > 0.01;
}

// Fast camera-relative screen-space ray march against DepthChain + previous frame's lit ColorBuffer.
// Uses Position3WsToPs (with g_vWorldToCameraOffset!) so projections match Borealis.Vulkan's camera-relative matrices.
bool TraceSsr( float3 origin, float3 reflDir, float surfaceZ, bool isWater, float camDist, int dW, int dH, out float3 outColor, out float outConf )
{
	outColor = 0.0;
	outConf = 0.0;

	if ( EnableHybridSsr == 0 || HasPrevLit == 0 )
		return false;

	float2 dSize = float2( dW, dH );
	int2 maxPx = int2( dW, dH ) - 1;
	float t = isWater ? max( 8.0, camDist * 0.015 ) : 6.0;
	float prevT = t;
	float stepLen = isWater ? 12.0 : 10.0;

	[loop]
	for ( int i = 0; i < 40; i++ )
	{
		float3 p = origin + reflDir * t;
		float4 clip = Position3WsToPs( p );
		if ( clip.w <= 0.05 )
			break;

		float2 ndc = clip.xy / clip.w;
		float2 uv = float2( ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5 );
		if ( any( uv < 0.0 ) || any( uv > 1.0 ) )
			break;

		int2 px = clamp( int2( uv * dSize ), int2( 0, 0 ), maxPx );
		float rawZ = g_tDepthChain.Load( int3( px, 0 ) ).r;
		if ( rawZ > 0.0 && rawZ <= 0.99 )
		{
			float rayViewZ = dot( p - g_vCameraPositionWs, g_vCameraDirWs.xyz );
			float sceneZ = Depth::Linearize( Depth::Normalize( rawZ ), float2( px ) + 0.5 );
			float diff = rayViewZ - sceneZ;
			float thickness = max( 24.0, stepLen * 2.2 );

			if ( diff > 0.0 && diff < thickness )
			{
				// Binary refinement for crisp, aligned self-reflections.
				float lo = prevT;
				float hi = t;
				float2 hitUv = uv;
				[unroll]
				for ( int b = 0; b < 4; b++ )
				{
					float mid = 0.5 * ( lo + hi );
					float3 mp = origin + reflDir * mid;
					float4 mc = Position3WsToPs( mp );
					if ( mc.w <= 0.05 ) break;
					float2 mUv = float2( mc.x / mc.w * 0.5 + 0.5, 0.5 - mc.y / mc.w * 0.5 );
					if ( any( mUv < 0.0 ) || any( mUv > 1.0 ) ) break;
					int2 mPx = clamp( int2( mUv * dSize ), int2( 0, 0 ), maxPx );
					float mRaw = g_tDepthChain.Load( int3( mPx, 0 ) ).r;
					float mRayZ = dot( mp - g_vCameraPositionWs, g_vCameraDirWs.xyz );
					float mSceneZ = Depth::Linearize( Depth::Normalize( mRaw ), float2( mPx ) + 0.5 );
					if ( mRaw > 0.0 && mRaw <= 0.99 && mRayZ > mSceneZ )
					{
						hi = mid;
						hitUv = mUv;
					}
					else
					{
						lo = mid;
					}
				}

				float3 hitWs = origin + reflDir * hi;
				// Reject hits below the water plane so ripples never reflect the submerged sand pool bottom.
				if ( isWater && hitWs.z < surfaceZ - 2.0 )
				{
					prevT = t;
					t += stepLen;
					stepLen *= 1.14;
					continue;
				}

				// Reproject refined world hit into last frame's lit color buffer.
				float2 prevUv = ReprojectFromLastFrameSs( hitWs ).xy * g_vInvViewportSize;
				if ( all( isfinite( prevUv ) ) && all( prevUv >= 0.0 ) && all( prevUv <= 1.0 ) )
				{
					float3 col = PrevLitColor.SampleLevel( g_sBilinearClamp, prevUv, 0 ).rgb;
					if ( all( isfinite( col ) ) )
					{
						float2 edge = min( prevUv, 1.0 - prevUv );
						float edgeFade = smoothstep( 0.0, 0.08, min( edge.x, edge.y ) );
						outColor = max( col, 0.0 );
						outConf = edgeFade;
						return edgeFade > 0.01;
					}
				}
				break;
			}
		}

		prevT = t;
		t += stepLen;
		stepLen *= 1.14;
	}

	return false;
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint outW, outH;
	OutRefl.GetDimensions( outW, outH );
	if ( id.x >= outW || id.y >= outH )
		return;

	uint nW, nH;
	InNormal.GetDimensions( nW, nH );
	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	if ( nW == 0 || nH == 0 || dW == 0 || dH == 0 )
	{
		OutRefl[id.xy] = 0.0;
		return;
	}

	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( outW, outH );
	int2 nPx = clamp( int2( uv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
	float4 normData = InNormal.Load( int3( nPx, 0 ) );
	if ( normData.w <= 0.0 )
	{
		OutRefl[id.xy] = 0.0;
		return;
	}

	float4 matData = InMat.Load( int3( nPx, 0 ) ); // roughness, metallic, emissive, kind (0=dyn, 1=bvh, 2..3=water + shore fade)
	bool isWater = matData.w > 1.5;
	float waterEdge = isWater ? smoothstep( 0.0, 1.0, saturate( matData.w - 2.0 ) ) : 1.0;
	float rawRough = isWater ? 0.03 : ( EnablePbrMaterials != 0 ? matData.x : 0.78 );
	float metallic = isWater ? 0.0 : ( EnablePbrMaterials != 0 ? matData.y : 0.0 );
	float forceGloss = saturate( ForceGloss );
	float roughness = lerp( saturate( rawRough ), 0.04, forceGloss );

	int2 maxPx = int2( dW, dH ) - 1;
	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), maxPx );
	float3 depthWorldPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
	float3 toCam = g_vCameraPositionWs - depthWorldPos;
	float3 viewDir = normalize( toCam );
	float camDist = isWater
		? ( normData.w / max( dot( -viewDir, g_vCameraDirWs.xyz ), 0.05 ) )
		: max( length( toCam ), 1e-4 );
	// Water uses exact intersected surface distance stored in normData.w (not submerged sand depth!).
	float3 worldPos = isWater ? ( g_vCameraPositionWs - viewDir * camDist ) : depthWorldPos;
	float3 geomN = normalize( normData.xyz );

	// Check dielectric glass panes sitting in front of the opaque surface (since glass skips the BVH so light passes through).
	float glassT;
	float3 glassN;
	bool isGlass = !isWater && IntersectGlassTris( g_vCameraPositionWs, -viewDir, camDist + 1.0, glassT, glassN );
	if ( isGlass )
	{
		worldPos = g_vCameraPositionWs - viewDir * glassT;
		camDist = glassT;
		geomN = dot( glassN, viewDir ) < 0.0 ? -glassN : glassN;
		rawRough = 0.02;
		roughness = 0.02;
		metallic = 0.0;
	}

	// Strictly gate non-water/non-glass reflections — rough painted/weathered metals never turn chrome!
	if ( !isWater && !isGlass && roughness >= RoughnessCutoff && forceGloss < 0.01 )
	{
		OutRefl[id.xy] = 0.0;
		return;
	}

	float3 normalWs = geomN;
	if ( !isWater && !isGlass && EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 && ( roughness < RoughnessCutoff || forceGloss >= 0.01 ) )
	{
		// Re-trace the primary ray to recover the normal-mapped surface normal so glossy/metallic reflections break across bumps & seams!
		Bvh::Hit rpHit;
		uint rpTriIdx;
		if ( TraceBvhAlphaTested( g_vCameraPositionWs, -viewDir, camDist * 1.08 + 24.0, rpHit, rpTriIdx, false ) )
		{
			float rpTol = max( 16.0, camDist * 0.06 );
			if ( abs( rpHit.Distance - camDist ) <= rpTol )
			{
				float3 smoothN = SoftRtSmoothNormal( rpTriIdx, rpHit.Barycentrics, rpHit.Normal );
				if ( dot( smoothN, viewDir ) < 0.0 )
					smoothN = -smoothN;
				float3 sAlbedo, sNormalTs;
				float sRough, sMetal, sAo, sEmissive;
				SoftRtSampleLayeredMaterial( rpHit.Id, rpTriIdx, rpHit.Barycentrics, true, EnablePbrMaterials != 0, sAlbedo, sRough, sMetal, sAo, sEmissive, sNormalTs );
				float3 bumpN = SoftRtNormalTsToWs( rpTriIdx, smoothN, sNormalTs );
				if ( dot( bumpN, geomN ) > 0.35 )
					normalWs = bumpN;
			}
		}
	}

	float ndotv = saturate( dot( normalWs, viewDir ) );
	float f0 = ( isWater ? 0.02 : ( isGlass ? 0.04 : lerp( 0.04, 0.65, metallic ) ) );
	float fresnel = f0 + ( 1.0 - f0 ) * pow( 1.0 - ndotv, 5.0 );
	float smoothFade = ( isWater || isGlass ) ? 1.0 : saturate( 1.0 - smoothstep( RoughnessCutoff * 0.35, RoughnessCutoff, roughness ) );
	float reflWeight = isWater
		? saturate( max( fresnel * 1.45, 0.42 ) * waterEdge )
		: ( isGlass
			? saturate( max( fresnel * 1.15, 0.06 ) * GlassReflectivity )
			: saturate( lerp( fresnel, max( fresnel, 0.75 ), forceGloss ) * smoothFade * ( 1.0 - roughness * 0.75 ) ) );

	float3 reflDir = reflect( -viewDir, normalWs );
	// Never shoot water reflection rays downward into the submerged pool floor.
	if ( isWater && reflDir.z < 0.01 )
		reflDir = normalize( float3( reflDir.xy, 0.01 ) );

	float lobe = ( isWater || isGlass ) ? 0.0 : ( roughness * roughness * 0.16 * ( 1.0 - forceGloss ) );
	if ( lobe > 0.002 )
	{
		uint seed = uint( FramePhase * 1024.0 );
		float r1 = Hash01( id.xy, seed + 53u );
		float r2 = Hash01( id.xy, seed + 193u );
		float3 t, b;
		BuildBasis( reflDir, t, b );
		float ang = r1 * ( 2.0 * SOFTRT_PI );
		float rad = sqrt( r2 ) * lobe;
		float3 jDir = normalize( reflDir + ( t * cos( ang ) + b * sin( ang ) ) * rad );
		if ( dot( jDir, geomN ) > 0.02 )
			reflDir = jDir;
	}

	float3 sunDir = normalize( SunDirection );
	float3 origin = worldPos + geomN * max( 1.2, camDist * 0.0015 );

	// 1. Try crisp camera-relative Hybrid SSR first (players, weapons, physgun beam, props, textures, clouds!).
	float3 ssrCol = 0.0;
	float ssrConf = 0.0;
	TraceSsr( origin, reflDir, worldPos.z, isWater, camDist, int( dW ), int( dH ), ssrCol, ssrConf );

	// 2. Fall back seamlessly to alpha-tested textured 3D BVH + off-screen dynamic entity OBBs/fire spheres
	//    + articulated 1st/3rd-person player bone capsules + real skybox sampling!
	float3 bvhCol = 0.0;
	if ( ssrConf < 0.90 )
	{
		float bestT = lerp( 24000.0, 6000.0, smoothstep( 0.12, 0.45, roughness ) );
		float3 invReflDir = 1.0 / reflDir;
		bool anyHit = false;
		bool hitUnlitEmissive = false;
		float3 hitPos = 0.0;
		float3 hitN = float3( 0.0, 0.0, 1.0 );
		float3 albedo = 0.0;
		float hitRough = 0.75;
		float hitMetal = 0.0;
		float hitAo = 1.0;
		float hitEmissive = 0.0;

		Bvh::Hit hit;
		uint triIdx;
		if ( TraceBvhAlphaTested( origin, reflDir, bestT, hit, triIdx, false ) )
		{
			bestT = hit.Distance;
			anyHit = true;
			hitPos = origin + reflDir * hit.Distance;
			hitN = SoftRtSmoothNormal( triIdx, hit.Barycentrics, hit.Normal );
			if ( dot( hitN, -reflDir ) < 0.0 )
				hitN = -hitN;
			float3 hitNormalTs;
			SoftRtSampleLayeredMaterial( hit.Id, triIdx, hit.Barycentrics, EnableTexturedRefl != 0, EnablePbrMaterials != 0, albedo, hitRough, hitMetal, hitAo, hitEmissive, hitNormalTs );
			if ( EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 )
				hitN = SoftRtNormalTsToWs( triIdx, hitN, hitNormalTs );
		}

		// Trace real-time skinned textured geometry (1st/3rd-person player + clothing + held weapon + NPCs/ragdolls)!
		if ( EnableEntityReflections != 0 && HasDynScene != 0 && DynSkinNodeCount > 0 && RayHitsAabb( origin, invReflDir, DynSkinBoundsMin.xyz, DynSkinBoundsMax.xyz, 1.5, bestT ) )
		{
			uint dMatId;
			float3 dN;
			float2 dBary;
			BvhTriUv dUv;
			if ( TraceDynBlas( g_DynSkinNodes, g_DynSkinTris, g_DynSkinUvs, 0, 0, DynSkinNodeCount, origin, reflDir, 1.5, bestT, dMatId, dN, dBary, dUv ) )
			{
				anyHit = true;
				hitPos = origin + reflDir * bestT;
				hitN = dot( dN, -reflDir ) < 0.0 ? -dN : dN;
				SampleDynMaterial( dMatId, dBary, dUv, float3( 1.0, 1.0, 1.0 ), albedo, hitRough, hitMetal, hitEmissive );
				hitAo = 1.0;
				hitUnlitEmissive = false;
			}
		}

		// Trace real-time cached full-detail textured rigid prop/vehicle/weapon TLAS instances!
		if ( EnableEntityReflections != 0 && HasDynScene != 0 && DynInstanceCount > 0 )
		{
			int instCount = clamp( DynInstanceCount, 0, 64 );
			[loop]
			for ( int ii = 0; ii < instCount; ii++ )
			{
				DynInstance inst = g_DynInstances[ii];
				if ( !RayHitsAabb( origin, invReflDir, inst.WorldMin.xyz, inst.WorldMax.xyz, 1.5, bestT ) )
					continue;
				float3 lo = float3(
					dot( float4( origin, 1.0 ), inst.InvRow0 ),
					dot( float4( origin, 1.0 ), inst.InvRow1 ),
					dot( float4( origin, 1.0 ), inst.InvRow2 ) );
				float3 ld = float3(
					dot( reflDir, inst.InvRow0.xyz ),
					dot( reflDir, inst.InvRow1.xyz ),
					dot( reflDir, inst.InvRow2.xyz ) );

				uint dMatId;
				float3 localN;
				float2 dBary;
				BvhTriUv dUv;
				if ( TraceDynBlas( g_DynRigidNodes, g_DynRigidTris, g_DynRigidUvs, (int)inst.Meta.x, (int)inst.Meta.y, (int)inst.Meta.z, lo, ld, 1.5, bestT, dMatId, localN, dBary, dUv ) )
				{
					float3 wN = normalize( localN.x * inst.InvRow0.xyz + localN.y * inst.InvRow1.xyz + localN.z * inst.InvRow2.xyz );
					anyHit = true;
					hitPos = origin + reflDir * bestT;
					hitN = dot( wN, -reflDir ) < 0.0 ? -wN : wN;
					SampleDynMaterial( dMatId, dBary, dUv, inst.Tint.rgb, albedo, hitRough, hitMetal, hitEmissive );
					hitAo = 1.0;
					hitUnlitEmissive = false;
				}
			}
		}

		// Trace live emissive fire/flame/explosion/spark particle spheres so glowing flames appear in off-screen reflections!
		if ( EnableEntityReflections != 0 && FireSphereCount > 0 )
		{
			int fCount = clamp( FireSphereCount, 0, 16 );
			[loop]
			for ( int fi = 0; fi < fCount; fi++ )
			{
				float4 f0 = g_FireSpheres[fi * 2 + 0];
				float4 f1 = g_FireSpheres[fi * 2 + 1];
				float3 tmpN = hitN;
				if ( HitSphereRefl( origin, reflDir, f0.xyz, f0.w, 1.5, bestT, tmpN ) )
				{
					anyHit = true;
					hitPos = origin + reflDir * bestT;
					hitN = tmpN;
					albedo = f1.rgb;
					hitEmissive = max( f1.w, 1.0 );
					hitUnlitEmissive = true;
				}
			}
		}

		if ( anyHit )
		{
			if ( hitUnlitEmissive )
			{
				bvhCol = albedo * max( hitEmissive, 1.0 );
			}
			else
			{
				float3 hitDiff = albedo * lerp( 1.0, 0.45, hitMetal );
				float ndotl = saturate( dot( hitN, sunDir ) );
				// Gate outdoor sky fill with a short sky-openness ray so enclosed dark interiors never glow in reflections!
				float nightRefl = saturate( SkyStars );
				float3 ambientFill = lerp( float3( 0.03, 0.03, 0.035 ), float3( 0.003, 0.004, 0.007 ), nightRefl );
				float3 skyRayDir = normalize( hitN * 0.35 + float3( 0.0, 0.0, 1.0 ) );
				if ( !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, skyRayDir, 1500.0 ) )
					ambientFill = lerp( SkyHorizon, SkyZenith, 0.5 ) * ( 0.38 * lerp( 1.0, 0.06, nightRefl ) );
				float3 lit = hitDiff * ( ambientFill * lerp( 0.25, 1.0, hitAo ) );
				if ( hitEmissive > 0.01 )
					lit += albedo * ( hitEmissive * 2.0 );
				if ( ndotl > 0.01 )
				{
					if ( !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, sunDir, 10000.0 ) )
					{
						lit += hitDiff * SunColor * ndotl;
						if ( EnablePbrMaterials != 0 && hitRough < 0.65 )
						{
							float3 f0Hit = lerp( float3( 0.04, 0.04, 0.04 ), max( albedo, float3( 0.35, 0.35, 0.35 ) ), hitMetal );
							lit += f0Hit * SunColor * EvalReflGgxSpec( hitN, -reflDir, sunDir, hitRough );
						}
					}
				}
				if ( DynamicLightCount > 0 )
					lit += hitDiff * EvalReflDynamicLights( hitPos, hitPos + hitN * 0.5, hitN );
				bvhCol = lit;
			}
		}
		else
		{
			float3 skyFb = EvalSky( reflDir, sunDir );
			float3 skyReal;
			float skyConf;
			if ( SampleScreenSky( reflDir, skyReal, skyConf ) )
				bvhCol = lerp( skyFb, skyReal, skyConf );
			else
				bvhCol = skyFb;
		}
	}

	float3 radiance = lerp( bvhCol, ssrCol, ssrConf );
	OutRefl[id.xy] = float4( max( radiance, 0.0 ), reflWeight );
}
