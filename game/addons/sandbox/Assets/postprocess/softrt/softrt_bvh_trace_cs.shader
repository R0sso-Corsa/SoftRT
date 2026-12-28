// SoftRT BVH compute tracer (half-res): compact L1-cached PBR materials, BVH sun shadows,
// exact Source 2 dynamic lights (flashlight/weapons/lamps), 2-bounce colored GI, GGX specular,
// and SVGF neighborhood-clamped temporal accumulation with luminance moments.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT BVH PBR trace & SVGF temporal";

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
StructuredBuffer<float4> g_WaterPlanes < Attribute( "WaterPlanes" ); >;
StructuredBuffer<float4> g_PlayerCapsules < Attribute( "PlayerCapsules" ); >; // 2 float4s/capsule: (a.xyz, r), (b.xyz, active)

RWTexture2D<float4> OutGi < Attribute( "OutGi" ); >;
RWTexture2D<float4> OutSun < Attribute( "OutSun" ); >;       // r=sunVis, g=ndotl, b=linDepth, a=ggxSpec
RWTexture2D<float4> OutDirect < Attribute( "OutDirect" ); >; // rgb=dynamic diffuse, a=1
RWTexture2D<float4> OutNormal < Attribute( "OutNormal" ); >; // xyz=normalWs, w=linDepth
RWTexture2D<float4> OutMat < Attribute( "OutMat" ); >;       // x=roughness, y=metallic, z=emissive, w=matched
RWTexture2D<float4> OutAlbedo < Attribute( "OutAlbedo" ); >; // rgb=linear BVH base color, a=1 when matched
RWTexture2D<float4> OutShadowPenumbra < Attribute( "OutShadowPenumbra" ); >; // r=contact-hardening penumbra [0=sharp..1=soft], g=blockerDistNorm
RWTexture2D<float4> OutVmLight < Attribute( "OutVmLight" ); >; // 4x1 probe at camera for first-person hands & weapons
RWTexture2D<float4> OutVmTrace < Attribute( "OutVmTrace" ); >; // half-res per-pixel viewmodel direct light + soft sunVis (-1 when non-VM)
RWTexture2D<float4> OutMoments < Attribute( "OutMoments" ); >; // x=m1(luma), y=m2(luma^2), z=histLen, w=dynLuma

Texture2D<float4> PrevGi < Attribute( "PrevGi" ); >;
Texture2D<float4> PrevSun < Attribute( "PrevSun" ); >;
Texture2D<float4> PrevDirect < Attribute( "PrevDirect" ); >;
Texture2D<float4> PrevNormal < Attribute( "PrevNormal" ); >;
Texture2D<float4> PrevMoments < Attribute( "PrevMoments" ); >;

