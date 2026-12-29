// SoftRT ReSTIR GI — Pass A (Candidate + Temporal Reservoir Reuse):
// Generates 1 cosine-weighted hemisphere bounce sample per GI pixel, merges with the
// reprojected previous-frame reservoir using Jacobian solid-angle correction, and stores the
// temporal reservoir without feedback bias (spatial reuse runs separately).
//
// EXPERIMENTAL REWRITE: this pass now dispatches at the independent GI resolution
// (GiResolutionScale, default quarter-res) instead of sharing the half-res trace resolution.
// The half-res trace outputs (InNormal/InMat/InDirect) and the half-res normal history
// (PrevNormal) are sampled through UV mapping, so this shader no longer assumes the dispatch
// grid matches their dimensions. GI BVH rays drop 4x-16x; sun/shadow/reflection detail is
// untouched at half-res; the SVGF denoiser + full-res composite reconstruct the surface.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT ReSTIR GI temporal reservoir";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"
#include "sbox/classes/bvh.slangh"
#include "softrt_bvh_common.slangh"
#include "softrt_sky_common.slangh"

StructuredBuffer<float4> g_DynamicLights < Attribute( "DynamicLights" ); >;
StructuredBuffer<float4> g_EmissiveLights < Attribute( "EmissiveLights" ); >;
StructuredBuffer<float4> g_ParticleLights < Attribute( "ParticleLights" ); >;
StructuredBuffer<float4> g_BeamSegments < Attribute( "BeamSegments" ); >;
RWStructuredBuffer<uint> g_Sharc < Attribute( "SharcCache" ); >; // 65536 * 5 uints: key, rSum*256, gSum*256, bSum*256, count

Texture2D<float4> InNormal < Attribute( "InNormal" ); >;   // half-res (UV-sampled)
Texture2D<float4> InMat < Attribute( "InMat" ); >;        // half-res (UV-sampled)
Texture2D<float4> InDirect < Attribute( "InDirect" ); >;  // half-res (UV-sampled)

Texture2D<float4> PrevNormal < Attribute( "PrevNormal" ); >;    // half-res (UV-sampled)
Texture2D<float4> PrevResPos < Attribute( "PrevResPos" ); >;    // GI-res history (Load)
Texture2D<float4> PrevResRad < Attribute( "PrevResRad" ); >;    // GI-res history (Load)
Texture2D<float4> PrevResNorm < Attribute( "PrevResNorm" ); >;  // GI-res history (Load)
Texture2D<float4> PrevMoments < Attribute( "PrevMoments" ); >;  // GI-res history (Load)

RWTexture2D<float4> OutResPos < Attribute( "OutResPos" ); >;   // xyz=hitPos (or sky dir), w=M
RWTexture2D<float4> OutResRad < Attribute( "OutResRad" ); >;   // rgb=radiance, a=W
RWTexture2D<float4> OutResNorm < Attribute( "OutResNorm" ); >; // xyz=hitNorm (or sky dir), w=isSky
RWTexture2D<float4> OutReproj < Attribute( "OutReproj" ); >;   // xy=prevUv, z=valid, w=prevSkyVis

