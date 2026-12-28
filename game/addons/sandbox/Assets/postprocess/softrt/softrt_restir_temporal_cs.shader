// SoftRT ReSTIR GI — Pass A (Candidate + Temporal Reservoir Reuse, half-res):
// Generates 1 cosine-weighted hemisphere bounce sample per pixel (half the ray cost of GiRays=2),
// merges with the reprojected previous-frame reservoir using Jacobian solid-angle correction,
// and stores the temporal reservoir without feedback bias (spatial reuse runs separately).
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

Texture2D<float4> InNormal < Attribute( "InNormal" ); >;
Texture2D<float4> InMat < Attribute( "InMat" ); >;
Texture2D<float4> InDirect < Attribute( "InDirect" ); >;

Texture2D<float4> PrevNormal < Attribute( "PrevNormal" ); >;
Texture2D<float4> PrevResPos < Attribute( "PrevResPos" ); >;   // xyz=hitPos (or sky dir), w=M
Texture2D<float4> PrevResRad < Attribute( "PrevResRad" ); >;   // rgb=radiance, a=W
Texture2D<float4> PrevResNorm < Attribute( "PrevResNorm" ); >; // xyz=hitNorm (or sky dir), w=isSky
Texture2D<float4> PrevMoments < Attribute( "PrevMoments" ); >;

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
int UseTemporal < Attribute( "UseTemporal" ); Default( 0 ); >;
int MaxTemporalM < Attribute( "MaxTemporalM" ); Default( 20 ); >;
int EnablePbrMaterials < Attribute( "EnablePbrMaterials" ); Default( 1 ); >;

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

float3 EvalDynamicBounce( float3 pos, float3 origin, float3 normalWs )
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

		if ( max( v1.r, max( v1.g, v1.b ) ) * atten <= 0.001 )
			continue;

		if ( lightCastsShadows )
		{
			float pull = min( 6.0, dist * 0.2 );
			if ( TraceBvhAnyHitAlpha( origin, lDir, max( dist - pull, 0.5 ) ) )
				continue;
		}

		accum += v1.rgb * ( atten * ndotl * DynamicLightScale );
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

	float4 nData = InNormal.Load( int3( id.xy, 0 ) );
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
	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( outW, outH );
	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
	float3 depthWorldPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
	float3 viewDir = normalize( g_vCameraPositionWs - depthWorldPos );
	float3 normalWs = normalize( nData.xyz );

	// Convert view-space linDepth back to Euclidean ray distance along viewDir.
	float camDist = linDepth / max( dot( -viewDir, g_vCameraDirWs.xyz ), 0.05 );
	float3 worldPos = g_vCameraPositionWs - viewDir * camDist;
	// Bias gently toward camera as well as normalWs so GI rays never poke through thin ceiling beams into the sky!
	float3 origin = worldPos + normalWs * 0.35 + viewDir * 0.45;
	float3 sunDir = normalize( SunDirection );

	uint seed = uint( FramePhase * 2048.0 );
	float r1 = Hash01( id.xy, seed + 17u );
	float r2 = Hash01( id.xy, seed + 73u );
	float r3 = Hash01( id.xy, seed + 199u );

	// 1. Trace 1 cosine-weighted hemisphere candidate ray (half the cost of GiRays = 2!).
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

			float hitNdotL = saturate( dot( hitN, sunDir ) );
			float3 bounce = 0.0;
			if ( hitE > 0.01 )
				bounce += hitAlbedo * ( hitE * 2.2 );

			if ( hitNdotL > 0.01 && !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, sunDir, 10000.0 ) )
				bounce += hitAlbedo * SunColor * ( hitNdotL * ( bi == 0 ? 0.85 : 0.32 ) );

			if ( DynamicLightCount > 0 && bi < 2 )
				bounce += hitAlbedo * EvalDynamicBounce( hitPos, hitPos + hitN * 1.5, hitN ) * ( bi == 0 ? 1.0 : 0.45 );

			if ( bi == bounces - 1 )
			{
				// Gate the sky-ambient bounce terminator by an actual sky-openness ray (mirrors softrt_bvh_refl_cs)
				// so fully-enclosed interiors never glow with unconditional horizon-tinted ambient!
				float3 skyRayDir = normalize( hitN * 0.35 + float3( 0.0, 0.0, 1.0 ) );
				if ( !TraceBvhAnyHitAlpha( hitPos + hitN * 0.5, skyRayDir, 1500.0 ) )
					bounce += hitAlbedo * lerp( SkyHorizon, SkyZenith, 0.5 ) * ( bi == 0 ? 0.25 : 0.16 );
			}

			float bCap = bi == 0 ? MaxBounceLuminance : max( MaxBounceLuminance * 0.65, 0.25 );
			candRad += throughput * SoftClampLuma( bounce, bCap );
			throughput *= hitAlbedo * lerp( 0.65, 0.30, hitM );
			if ( bi == bounces - 1 || max( throughput.r, max( throughput.g, throughput.b ) ) < 0.04 )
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
	float dynLum = Luma( InDirect.Load( int3( id.xy, 0 ) ).rgb );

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