float3 SunDirection < Attribute( "SunDirection" ); Default3( 0.45, 0.35, 0.82 ); >;
float3 SunColor < Attribute( "SunColor" ); Default3( 2.8, 2.6, 2.25 ); >;
float3 SkyZenith < Attribute( "SkyZenith" ); Default3( 0.28, 0.42, 0.65 ); >;
float3 SkyHorizon < Attribute( "SkyHorizon" ); Default3( 0.62, 0.66, 0.70 ); >;
int SkyOverride < Attribute( "SkyOverride" ); Default( 0 ); >;
float SkyCloudiness < Attribute( "SkyCloudiness" ); Default( 0.35 ); >;
float SkyStars < Attribute( "SkyStars" ); Default( 0.0 ); >;
float SkyTime < Attribute( "SkyTime" ); Default( 0.0 ); >;
float SunRadius < Attribute( "SunRadius" ); Default( 0.02 ); >;
int GiRays < Attribute( "GiRays" ); Default( 2 ); >;
int GiBounces < Attribute( "GiBounces" ); Default( 1 ); >;
float GiMaxDist < Attribute( "GiMaxDist" ); Default( 2560.0 ); >;
float MaxBounceLuminance < Attribute( "MaxBounceLuminance" ); Default( 3.5 ); >;
float FramePhase < Attribute( "FramePhase" ); Default( 0.0 ); >;
int DynamicLightCount < Attribute( "DynamicLightCount" ); Default( 0 ); >;
float DynamicLightScale < Attribute( "DynamicLightScale" ); Default( 1.0 ); >;
int WaterPlaneCount < Attribute( "WaterPlaneCount" ); Default( 0 ); >;
float WaterTime < Attribute( "WaterTime" ); Default( 0.0 ); >;
float4 PlayerCapsuleBase < Attribute( "PlayerCapsuleBase" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >; // feet.xyz, enabled (>0)
float4 PlayerCapsuleTop < Attribute( "PlayerCapsuleTop" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;   // right.xyz (yaw-aligned), height
float4 PlayerBounds < Attribute( "PlayerBounds" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;           // center.xyz, bounding radius
int PlayerCapsuleCount < Attribute( "PlayerCapsuleCount" ); Default( 0 ); >;
float RoughnessScale < Attribute( "RoughnessScale" ); Default( 1.0 ); >;
float SpecularStrength < Attribute( "SpecularStrength" ); Default( 1.0 ); >;
int EnablePbrMaterials < Attribute( "EnablePbrMaterials" ); Default( 1 ); >;
int EnableReSTIR < Attribute( "EnableReSTIR" ); Default( 1 ); >;
int EnableRTAO < Attribute( "EnableRTAO" ); Default( 1 ); >;
float AoRadius < Attribute( "AoRadius" ); Default( 96.0 ); >;
int AoRays < Attribute( "AoRays" ); Default( 2 ); >;
int EnableSSS < Attribute( "EnableSSS" ); Default( 1 ); >;
float SssStrength < Attribute( "SssStrength" ); Default( 0.65 ); >;
int EnableDynamicShadows < Attribute( "EnableDynamicShadows" ); Default( 1 ); >;
int ContactHardening < Attribute( "ContactHardening" ); Default( 1 ); >;
int UseTemporal < Attribute( "UseTemporal" ); Default( 0 ); >;
float TemporalAlpha < Attribute( "TemporalAlpha" ); Default( 0.10 ); >;
int DebugPrimaryBvh < Attribute( "DebugPrimaryBvh" ); Default( 0 ); >;

static const float SOFTRT_PI = 3.14159265;
static const float SOFTRT_GOLDEN = 2.39996323;

float Luma( float3 c )
{
	return dot( c, float3( 0.2126729, 0.7151522, 0.0721750 ) );
}

void FetchMaterial( uint matId, out float3 albedo, out float roughness, out float metallic, out float emissive )
{
	float emissiveScale, emissiveMaskMode;
	SoftRtFetchFallbackMaterial( matId, albedo, roughness, metallic, emissiveScale, emissiveMaskMode );
	roughness = clamp( roughness * RoughnessScale, 0.04, 0.98 );
	emissive = emissiveMaskMode > 0.5 ? 0.0 : emissiveScale;
}

// Jorge Jimenez's Interleaved Gradient Noise (blue-noise-like screen distribution; eliminates white-noise clumping).
float Ign( uint2 p, float frameSeed )
{
	float2 pf = float2( p ) + 5.588238 * frameSeed;
	return frac( 52.9829189 * frac( dot( pf, float2( 0.06711056, 0.00583715 ) ) ) );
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
		return SoftRtEvalProceduralSky( dir, sunDir, SunColor, SkyZenith, SkyHorizon, SkyCloudiness, SkyStars, SkyTime, false );
	float up = saturate( dir.z );
	float3 sky = lerp( SkyHorizon, SkyZenith, pow( up, 0.55 ) );
	float sunDot = saturate( dot( dir, sunDir ) );
	sky += SunColor * ( pow( sunDot, 16.0 ) * 0.14 );
	return sky;
}

float3 SoftClampLuma( float3 c, float maxLum )
{
	float l = Luma( c );
	float rolled = l / ( 1.0 + l / max( maxLum, 0.25 ) );
	return l > 1e-4 ? c * ( rolled / l ) : c;
}

// Compact isotropic GGX specular BRDF (returns scalar highlight intensity before F0 tinting).
float EvalGgxSpec( float3 n, float3 v, float3 l, float roughness )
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

	float k = ( roughness + 1.0 );
	k = ( k * k ) * 0.125;
	float Gv = ndotv / ( ndotv * ( 1.0 - k ) + k );
	float Gl = ndotl / ( ndotl * ( 1.0 - k ) + k );

	return min( D * Gv * Gl * ndotl * 0.35, 6.0 );
}

float3 DecodeOctahedral( float2 enc )
{
	float2 e = enc * 2.0 - 1.0;
	float3 n = float3( e, 1.0 - abs( e.x ) - abs( e.y ) );
	float t = saturate( -n.z );
	n.xy += float2( n.x >= 0.0 ? -t : t, n.y >= 0.0 ? -t : t );
	return normalize( n );
}

float3 SafeNormal( int2 px, int2 maxPx, float3 viewDir )
{
	if ( NormalsTextureIndex != -1 )
	{
		float4 gn = Normals::Load( px );
		if ( gn.a >= 0.5 && all( isfinite( gn.xy ) ) )
		{
			float3 n = DecodeOctahedral( gn.xy );
			if ( dot( n, viewDir ) < 0.0 )
				n = -n;
			return n;
		}
	}

	// Smooth central-difference fallback (max 2px step) so curved dynamic characters/props never look faceted/low-poly.
	float3 pC = Depth::GetWorldPosition( float2( px ) + 0.5 );
	float dC = Depth::GetLinear( float2( px ) + 0.5 );

	float3 dx = 0.0;
	[unroll]
	for ( int s = 1; s <= 2; s++ )
	{
		int2 pL = int2( max( px.x - s, 0 ), px.y );
		int2 pR = int2( min( px.x + s, maxPx.x ), px.y );
		float dL = abs( Depth::GetLinear( float2( pL ) + 0.5 ) - dC );
		float dR = abs( Depth::GetLinear( float2( pR ) + 0.5 ) - dC );
		if ( dL > 1e-4 && dR > 1e-4 && dL < 6.0 && dR < 6.0 )
			dx = Depth::GetWorldPosition( float2( pR ) + 0.5 ) - Depth::GetWorldPosition( float2( pL ) + 0.5 );
		else if ( dL > 1e-4 && ( dR <= 1e-4 || dL < dR ) )
			dx = pC - Depth::GetWorldPosition( float2( pL ) + 0.5 );
		else if ( dR > 1e-4 )
			dx = Depth::GetWorldPosition( float2( pR ) + 0.5 ) - pC;
		if ( dot( dx, dx ) > 1e-8 ) break;
	}

	float3 dy = 0.0;
	[unroll]
	for ( int s = 1; s <= 2; s++ )
	{
		int2 pU = int2( px.x, max( px.y - s, 0 ) );
		int2 pD = int2( px.x, min( px.y + s, maxPx.y ) );
		float dU = abs( Depth::GetLinear( float2( pU ) + 0.5 ) - dC );
		float dD = abs( Depth::GetLinear( float2( pD ) + 0.5 ) - dC );
		if ( dU > 1e-4 && dD > 1e-4 && dU < 6.0 && dD < 6.0 )
			dy = Depth::GetWorldPosition( float2( pD ) + 0.5 ) - Depth::GetWorldPosition( float2( pU ) + 0.5 );
		else if ( dU > 1e-4 && ( dD <= 1e-4 || dU < dD ) )
			dy = pC - Depth::GetWorldPosition( float2( pU ) + 0.5 );
		else if ( dD > 1e-4 )
			dy = Depth::GetWorldPosition( float2( pD ) + 0.5 ) - pC;
		if ( dot( dy, dy ) > 1e-8 ) break;
	}

	float3 n = cross( dy, dx );
	if ( dot( n, n ) < 1e-8 || !all( isfinite( n ) ) )
		return viewDir;
	n = normalize( n );
	if ( dot( n, viewDir ) < 0.0 )
		n = -n;
	return n;
}

// Intersect camera ray directly with detected horizontal water slabs!
// Crucial because water is translucent, so DepthChain stores the submerged pool floor, NOT the water surface.
bool IntersectWaterPlane( float3 ro, float3 rd, float maxDist, out float outT, out float3 outPos )
{
	outT = maxDist;
	outPos = 0.0;
	if ( abs( rd.z ) < 1e-4 )
		return false;

	int count = clamp( WaterPlaneCount, 0, 16 );
	bool found = false;
	for ( int i = 0; i < count; i++ )
	{
		float4 bounds = g_WaterPlanes[i * 2];
		float wz = g_WaterPlanes[i * 2 + 1].x;
		float t = ( wz - ro.z ) / rd.z;
		if ( t <= 1.0 || t >= outT )
			continue;
		float3 hit = ro + rd * t;
		if ( hit.x >= bounds.x - 16.0 && hit.x <= bounds.z + 16.0 && hit.y >= bounds.y - 16.0 && hit.y <= bounds.w + 16.0 )
		{
			outT = t;
			outPos = hit;
			found = true;
		}
	}
	return found;
}

// Check whether a rasterized 3D WaterBody wave surface point lies inside a detected water slab's XY & wave-height envelope.
bool PointInWaterWaveBand( float3 worldPos, out float outWaterZ )
{
	outWaterZ = 0.0;
	int count = clamp( WaterPlaneCount, 0, 16 );
	for ( int i = 0; i < count; i++ )
	{
		float4 bounds = g_WaterPlanes[i * 2];
		float4 meta = g_WaterPlanes[i * 2 + 1];
		float wz = meta.x;
		float pad = max( meta.z, 8.0 );
		if ( worldPos.x >= bounds.x - 16.0 && worldPos.x <= bounds.z + 16.0
			&& worldPos.y >= bounds.y - 16.0 && worldPos.y <= bounds.w + 16.0
			&& abs( worldPos.z - wz ) <= pad )
		{
			outWaterZ = wz;
			return true;
		}
	}
	return false;
}

float3 WaterRippleNormal( float3 worldPos, float time )
{
	float wx = sin( worldPos.x * 0.045 + time * 1.4 ) * cos( worldPos.y * 0.038 - time * 1.1 )
		+ 0.5 * sin( worldPos.x * 0.11 - time * 2.1 + worldPos.y * 0.07 );
	float wy = cos( worldPos.x * 0.032 - time * 1.2 ) * sin( worldPos.y * 0.052 + time * 1.6 )
		+ 0.5 * cos( worldPos.y * 0.13 + time * 1.9 - worldPos.x * 0.06 );
	return normalize( float3( wx * 0.016, wy * 0.016, 1.0 ) );
}

bool RayHitsCapsuleSeg( float3 ro, float3 rd, float3 a, float3 b, float r, float minT, float maxT )
{
	float3 ba = b - a;
	float3 oa = ro - a;
	float baba = dot( ba, ba );
	float bard = dot( ba, rd );
	float baoa = dot( ba, oa );
	float rdoa = dot( rd, oa );
	float oaoa = dot( oa, oa );

	float qa = baba - bard * bard;
	float qb = baba * rdoa - baoa * bard;
	float qc = baba * oaoa - baoa * baoa - r * r * baba;
	float disc = qb * qb - qa * qc;
	if ( disc >= 0.0 && qa > 1e-5 )
	{
		float t = ( -qb - sqrt( disc ) ) / qa;
		float y = baoa + t * bard;
		if ( t > minT && t < maxT && y > 0.0 && y < baba )
			return true;
	}
	float3 capA = ro - a;
	float bA = dot( capA, rd );
	float dA = bA * bA - ( dot( capA, capA ) - r * r );
	if ( dA >= 0.0 ) { float tA = -bA - sqrt( dA ); if ( tA > minT && tA < maxT ) return true; }
	float3 capB = ro - b;
	float bB = dot( capB, rd );
	float dB = bB * bB - ( dot( capB, capB ) - r * r );
	if ( dB >= 0.0 ) { float tB = -bB - sqrt( dB ); if ( tB > minT && tB < maxT ) return true; }
	return false;
}

// Live animated bone capsules from SkinnedModelRenderer (falls back to 4-part humanoid silhouette if unavailable).
// Uses tight minT=0.5 on static ground so the shadow connects flush to the player's boots, and skips dynamic self-shadow.
bool RayHitsPlayerCapsule( float3 ro, float3 rd, float maxT, bool isDynamicSurface )
{
	if ( isDynamicSurface )
		return false;

	if ( PlayerCapsuleCount > 0 )
	{
		float3 oc = ro - PlayerBounds.xyz;
		float br = PlayerBounds.w;
		float b = dot( oc, rd );
		float c = dot( oc, oc ) - br * br;
		if ( c > 0.0 && ( b > 0.0 || b * b - c < 0.0 ) )
			return false;

		int count = clamp( PlayerCapsuleCount, 0, 48 );
		[loop]
		for ( int i = 0; i < count; i++ )
		{
			float4 c0 = g_PlayerCapsules[i * 2 + 0];
			float4 c1 = g_PlayerCapsules[i * 2 + 1];
			if ( c1.w <= 0.5 )
				continue;
			if ( RayHitsCapsuleSeg( ro, rd, c0.xyz, c1.xyz, c0.w, 0.5, maxT ) )
				return true;
		}
		return false;
	}

	if ( PlayerCapsuleBase.w <= 0.5 )
		return false;

	float3 feet = PlayerCapsuleBase.xyz;
	float3 right = normalize( PlayerCapsuleTop.xyz );
	float2 dStart = ro.xy - feet.xy;
	if ( ro.z >= feet.z - 2.0 && ro.z <= feet.z + 72.0 && dot( dStart, dStart ) < 16.0 * 16.0 )
		return false;

	// Head sphere
	float3 head = ro - ( feet + float3( 0.0, 0.0, 62.0 ) );
	float bH = dot( head, rd );
	float dH = bH * bH - ( dot( head, head ) - 5.5 * 5.5 );
	if ( dH >= 0.0 ) { float tH = -bH - sqrt( dH ); if ( tH > 0.5 && tH < maxT ) return true; }

	// Torso (slightly wider shoulders)
	if ( RayHitsCapsuleSeg( ro, rd, feet + float3( 0.0, 0.0, 34.0 ), feet + float3( 0.0, 0.0, 52.0 ), 8.0, 0.5, maxT ) )
		return true;
	// Left & right legs
	if ( RayHitsCapsuleSeg( ro, rd, feet - right * 4.6 + float3( 0.0, 0.0, 0.0 ), feet - right * 4.6 + float3( 0.0, 0.0, 32.0 ), 4.2, 0.5, maxT ) )
		return true;
	if ( RayHitsCapsuleSeg( ro, rd, feet + right * 4.6 + float3( 0.0, 0.0, 0.0 ), feet + right * 4.6 + float3( 0.0, 0.0, 32.0 ), 4.2, 0.5, maxT ) )
		return true;
	return false;
}

bool IsDynamicShadowBlocked( float3 ro, float3 rd, float maxT, bool isDynamicSurface, bool hasLightPos, float3 lightPos )
{
	if ( EnableDynamicShadows != 0 && HasDynScene != 0 )
	{
		if ( TraceDynAnyHitExcludeHost( ro, rd, isDynamicSurface ? 3.5 : 0.5, maxT, hasLightPos, lightPos ) )
			return true;
		// Keep player capsule fallback only when live skinned player BVH isn't populated yet.
		if ( DynSkinNodeCount <= 0 )
			return RayHitsPlayerCapsule( ro, rd, maxT, isDynamicSurface );
		return false;
	}
	return RayHitsPlayerCapsule( ro, rd, maxT, isDynamicSurface );
}

float3 EvalDynamicLights( float3 pos, float3 origin, float3 normalWs, float3 viewDir, float roughness, bool traceShadows, bool checkDynShadows, bool isDynamicSurface, inout float outSpec )
{
	int count = clamp( DynamicLightCount, 0, 128 );
	if ( count <= 0 )
		return 0.0;

	float3 accum = 0.0;
	[loop]
	for ( int i = 0; i < count; i++ )
	{
		int baseIdx = i * 4;
		float4 v0 = g_DynamicLights[baseIdx + 0]; // pos.xyz, radius
		float4 v1 = g_DynamicLights[baseIdx + 1]; // linearRgb, flags (bit0=isSpot, bit1=castShadows)
		float4 v2 = g_DynamicLights[baseIdx + 2]; // spotDir.xyz (or atten0 in x for point), truncation
		float4 v3 = g_DynamicLights[baseIdx + 3]; // cosInner, cosOuter, atten1, atten2

		int flags = (int)( v1.w + 0.5 );
		bool isSpot = ( flags & 1 ) != 0;
		bool lightCastsShadows = ( flags & 2 ) != 0;

		float3 toLight = v0.xyz - pos;
		float dist = length( toLight );
		float radius = max( v0.w, 1.0 );
		if ( dist <= 0.001 || dist >= radius )
			continue;

		float3 lDir = toLight / dist;
		float ndotl = saturate( dot( normalWs, lDir ) );
		if ( ndotl <= 0.001 )
			continue;

		// Exact Borealis/Source 2 distance falloff (obsolete.slangh:CalculateDistanceFalloff) + constant attenuation.
		float distSq = max( dist * dist, 1.0 );
		float atten0 = isSpot ? 0.0 : max( v2.x, 0.0 );
		float denom = max( atten0 + dist * v3.z + distSq * v3.w, 1e-4 );
		float atten = saturate( 1.0 / denom - v2.w );

		if ( isSpot )
		{
			// Linear Borealis spotlight cone (matches light.slangh:312 instead of darkening the outer penumbra).
			float cosAng = dot( -lDir, normalize( v2.xyz ) );
			float cone = saturate( ( cosAng - v3.y ) / max( v3.x - v3.y, 0.005 ) );
			if ( cone <= 0.001 )
				continue;
			atten *= cone;
		}

		float lightPower = max( v1.r, max( v1.g, v1.b ) ) * atten;
		if ( lightPower <= 0.0005 )
			continue;

		// Skip shadow rays for lights contributing < 1.5% of already-accumulated direct lighting.
		// Exclude any small dynamic prop enclosing the light center so lamp bulbs/cages/housings never block their own light!
		bool worthShadow = traceShadows && lightCastsShadows && ( lightPower >= max( 0.002, Luma( accum ) * 0.015 ) );
		if ( worthShadow )
		{
			float pull = min( 6.0, dist * 0.2 );
			float rayMax = max( dist - pull, 0.5 );
			if ( TraceBvhAnyHitAlpha( origin, lDir, rayMax ) || ( checkDynShadows && IsDynamicShadowBlocked( origin, lDir, rayMax, isDynamicSurface, true, v0.xyz ) ) )
				continue;
		}

		float3 energy = v1.rgb * ( atten * DynamicLightScale );
		accum += energy * ndotl;
		if ( EnablePbrMaterials != 0 && SpecularStrength > 0.001 )
			outSpec += Luma( energy ) * EvalGgxSpec( normalWs, viewDir, lDir, roughness );
	}

	return SoftClampLuma( accum, 12.0 );
}

// Deterministic 12-ray BVH lighting probe right at the camera/viewmodel position (runs on 1 thread total!).
// Feeds true sun visibility, 3D bounce GI, sky openness, shadowed dynamic lights, and dominant light direction
// into the first-person hands & weapon so they match dark garages, doorways, flashlights, and daylight seamlessly.
void ComputeViewmodelProbe( float3 sunDir )
{
	float3 camFwd = normalize( g_vCameraDirWs.xyz );
	float3 vmPos = g_vCameraPositionWs;
	if ( TraceBvhAnyHitAlpha( g_vCameraPositionWs, camFwd, 20.0 ) )
	{
		Bvh::Hit fwdHit;
		uint fwdTri;
		if ( TraceBvhAlphaTested( g_vCameraPositionWs, camFwd, 20.0, fwdHit, fwdTri, false ) )
			vmPos = g_vCameraPositionWs + camFwd * max( fwdHit.Distance * 0.5, 1.0 );
		else
			vmPos = g_vCameraPositionWs + camFwd * 12.0;
	}
	else
		vmPos = g_vCameraPositionWs + camFwd * 12.0;

	float vmSunVis = TraceBvhAnyHitAlpha( vmPos, sunDir, 40000.0 ) ? 0.0 : 1.0;

	float3 giSum = 0.0;
	float skyHits = 0.0;
	float3 domDir = sunDir * ( vmSunVis * Luma( SunColor ) * 1.2 );
	float maxGiDist = max( GiMaxDist, 128.0 );

	static const int VM_RAYS = 12;
	[loop]
	for ( int i = 0; i < VM_RAYS; i++ )
	{
		float z = 1.0 - ( 2.0 * ( float( i ) + 0.5 ) / float( VM_RAYS ) );
		float r = sqrt( max( 0.0, 1.0 - z * z ) );
		float phi = float( i ) * SOFTRT_GOLDEN;
		float3 dir = float3( cos( phi ) * r, sin( phi ) * r, z );

		float3 rad = 0.0;
		Bvh::Hit hit;
		uint triIdx;
		if ( TraceBvhAlphaTested( vmPos, dir, maxGiDist, hit, triIdx, false ) )
		{
			float3 hitPos = vmPos + dir * hit.Distance;
			float3 hitN = SoftRtSmoothNormal( triIdx, hit.Barycentrics, hit.Normal );
			if ( dot( hitN, -dir ) < 0.0 )
				hitN = -hitN;
			float3 hAlbedo;
			float hR, hM, hAo, hE;
			float3 hNormalTs;
			SoftRtSampleLayeredMaterial( hit.Id, triIdx, hit.Barycentrics, EnableTexturedRefl != 0, EnablePbrMaterials != 0, hAlbedo, hR, hM, hAo, hE, hNormalTs );
			if ( EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 )
				hitN = SoftRtNormalTsToWs( triIdx, hitN, hNormalTs );

			float3 bounce = hAlbedo * float3( 0.02, 0.02, 0.025 );
			if ( hE > 0.01 )
				bounce += hAlbedo * ( hE * 2.2 );

			float hNdotL = saturate( dot( hitN, sunDir ) );
			if ( hNdotL > 0.01 )
			{
				if ( !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, sunDir, 10000.0 ) )
					bounce += hAlbedo * SunColor * ( hNdotL * 0.9 );
			}

			if ( DynamicLightCount > 0 )
			{
				float dummySpec = 0.0;
				float3 dynBounce = EvalDynamicLights( hitPos, hitPos + hitN * 1.5, hitN, -dir, hR, true, false, false, dummySpec ) * 0.65;
				bounce += hAlbedo * SoftClampLuma( dynBounce, 2.5 );
			}

			rad = SoftClampLuma( bounce, MaxBounceLuminance );
		}
		else
		{
			skyHits += 1.0;
			rad = SoftClampLuma( EvalSky( dir, sunDir ) * 0.9, MaxBounceLuminance );
		}

		giSum += rad;
		domDir += dir * ( Luma( rad ) * 0.75 );
	}

	float3 vmGi = giSum / float( VM_RAYS );
	float vmSkyVis = skyHits / float( VM_RAYS );

	float3 vmDyn = 0.0;
	int dlCount = clamp( DynamicLightCount, 0, 128 );
	[loop]
	for ( int i = 0; i < dlCount; i++ )
	{
		int baseIdx = i * 4;
		float4 v0 = g_DynamicLights[baseIdx + 0];
		float4 v1 = g_DynamicLights[baseIdx + 1];
		float4 v2 = g_DynamicLights[baseIdx + 2];
		float4 v3 = g_DynamicLights[baseIdx + 3];

		int flags = (int)( v1.w + 0.5 );
		bool isSpot = ( flags & 1 ) != 0;
		bool lightCastsShadows = ( flags & 2 ) != 0;

		float3 toLight = v0.xyz - vmPos;
		float dist = max( length( toLight ), 4.0 );
		float radius = max( v0.w, 1.0 );
		if ( dist >= radius )
			continue;

		float3 lDir = toLight / dist;
		float distSq = max( dist * dist, 16.0 );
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

		if ( max( v1.r, max( v1.g, v1.b ) ) * atten <= 0.0005 )
			continue;

		if ( lightCastsShadows )
		{
			float pull = min( 6.0, dist * 0.2 );
			if ( TraceBvhAnyHitAlpha( vmPos, lDir, max( dist - pull, 0.5 ) ) )
				continue;
		}

		float3 energy = v1.rgb * ( atten * DynamicLightScale );
		vmDyn += energy;
		domDir += lDir * Luma( energy );
	}
	vmDyn = SoftClampLuma( vmDyn, 4.0 );

	float domLen = length( domDir );
	float3 domN = domLen > 1e-4 ? ( domDir / domLen ) : sunDir;

	OutVmLight[uint2( 0, 0 )] = float4( vmSunVis, vmSkyVis, 0.0, 1.0 );
	OutVmLight[uint2( 1, 0 )] = float4( max( vmGi, 0.0 ), 1.0 );
	OutVmLight[uint2( 2, 0 )] = float4( max( vmDyn, 0.0 ), 1.0 );
	OutVmLight[uint2( 3, 0 )] = float4( domN, min( domLen, 8.0 ) );
}

// Reconstruct smooth world-space normal strictly inside the viewmodel overlay depth slice [0.99..1.0].
float3 SafeVmNormal( int2 px, int2 maxPx, float3 worldPos, float3 viewDir )
{
	if ( NormalsTextureIndex != -1 )
	{
		float4 gn = Normals::Load( px );
		if ( gn.a >= 0.5 && all( isfinite( gn.xy ) ) )
		{
			float3 n = DecodeOctahedral( gn.xy );
			if ( dot( n, viewDir ) < 0.0 )
				n = -n;
			return n;
		}
	}

	float3 dx = 0.0;
	int2 pL = int2( max( px.x - 1, 0 ), px.y );
	int2 pR = int2( min( px.x + 1, maxPx.x ), px.y );
	bool vL = g_tDepthChain.Load( int3( pL, 0 ) ).r > 0.99;
	bool vR = g_tDepthChain.Load( int3( pR, 0 ) ).r > 0.99;
	if ( vL && vR )
	{
		float3 d = Depth::GetWorldPosition( float2( pR ) + 0.5 ) - Depth::GetWorldPosition( float2( pL ) + 0.5 );
		if ( dot( d, d ) < 25.0 ) dx = d;
	}
	else if ( vL )
	{
		float3 d = worldPos - Depth::GetWorldPosition( float2( pL ) + 0.5 );
		if ( dot( d, d ) < 16.0 ) dx = d;
	}
	else if ( vR )
	{
		float3 d = Depth::GetWorldPosition( float2( pR ) + 0.5 ) - worldPos;
		if ( dot( d, d ) < 16.0 ) dx = d;
	}

	float3 dy = 0.0;
	int2 pU = int2( px.x, max( px.y - 1, 0 ) );
	int2 pD = int2( px.x, min( px.y + 1, maxPx.y ) );
	bool vU = g_tDepthChain.Load( int3( pU, 0 ) ).r > 0.99;
	bool vD = g_tDepthChain.Load( int3( pD, 0 ) ).r > 0.99;
	if ( vU && vD )
	{
		float3 d = Depth::GetWorldPosition( float2( pD ) + 0.5 ) - Depth::GetWorldPosition( float2( pU ) + 0.5 );
		if ( dot( d, d ) < 25.0 ) dy = d;
	}
	else if ( vU )
	{
		float3 d = worldPos - Depth::GetWorldPosition( float2( pU ) + 0.5 );
		if ( dot( d, d ) < 16.0 ) dy = d;
	}
	else if ( vD )
	{
		float3 d = Depth::GetWorldPosition( float2( pD ) + 0.5 ) - worldPos;
		if ( dot( d, d ) < 16.0 ) dy = d;
	}

	float3 n = cross( dy, dx );
	if ( dot( n, n ) < 1e-8 || !all( isfinite( n ) ) )
		return viewDir;
	n = normalize( n );
	if ( dot( n, viewDir ) < 0.0 )
		n = -n;
	return n;
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	// Run camera/viewmodel BVH lighting probe unconditionally before any sky/depth early-out.
	if ( id.x == 0 && id.y == 0 )
		ComputeViewmodelProbe( normalize( SunDirection ) );

	uint outW, outH;
	OutGi.GetDimensions( outW, outH );
	if ( id.x >= outW || id.y >= outH )
		return;

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	if ( dW == 0 || dH == 0 )
	{
		OutGi[id.xy] = 0.0;
		OutSun[id.xy] = 0.0;
		OutDirect[id.xy] = 0.0;
		OutNormal[id.xy] = float4( 0.0, 0.0, 1.0, 0.0 );
		OutMat[id.xy] = float4( 0.75, 0.0, 0.0, -1.0 );
		OutAlbedo[id.xy] = 0.0;
		OutShadowPenumbra[id.xy] = float4( 1.0, -1.0, -1.0, -1.0 );
		OutVmTrace[id.xy] = float4( 0.0, 0.0, 0.0, -1.0 );
		OutMoments[id.xy] = 0.0;
		return;
	}

	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( outW, outH );
	int2 maxPx = int2( dW, dH ) - 1;
	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), maxPx );
	float rawZ = g_tDepthChain.Load( int3( px, 0 ) ).r;

	if ( rawZ <= 0.0 )
	{
		OutGi[id.xy] = 0.0;
		OutSun[id.xy] = 0.0;
		OutDirect[id.xy] = 0.0;
		OutNormal[id.xy] = float4( 0.0, 0.0, 1.0, 0.0 );
		OutMat[id.xy] = float4( 0.75, 0.0, 0.0, -1.0 );
		OutAlbedo[id.xy] = 0.0;
		OutShadowPenumbra[id.xy] = float4( 1.0, -1.0, -1.0, -1.0 );
		OutVmTrace[id.xy] = float4( 0.0, 0.0, 0.0, -1.0 );
		OutMoments[id.xy] = 0.0;
		return;
	}

	// Per-pixel world-space viewmodel ray tracing (0.99-1.0 overlay depth slice):
	// Writes zero/sentinel into world buffers so zero halos bleed onto walls behind the gun,
	// while tracing real per-pixel 4-tap soft BVH sun shadows + shadowed dynamic lights into OutVmTrace
	// so shadows & lamps sweep cleanly across fingers, wrists, and weapon geometry!
	if ( rawZ > 0.99 )
	{
		OutGi[id.xy] = 0.0;
		OutSun[id.xy] = 0.0;
		OutDirect[id.xy] = 0.0;
		OutNormal[id.xy] = float4( 0.0, 0.0, 1.0, 0.0 );
		OutMat[id.xy] = float4( 0.75, 0.0, 0.0, -1.0 );
		OutAlbedo[id.xy] = 0.0;
		OutShadowPenumbra[id.xy] = float4( 1.0, -1.0, -1.0, -1.0 );
		OutMoments[id.xy] = 0.0;

		float3 vmPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
		float3 vmToCam = g_vCameraPositionWs - vmPos;
		float vmDist = length( vmToCam );
		float3 vmViewDir = vmDist > 1e-4 ? ( vmToCam / vmDist ) : -normalize( g_vCameraDirWs.xyz );
		if ( !all( isfinite( vmPos ) ) || vmDist < 1.0 || vmDist > 90.0 )
		{
			vmDist = clamp( all( isfinite( vmPos ) ) ? vmDist : 18.0, 8.0, 40.0 );
			vmPos = g_vCameraPositionWs - vmViewDir * vmDist;
		}

		// Clamp trace origin behind any close wall so peeking right into geometry doesn't start inside the wall.
		float3 vmOrigin = vmPos;
		float3 vmN = SafeVmNormal( px, maxPx, vmPos, vmViewDir );
		if ( TraceBvhAnyHitAlpha( g_vCameraPositionWs, -vmViewDir, vmDist ) )
		{
			Bvh::Hit wh;
			uint wTri;
			if ( TraceBvhAlphaTested( g_vCameraPositionWs, -vmViewDir, vmDist, wh, wTri, false ) )
				vmOrigin = g_vCameraPositionWs - vmViewDir * max( wh.Distance - 1.5, 1.0 );
		}
		else
		{
			vmOrigin = vmPos + vmN * 0.6;
		}

		float3 vmSunDir = normalize( SunDirection );
		float3 st, sb;
		BuildBasis( vmSunDir, st, sb );
		// Ordered 2x2 Bayer angle offsets (8 evenly-spaced angles per 2x2 block) paired with 3x3 depth-aware
		// gather in softrt.shader gives a grain-free soft sweeping penumbra at only 2 rays/px!
		float diskR = max( SunRadius, 0.014 );
		int bayer = int( ( id.x & 1u ) + ( ( id.y & 1u ) << 1u ) );
		float rot = float( bayer ) * ( SOFTRT_PI * 0.25 );
		float vmSunVis = 0.0;
		[unroll]
		for ( int si = 0; si < 2; si++ )
		{
			float ang = rot + float( si ) * SOFTRT_PI;
			float3 sr = normalize( vmSunDir + ( st * cos( ang ) + sb * sin( ang ) ) * diskR );
			if ( !TraceBvhAnyHitAlpha( vmOrigin, sr, 40000.0 ) )
				vmSunVis += 0.5;
		}

		float vmNdotL = saturate( dot( vmN, vmSunDir ) );
		float vmSpec = 0.0;
		// Check static BVH shadows for dynamic lights (skip player capsule/self-body so hands never self-shadow).
		float3 vmDyn = EvalDynamicLights( vmOrigin, vmOrigin, vmN, vmViewDir, 0.45, true, false, true, vmSpec );
		vmDyn = SoftClampLuma( vmDyn * 0.72, 2.4 );

		// Balanced per-pixel direct sun + dynamic lights + subtle terminator SSS wrap (never blows out skin outside!).
		float3 vmDirect = SunColor * ( vmSunVis * lerp( 0.05, 0.66, vmNdotL ) ) + vmDyn;
		if ( EnableSSS != 0 && SssStrength > 0.001 && vmNdotL > 0.0 && vmNdotL < 0.65 )
		{
			float vmTerm = saturate( 1.0 - abs( vmNdotL - 0.22 ) * 3.0 );
			vmDirect += SunColor * float3( 1.0, 0.36, 0.20 ) * ( vmSunVis * vmTerm * SssStrength * 0.08 );
		}
		vmDirect += float3( 0.95, 0.95, 0.95 ) * min( vmSpec * SpecularStrength * 0.14, 0.45 );

		OutVmTrace[id.xy] = float4( max( vmDirect, 0.0 ), vmSunVis );
		return;
	}

	OutVmTrace[id.xy] = float4( 0.0, 0.0, 0.0, -1.0 );

	float3 worldPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
	float linDepth = Depth::Linearize( Depth::Normalize( rawZ ), float2( px ) + 0.5 );
	float3 toCam = g_vCameraPositionWs - worldPos;
	float camDist = max( length( toCam ), 1e-4 );
	float3 viewDir = toCam / camDist;
	float3 sunDir = normalize( SunDirection );

	// Single alpha-tested primary BVH trace feeds normal, per-texel PBR properties, AND reflection shader.
	// Use a tight match threshold for thin foliage cards (and reject mismatched normals) so low-LOD bush/tree cards
	// sitting near walls never project giant glowing triangular SSS/shadow decals onto solid bricks behind them!
	Bvh::Hit pHit;
	uint pTriIdx = 0;
	bool hasBvhHit = TraceBvhAlphaTested( g_vCameraPositionWs, -viewDir, camDist * 1.08 + 24.0, pHit, pTriIdx, false );
	bool hitIsFoliage = hasBvhHit && SoftRtIsFoliage( pHit.Id );
	float matchTol = hitIsFoliage ? 2.5 : max( 16.0, camDist * 0.06 );
	bool matched = hasBvhHit && abs( pHit.Distance - camDist ) <= matchTol;
	// Prevent lower edges of dynamic props/characters resting on static floors or near walls
	// (where pHit.Distance - camDist <= matchTol) from snapping onto the static surface behind them.
	bool isDynHit = false;
	bool dynAllowMat = false;
	uint dynMatId = 0;
	float2 dynBary = 0.0;
	BvhTriUv dynUv = (BvhTriUv)0;
	float3 dynTint = float3( 1.0, 1.0, 1.0 );
	if ( HasDynScene != 0 && ( !hasBvhHit || pHit.Distance > camDist + 0.05 ) )
	{
		float dynPad = max( 4.0, camDist * 0.02 );
		float dynMinT = max( camDist - dynPad, 0.5 );
		float dynMaxT = hasBvhHit ? min( pHit.Distance - 0.05, camDist + dynPad ) : ( camDist + dynPad );
		if ( dynMaxT > dynMinT && TraceDynClosestHit( g_vCameraPositionWs, -viewDir, dynMinT, dynMaxT, dynMatId, dynBary, dynUv, dynTint, dynAllowMat ) )
		{
			isDynHit = true;
			matched = false;
		}
	}
	if ( matched && hitIsFoliage && pHit.Distance < camDist - 1.0 && NormalsTextureIndex != -1 )
	{
		float4 gnCheck = Normals::Load( px );
		if ( gnCheck.a >= 0.5 && all( isfinite( gnCheck.xy ) ) )
		{
			float3 rN = DecodeOctahedral( gnCheck.xy );
			if ( abs( dot( pHit.Normal, rN ) ) < 0.55 )
				matched = false;
		}
	}
	bool isFoliage = matched && hitIsFoliage;

	float3 triAlbedo = float3( 0.30, 0.29, 0.27 );
	float pRough = 0.75;
	float pMetal = 0.0;
	float pAo = 1.0;
	float pEmissive = 0.0;
	float3 pNormalTs = float3( 0.0, 0.0, 1.0 );
	if ( isDynHit && dynAllowMat )
	{
		float dynR, dynM, dynE;
		SampleDynMaterial( dynMatId, dynBary, dynUv, dynTint, triAlbedo, dynR, dynM, dynE );
		// Recover albedo/metalness for external metallic props without forcing noisy mirror reflections or unmasked emission.
		pMetal = dynM;
		pRough = 0.75;
		pEmissive = 0.0;
	}
	else if ( matched )
	{
		// Primary sample at the SMOOTH geometric surface: every half-res buffer must stay band-limited
		// to smooth lighting (per-texel relief is re-evaluated per FULL-RES pixel in the composite —
		// half-res relief was the pixelation: crisp normals inside 756x418 buffers magnify to 2x2 blocks).
		SoftRtSampleLayeredMaterial( pHit.Id, pTriIdx, pHit.Barycentrics, EnableTexturedRefl != 0, EnablePbrMaterials != 0, triAlbedo, pRough, pMetal, pAo, pEmissive, pNormalTs );
		pRough = clamp( pRough * RoughnessScale, 0.04, 0.98 );
	}

	if ( DebugPrimaryBvh != 0 )
	{
		if ( hasBvhHit )
		{
			float3 dbgAlbedo;
			float dbgR, dbgM, dbgAo, dbgE;
			float3 dbgNormalTs;
			SoftRtSampleLayeredMaterial( pHit.Id, pTriIdx, pHit.Barycentrics, EnableTexturedRefl != 0, EnablePbrMaterials != 0, dbgAlbedo, dbgR, dbgM, dbgAo, dbgE, dbgNormalTs );
			float3 pN = SoftRtSmoothNormal( pTriIdx, pHit.Barycentrics, pHit.Normal );
			if ( dot( pN, viewDir ) < 0.0 )
				pN = -pN;
			if ( EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 )
				pN = SoftRtNormalTsToWs( pTriIdx, pN, dbgNormalTs );
			OutGi[id.xy] = float4( dbgAlbedo, 1.0 );
			OutSun[id.xy] = float4( 1.0, saturate( dot( pN, sunDir ) ), linDepth, 0.0 );
			OutNormal[id.xy] = float4( pN, linDepth );
			OutMat[id.xy] = float4( clamp( dbgR * RoughnessScale, 0.04, 0.98 ), dbgM, dbgE, 1.0 );
			OutAlbedo[id.xy] = float4( dbgAlbedo, 1.0 );
		}
		else
		{
			OutGi[id.xy] = float4( 1.0, 0.0, 1.0, 0.0 );
			OutSun[id.xy] = float4( 1.0, 0.0, linDepth, 0.0 );
			OutNormal[id.xy] = float4( viewDir, linDepth );
			OutMat[id.xy] = float4( 0.75, 0.0, 0.0, 0.0 );
			OutAlbedo[id.xy] = 0.0;
		}
		OutShadowPenumbra[id.xy] = float4( 1.0, -1.0, -1.0, -1.0 );
		OutDirect[id.xy] = 0.0;
		OutMoments[id.xy] = float4( 0.0, 0.0, 1.0, 0.0 );
		return;
	}

	float3 normalWs;
	float bias;
	float waterT;
	float3 waterPos;
	float waveZ;
	// 1. Opaque WaterBody meshes write their displaced 3D wave crests/troughs into DepthChain (not in BVH).
	//    Detecting them directly via the wave-height band eliminates wave-crest contour rings & comb striping!
	bool inWaveBand = PointInWaterWaveBand( worldPos, waveZ );
	bool isWaveWater = false;
	if ( inWaveBand && ( !hasBvhHit || pHit.Distance > camDist + 4.0 ) )
	{
		float3 waveN = SafeNormal( px, maxPx, viewDir );
		isWaveWater = waveN.z > 0.55;
	}
	// 2. Fallback camera-ray plane intersection for translucent water that skips DepthChain.
	bool isPlaneWater = !isWaveWater && IntersectWaterPlane( g_vCameraPositionWs, -viewDir, camDist, waterT, waterPos );
	bool isWater = isWaveWater || isPlaneWater;
	float waterDepth = isWaveWater
		? ( hasBvhHit ? max( 0.0, pHit.Distance - camDist ) : 48.0 )
		: ( isPlaneWater ? max( 0.0, camDist - waterT ) : 0.0 );
	// Classify genuine dynamic meshes as live dynamic BVH hits or pixels sitting IN FRONT of the static BVH.
	// A mismatched static wall sitting BEHIND a thin LOD1 bush card stays matKind = 1.0 so it never flips into
	// bright washed-out wrapped dynamic lighting (the giant triangular decal bands behind bushes)!
	bool isDynamicSurface = isDynHit || !hasBvhHit || pHit.Distance > camDist + max( 16.0, camDist * 0.06 );
	float matKind = isWater ? ( 2.0 + saturate( waterDepth / 20.0 ) ) : ( isDynamicSurface ? 0.0 : 1.0 );
	if ( isWater )
	{
		if ( isPlaneWater )
		{
			worldPos = waterPos;
			camDist = waterT;
			linDepth = max( dot( waterPos - g_vCameraPositionWs, g_vCameraDirWs.xyz ), 1.0 );
		}
		normalWs = WaterRippleNormal( worldPos, WaterTime );
		pRough = 0.03;
		pMetal = 0.0;
		pEmissive = 0.0;
		bias = 1.5;
	}
	else if ( matched )
	{
		worldPos = g_vCameraPositionWs - viewDir * pHit.Distance;
		// Smooth barycentric vertex normal: curved displacements/props shade & bias like the rasterizer sees them!
		normalWs = SoftRtSmoothNormal( pTriIdx, pHit.Barycentrics, pHit.Normal );
		if ( dot( normalWs, viewDir ) < 0.0 )
			normalWs = -normalWs;
		camDist = pHit.Distance;
		// Keep bias tight on indoor beams/girders so GI/shadow rays never poke through thin steel ribs into the sky.
		bias = max( 0.60, min( camDist * 0.0012, 1.5 ) );
	}
	else
	{
		normalWs = SafeNormal( px, maxPx, viewDir );
		bias = max( 0.75, min( camDist * 0.0015, 1.6 ) );
	}

	// Per-texel textured shading normal stays ONLY for the GI ray chain (inherited below); all
	// primary OUT buffers shade with the smooth geometric normal so the composite's full-res relief
	// reconstruction is the sole source of per-texel detail (no half-res lattice in any output).
	float3 shadingN = normalWs;
	if ( !isWater && matched && EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 )
		shadingN = SoftRtNormalTsToWs( pTriIdx, normalWs, pNormalTs );

	float3 origin = worldPos + normalWs * bias;

	uint seed = uint( FramePhase * 1024.0 );
	float frameIdx = FramePhase * 64.0;
	// Blue-noise-like IGN prevents white-noise clumping in soft sun shadows & short-range RTAO.
	float rndA = Ign( id.xy, frameIdx );
	float rndB = Ign( id.xy + uint2( 17u, 31u ), frameIdx + 11.0 );
	float rndC = Ign( id.xy + uint2( 47u, 13u ), frameIdx + 23.0 );

	// 1. Real alpha-tested BVH contact-hardening directional sun shadow ray + player capsule shadow + two-sided foliage scatter + GGX spec
	float sunVis = 0.0;
	float specAccum = 0.0;
	float blockerDist = 40000.0;
	bool sunBlocked = false;
	// Smooth geometric NdotL here — the composite re-evaluates the textured NdotL per full-res pixel.
	float ndotl = saturate( dot( normalWs, sunDir ) );
	float folDot = isFoliage ? saturate( abs( dot( normalWs, sunDir ) ) * 0.55 + 0.25 ) : 0.0;
	if ( ndotl > 0.001 || isFoliage )
	{
		float3 st, sb;
		BuildBasis( sunDir, st, sb );
		float r = sqrt( rndC ) * max( SunRadius, 0.0 );
		float phi = rndA * ( 2.0 * SOFTRT_PI );
		float3 sunRay = normalize( sunDir + ( st * cos( phi ) + sb * sin( phi ) ) * r );

		if ( EnableDynamicShadows != 0 && HasDynScene != 0 )
		{
			if ( TraceDynClosestDist( origin, sunRay, matKind < 0.5 ? 3.5 : 0.5, blockerDist ) )
				sunBlocked = true;
			else if ( DynSkinNodeCount <= 0 && RayHitsPlayerCapsule( origin, sunRay, 40000.0, matKind < 0.5 ) )
			{
				blockerDist = min( blockerDist, 28.0 );
				sunBlocked = true;
			}
		}
		else if ( RayHitsPlayerCapsule( origin, sunRay, 40000.0, matKind < 0.5 ) )
		{
			blockerDist = min( blockerDist, 28.0 );
			sunBlocked = true;
		}

		Bvh::Hit shHit;
		uint shTri;
		if ( TraceBvhAlphaTested( origin, sunRay, blockerDist, shHit, shTri, false ) )
		{
			blockerDist = min( blockerDist, shHit.Distance );
			sunBlocked = true;
		}

		sunVis = sunBlocked ? ( isFoliage ? 0.22 : 0.0 ) : 1.0;
		if ( isFoliage )
			ndotl = max( ndotl, folDot );
		if ( !sunBlocked && ( isWater || ( EnablePbrMaterials != 0 && SpecularStrength > 0.001 ) ) )
			specAccum += Luma( SunColor ) * EvalGgxSpec( shadingN, viewDir, sunDir, pRough );
	}
	float penumbra = ( sunBlocked && ContactHardening != 0 )
		? saturate( ( blockerDist - 4.0 ) / max( 260.0 / max( SunRadius / 0.02, 0.25 ), 24.0 ) )
		: 1.0;

	// 2. Real BVH ray-traced dynamic lights (flashlight, physgun, muzzle flashes, lamps) + GGX specular
	float3 directDyn = EvalDynamicLights( worldPos, origin, shadingN, viewDir, pRough, true, true, matKind < 0.5, specAccum );

	// 2b. Subsurface scattering (SSS): backlit chlorophyll sun transmission on foliage/grass/leaves
	//     and subtle warm translucent wrap on dynamic skin/characters.
	if ( EnableSSS != 0 && SssStrength > 0.001 && !isWater )
	{
		if ( isFoliage )
		{
			float backDot = pow( saturate( dot( viewDir, -sunDir ) ), 2.5 );
			float sssWrap = saturate( backDot * 0.90 + saturate( dot( -shadingN, sunDir ) ) * 0.35 + 0.10 );
			if ( sssWrap > 0.01 )
			{
				bool sssBlocked = TraceBvhAnyHitAlpha( worldPos + sunDir * 6.0, sunDir, 40000.0 );
				if ( !sssBlocked )
					directDyn += SunColor * float3( 1.05, 1.25, 0.42 ) * ( sssWrap * SssStrength * 0.60 );
			}
		}
		else if ( matKind < 0.5 && ndotl > 0.0 && ndotl < 0.65 )
		{
			float term = saturate( 1.0 - abs( ndotl - 0.22 ) * 3.0 );
			directDyn += SunColor * float3( 1.0, 0.36, 0.20 ) * ( term * sunVis * SssStrength * 0.14 );
		}
	}

	// Apply per-texel material AO to specular highlights for grounded micro-crevice shading.
	if ( !isWater && matched )
		specAccum *= lerp( 0.35, 1.0, pAo );

	// 2c. Real short-range Ray-Traced Ambient Occlusion (RTAO) across static alpha-tested BVH + live dynamic meshes!
	float rtao = 1.0;
	if ( EnableRTAO != 0 && !isWater && camDist < 3500.0 )
	{
		int aoCount = camDist > 1200.0 ? 1 : clamp( AoRays, 1, 4 );
		float aoRad = max( AoRadius, 12.0 );
		float3 at, ab;
		BuildBasis( normalWs, at, ab );
		float aoBasePhi = rndC * ( 2.0 * SOFTRT_PI );
		float aoSum = 0.0;

		[loop]
		for ( int ai = 0; ai < aoCount; ai++ )
		{
			float au = ( float( ai ) + Ign( id.xy + uint2( uint( ai ) * 19u, uint( ai ) * 7u ), frameIdx + 37.0 + float( ai ) * 13.0 ) ) / float( aoCount );
			float aphi = aoBasePhi + float( ai ) * SOFTRT_GOLDEN;
			float asinT = sqrt( saturate( au ) );
			float acosT = sqrt( saturate( 1.0 - au ) );
			float3 adir = normalize( at * ( cos( aphi ) * asinT ) + ab * ( sin( aphi ) * asinT ) + normalWs * acosT );

			float bestAoT = aoRad;
			Bvh::Hit aoHit;
			uint aoTri;
			if ( TraceBvhAlphaTested( origin, adir, bestAoT, aoHit, aoTri, false ) )
				bestAoT = min( bestAoT, aoHit.Distance );
			if ( EnableDynamicShadows != 0 && HasDynScene != 0 )
				TraceDynClosestDist( origin, adir, matKind < 0.5 ? 2.5 : 0.5, bestAoT );
			else if ( matKind >= 0.5 && RayHitsPlayerCapsule( origin, adir, bestAoT, false ) )
				bestAoT = min( bestAoT, aoRad * 0.4 );

			float normT = saturate( bestAoT / aoRad );
			aoSum += smoothstep( 0.0, 1.0, normT );
		}

		rtao = aoSum / float( aoCount );
		if ( matched )
			rtao *= lerp( 0.65, 1.0, pAo );
	}

	// 3. Real BVH multi-bounce cosine-weighted hemisphere GI + sky visibility (skipped when ReSTIR GI handles Pass 1b/1c!)
	float3 giAccum = 0.0;
	float skyVis = 0.0;
	if ( EnableReSTIR == 0 )
	{
		int rays = clamp( GiRays, 1, 16 );
		int bounces = clamp( GiBounces, 1, 4 );
		float3 t, b;
		BuildBasis( normalWs, t, b );
		float basePhi = rndA * ( 2.0 * SOFTRT_PI );
		float maxGiDist = max( GiMaxDist, 128.0 );

		[loop]
		for ( int i = 0; i < rays; i++ )
		{
			float u = ( float( i ) + rndB ) / float( rays );
			float phi = basePhi + float( i ) * SOFTRT_GOLDEN;
			float sinTheta = sqrt( saturate( u ) );
			float cosTheta = sqrt( saturate( 1.0 - u ) );
			float3 curDir = normalize( t * ( cos( phi ) * sinTheta ) + b * ( sin( phi ) * sinTheta ) + normalWs * cosTheta );
			float3 curOrigin = origin;
			float3 throughput = 1.0;
			float3 pathRad = 0.0;

			[loop]
			for ( int bi = 0; bi < bounces; bi++ )
			{
				Bvh::Hit hit;
				uint hitTriIdx;
				if ( TraceBvhAlphaTested( curOrigin, curDir, maxGiDist, hit, hitTriIdx, false ) )
				{
					float3 hitPos = curOrigin + curDir * hit.Distance;
					float3 hitN = SoftRtSmoothNormal( hitTriIdx, hit.Barycentrics, hit.Normal );
					if ( dot( hitN, -curDir ) < 0.0 )
						hitN = -hitN;

					float3 hitAlbedo;
					float hitR, hitM, hitAo, hitE;
					float3 hitNormalTs;
					SoftRtSampleLayeredMaterial( hit.Id, hitTriIdx, hit.Barycentrics, EnableTexturedRefl != 0, EnablePbrMaterials != 0, hitAlbedo, hitR, hitM, hitAo, hitE, hitNormalTs );
					if ( EnableTexturedRefl != 0 && HasBvhNormalAtlas != 0 )
						hitN = SoftRtNormalTsToWsGi( hitTriIdx, hitN, hitNormalTs );
					hitR = clamp( hitR * RoughnessScale, 0.04, 0.98 );

					float hitNdotL = saturate( dot( hitN, sunDir ) );
					float3 bounce = 0.0;
					if ( hitE > 0.01 )
						bounce += hitAlbedo * ( hitE * 2.2 );

					if ( hitNdotL > 0.01 && !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, sunDir, 10000.0 ) )
						bounce += hitAlbedo * SunColor * ( hitNdotL * ( bi == 0 ? 0.85 : 0.32 ) );

					if ( DynamicLightCount > 0 && bi < 2 )
					{
						float dummySpec = 0.0;
						float3 dynBounce = EvalDynamicLights( hitPos, hitPos + hitN * 1.5, hitN, -curDir, hitR, true, false, false, dummySpec ) * ( bi == 0 ? 0.4 : 0.22 );
						bounce += hitAlbedo * SoftClampLuma( dynBounce, 0.85 );
					}

					if ( bi == bounces - 1 )
					{
						// Gate the sky-ambient bounce terminator by an actual sky-openness ray (mirrors softrt_bvh_refl_cs)
						// so fully-enclosed interiors never glow with unconditional horizon-tinted ambient!
						float3 skyRayDir = normalize( hitN * 0.35 + float3( 0.0, 0.0, 1.0 ) );
						if ( !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, skyRayDir, 1500.0 ) )
							bounce += hitAlbedo * lerp( SkyHorizon, SkyZenith, 0.5 ) * ( bi == 0 ? 0.25 : 0.16 );
					}

					float bCap = bi == 0 ? MaxBounceLuminance : max( MaxBounceLuminance * 0.65, 0.25 );
					pathRad += throughput * SoftClampLuma( bounce, bCap );
					throughput *= hitAlbedo * lerp( 0.65, 0.30, hitM );
					if ( bi == bounces - 1 || max( throughput.r, max( throughput.g, throughput.b ) ) < 0.04 )
						break;

					float br1 = Hash01( id.xy, seed + 503u + uint( i * 17 + bi ) * 97u );
					float br2 = Hash01( id.xy, seed + 709u + uint( i * 29 + bi ) * 131u );
					float3 bt, bb;
					BuildBasis( hitN, bt, bb );
					float bphi = br1 * ( 2.0 * SOFTRT_PI );
					float bsin = sqrt( saturate( br2 ) );
					float bcos = sqrt( saturate( 1.0 - br2 ) );
					curDir = normalize( bt * ( cos( bphi ) * bsin ) + bb * ( sin( bphi ) * bsin ) + hitN * bcos );
					curOrigin = hitPos + hitN * 1.5;
				}
				else
				{
					if ( bi == 0 )
						skyVis += 1.0;
					pathRad += throughput * SoftClampLuma( EvalSky( curDir, sunDir ) * 0.9, MaxBounceLuminance );
					break;
				}
			}

			giAccum += SoftClampLuma( pathRad, MaxBounceLuminance );
		}

		giAccum /= float( rays );
		skyVis /= float( rays );
	}

	float4 giNow = float4( giAccum, skyVis );
	float4 sunNow = float4( sunVis, ndotl, linDepth, specAccum * SpecularStrength );
	float4 directNow = float4( directDyn, rtao );

	// 4. SVGF temporal accumulation with history length ramp & luminance moments (variance = m2 - m1^2).
	float giLum = Luma( giNow.rgb );
	float dynLum = Luma( directNow.rgb );
	float m1 = giLum;
	float m2 = giLum * giLum;
	float histLen = 1.0;

	if ( UseTemporal != 0 )
	{
		// ReprojectFromLastFrameSs returns screen-pixel coords [0..ViewportSize] (RenderView.cs:FillViewportConstants), NOT NDC!
		float3 prevSs = ReprojectFromLastFrameSs( worldPos );
		float2 prevUv = prevSs.xy * g_vInvViewportSize;
		if ( all( isfinite( prevUv ) ) && all( prevUv >= 0.0 ) && all( prevUv <= 1.0 ) && prevSs.z >= 0.0 && prevSs.z <= 1.0 )
		{
			int2 pCoord = clamp( int2( prevUv * float2( outW, outH ) ), int2( 0, 0 ), int2( outW, outH ) - 1 );
			float4 pNorm = PrevNormal.Load( int3( pCoord, 0 ) );
			if ( pNorm.w > 0.0 && dot( pNorm.xyz, normalWs ) > 0.85 && abs( pNorm.w - linDepth ) <= max( 8.0, linDepth * 0.12 ) )
			{
				float4 pGi = PrevGi.SampleLevel( g_sBilinearClamp, prevUv, 0 );
				float4 pSun = PrevSun.SampleLevel( g_sBilinearClamp, prevUv, 0 );
				float4 pDirect = PrevDirect.SampleLevel( g_sBilinearClamp, prevUv, 0 );
				float4 pMom = PrevMoments.SampleLevel( g_sBilinearClamp, prevUv, 0 );

				histLen = min( pMom.z + 1.0, 32.0 );
				float aGi = max( clamp( TemporalAlpha, 0.04, 1.0 ), 1.0 / histLen );
				float aMom = max( 0.2, 1.0 / histLen );

				// Fast reaction when dynamic lights flip sharply (prevents flashlight ghost trails).
					// Compare the raw sample against the ACCUMULATED history luma, not last frame's raw
					// sample: in dark scenes two raw 2-spp samples differ by noise alone, which re-triggered
					// the fast path every frame -> direct light never accumulated -> permanent half-res
					// noise blocks (the "severe pixelation in dark interiors" report).
					float histLum = Luma( pDirect.rgb );
					float dynDelta = abs( dynLum - histLum ) / max( max( dynLum, histLum ), 0.25 );
					dynDelta = abs( dynLum - histLum ) < 0.06 ? 0.0 : dynDelta; // dead-band: dark noise is not a jump
					float aDir = dynDelta > 0.30 ? clamp( lerp( 0.35, 0.90, saturate( dynDelta ) ), 0.25, 1.0 ) : max( 0.12, 1.0 / histLen );

				giNow = lerp( pGi, giNow, aGi );
				float sunBlend = ( sunBlocked && ContactHardening != 0 ) ? lerp( 0.28, 0.08, penumbra ) : clamp( aGi, 0.06, 0.16 );
				sunNow.r = lerp( pSun.r, sunNow.r, sunBlend );
				sunNow.a = lerp( pSun.a, sunNow.a, 0.35 );
				directNow.rgb = lerp( pDirect.rgb, directNow.rgb, aDir );
				directNow.a = lerp( pDirect.a, directNow.a, max( 0.06, 1.0 / histLen ) );

				float blendLum = Luma( giNow.rgb );
				m1 = lerp( pMom.x, blendLum, aMom );
				m2 = lerp( pMom.y, blendLum * blendLum, aMom );
			}
		}
	}

	if ( EnableReSTIR == 0 )
	{
		OutGi[id.xy] = giNow;
		OutMoments[id.xy] = float4( m1, m2, histLen, dynLum );
	}
	OutSun[id.xy] = sunNow;
	OutDirect[id.xy] = directNow;
	OutNormal[id.xy] = float4( normalWs, linDepth );
	OutMat[id.xy] = float4( pRough, pMetal, pEmissive, matKind );
	OutAlbedo[id.xy] = ( matched || ( isDynHit && dynAllowMat ) ) ? float4( triAlbedo, 1.0 ) : 0.0;
	// g/z/a = surface identity for the composite's FULL-RES relief pass, split to fit RGBA16F:
	// g = atlas material slot (<= ~500, exact in half-float), z = triIdx >> 10, a = triIdx & 1023.
	// (The raw triIdx would overflow half-float's 65504 max on 852k-tri maps -> inf -> relief never fires!)
	// -1 sentinels = no relief (dynamic props, water, sky, LOD-mismatch pixels).
	float relHi = -1.0, relLo = -1.0, relMid = -1.0;
	if ( matched && !isWater )
	{
		relHi = (float)( pTriIdx >> 10 );
		relLo = (float)( pTriIdx & 1023u );
		relMid = (float)pHit.Id;
	}
	OutShadowPenumbra[id.xy] = float4( penumbra, relMid, relHi, relLo );
}
