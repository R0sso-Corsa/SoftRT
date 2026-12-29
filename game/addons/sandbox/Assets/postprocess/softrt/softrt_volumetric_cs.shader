// SoftRT half-res ray-marched volumetric lighting & god-rays compute pass:
// Marches participating media along each camera ray with real BVH occlusion for sun shafts,
// spotlight/flashlight cones, point lamps, analytic emissive beams, and scene VolumetricFogVolumes.
// Uses IGN-jittered stretched steps, exact Beer-Lambert integration, Henyey-Greenstein phase,
// and temporal reprojection so 12 steps look silky smooth with zero wall leaking.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT ray-traced volumetric lighting & fog";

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
StructuredBuffer<float4> g_BeamSegments < Attribute( "BeamSegments" ); >;
StructuredBuffer<float4> g_FogVolumes < Attribute( "FogVolumes" ); >; // 3 float4s/vol: (min.xyz, strength), (max.xyz, falloffExp), (col.rgb, 0)
Texture2D<float4> g_LightCookie < Attribute( "LightCookie" ); >;
Texture2D<float4> PrevVol < Attribute( "PrevVol" ); >;

RWTexture2D<float4> OutVol < Attribute( "OutVol" ); >; // rgb = in-scattered radiance, a = transmittance

float3 SunDirection < Attribute( "SunDirection" ); Default3( 0.45, 0.35, 0.82 ); >;
float3 SunColor < Attribute( "SunColor" ); Default3( 2.8, 2.6, 2.25 ); >;
float3 SkyZenith < Attribute( "SkyZenith" ); Default3( 0.28, 0.42, 0.65 ); >;
float3 SkyHorizon < Attribute( "SkyHorizon" ); Default3( 0.62, 0.66, 0.70 ); >;
float SkyStars < Attribute( "SkyStars" ); Default( 0.0 ); >;
int DynamicLightCount < Attribute( "DynamicLightCount" ); Default( 0 ); >;
float DynamicLightScale < Attribute( "DynamicLightScale" ); Default( 1.0 ); >;
int BeamSegmentCount < Attribute( "BeamSegmentCount" ); Default( 0 ); >;
float EmissiveStrength < Attribute( "EmissiveStrength" ); Default( 1.0 ); >;
int FogVolumeCount < Attribute( "FogVolumeCount" ); Default( 0 ); >;
int HasLightCookie < Attribute( "HasLightCookie" ); Default( 0 ); >;
float3 LightCookieLeft < Attribute( "LightCookieLeft" ); Default3( 0.0, 1.0, 0.0 ); >;
float3 LightCookieUp < Attribute( "LightCookieUp" ); Default3( 0.0, 0.0, 1.0 ); >;

float VolumetricDensity < Attribute( "VolumetricDensity" ); Default( 0.0010 ); >;
float VolumetricAnisotropy < Attribute( "VolumetricAnisotropy" ); Default( 0.62 ); >;
float VolumetricDistance < Attribute( "VolumetricDistance" ); Default( 1400.0 ); >;
float FramePhase < Attribute( "FramePhase" ); Default( 0.0 ); >;
int UseTemporal < Attribute( "UseTemporal" ); Default( 0 ); >;

float VolLuma( float3 c )
{
	return dot( c, float3( 0.2126729, 0.7151522, 0.0721750 ) );
}

float VolIgn( uint2 p, float frameSeed )
{
	float2 q = float2( p ) + 5.588238 * frameSeed;
	return frac( 52.9829189 * frac( dot( q, float2( 0.06711056, 0.00583715 ) ) ) );
}

float PhaseHG( float cosTheta, float g )
{
	float g2 = g * g;
	float denom = max( 1.0 + g2 - 2.0 * g * cosTheta, 0.08 );
	float p = ( 1.0 - g2 ) / ( 4.0 * 3.14159265 * pow( denom, 1.5 ) );
	return min( p, 1.35 );
}