float3 SunDirection < Attribute( "SunDirection" ); Default3( 0.45, 0.35, 0.82 ); >;
float3 SunColor < Attribute( "SunColor" ); Default3( 2.8, 2.6, 2.25 ); >;
float3 SkyZenith < Attribute( "SkyZenith" ); Default3( 0.34, 0.56, 0.90 ); >;
float3 SkyHorizon < Attribute( "SkyHorizon" ); Default3( 0.68, 0.74, 0.82 ); >;
int SkyOverride < Attribute( "SkyOverride" ); Default( 0 ); >;
float SkyCloudiness < Attribute( "SkyCloudiness" ); Default( 0.35 ); >;
float SkyStars < Attribute( "SkyStars" ); Default( 0.0 ); >;
float SkyTime < Attribute( "SkyTime" ); Default( 0.0 ); >;
float GiMaxDist < Attribute( "GiMaxDist" ); Default( 2560.0 ); >;
int GiBounces < Attribute( "GiBounces" ); Default( 1 ); >;
float MaxBounceLuminance < Attribute( "MaxBounceLuminance" ); Default( 3.5 ); >;
float FramePhase < Attribute( "FramePhase" ); Default( 0.0 ); >;
int DynamicLightCount < Attribute( "DynamicLightCount" ); Default( 0 ); >;
float DynamicLightScale < Attribute( "DynamicLightScale" ); Default( 1.0 ); >;
int EnableEmissiveLights < Attribute( "EnableEmissiveLights" ); Default( 0 ); >;
float EmissiveStrength < Attribute( "EmissiveStrength" ); Default( 1.0 ); >;
int ParticleLightCount < Attribute( "ParticleLightCount" ); Default( 0 ); >;
int BeamSegmentCount < Attribute( "BeamSegmentCount" ); Default( 0 ); >;
int UseTemporal < Attribute( "UseTemporal" ); Default( 0 ); >;
int MaxTemporalM < Attribute( "MaxTemporalM" ); Default( 20 ); >;
int EnablePbrMaterials < Attribute( "EnablePbrMaterials" ); Default( 1 ); >;
int SharcEnabled < Attribute( "SharcEnabled" ); Default( 1 ); >;
int SharcEpoch < Attribute( "SharcEpoch" ); Default( 1 ); >;

static const uint SHARC_SLOTS = 65536u;
static const uint SHARC_MASK = 65535u;
static const uint SHARC_STRIDE = 5u;

uint SharcNormalOct( float3 n )
{
	float3 a = abs( n );
	if ( a.x >= a.y && a.x >= a.z ) return n.x >= 0.0 ? 0u : 1u;
	if ( a.y >= a.z ) return n.y >= 0.0 ? 2u : 3u;
	return n.z >= 0.0 ? 4u : 5u;
}

void SharcAddress( float3 pos, float3 n, float camDist, out uint outSlot, out uint outKey )
{
	float lodF = floor( max( 0.0, log2( max( camDist / 384.0, 1.0 ) ) ) );
	uint lod = min( (uint)lodF, 5u );
	float cellSz = 28.0 * exp2( float( lod ) );
	int3 c = int3( floor( pos / cellSz ) );
	uint nOct = SharcNormalOct( n );
	uint h = (uint)c.x * 73856093u ^ (uint)c.y * 19349663u ^ (uint)c.z * 83492791u ^ ( nOct * 2654435761u ) ^ ( lod * 40503u );
	outSlot = h & SHARC_MASK;
	uint epoch = (uint)( SharcEpoch & 0xFFFF );
	uint k = ( h >> 16 ) ^ ( (uint)c.x * 131u + (uint)c.y * 977u + (uint)c.z * 3137u ) ^ ( epoch * 16777619u ) ^ ( nOct * 17u + lod * 53u );
	outKey = k == 0u ? 1u : k;
}

bool SharcLookup( float3 pos, float3 n, float camDist, out float3 outIrrad, out uint outSlot, out uint outKey )
{
	outIrrad = 0.0;
	SharcAddress( pos, n, camDist, outSlot, outKey );
	if ( SharcEnabled == 0 )
		return false;
	uint b = outSlot * SHARC_STRIDE;
	uint storedKey = g_Sharc[b];
	if ( storedKey != outKey )
		return false;
	uint cnt = g_Sharc[b + 4u];
	if ( cnt < 4u )
		return false;
	float inv = 1.0 / ( 256.0 * float( cnt ) );
	outIrrad = float3( float( g_Sharc[b + 1u] ), float( g_Sharc[b + 2u] ), float( g_Sharc[b + 3u] ) ) * inv;
	return true;
}

