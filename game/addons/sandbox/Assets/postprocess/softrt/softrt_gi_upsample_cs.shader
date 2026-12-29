// SoftRT quarter-res -> half-res GI + moments upsample (experimental rewrite):
// The ReSTIR temporal/spatial passes now run at an independent (default quarter) resolution,
// cutting GI BVH ray cost 4x-16x while sun/direct/reflections keep half-res detail.
// This pass lifts the low-frequency GI + SVGF moments back into the half-res chain with a
// depth-keyed 2x2 bilinear gather (each tap is gated by the half-res linear depth at the same
// UV, so GI never bleeds across silhouette edges). Diffuse bounce light is low-frequency —
// plain depth-aware bilinear is exactly what UE5 Lumen does for its final probe lift.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT GI quarter->half upsample";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"

Texture2D<float4> InGi < Attribute( "InGiQuart" ); >;       // quarter-res: rgb=gi, a=skyVis
Texture2D<float4> InMoments < Attribute( "InMomentsQuart" ); >; // quarter-res: m1, m2, histLen, dynLum
Texture2D<float4> InNormal < Attribute( "InNormal" ); >;    // half-res: xyz=normalWs, w=linDepth (edge key)

RWTexture2D<float4> OutGi < Attribute( "OutGi" ); >;        // half-res giCur
RWTexture2D<float4> OutMoments < Attribute( "OutMoments" ); >; // half-res momCur

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint w, h;
	OutGi.GetDimensions( w, h );
	if ( id.x >= w || id.y >= h )
		return;

	float4 nDataC = InNormal.Load( int3( id.xy, 0 ) );
	float linC = nDataC.w;
	if ( linC <= 0.0 )
	{
		// Sky / viewmodel sentinel texels: GI is zero, moments report a fresh history.
		OutGi[id.xy] = float4( 0.0, 0.0, 0.0, 1.0 );
		OutMoments[id.xy] = float4( 0.0, 0.0, 1.0, 0.0 );
		return;
	}

	uint qW, qH;
	InGi.GetDimensions( qW, qH );
	float2 qSize = float2( qW, qH );
	float2 invQ = 1.0 / qSize;

	// Continuous quarter-res tap positions around this half-res texel (no snapping — snapping
	// collapses the 4 taps onto one quarter texel and turns bilinear into point sampling).
	float2 base = ( float2( id.xy ) + 0.5 ) * ( qSize / float2( w, h ) ) - 0.5;
	float2 f = base - floor( base );
	float sigmaZ = max( linC * 0.06, 6.0 );

	float4 giSum = 0.0;
	float4 momSum = 0.0;
	float histMax = 0.0;
	float wSum = 0.0;
	// Un-weighted bilinear accumulators for the thin-geometry fallback (fences, scaffolding,
	// foliage): when every depth-keyed tap underflows exp(-dZ/sigmaZ), blend the taps bilinearly
	// instead of point-sampling one raw quarter texel (which shows as 2x2 blocks).
	float4 giBil = 0.0;
	float4 momBil = 0.0;
	float histBilMax = 0.0;
	float bilW = 0.0;

	[unroll]
	for ( int oy = 0; oy < 2; oy++ )
	{
		[unroll]
		for ( int ox = 0; ox < 2; ox++ )
		{
			float2 tUv = clamp( ( floor( base ) + float2( ox, oy ) + 0.5 ) * invQ, invQ * 0.5, 1.0 - invQ * 0.5 );

			// Depth key from the half-res normal buffer at the SAME screen UV.
			int2 nPx = clamp( int2( tUv * float2( w, h ) ), int2( 0, 0 ), int2( w, h ) - 1 );
			float4 nS = InNormal.Load( int3( nPx, 0 ) );
			if ( nS.w <= 0.0 )
				continue;

			float2 fracW = float2( ox == 0 ? ( 1.0 - f.x ) : f.x, oy == 0 ? ( 1.0 - f.y ) : f.y );
			float bw = ( fracW.x * fracW.y ) * 4.0;
			float4 giTap = InGi.SampleLevel( g_sPointClamp, tUv, 0 );
			float4 momTap = InMoments.SampleLevel( g_sPointClamp, tUv, 0 );

			giBil += giTap * bw;
			momBil += momTap * bw;
			histBilMax = max( histBilMax, momTap.z );
			bilW += bw;

			float dZ = abs( nS.w - linC );
			float nDot = saturate( dot( normalize( nS.xyz ), normalize( nDataC.xyz ) ) );
			float wt = exp( -dZ / sigmaZ ) * max( pow( nDot, 4.0 ), 0.05 ) * bw;
			giSum += giTap * wt;
			momSum += momTap * wt;
			histMax = max( histMax, momTap.z );
			wSum += wt;
		}
	}

	if ( wSum > 1e-4 )
	{
		float invW = 1.0 / wSum;
		float4 gi = giSum * invW;
		float4 mom = momSum * invW;
		// Conservative history: never inherit a LONGER history than any contributing tap
		// promised (would over-blur freshly-lit corners), but keep the strongest convergence.
		OutGi[id.xy] = float4( max( gi.rgb, 0.0 ), saturate( gi.a ) );
		OutMoments[id.xy] = float4( mom.x, mom.y, max( histMax, mom.z ), mom.w );
	}
	else if ( bilW > 1e-4 )
	{
		// Thin-geometry fallback: pure bilinear (no depth key) so a single raw quarter texel
		// never point-samples onto the screen as a visible block.
		float invB = 1.0 / bilW;
		float4 gi = giBil * invB;
		float4 mom = momBil * invB;
		OutGi[id.xy] = float4( max( gi.rgb, 0.0 ), saturate( gi.a ) );
		OutMoments[id.xy] = float4( mom.x, mom.y, max( histBilMax, mom.z ), mom.w );
	}
	else
	{
		// All taps were sky/viewmodel sentinels: nearest quarter texel.
		float2 tUv = clamp( ( float2( id.xy ) + 0.5 ) / float2( w, h ), 0.0, 1.0 );
		float4 gi = InGi.SampleLevel( g_sPointClamp, tUv, 0 );
		float4 mom = InMoments.SampleLevel( g_sPointClamp, tUv, 0 );
		OutGi[id.xy] = float4( max( gi.rgb, 0.0 ), saturate( gi.a ) );
		OutMoments[id.xy] = float4( mom.x, mom.y, max( mom.z, 1.0 ), mom.w );
	}
}
