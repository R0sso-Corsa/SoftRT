// SoftRT ReSTIR GI — Pass B (Multi-Sample RGB Spatial Reservoir Gather + Temporal Stabilization):
// Averages unbiased reservoir-weighted radiance (rad * W) across up to 8 depth/normal-matched
// disk neighbors instead of picking 1 noisy RGB sample — eliminating blue/orange chrominance
// noise and energy loss (no double SoftClampLuma or occluded-weight bias).
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT ReSTIR GI spatial gather";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"
#include "sbox/classes/bvh.slangh"
#include "softrt_bvh_common.slangh"

Texture2D<float4> InNormal < Attribute( "InNormal" ); >;
Texture2D<float4> InDirect < Attribute( "InDirect" ); >;
Texture2D<float4> InResPos < Attribute( "InResPos" ); >;
Texture2D<float4> InResRad < Attribute( "InResRad" ); >;
Texture2D<float4> InResNorm < Attribute( "InResNorm" ); >;
Texture2D<float4> InReproj < Attribute( "InReproj" ); >;
Texture2D<float4> PrevGi < Attribute( "PrevGi" ); >;
Texture2D<float4> PrevMoments < Attribute( "PrevMoments" ); >;

RWTexture2D<float4> OutGi < Attribute( "OutGi" ); >;
RWTexture2D<float4> OutMoments < Attribute( "OutMoments" ); >;

float SpatialRadius < Attribute( "SpatialRadius" ); Default( 16.0 ); >;
int SpatialSamples < Attribute( "SpatialSamples" ); Default( 8 ); >;
int SpatialVisibilityCheck < Attribute( "SpatialVisibilityCheck" ); Default( 1 ); >;
float MaxBounceLuminance < Attribute( "MaxBounceLuminance" ); Default( 3.5 ); >;
float FramePhase < Attribute( "FramePhase" ); Default( 0.0 ); >;