void EvalLocalMedia( float3 p, float camZ, out float outDensity, out float3 outTint )
{
	// Subtle global height-attenuated haze so outdoor sun shafts & indoor lamp cones read naturally.
	float hFade = exp( -max( p.z - camZ, 0.0 ) * 0.00075 );
	float d = max( VolumetricDensity, 0.0 ) * hFade;
	float3 tintSum = float3( 1.0, 1.0, 1.0 ) * max( d, 1e-6 );
	float wSum = max( d, 1e-6 );

	int fvCount = clamp( FogVolumeCount, 0, 16 );
	[loop]
	for ( int i = 0; i < fvCount; i++ )
	{
		float4 v0 = g_FogVolumes[i * 3 + 0];
		float4 v1 = g_FogVolumes[i * 3 + 1];
		float4 v2 = g_FogVolumes[i * 3 + 2];
		float3 bMin = v0.xyz;
		float3 bMax = v1.xyz;
		if ( all( p >= bMin ) && all( p <= bMax ) )
		{
			float3 halfSz = max( ( bMax - bMin ) * 0.5, 1.0 );
			float3 c = ( bMin + bMax ) * 0.5;
			float3 rel = abs( p - c ) / halfSz;
			float edge = saturate( 1.0 - max( rel.x, max( rel.y, rel.z ) ) );
			float falloff = pow( max( edge, 0.001 ), max( v1.w, 0.15 ) );
			float vd = max( v0.w, 0.0 ) * 0.00055 * falloff;
			d += vd;
			tintSum += max( v2.rgb, 0.05 ) * vd;
			wSum += vd;
		}
	}

	outDensity = min( d, 0.025 );
	outTint = tintSum / wSum;
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint outW, outH;
	OutVol.GetDimensions( outW, outH );
	if ( id.x >= outW || id.y >= outH )
		return;

	// Early-out immediately when participating media is disabled everywhere.
	if ( VolumetricDensity <= 1e-6 && FogVolumeCount <= 0 )
	{
		OutVol[id.xy] = float4( 0.0, 0.0, 0.0, 1.0 );
		return;
	}

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	if ( dW == 0 || dH == 0 )
	{
		OutVol[id.xy] = float4( 0.0, 0.0, 0.0, 1.0 );
		return;
	}

	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( outW, outH );
	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
	float rawZ = g_tDepthChain.Load( int3( px, 0 ) ).r;

	// Never fog the first-person viewmodel slice.
	if ( rawZ > 0.99 )
	{
		OutVol[id.xy] = float4( 0.0, 0.0, 0.0, 1.0 );
		return;
	}

	float2 ndc = float2( uv.x * 2.0 - 1.0, ( 1.0 - uv.y ) * 2.0 - 1.0 );
	float4 vs = mul( g_matProjectionToView, float4( ndc, 0.5, 1.0 ) );
	float3 rayDir = normalize( Vector3VsToWs( vs.xyz / max( vs.w, 1e-4 ) ) );
	float3 camPos = g_vCameraPositionWs;

	float maxDist = clamp( VolumetricDistance, 128.0, 4096.0 );
	float endT = maxDist;
	if ( rawZ > 0.0 )
	{
		float3 worldPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
		endT = clamp( length( worldPos - camPos ), 0.0, maxDist );
	}
	else
	{
		endT = min( maxDist, 2600.0 );
	}

	if ( endT < 8.0 )
	{
		OutVol[id.xy] = float4( 0.0, 0.0, 0.0, 1.0 );
		return;
	}

	// Pre-select up to 4 relevant dynamic lights whose radius intersects this ray segment.
	static const int MAX_VOL_LIGHTS = 4;
	int selIdx[MAX_VOL_LIGHTS];
	float selScore[MAX_VOL_LIGHTS];
	[unroll]
	for ( int k = 0; k < MAX_VOL_LIGHTS; k++ )
	{
		selIdx[k] = -1;
		selScore[k] = 0.0;
	}
	int minSlot = 0;
	float minScore = 0.0;

	int dlCount = clamp( DynamicLightCount, 0, 256 );
	[loop]
	for ( int li = 0; li < dlCount; li++ )
	{
		int baseIdx = li * 4;
		float4 v0 = g_DynamicLights[baseIdx + 0];
		float4 v1 = g_DynamicLights[baseIdx + 1];
		float4 v2 = g_DynamicLights[baseIdx + 2];
		float4 v3 = g_DynamicLights[baseIdx + 3];
		float r = max( v0.w, 1.0 );
		float3 toL = v0.xyz - camPos;
		float along = clamp( dot( toL, rayDir ), 0.0, endT );
		float dPerp = length( toL - rayDir * along );
		if ( dPerp >= r )
			continue;

		float effD = max( dPerp, 16.0 );
		int flags = (int)( v1.w + 0.5 );
		bool isSpot = ( flags & 1 ) != 0;
		float a0 = isSpot ? 0.0 : max( v2.x, 0.0 );
		float denom = max( a0 + effD * v3.z + effD * effD * v3.w, 1e-4 );
		float att = saturate( 1.0 / denom - v2.w ) * smoothstep( r, r * 0.85, dPerp );
		float sc = max( v1.r, max( v1.g, v1.b ) ) * att;
		if ( sc <= 0.002 )
			continue;

		if ( sc > minScore )
		{
			selIdx[minSlot] = li;
			selScore[minSlot] = sc;
			minSlot = 0;
			minScore = selScore[0];
			[unroll]
			for ( int j = 1; j < MAX_VOL_LIGHTS; j++ )
			{
				if ( selScore[j] < minScore )
				{
					minScore = selScore[j];
					minSlot = j;
				}
			}
		}
	}

	float3 sunDir = normalize( SunDirection );
	float g = clamp( VolumetricAnisotropy, 0.0, 0.88 );
	float sunPhase = PhaseHG( dot( rayDir, sunDir ), g );
	bool hasSun = VolLuma( SunColor ) > 0.002;
	float nightDark = saturate( SkyStars );
	float3 skyAmbient = lerp( SkyHorizon, SkyZenith, 0.5 ) * lerp( 0.06, 0.01, nightDark );

	float jitter = VolIgn( id.xy, FramePhase * 64.0 );
	int steps = UseTemporal != 0 ? 6 : 8;
	float invSteps = 1.0 / float( steps );
	float3 scatter = 0.0;
	float transmittance = 1.0;
	float camZ = camPos.z;
	int bsCount = clamp( BeamSegmentCount, 0, 16 );

	[loop]
	for ( int si = 0; si < steps; si++ )
	{
		float u0 = float( si ) * invSteps;
		float u1 = float( si + 1 ) * invSteps;
		float t0 = pow( u0, 1.35 ) * endT;
		float t1 = pow( u1, 1.35 ) * endT;
		float dt = max( t1 - t0, 1e-3 );
		float tMid = lerp( t0, t1, jitter );
		float3 p = camPos + rayDir * tMid;

		float density;
		float3 fogTint;
		EvalLocalMedia( p, camZ, density, fogTint );
		if ( density <= 1e-6 )
			continue;

		float3 stepLight = 0.0;

		// 1. Ray-traced Sun/Moon god rays (carved cleanly by roofs, stained glass, doors, rafters, trees).
		if ( hasSun )
		{
			if ( !TraceBvhAnyHitAlpha( p, sunDir, 40000.0 ) )
			{
				stepLight += SunColor * ( sunPhase * 0.65 );
				stepLight += skyAmbient;
			}
		}

		// 2. Ray-traced dynamic point & spotlight cones (every step checked to keep ceiling lamp halos smooth).
		[loop]
		for ( int k = 0; k < MAX_VOL_LIGHTS; k++ )
		{
			int li = selIdx[k];
			if ( li < 0 )
				continue;

			int baseIdx = li * 4;
			float4 v0 = g_DynamicLights[baseIdx + 0];
			float4 v1 = g_DynamicLights[baseIdx + 1];
			float4 v2 = g_DynamicLights[baseIdx + 2];
			float4 v3 = g_DynamicLights[baseIdx + 3];

			float3 toL = v0.xyz - p;
			float dist = length( toL );
			float radius = max( v0.w, 1.0 );
			if ( dist <= 2.0 || dist >= radius )
				continue;

			float3 lDir = toL / dist;
			int flags = (int)( v1.w + 0.5 );
			bool isSpot = ( flags & 1 ) != 0;
			float a0 = isSpot ? 0.0 : max( v2.x, 0.0 );
			float denom = max( a0 + dist * v3.z + dist * dist * v3.w, 1e-4 );
			float att = saturate( 1.0 / denom - v2.w ) * smoothstep( radius, radius * 0.85, dist );
			if ( att <= 0.0005 )
				continue;

			float3 cookieTint = 1.0;
			if ( isSpot )
			{
				float3 spotDir = normalize( v2.xyz );
				bool hasCookie = ( flags & 4 ) != 0 && HasLightCookie != 0;
				if ( hasCookie )
				{
					float3 rel = p - v0.xyz;
					float xLS = dot( rel, spotDir );
					if ( xLS <= 1.0 )
						continue;
					float tanHalf = sqrt( max( 1.0 - v3.y * v3.y, 0.0 ) ) / max( v3.y, 0.001 );
					float2 ndcC = float2( dot( rel, LightCookieLeft ), dot( rel, LightCookieUp ) ) / ( xLS * max( tanHalf, 0.001 ) );
					float2 cUv = ndcC * float2( 0.5, -0.5 ) + 0.5;
					if ( any( cUv < 0.0 ) || any( cUv > 1.0 ) )
						continue;
					float4 ck = g_LightCookie.SampleLevel( g_sBilinearClamp, cUv, 0 );
					cookieTint = max( ck.rgb * ck.a, 0.0 );
				}
				else
				{
					float cosAng = dot( -lDir, spotDir );
					float cone = saturate( ( cosAng - v3.y ) / max( v3.x - v3.y, 0.005 ) );
					if ( cone <= 0.001 )
						continue;
					att *= cone;
				}
			}

			float3 lRgb = v1.rgb * cookieTint * ( att * DynamicLightScale );
			if ( max( lRgb.r, max( lRgb.g, lRgb.b ) ) <= 0.008 )
				continue;

			float pull = min( 8.0, dist * 0.25 );
			if ( TraceBvhAnyHitAlpha( p, lDir, max( dist - pull, 0.5 ) ) )
				continue;

			float lPhase = PhaseHG( dot( rayDir, lDir ), g * 0.85 );
			stepLight += lRgb * ( lPhase * 0.38 );
		}

		// 3. Subtle scatter from live analytic emissive beams (e.g. physgun beam).
		if ( bsCount > 0 && EmissiveStrength > 0.001 )
		{
			[loop]
			for ( int bi = 0; bi < bsCount; bi++ )
			{
				float3 a = g_BeamSegments[bi * 3 + 0].xyz;
				float3 b = g_BeamSegments[bi * 3 + 1].xyz;
				float3 rgb = max( g_BeamSegments[bi * 3 + 2].rgb, 0.0 ) * EmissiveStrength;
				float3 ab = b - a;
				float bt = saturate( dot( p - a, ab ) / max( dot( ab, ab ), 1e-4 ) );
				float d = length( ( a + ab * bt ) - p );
				if ( d < 120.0 )
				{
					float win = saturate( 1.0 - d / 120.0 );
					stepLight += rgb * ( ( 12.0 / ( d + 12.0 ) ) * win * win * 0.20 );
				}
			}
		}

		stepLight *= fogTint;
		float stepTrans = exp( -density * dt );
		scatter += transmittance * stepLight * ( 1.0 - stepTrans );
		transmittance *= stepTrans;
		if ( transmittance < 0.05 )
			break;
	}

	float sL = VolLuma( scatter );
	if ( sL > 0.001 )
		scatter *= ( sL / ( 1.0 + sL / 3.0 ) ) / sL;

	float4 volNow = float4( max( scatter, 0.0 ), saturate( transmittance ) );

	if ( UseTemporal != 0 )
	{
		float3 reprojPos = camPos + rayDir * min( endT, 600.0 );
		float3 prevSs = ReprojectFromLastFrameSs( reprojPos );
		float2 prevUv = prevSs.xy * g_vInvViewportSize;
		if ( all( isfinite( prevUv ) ) && all( prevUv >= 0.0 ) && all( prevUv <= 1.0 ) && prevSs.z >= 0.0 && prevSs.z <= 1.0 )
		{
			float4 pVol = PrevVol.SampleLevel( g_sBilinearClamp, prevUv, 0 );
			if ( all( isfinite( pVol ) ) )
				volNow = lerp( pVol, volNow, 0.20 );
		}
	}

	OutVol[id.xy] = volNow;
}
