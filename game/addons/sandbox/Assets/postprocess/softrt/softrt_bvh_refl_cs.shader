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
StructuredBuffer<float4> g_EmissiveLights < Attribute( "EmissiveLights" ); >;
StructuredBuffer<float4> g_ParticleLights < Attribute( "ParticleLights" ); >;
StructuredBuffer<float4> g_BeamSegments < Attribute( "BeamSegments" ); >;
StructuredBuffer<float4> g_FireSpheres < Attribute( "FireSpheres" ); >; // 2 float4s/sphere: (pos, radius), (rgb, emissive)
StructuredBuffer<BvhNode> g_GlassNodes < Attribute( "GlassNodes" ); >;
StructuredBuffer<BvhTriangle> g_GlassBvhTris < Attribute( "GlassBvhTris" ); >;
StructuredBuffer<float4> g_WaterPlanes < Attribute( "WaterPlanes" ); >; // 2 float4s/plane: (minX, minY, maxX, maxY), (z, depth, wavePad, customShader)

Texture2D<float4> InNormal < Attribute( "InNormal" ); >;
Texture2D<float4> InMat < Attribute( "InMat" ); >;
Texture2D<float4> InShadowPenumbra < Attribute( "InShadowPenumbra" ); >;
Texture2D<float4> PrevLitColor < Attribute( "PrevLitColor" ); >;
RWTexture2D<float4> OutRefl < Attribute( "OutRefl" ); >;
RWTexture2D<float4> OutRefr < Attribute( "OutRefr" ); >; // a: 0=none, (0..1]=water edge, (1..2]=1+glass transmit weight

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
int EnableEmissiveLights < Attribute( "EnableEmissiveLights" ); Default( 0 ); >;
float EmissiveStrength < Attribute( "EmissiveStrength" ); Default( 1.0 ); >;
int ParticleLightCount < Attribute( "ParticleLightCount" ); Default( 0 ); >;
int BeamSegmentCount < Attribute( "BeamSegmentCount" ); Default( 0 ); >;
int FireSphereCount < Attribute( "FireSphereCount" ); Default( 0 ); >;
int EnableGlassReflections < Attribute( "EnableGlassReflections" ); Default( 1 ); >;
float GlassReflectivity < Attribute( "GlassReflectivity" ); Default( 1.0 ); >;
int EnableRefraction < Attribute( "EnableRefraction" ); Default( 1 ); >;
float RefractionStrength < Attribute( "RefractionStrength" ); Default( 1.0 ); >;
float WaterIor < Attribute( "WaterIor" ); Default( 1.333 ); >;
float GlassIor < Attribute( "GlassIor" ); Default( 1.52 ); >;
float WaterAbsorption < Attribute( "WaterAbsorption" ); Default( 1.0 ); >;
float WaterTime < Attribute( "WaterTime" ); Default( 0.0 ); >;
int GlassTriCount < Attribute( "GlassTriCount" ); Default( 0 ); >;
int GlassNodeCount < Attribute( "GlassNodeCount" ); Default( 0 ); >;
float4 GlassBoundsMin < Attribute( "GlassBoundsMin" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;
float4 GlassBoundsMax < Attribute( "GlassBoundsMax" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;
int WaterPlaneCount < Attribute( "WaterPlaneCount" ); Default( 0 ); >;
int EnableDynamicShadows < Attribute( "EnableDynamicShadows" ); Default( 1 ); >;

static const float SOFTRT_PI = 3.14159265;

float lumaRefl( float3 c )
{
	return dot( c, float3( 0.2126729, 0.7151522, 0.0721750 ) );
}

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

bool HitBeamCapsuleRefl( float3 ro, float3 rd, float3 a, float3 b, float r, float minT, inout float bestT, out float3 outN )
{
	outN = -rd;
	float3 ab = b - a;
	float ab2 = dot( ab, ab );
	if ( ab2 < 0.25 )
		return false;
	float3 ao = ro - a;
	float rdab = dot( rd, ab );
	float rdao = dot( rd, ao );
	float abao = dot( ab, ao );
	float denom = ab2 - rdab * rdab;
	float ts = denom > 1e-5 ? clamp( ( abao - rdao * rdab ) / denom, 0.0, 1.0 ) : 0.0;
	float3 closest = a + ab * ts;
	float tr = dot( closest - ro, rd );
	if ( tr <= minT || tr >= bestT )
		return false;
	float3 diff = ( ro + rd * tr ) - closest;
	if ( dot( diff, diff ) > r * r )
		return false;
	bestT = tr;
	float dLen = length( diff );
	outN = dLen > 1e-4 ? ( diff / dLen ) : -rd;
	return true;
}

bool IntersectWaterPlaneRefl( float3 ro, float3 rd, float minT, inout float bestT, out float3 outPos, out float3 outN )
{
	outPos = 0.0;
	outN = float3( 0.0, 0.0, 1.0 );
	if ( rd.z >= -1e-4 )
		return false;
	int count = clamp( WaterPlaneCount, 0, 16 );
	bool found = false;
	for ( int i = 0; i < count; i++ )
	{
		float4 bounds = g_WaterPlanes[i * 2];
		float4 meta = g_WaterPlanes[i * 2 + 1];
		float wz = meta.x;
		if ( ro.z <= wz + 0.5 )
			continue;
		float t = ( wz - ro.z ) / rd.z;
		if ( t <= minT || t >= bestT )
			continue;
		float3 hit = ro + rd * t;
		if ( hit.x >= bounds.x - 16.0 && hit.x <= bounds.z + 16.0 && hit.y >= bounds.y - 16.0 && hit.y <= bounds.w + 16.0 )
		{
			bestT = t;
			outPos = hit;
			outN = float3( 0.0, 0.0, 1.0 );
			found = true;
		}
	}
	return found;
}

bool TraceReflShadowAnyHit( float3 origin, float3 dir, float maxDist, bool hasLightPos, float3 lightPos )
{
	if ( TraceBvhAnyHitAlpha( origin, dir, maxDist ) )
		return true;
	if ( EnableEntityReflections != 0 && EnableDynamicShadows != 0 && HasDynScene != 0 )
		return TraceDynAnyHitExcludeHost( origin, dir, 1.5, maxDist, hasLightPos, lightPos );
	return false;
}

struct ReflHitInfo
{
	bool anyHit;
	bool unlitEmissive;
	bool isWater;
	float t;
	float3 pos;
	float3 n;
	float3 albedo;
	float rough;
	float metal;
	float ao;
	float emissive;
};

// Trace one ray against EVERYTHING in the scene: static alpha-tested BVH, dynamic skinned meshes
// (1st/3rd-person player, clothing, weapons, NPCs, ragdolls), all 192 rigid prop/vehicle instances,
// water slabs, emissive beams, fire/explosion spheres, and glowing particle orbs.
void TraceReflScene( float3 origin, float3 rd, float maxT, bool includeWater, out ReflHitInfo outHit )
{
	outHit = (ReflHitInfo)0;
	outHit.t = maxT;
	outHit.n = float3( 0.0, 0.0, 1.0 );
	outHit.rough = 0.75;
	outHit.ao = 1.0;

	float bestT = maxT;
	float3 invRd = 1.0 / rd;

	Bvh::Hit hit;
	uint triIdx;
	if ( TraceBvhAlphaTested( origin, rd, bestT, hit, triIdx, false ) )
	{
		bestT = hit.Distance;
		outHit.anyHit = true;
		outHit.t = bestT;
		outHit.pos = origin + rd * bestT;
		outHit.n = SoftRtSmoothNormal( triIdx, hit.Barycentrics, hit.Normal );
		if ( dot( outHit.n, -rd ) < 0.0 )
			outHit.n = -outHit.n;
		float3 hitNormalTs;
		SoftRtSampleLayeredMaterial( hit.Id, triIdx, hit.Barycentrics, EnableTexturedRefl != 0, EnablePbrMaterials != 0, outHit.albedo, outHit.rough, outHit.metal, outHit.ao, outHit.emissive, hitNormalTs );
		if ( EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 )
			outHit.n = SoftRtNormalTsToWs( triIdx, outHit.n, hitNormalTs );
	}

	if ( EnableEntityReflections != 0 && HasDynScene != 0 && DynSkinNodeCount > 0 && RayHitsAabb( origin, invRd, DynSkinBoundsMin.xyz, DynSkinBoundsMax.xyz, 1.5, bestT ) )
	{
		uint dMatId;
		float3 dN;
		float2 dBary;
		BvhTriUv dUv;
		if ( TraceDynBlas( g_DynSkinNodes, g_DynSkinTris, g_DynSkinUvs, 0, 0, DynSkinNodeCount, origin, rd, 1.5, bestT, dMatId, dN, dBary, dUv ) )
		{
			outHit.anyHit = true;
			outHit.unlitEmissive = false;
			outHit.isWater = false;
			outHit.t = bestT;
			outHit.pos = origin + rd * bestT;
			outHit.n = dot( dN, -rd ) < 0.0 ? -dN : dN;
			SampleDynMaterial( dMatId, dBary, dUv, float3( 1.0, 1.0, 1.0 ), outHit.albedo, outHit.rough, outHit.metal, outHit.emissive );
			outHit.ao = 1.0;
		}
	}

	if ( EnableEntityReflections != 0 && HasDynScene != 0 && DynInstanceCount > 0 )
	{
		int instCount = clamp( DynInstanceCount, 0, 192 );
		[loop]
		for ( int ii = 0; ii < instCount; ii++ )
		{
			DynInstance inst = g_DynInstances[ii];
			if ( !RayHitsAabb( origin, invRd, inst.WorldMin.xyz, inst.WorldMax.xyz, 1.5, bestT ) )
				continue;
			float3 lo = float3(
				dot( float4( origin, 1.0 ), inst.InvRow0 ),
				dot( float4( origin, 1.0 ), inst.InvRow1 ),
				dot( float4( origin, 1.0 ), inst.InvRow2 ) );
			float3 ld = float3(
				dot( rd, inst.InvRow0.xyz ),
				dot( rd, inst.InvRow1.xyz ),
				dot( rd, inst.InvRow2.xyz ) );

			uint dMatId;
			float3 localN;
			float2 dBary;
			BvhTriUv dUv;
			if ( TraceDynBlas( g_DynRigidNodes, g_DynRigidTris, g_DynRigidUvs, (int)inst.Meta.x, (int)inst.Meta.y, (int)inst.Meta.z, lo, ld, 1.5, bestT, dMatId, localN, dBary, dUv ) )
			{
				float3 wN = normalize( localN.x * inst.InvRow0.xyz + localN.y * inst.InvRow1.xyz + localN.z * inst.InvRow2.xyz );
				outHit.anyHit = true;
				outHit.unlitEmissive = false;
				outHit.isWater = false;
				outHit.t = bestT;
				outHit.pos = origin + rd * bestT;
				outHit.n = dot( wN, -rd ) < 0.0 ? -wN : wN;
				SampleDynMaterial( dMatId, dBary, dUv, inst.Tint.rgb, outHit.albedo, outHit.rough, outHit.metal, outHit.emissive );
				outHit.ao = 1.0;
			}
		}
	}

	if ( includeWater && WaterPlaneCount > 0 )
	{
		float3 wPos, wN;
		if ( IntersectWaterPlaneRefl( origin, rd, 1.5, bestT, wPos, wN ) )
		{
			outHit.anyHit = true;
			outHit.unlitEmissive = false;
			outHit.isWater = true;
			outHit.t = bestT;
			outHit.pos = wPos;
			outHit.n = wN;
			outHit.albedo = float3( 0.02, 0.08, 0.11 );
			outHit.rough = 0.03;
			outHit.metal = 0.0;
			outHit.ao = 1.0;
			outHit.emissive = 0.0;
		}
	}

	if ( EnableEntityReflections != 0 && FireSphereCount > 0 )
	{
		int fCount = clamp( FireSphereCount, 0, 16 );
		[loop]
		for ( int fi = 0; fi < fCount; fi++ )
		{
			float4 f0 = g_FireSpheres[fi * 2 + 0];
			float4 f1 = g_FireSpheres[fi * 2 + 1];
			float3 tmpN = outHit.n;
			if ( HitSphereRefl( origin, rd, f0.xyz, f0.w, 1.5, bestT, tmpN ) )
			{
				outHit.anyHit = true;
				outHit.unlitEmissive = true;
				outHit.isWater = false;
				outHit.t = bestT;
				outHit.pos = origin + rd * bestT;
				outHit.n = tmpN;
				outHit.albedo = f1.rgb;
				outHit.emissive = max( f1.w, 1.0 );
			}
		}
	}

	if ( EnableEmissiveLights != 0 && EmissiveStrength > 0.001 )
	{
		int bsCount = clamp( BeamSegmentCount, 0, 16 );
		[loop]
		for ( int bi = 0; bi < bsCount; bi++ )
		{
			float4 s0 = g_BeamSegments[bi * 3 + 0];
			float4 s1 = g_BeamSegments[bi * 3 + 1];
			float4 s2 = g_BeamSegments[bi * 3 + 2];
			float3 tmpN;
			if ( HitBeamCapsuleRefl( origin, rd, s0.xyz, s1.xyz, 1.6, 1.5, bestT, tmpN ) )
			{
				outHit.anyHit = true;
				outHit.unlitEmissive = true;
				outHit.isWater = false;
				outHit.t = bestT;
				outHit.pos = origin + rd * bestT;
				outHit.n = tmpN;
				outHit.albedo = max( s2.rgb, 0.0 ) * EmissiveStrength;
				outHit.emissive = 2.8;
			}
		}

		int ptCount = clamp( ParticleLightCount, 0, 32 );
		[loop]
		for ( int pi = 0; pi < ptCount; pi++ )
		{
			float4 p0 = g_ParticleLights[pi * 2 + 0];
			float4 r0 = g_ParticleLights[pi * 2 + 1];
			float orbR = clamp( p0.w * 0.03, 0.6, 2.2 );
			float3 tmpN = outHit.n;
			if ( HitSphereRefl( origin, rd, p0.xyz, orbR, 1.5, bestT, tmpN ) )
			{
				outHit.anyHit = true;
				outHit.unlitEmissive = true;
				outHit.isWater = false;
				outHit.t = bestT;
				outHit.pos = origin + rd * bestT;
				outHit.n = tmpN;
				outHit.albedo = max( r0.rgb, 0.0 ) * EmissiveStrength;
				outHit.emissive = 2.4;
			}
		}
	}
}

float3 EvalReflDynamicLights( float3 pos, float3 origin, float3 normalWs, float3 viewDir, float rough, float3 f0, out float3 outSpec )
{
	outSpec = 0.0;
	int count = clamp( DynamicLightCount, 0, 256 );
	if ( count <= 0 )
		return 0.0;

	// Pixel-local top-6 selection ranked by actual received irradiance at the reflection hit.
	// Traces static BVH occlusion for every kept light (including baked lamps with fixture pull-back)
	// so camera-order sorting never swaps shadow slots or leaks blocked lamps through walls.
	static const int MAX_SEL_REFL = 6;
	int topIdx[MAX_SEL_REFL];
	float topScore[MAX_SEL_REFL];
	[unroll]
	for ( int k = 0; k < MAX_SEL_REFL; k++ )
	{
		topIdx[k] = -1;
		topScore[k] = 0.0;
	}
	int minSlot = 0;
	float minScore = 0.0;
	float maxScore = 0.0;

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

		float score = max( v1.r, max( v1.g, v1.b ) ) * atten * ndotl;
		if ( score <= 0.002 )
			continue;

		maxScore = max( maxScore, score );
		if ( score > minScore )
		{
			topIdx[minSlot] = i;
			topScore[minSlot] = score;
			minSlot = 0;
			minScore = topScore[0];
			[unroll]
			for ( int k = 1; k < MAX_SEL_REFL; k++ )
			{
				if ( topScore[k] < minScore )
				{
					minScore = topScore[k];
					minSlot = k;
				}
			}
		}
	}

	float3 accum = 0.0;
	if ( maxScore > 0.0 )
	{
		float minKeepScore = max( 0.002, maxScore * 0.01 );
		[loop]
		for ( int s = 0; s < MAX_SEL_REFL; s++ )
		{
			int li = topIdx[s];
			if ( li < 0 || topScore[s] < minKeepScore )
				continue;

			int baseIdx = li * 4;
			float4 v0 = g_DynamicLights[baseIdx + 0];
			float4 v1 = g_DynamicLights[baseIdx + 1];
			float4 v2 = g_DynamicLights[baseIdx + 2];
			float4 v3 = g_DynamicLights[baseIdx + 3];

			int flags = (int)( v1.w + 0.5 );
			bool isSpot = ( flags & 1 ) != 0;
			bool lightCastsShadows = ( flags & 2 ) != 0;

			float3 toLight = v0.xyz - pos;
			float dist = length( toLight );
			float3 lDir = toLight / max( dist, 1e-4 );
			float ndotl = saturate( dot( normalWs, lDir ) );
			float distSq = max( dist * dist, 1.0 );
			float atten0 = isSpot ? 0.0 : max( v2.x, 0.0 );
			float denom = max( atten0 + dist * v3.z + distSq * v3.w, 1e-4 );
			float atten = saturate( 1.0 / denom - v2.w );
			if ( isSpot )
			{
				float cosAng = dot( -lDir, normalize( v2.xyz ) );
				atten *= saturate( ( cosAng - v3.y ) / max( v3.x - v3.y, 0.005 ) );
			}

			float pull = lightCastsShadows ? min( 6.0, dist * 0.2 ) : min( 18.0, dist * 0.35 );
			if ( TraceReflShadowAnyHit( origin, lDir, max( dist - pull, 0.5 ), true, v0.xyz ) )
				continue;

			float3 lCol = v1.rgb * ( atten * DynamicLightScale );
			accum += lCol * ndotl;
			if ( EnablePbrMaterials != 0 && rough < 0.65 )
				outSpec += f0 * lCol * EvalReflGgxSpec( normalWs, viewDir, lDir, rough );
		}
	}
	if ( EnableEmissiveLights != 0 && EmissiveStrength > 0.001 )
	{
		uint emCount = min( (uint)max( g_EmissiveLights[32].x, 0.0 ), 16u );
		[loop]
		for ( uint ei = 0u; ei < emCount; ei++ )
		{
			float4 p0 = g_EmissiveLights[ei * 2u + 0u];
			float4 r0 = g_EmissiveLights[ei * 2u + 1u];
			bool isVmEm = r0.w > 0.5;
			float3 toL = p0.xyz - pos;
			float dist = length( toL );
			float rad = max( p0.w, isVmEm ? 36.0 : 64.0 );
			if ( dist >= rad )
				continue;
			float3 lDir = dist > 1e-3 ? ( toL / dist ) : normalWs;
			float ndotl = saturate( dot( normalWs, lDir ) );
			if ( ndotl <= 0.005 )
				continue;
			float win = saturate( 1.0 - dist / rad );
			float att = ( 1.0 / ( 1.0 + max( dist * dist, isVmEm ? 100.0 : 160.0 ) / ( rad * rad * 0.065 ) ) ) * win * win;
			accum += max( r0.rgb, 0.0 ) * ( EmissiveStrength * att * ndotl * ( isVmEm ? 0.55 : 1.2 ) );
		}
		int ptCount = clamp( ParticleLightCount, 0, 32 );
		[loop]
		for ( int pi = 0; pi < ptCount; pi++ )
		{
			float4 p0 = g_ParticleLights[pi * 2 + 0];
			float4 r0 = g_ParticleLights[pi * 2 + 1];
			bool isNear = r0.w > 0.5;
			float3 toL = p0.xyz - pos;
			float dist = length( toL );
			float rad = max( p0.w, 32.0 );
			if ( dist >= rad )
				continue;
			float3 lDir = dist > 1e-3 ? ( toL / dist ) : normalWs;
			float ndotl = saturate( dot( normalWs, lDir ) );
			if ( ndotl <= 0.005 )
				continue;
			float win = saturate( 1.0 - dist / rad );
			float att = ( 1.0 / ( 1.0 + max( dist * dist, isNear ? 80.0 : 120.0 ) / ( rad * rad * 0.065 ) ) ) * win * win;
			accum += max( r0.rgb, 0.0 ) * ( EmissiveStrength * att * ndotl * ( isNear ? 0.65 : 1.0 ) );
		}
		int bsCount = clamp( BeamSegmentCount, 0, 16 );
		int curId = -1;
		float bestDist = 1e20;
		float3 bestQ = 0.0, bestRgb = 0.0;
		float bestRad = 0.0;
		[loop]
		for ( int bi = 0; bi <= bsCount; bi++ )
		{
			int segId = -2;
			float3 a = 0.0, b = 0.0, rgb = 0.0;
			float rad = 0.0;
			if ( bi < bsCount )
			{
				float4 s0 = g_BeamSegments[bi * 3 + 0];
				float4 s1 = g_BeamSegments[bi * 3 + 1];
				float4 s2 = g_BeamSegments[bi * 3 + 2];
				a = s0.xyz; b = s1.xyz; rad = max( s0.w, 64.0 );
				rgb = max( s2.rgb, 0.0 ) * EmissiveStrength;
				segId = (int)( s2.w + 0.5 );
			}
			if ( curId >= 0 && segId != curId )
			{
				if ( bestDist < bestRad )
				{
					float3 lDir = bestDist > 1e-3 ? ( ( bestQ - pos ) / bestDist ) : normalWs;
					float ndotl = saturate( dot( normalWs, lDir ) );
					if ( ndotl > 0.005 )
					{
						float win = saturate( 1.0 - bestDist / bestRad );
						float att = ( 22.0 / ( bestDist + 22.0 ) ) * win * win;
						accum += bestRgb * ( att * ndotl * 0.85 );
					}
				}
				bestDist = 1e20;
			}
			if ( bi < bsCount )
			{
				curId = segId;
				float3 ab = b - a;
				float bt = saturate( dot( pos - a, ab ) / max( dot( ab, ab ), 1e-4 ) );
				float3 q = a + ab * bt;
				float d = length( q - pos );
				if ( d < bestDist ) { bestDist = d; bestQ = q; bestRgb = rgb; bestRad = rad; }
			}
		}
	}
	outSpec = min( outSpec, 4.0 );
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

float3 ShadeReflHit( ReflHitInfo h, float3 incomingDir, float3 sunDir )
{
	if ( !h.anyHit )
	{
		float3 skyFb = EvalSky( incomingDir, sunDir );
		float3 skyReal;
		float skyConf;
		if ( SampleScreenSky( incomingDir, skyReal, skyConf ) )
			return lerp( skyFb, skyReal, skyConf );
		return skyFb;
	}
	if ( h.unlitEmissive )
		return h.albedo * max( h.emissive, 1.0 );

	float3 hitDiff = h.albedo * lerp( 1.0, 0.45, h.metal );
	float ndotl = saturate( dot( h.n, sunDir ) );
	// Gate outdoor sky fill with a short sky-openness ray (static + dynamic!) so enclosed dark interiors never glow in reflections.
	float nightRefl = saturate( SkyStars );
	float3 ambientFill = lerp( float3( 0.03, 0.03, 0.035 ), float3( 0.003, 0.004, 0.007 ), nightRefl );
	if ( h.t < 2000.0 )
	{
		float3 skyRayDir = normalize( h.n * 0.35 + float3( 0.0, 0.0, 1.0 ) );
		if ( !TraceReflShadowAnyHit( h.pos + h.n * 0.5, skyRayDir, 1500.0, false, 0.0 ) )
			ambientFill = lerp( SkyHorizon, SkyZenith, 0.5 ) * ( 0.38 * lerp( 1.0, 0.06, nightRefl ) );
	}
	else
	{
		ambientFill = lerp( SkyHorizon, SkyZenith, 0.5 ) * ( 0.30 * lerp( 1.0, 0.06, nightRefl ) );
	}
	float3 lit = hitDiff * ( ambientFill * lerp( 0.25, 1.0, h.ao ) );
	if ( h.emissive > 0.01 )
		lit += h.albedo * ( h.emissive * 2.0 );
	float3 f0Hit = h.isWater
		? float3( 0.02, 0.02, 0.02 )
		: lerp( float3( 0.04, 0.04, 0.04 ), max( h.albedo, float3( 0.35, 0.35, 0.35 ) ), h.metal );
	if ( ndotl > 0.01 )
	{
		if ( !TraceReflShadowAnyHit( h.pos + h.n * 0.5, sunDir, 10000.0, false, 0.0 ) )
		{
			lit += hitDiff * SunColor * ndotl;
			if ( EnablePbrMaterials != 0 && h.rough < 0.65 )
				lit += f0Hit * SunColor * EvalReflGgxSpec( h.n, -incomingDir, sunDir, h.rough );
		}
	}
	if ( DynamicLightCount > 0 || ( EnableEmissiveLights != 0 && EmissiveStrength > 0.001 ) )
	{
		float3 dynSpec;
		float3 dynDiff = EvalReflDynamicLights( h.pos, h.pos + h.n * 0.5, h.n, -incomingDir, h.rough, f0Hit, dynSpec );
		lit += hitDiff * dynDiff + dynSpec;
	}
	return lit;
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
		OutRefr[id.xy] = 0.0;
		return;
	}

	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( outW, outH );
	int2 nPx = clamp( int2( uv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
	float4 normData = InNormal.Load( int3( nPx, 0 ) );
	if ( normData.w <= 0.0 )
	{
		OutRefl[id.xy] = 0.0;
		OutRefr[id.xy] = 0.0;
		return;
	}

	float4 matData = InMat.Load( int3( nPx, 0 ) ); // roughness, metallic, emissive, kind (0=dyn, 1=bvh, 2..3=water, 4=custom water shader)
	if ( matData.w >= 3.5 )
	{
		OutRefl[id.xy] = 0.0;
		OutRefr[id.xy] = 0.0;
		return;
	}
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
		OutRefr[id.xy] = 0.0;
		return;
	}

	float3 normalWs = geomN;
	if ( !isWater && !isGlass && EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 && camDist < 1800.0 && ( roughness < min( RoughnessCutoff, 0.30 ) || forceGloss >= 0.01 ) )
	{
		// Reuse Pass 1's stored primary surface identity (matId, triIdx>>10, triIdx&1023) to recover
		// the normal-mapped reflection normal with 1 triangle intersection instead of a full BVH re-trace!
		float4 sp = InShadowPenumbra.Load( int3( id.xy, 0 ) );
		if ( sp.y >= 0.0 && sp.z >= 0.0 && sp.w >= 0.0 )
		{
			uint rpMatId = (uint)round( sp.y );
			uint rpTriIdx = ( (uint)round( sp.z ) << 10 ) | (uint)round( sp.w );
			float rpDist;
			float2 rpBary;
			float3 rpTriNorm;
			if ( SoftRtHitStoredTri( rpTriIdx, g_vCameraPositionWs, -viewDir, camDist * 1.08 + 24.0, rpDist, rpBary, rpTriNorm ) )
			{
				float rpTol = max( 16.0, camDist * 0.06 );
				if ( abs( rpDist - camDist ) <= rpTol )
				{
					float3 smoothN = SoftRtSmoothNormal( rpTriIdx, rpBary, rpTriNorm );
					if ( dot( smoothN, viewDir ) < 0.0 )
						smoothN = -smoothN;
					float3 sAlbedo, sNormalTs;
					float sRough, sMetal, sAo, sEmissive;
					SoftRtSampleLayeredMaterial( rpMatId, rpTriIdx, rpBary, true, EnablePbrMaterials != 0, sAlbedo, sRough, sMetal, sAo, sEmissive, sNormalTs );
					float3 bumpN = SoftRtNormalTsToWs( rpTriIdx, smoothN, sNormalTs );
					if ( dot( bumpN, geomN ) > 0.35 )
						normalWs = normalize( lerp( smoothN, bumpN, 0.50 ) );
				}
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

	if ( !isWater && !isGlass && reflWeight < 0.01 )
	{
		OutRefl[id.xy] = 0.0;
		OutRefr[id.xy] = 0.0;
		return;
	}

	float3 reflDir = reflect( -viewDir, normalWs );
	// Never shoot water reflection rays downward into the submerged pool floor.
	if ( isWater && reflDir.z < 0.01 )
		reflDir = normalize( float3( reflDir.xy, 0.01 ) );
	// Keep normal-mapped reflection rays strictly above the geometric surface so mortar/grout seams
	// never aim grazing rays straight into the floor and produce #000000 self-hit speckles.
	else if ( !isWater )
	{
		float dGeom = dot( reflDir, geomN );
		if ( dGeom < 0.03 )
			reflDir = normalize( reflDir + geomN * ( 0.06 - dGeom ) );
	}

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

	// 2. Fall back seamlessly to full-scene BVH tracing (static alpha-tested BVH, dynamic skinned
	//    1st/3rd-person player + clothing + weapons + NPCs, all 192 rigid prop/vehicle instances,
	//    water slabs, glass panes, emissive beams, fire/explosion spheres, glowing particles,
	//    dynamic shadow rays, real skybox sampling, and 1-bounce mirror/water/glass/chrome reflections).
	float3 bvhCol = 0.0;
	if ( ssrConf < 0.90 )
	{
		float bestT = lerp( 32000.0, 12000.0, smoothstep( 0.12, 0.45, roughness ) );
		ReflHitInfo pHit;
		TraceReflScene( origin, reflDir, bestT, true, pHit );
		bvhCol = ShadeReflHit( pHit, reflDir, sunDir );

		// 1-bounce reflection-of-reflection when a mirror/shiny object sees water or smooth chrome/mirrors.
		if ( pHit.anyHit && !pHit.unlitEmissive && ( pHit.isWater || ( pHit.metal > 0.65 && pHit.rough < 0.25 ) ) )
		{
			float3 secDir = reflect( reflDir, pHit.n );
			if ( pHit.isWater && secDir.z < 0.01 )
				secDir = normalize( float3( secDir.xy, 0.01 ) );
			float secNdotV = saturate( dot( pHit.n, -reflDir ) );
			float3 secF0 = pHit.isWater ? float3( 0.02, 0.02, 0.02 ) : max( pHit.albedo, float3( 0.35, 0.35, 0.35 ) );
			float3 secF = secF0 + ( 1.0 - secF0 ) * pow( 1.0 - secNdotV, 5.0 );
			ReflHitInfo sHit;
			TraceReflScene( pHit.pos + pHit.n * 1.2, secDir, 16000.0, false, sHit );
			float3 secCol = ShadeReflHit( sHit, secDir, sunDir );
			float secW = pHit.isWater ? 0.85 : saturate( ( 1.0 - pHit.rough * 2.5 ) * 0.88 );
			bvhCol = lerp( bvhCol, secCol, secF * secW );
		}

		// Glass panes intersecting the reflection ray reflect the scene/sky via Fresnel over the transmitted hit behind them.
		float maxGlassT = pHit.anyHit ? pHit.t : bestT;
		float gT;
		float3 gN;
		if ( IntersectGlassTris( origin, reflDir, maxGlassT, gT, gN ) )
		{
			float3 gn = dot( gN, -reflDir ) < 0.0 ? -gN : gN;
			float3 gPos = origin + reflDir * gT;
			float3 gReflDir = reflect( reflDir, gn );
			float gNdotV = saturate( dot( gn, -reflDir ) );
			float gF = saturate( max( 0.04 + 0.96 * pow( 1.0 - gNdotV, 5.0 ), 0.06 ) * GlassReflectivity );
			ReflHitInfo gHit;
			TraceReflScene( gPos + gn * 1.2, gReflDir, 16000.0, true, gHit );
			float3 gReflCol = ShadeReflHit( gHit, gReflDir, sunDir );
			bvhCol = lerp( bvhCol * float3( 0.92, 0.97, 0.98 ), gReflCol, gF );
		}
	}

	float3 radiance = lerp( bvhCol, ssrCol, ssrConf );

	// 3. Physically based Snell refraction for water (Beer-Lambert absorption + underwater shadows/geometry)
	//    and dielectric glass (parallel-plate lateral slab displacement + subtle refractive bend + tint).
	float4 outRefr = 0.0;
	if ( EnableRefraction != 0 && ( isWater || isGlass ) && camDist < 4000.0 && ( !isWater || waterEdge >= 0.02 ) )
	{
		float rStr = clamp( RefractionStrength, 0.0, 2.0 );
		if ( isWater )
		{
			bool fromUnder = g_vCameraPositionWs.z < worldPos.z;
			float3 baseN = fromUnder ? float3( 0.0, 0.0, -1.0 ) : float3( 0.0, 0.0, 1.0 );
			float3 wNorm = fromUnder ? -normalWs : normalWs;
			// Scale subtle WaterRippleNormal tilt for visible rippling refraction while keeping reflections smooth.
			float3 rNorm = normalize( float3( wNorm.xy * ( 2.2 * rStr ), baseN.z ) );
			if ( dot( rNorm, viewDir ) < 0.0 )
				rNorm = baseN;

			float ior = clamp( WaterIor, 1.01, 2.0 );
			float eta = fromUnder ? ior : ( 1.0 / ior );
			float3 refrDir = refract( -viewDir, rNorm, eta );
			bool tir = dot( refrDir, refrDir ) < 1e-4;
			if ( tir )
			{
				// Underwater total internal reflection beyond Snell's window (~48.6°).
				outRefr = float4( max( radiance, 0.0 ), waterEdge );
			}
			else
			{
				refrDir = normalize( refrDir );
				float3 rOrigin = worldPos - baseN * max( 0.6, camDist * 0.001 );
				ReflHitInfo rHit;
				TraceReflScene( rOrigin, refrDir, 5000.0, false, rHit );
				float3 refrCol = ShadeReflHit( rHit, refrDir, sunDir );
				float waterPath = rHit.anyHit ? rHit.t : 600.0;
				float3 sigmaAbs = float3( 0.0075, 0.0024, 0.0013 ) * max( WaterAbsorption, 0.0 );
				float3 absorb = exp( -sigmaAbs * min( waterPath, 1600.0 ) );
				float sunSkyLum = max( lumaRefl( SunColor ) * 0.22 + lumaRefl( SkyHorizon ) * 0.30, 0.12 );
				float3 waterScatter = float3( 0.012, 0.075, 0.110 ) * sunSkyLum;
				refrCol = lerp( waterScatter, refrCol, absorb );
				outRefr = float4( max( refrCol, 0.0 ), waterEdge );
			}
		}
		else // isGlass
		{
			float gIor = clamp( GlassIor, 1.01, 2.2 );
			float3 gIn = refract( -viewDir, normalWs, 1.0 / gIor );
			if ( dot( gIn, gIn ) < 1e-4 )
				gIn = -viewDir;
			else
				gIn = normalize( gIn );

			// Keep thin-pane slab exit strictly in front of the nearest opaque surface behind the glass.
			float behindDist = max( length( depthWorldPos - worldPos ) - 0.5, 0.5 );
			float slab = min( 14.0 * rStr, behindDist );
			float3 exitPos = worldPos + gIn * slab;
			// Combine parallel-plate lateral shift with a gentle refractive bend so single-quad panes refract crisply.
			float3 refrDir = normalize( lerp( -viewDir, gIn, saturate( 0.16 * rStr ) ) );
			ReflHitInfo rHit;
			TraceReflScene( exitPos, refrDir, 16000.0, true, rHit );
			float3 refrCol = ShadeReflHit( rHit, refrDir, sunDir ) * float3( 0.91, 0.97, 0.98 );
			float gTransmit = saturate( 0.85 * ( 1.0 - fresnel * 0.5 ) );
			outRefr = float4( max( refrCol, 0.0 ), 1.0 + gTransmit );
		}
	}

	OutRefl[id.xy] = float4( max( radiance, 0.0 ), reflWeight );
	OutRefr[id.xy] = outRefr;
}