void SharcInsert( uint slot, uint key, float3 irrad, bool doRefresh )
{
	if ( SharcEnabled == 0 )
		return;
	float3 cl = clamp( irrad, 0.0, 12.0 );
	uint rq = (uint)round( cl.r * 256.0 );
	uint gq = (uint)round( cl.g * 256.0 );
	uint bq = (uint)round( cl.b * 256.0 );
	uint b = slot * SHARC_STRIDE;
	uint oldKey = g_Sharc[b];
	if ( oldKey != key )
	{
		uint prev;
		InterlockedExchange( g_Sharc[b], key, prev );
		g_Sharc[b + 1u] = rq;
		g_Sharc[b + 2u] = gq;
		g_Sharc[b + 3u] = bq;
		g_Sharc[b + 4u] = 1u;
		return;
	}
	uint cnt = g_Sharc[b + 4u];
	if ( cnt < 48u )
	{
		InterlockedAdd( g_Sharc[b + 1u], rq );
		InterlockedAdd( g_Sharc[b + 2u], gq );
		InterlockedAdd( g_Sharc[b + 3u], bq );
		InterlockedAdd( g_Sharc[b + 4u], 1u );
	}
	else if ( doRefresh )
	{
		// Exponential half-life refresh lets moving lights / doors propagate smoothly in ~2 updates.
		g_Sharc[b + 1u] = ( g_Sharc[b + 1u] >> 1 ) + rq;
		g_Sharc[b + 2u] = ( g_Sharc[b + 2u] >> 1 ) + gq;
		g_Sharc[b + 3u] = ( g_Sharc[b + 3u] >> 1 ) + bq;
		g_Sharc[b + 4u] = ( cnt >> 1 ) + 1u;
	}
}

static const float SOFTRT_PI = 3.14159265;

float Luma( float3 c )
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

void FetchMaterial( uint matId, out float3 albedo, out float emissive )
{
	float r, m, emissiveScale, emissiveMaskMode;
	SoftRtFetchFallbackMaterial( matId, albedo, r, m, emissiveScale, emissiveMaskMode );
	emissive = emissiveMaskMode > 0.5 ? 0.0 : emissiveScale;
}