static const float SOFTRT_PI = 3.14159265;
static const float SOFTRT_GOLDEN = 2.39996323;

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

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint w, h;
	OutGi.GetDimensions( w, h );
	if ( id.x >= w || id.y >= h )
		return;

	int2 maxOut = int2( w, h ) - 1;
	float4 nDataC = InNormal.Load( int3( id.xy, 0 ) );
	float linC = nDataC.w;
	if ( linC <= 0.0 )
	{
		OutGi[id.xy] = 0.0;
		OutMoments[id.xy] = 0.0;
		return;
	}

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	float2 uvC = ( float2( id.xy ) + 0.5 ) / float2( w, h );
	int2 pxC = clamp( int2( uvC * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
	float3 depthPosC = Depth::GetWorldPosition( float2( pxC ) + 0.5 );
	float3 viewDirC = normalize( g_vCameraPositionWs - depthPosC );
	float camDistC = linC / max( dot( -viewDirC, g_vCameraDirWs.xyz ), 0.05 );
	float3 worldPosC = g_vCameraPositionWs - viewDirC * camDistC;
	float3 nC = normalize( nDataC.xyz );
	float3 originC = worldPosC + nC * max( 0.85, camDistC * 0.0008 );

	float4 cResPos = InResPos.Load( int3( id.xy, 0 ) );
	float4 cResRad = InResRad.Load( int3( id.xy, 0 ) );
	float4 cResNorm = InResNorm.Load( int3( id.xy, 0 ) );
	float4 reproj = InReproj.Load( int3( id.xy, 0 ) );

	float cM = max( cResPos.w, 1.0 );
	float cW = clamp( cResRad.a, 0.0, 4.0 );
	float cWeight = sqrt( cM ); // smooth confidence weight without letting old pixels freeze new lighting

	float3 radAccum = max( cResRad.rgb, 0.0 ) * ( cW * cWeight );
	float skyAccum = cResNorm.w * cWeight;
	float wTotal = cWeight;

	uint seed = uint( FramePhase * 2048.0 );
	float baseAng = Hash01( id.xy, seed + 311u ) * ( 2.0 * SOFTRT_PI );
	float radiusPx = max( SpatialRadius, 2.0 );
	int samples = clamp( SpatialSamples, 0, 8 );
	float sigmaZ = max( linC * 0.10, 8.0 );

	[loop]
	for ( int i = 0; i < samples; i++ )
	{
		float r = sqrt( ( float( i ) + Hash01( id.xy, seed + 401u + uint( i ) * 37u ) ) / max( float( samples ), 1.0 ) ) * radiusPx;
		float ang = baseAng + float( i ) * SOFTRT_GOLDEN;
		int2 nc = int2( id.xy ) + int2( round( float2( cos( ang ), sin( ang ) ) * r ) );
		if ( any( nc < 0 ) || any( nc > maxOut ) )
			continue;

		float4 nDataN = InNormal.Load( int3( nc, 0 ) );
		if ( nDataN.w <= 0.0 )
			continue;

		float depthDiff = abs( nDataN.w - linC );
		if ( depthDiff > max( 12.0, linC * 0.12 ) )
			continue;

		float3 nN = normalize( nDataN.xyz );
		float nDot = dot( nN, nC );
		if ( nDot < 0.85 )
			continue;

		float4 nResPos = InResPos.Load( int3( nc, 0 ) );
		float4 nResRad = InResRad.Load( int3( nc, 0 ) );
		float4 nResNorm = InResNorm.Load( int3( nc, 0 ) );
		float nM = clamp( nResPos.w, 0.0, 28.0 );
		float nW = clamp( nResRad.a, 0.0, 4.0 );
		float nSky = nResNorm.w;
		if ( nM <= 0.0 || nW <= 0.0 )
			continue;

		// Validate that the neighbor's bounce point sits in front of our surface (and isn't behind a wall).
		if ( nSky < 0.5 )
		{
			float3 toS = nResPos.xyz - worldPosC;
			float distS = length( toS );
			if ( distS < 2.0 )
				continue;
			float3 dirS = toS / distS;
			if ( dot( nC, dirS ) <= 0.02 || dot( nResNorm.xyz, -dirS ) <= 0.02 )
				continue;

			// Visibility validation on adopted neighbor samples prevents wall/roof leaks with zero energy bias
			// because rejected neighbors are simply skipped (excluded from wTotal too!).
			if ( SpatialVisibilityCheck != 0 && i < 4 )
			{
				if ( TraceBvhAnyHitAlpha( originC, dirS, distS - 2.5 ) )
					continue;
			}
		}
		else
		{
			// A neighbor's sky sample must be sky-visible from THIS pixel too: a window-facing neighbor's
			// sky radiance never bleeds onto the enclosed wall/ceiling pixels around it!
			float3 skyDir = normalize( nResPos.xyz );
			if ( dot( nC, skyDir ) <= 0.02 )
				continue;
			if ( SpatialVisibilityCheck != 0 && i < 4 && TraceBvhAnyHitAlpha( originC, skyDir, 1500.0 ) )
				continue;
		}

		// Spatial + geometric confidence weight (energy-conserving: always divided out by wTotal!).
		float wDist = exp( -depthDiff / sigmaZ );
		float wNorm = pow( saturate( nDot ), 8.0 );
		float weight = wDist * wNorm * sqrt( nM );

		radAccum += max( nResRad.rgb, 0.0 ) * ( nW * weight );
		skyAccum += nSky * weight;
		wTotal += weight;
	}

	float3 giFinal = radAccum / max( wTotal, 1e-4 );
	float skyVis = skyAccum / max( wTotal, 1e-4 );

	// Cap extreme single-frame outliers cleanly without double-compressing normal bounce energy.
	float l = Luma( giFinal );
	if ( l > MaxBounceLuminance )
		giFinal *= MaxBounceLuminance / l;

	// Strong temporal stabilization (resets quickly when flashlight / dynamic light jumps).
	float dynLum = Luma( InDirect.Load( int3( id.xy, 0 ) ).rgb );
	float giLum = Luma( giFinal );
	float m1 = giLum;
	float m2 = giLum * giLum;
	float histLen = 1.0;

	if ( reproj.z > 0.5 )
	{
		float4 pGi = PrevGi.SampleLevel( g_sBilinearClamp, reproj.xy, 0 );
		float4 pMom = PrevMoments.SampleLevel( g_sBilinearClamp, reproj.xy, 0 );
		// Dead-band + higher luma floor: in dark scenes the accumulated dyn luma is tiny, so plain
		// noise crossed the 0.35 relative threshold and clamped histLen to 2 every frame -> the GI
		// temporal EMA never converged -> permanent half-res noise blocks in lamp-lit interiors.
		float dynDelta = abs( dynLum - pMom.w ) / max( max( dynLum, pMom.w ), 0.25 );
		dynDelta = abs( dynLum - pMom.w ) < 0.06 ? 0.0 : dynDelta; // dark noise is not a light jump
		histLen = dynDelta > 0.35 ? 2.0 : min( pMom.z + 1.0, 32.0 );
		float aGi = max( dynDelta > 0.35 ? 0.35 : 0.06, 1.0 / histLen );
		float aMom = max( 0.15, 1.0 / histLen );
		giFinal = lerp( pGi.rgb, giFinal, aGi );
		skyVis = lerp( pGi.a, skyVis, aGi );
		float bLum = Luma( giFinal );
		m1 = lerp( pMom.x, bLum, aMom );
		m2 = lerp( pMom.y, bLum * bLum, aMom );
	}

	OutGi[id.xy] = float4( max( giFinal, 0.0 ), saturate( skyVis ) );
	OutMoments[id.xy] = float4( m1, m2, histLen, dynLum );
}