// Pixel-local top-6 dynamic-light bounce for GI hit points. Traces static BVH occlusion
// for every kept light (including baked lamps with fixture pull-back) so camera-order sorting
// never swaps shadow slots and blocked lamps never leak through walls/ceilings.
float3 EvalDynamicBounce( float3 pos, float3 origin, float3 normalWs )
{
	int count = clamp( DynamicLightCount, 0, 256 );
	if ( count <= 0 )
		return 0.0;

	static const int MAX_SEL_BOUNCE = 4;
	int topIdx[MAX_SEL_BOUNCE];
	float topScore[MAX_SEL_BOUNCE];
	[unroll]
	for ( int k = 0; k < MAX_SEL_BOUNCE; k++ )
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

		int flags = (int)( v1.w + 0.5 );
		bool isSpot = ( flags & 1 ) != 0;

		float3 toLight = v0.xyz - pos;
		float dist = length( toLight );
		float radius = max( v0.w, 1.0 );
		if ( dist <= 0.001 || dist >= radius )
			continue;

		float3 lDir = toLight / dist;
		float ndotl = saturate( dot( normalWs, lDir ) );
		if ( ndotl <= 0.001 )
			continue;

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
		if ( score <= 0.001 )
			continue;

		maxScore = max( maxScore, score );
		if ( score > minScore )
		{
			topIdx[minSlot] = i;
			topScore[minSlot] = score;
			minSlot = 0;
			minScore = topScore[0];
			[unroll]
			for ( int k = 1; k < MAX_SEL_BOUNCE; k++ )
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
		float minKeepScore = max( 0.001, maxScore * 0.01 );
		[loop]
		for ( int s = 0; s < MAX_SEL_BOUNCE; s++ )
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
			if ( TraceBvhAnyHitAlpha( origin, lDir, max( dist - pull, 0.5 ) ) )
				continue;

			accum += v1.rgb * ( atten * ndotl * DynamicLightScale );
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
			accum += max( r0.rgb, 0.0 ) * ( EmissiveStrength * att * ndotl * ( isVmEm ? 0.50 : 1.1 ) );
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
			accum += max( r0.rgb, 0.0 ) * ( EmissiveStrength * att * ndotl * ( isNear ? 0.60 : 0.90 ) );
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
						accum += bestRgb * ( att * ndotl * 0.70 );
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
	return SoftClampLuma( accum * 0.55, 2.0 );
}

float ComputeJacobian( float3 curPos, float3 curN, float3 samplePos, float3 sampleN, float isSky )
{
	if ( isSky > 0.5 )
		return saturate( dot( curN, normalize( samplePos ) ) ) > 0.02 ? 1.0 : 0.0;

	float3 v = samplePos - curPos;
	float dist = length( v );
	if ( dist < 2.0 )
		return 0.0;
	float3 dir = v / dist;
	float cosV = dot( curN, dir );
	float cosS = dot( sampleN, -dir );
	if ( cosV <= 0.02 || cosS <= 0.02 )
		return 0.0;
	return cosV;
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint outW, outH;
	OutResPos.GetDimensions( outW, outH );
	if ( id.x >= outW || id.y >= outH )
		return;

	// ---- UV-map the half-res trace inputs into this (GI-res) dispatch grid ----
	uint nW, nH;
	InNormal.GetDimensions( nW, nH );
	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( outW, outH );
	int2 nPx = clamp( int2( uv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
	float4 nData = InNormal.Load( int3( nPx, 0 ) );
	float linDepth = nData.w;
	if ( linDepth <= 0.0 )
	{
		OutResPos[id.xy] = 0.0;
		OutResRad[id.xy] = 0.0;
		OutResNorm[id.xy] = float4( 0.0, 0.0, 1.0, 1.0 );
		OutReproj[id.xy] = float4( 0.0, 0.0, 0.0, 1.0 );
		return;
	}

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
	float3 depthWorldPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
	float3 viewDir = normalize( g_vCameraPositionWs - depthWorldPos );
	float3 normalWs = normalize( nData.xyz );

	// Convert view-space linDepth back to Euclidean ray distance along viewDir.
	float camDist = linDepth / max( dot( -viewDir, g_vCameraDirWs.xyz ), 0.05 );
	float3 worldPos = g_vCameraPositionWs - viewDir * camDist;
	// Clear RGBA16F depth quantization (~0.5u at 800u, ~1u at 1600u) so half-res GI rays don't self-intersect walls.
	float bias = max( 1.0, min( camDist * 0.0025, 3.5 ) );
	float3 origin = worldPos + normalWs * bias;
	float3 sunDir = normalize( SunDirection );

	uint seed = uint( FramePhase * 2048.0 );
	float r1 = Hash01( id.xy, seed + 17u );
	float r2 = Hash01( id.xy, seed + 73u );
	float r3 = Hash01( id.xy, seed + 199u );

	// 1. Trace 1 cosine-weighted hemisphere candidate ray per GI pixel (ReSTIR temporal +
	//    spatial reuse reconstructs the rest — the experimental rewrite's 1-spp default).
	float3 t, b;
	BuildBasis( normalWs, t, b );
	float phi = r1 * ( 2.0 * SOFTRT_PI );
	float sinT = sqrt( saturate( r2 ) );
	float cosT = sqrt( saturate( 1.0 - r2 ) );
	float3 rayDir = normalize( t * ( cos( phi ) * sinT ) + b * ( sin( phi ) * sinT ) + normalWs * cosT );

	float3 candPos = rayDir; // sky direction when isSky = 1
	float3 candNorm = -rayDir;
	float3 candRad = 0.0;
	float candSky = 1.0;

	int bounces = clamp( GiBounces, 1, 4 );
	float maxGiDist = max( GiMaxDist, 128.0 );
	float3 curOrigin = origin;
	float3 curDir = rayDir;
	float3 throughput = 1.0;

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
			if ( bi == 0 )
			{
				candSky = 0.0;
				candPos = hitPos;
				candNorm = hitN;
			}

			// SHARC-style world-space radiance cache on incoming diffuse irradiance (preserves full albedo detail!):
			// Cache hits skip nested sun + dynamic-light + sky-openness BVH shadow rays on ~87% of GI hits.
			float3 bounce = 0.0;
			if ( hitE > 0.01 )
				bounce += hitAlbedo * ( hitE * 2.2 );

			uint shSlot, shKey;
			float3 cachedIrrad;
			float hitCamDist = length( hitPos - g_vCameraPositionWs );
			bool doSharcRefresh = ( ( id.x ^ id.y ^ (uint)( FramePhase * 64.0 ) ) & 7u ) == 0u;
			if ( !doSharcRefresh && SharcLookup( hitPos, hitN, hitCamDist, cachedIrrad, shSlot, shKey ) )
			{
				bounce += hitAlbedo * cachedIrrad;
			}
			else
			{
				float3 irrad = 0.0;
				// Back-facing hit points never pay for a sun visibility ray (1d early-out).
				float hitNdotL = saturate( dot( hitN, sunDir ) );
				if ( hitNdotL > 0.01 && !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, sunDir, 10000.0 ) )
					irrad += SunColor * ( hitNdotL * 0.85 );

				if ( DynamicLightCount > 0 )
					irrad += EvalDynamicBounce( hitPos, hitPos + hitN * 1.5, hitN ) * ( bi == 0 ? 1.0 : 0.85 );

				if ( bi == bounces - 1 )
				{
					float3 skyRayDir = normalize( hitN * 0.35 + float3( 0.0, 0.0, 1.0 ) );
					if ( !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, skyRayDir, 1500.0 ) )
						irrad += lerp( SkyHorizon, SkyZenith, 0.5 ) * 0.20;
				}
				SharcAddress( hitPos, hitN, hitCamDist, shSlot, shKey );
				SharcInsert( shSlot, shKey, irrad, doSharcRefresh );
				bounce += hitAlbedo * irrad;
			}

			candRad += throughput * SoftClampLuma( bounce, MaxBounceLuminance );
			// Preserve physical cosine-weighted Lambertian throughput (capped below 1.0 for stability)
			// instead of choking by 0.65 per bounce, which killed bounces 2-4 to near zero.
			throughput *= min( hitAlbedo, 0.90 ) * lerp( 0.96, 0.30, hitM );
			if ( bi == bounces - 1 || max( throughput.r, max( throughput.g, throughput.b ) ) < 0.012 )
				break;

			float br1 = Hash01( id.xy, seed + 503u + uint( bi ) * 97u );
			float br2 = Hash01( id.xy, seed + 709u + uint( bi ) * 131u );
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
				candSky = 1.0;
			candRad += throughput * SoftClampLuma( EvalSky( curDir, sunDir ) * 0.9, MaxBounceLuminance );
			break;
		}
	}
	candRad = SoftClampLuma( candRad, MaxBounceLuminance );

	// Candidate reservoir (cosine-weighted proposal cancels cosTheta cleanly -> target pHat = Luma(rad)).
	float pHatCand = max( Luma( candRad ), 1e-4 );
	float3 selPos = candPos;
	float3 selNorm = candNorm;
	float3 selRad = candRad;
	float selSky = candSky;
	float wSum = pHatCand;
	float M = 1.0;
	float selPHat = pHatCand;

	// 2. Temporal reservoir reuse via ReprojectFromLastFrameSs (clamped M prevents ghosting).
	float2 prevUvOut = 0.0;
	float validReproj = 0.0;
	float4 dirData = InDirect.Load( int3( nPx, 0 ) );
	float dynLum = Luma( dirData.rgb );

	if ( UseTemporal != 0 )
	{
		// ReprojectFromLastFrameSs returns screen-pixel coords [0..ViewportSize] (RenderView.cs:FillViewportConstants), NOT NDC!
		// Remove the integer-pixel floor bias (px+0.5 vs uv*dSize) so stationary frames hit exact GI-res texel centers.
		float2 pxBias = ( float2( px ) + 0.5 ) - uv * float2( dW, dH );
		float3 prevSs = ReprojectFromLastFrameSs( worldPos );
		float2 prevUv = ( prevSs.xy - pxBias ) * g_vInvViewportSize;
		if ( all( isfinite( prevUv ) ) && all( prevUv >= 0.0 ) && all( prevUv <= 1.0 ) && prevSs.z >= 0.0 && prevSs.z <= 1.0 )
		{
			// Reservoir history lives at GI-res; the normal history stays half-res.
			int2 pCoord = clamp( int2( prevUv * float2( outW, outH ) ), int2( 0, 0 ), int2( outW, outH ) - 1 );
			int2 pNormCoord = clamp( int2( prevUv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
			float4 pNorm = PrevNormal.Load( int3( pNormCoord, 0 ) );
			if ( pNorm.w > 0.0 && dot( normalize( pNorm.xyz ), normalWs ) > 0.90 && abs( pNorm.w - linDepth ) <= max( 4.0, linDepth * 0.06 ) )
			{
				prevUvOut = prevUv;
				validReproj = 1.0;

				float4 pResPos = PrevResPos.Load( int3( pCoord, 0 ) );
				float4 pResRad = PrevResRad.Load( int3( pCoord, 0 ) );
				float4 pResNorm = PrevResNorm.Load( int3( pCoord, 0 ) );
				float4 pMom = PrevMoments.Load( int3( pCoord, 0 ) );

				float pM = clamp( pResPos.w, 0.0, float( clamp( MaxTemporalM, 4, 32 ) ) );
				// Reset temporal memory when flashlight / dynamic light jumps sharply.
				// Dead-band + higher luma floor: dark-scene noise in the tiny accumulated dyn luma used to
				// cross the 0.35 relative threshold every frame, resetting the reservoir forever.
				float dynDelta = abs( dynLum - pMom.w ) / max( max( dynLum, pMom.w ), 0.25 );
				if ( dynDelta > 0.35 && abs( dynLum - pMom.w ) >= 0.06 )
					pM = min( pM, 2.0 );

				float pW = clamp( pResRad.a, 0.0, 4.0 );
				float pSky = pResNorm.w;
				float pVis = ComputeJacobian( worldPos, normalWs, pResPos.xyz, pResNorm.xyz, pSky );
				if ( pM > 0.0 && pVis > 0.0 && pW > 0.0 )
				{
					float pHatPrev = max( Luma( pResRad.rgb ), 1e-4 );
					float wPrev = pHatPrev * pW * pM;
					wSum += wPrev;
					M += pM;
					if ( r3 * wSum < wPrev )
					{
						selPos = pResPos.xyz;
						selNorm = pResNorm.xyz;
						selRad = pResRad.rgb;
						selSky = pSky;
						selPHat = pHatPrev;
					}
				}
			}
		}
	}

	float finalW = selPHat > 1e-4 ? clamp( wSum / max( M * selPHat, 1e-4 ), 0.0, 4.0 ) : 0.0;

	OutResPos[id.xy] = float4( selPos, M );
	OutResRad[id.xy] = float4( max( selRad, 0.0 ), finalW );
	OutResNorm[id.xy] = float4( selNorm, selSky );
	OutReproj[id.xy] = float4( prevUvOut, validReproj, selSky );
}
