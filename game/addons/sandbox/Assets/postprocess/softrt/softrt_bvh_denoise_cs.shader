// SoftRT SVGF variance-guided 3x3 A-Trous wavelet denoiser (compute):
// Replaces the 6-pass fixed Gaussian with 3 fast isotropic passes (2x fewer dispatches & taps!),
// jointly filtering GI, sun shadows/specular, dynamic lights, and BVH reflections while keeping
// shadow boundaries, flashlight cones, and geometric corners razor sharp.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT SVGF A-Trous denoiser";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"

Texture2D<float4> InGi < Attribute( "InGi" ); >;
Texture2D<float4> InSun < Attribute( "InSun" ); >;
Texture2D<float4> InDirect < Attribute( "InDirect" ); >;
Texture2D<float4> InRefl < Attribute( "InRefl" ); >;
Texture2D<float4> InNormal < Attribute( "InNormal" ); >;
Texture2D<float4> InMat < Attribute( "InMat" ); >;
Texture2D<float4> InMoments < Attribute( "InMoments" ); >;
Texture2D<float4> InShadowPenumbra < Attribute( "InShadowPenumbra" ); >;

RWTexture2D<float4> OutGi < Attribute( "OutGi" ); >;
RWTexture2D<float4> OutSun < Attribute( "OutSun" ); >;
RWTexture2D<float4> OutDirect < Attribute( "OutDirect" ); >;
RWTexture2D<float4> OutRefl < Attribute( "OutRefl" ); >;

int DenoiseStep < Attribute( "DenoiseStep" ); Default( 1 ); >;
float DenoiseStrength < Attribute( "DenoiseStrength" ); Default( 1.0 ); >;
float ForceGloss < Attribute( "ForceGloss" ); Default( 0.0 ); >;
int ContactHardening < Attribute( "ContactHardening" ); Default( 1 ); >;
int SkipGi < Attribute( "SkipGi" ); Default( 0 ); >;
int SunOnly < Attribute( "SunOnly" ); Default( 0 ); >;

float Luma( float3 c )
{
	return dot( c, float3( 0.2126729, 0.7151522, 0.0721750 ) );
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint w, h;
	OutSun.GetDimensions( w, h );
	if ( id.x >= w || id.y >= h )
		return;

	int2 maxOut = int2( w, h ) - 1;
	float4 nDataC = InNormal.Load( int3( id.xy, 0 ) );
	float linC = nDataC.w;

	if ( linC <= 0.0 )
	{
		if ( SkipGi == 0 && SunOnly == 0 ) OutGi[id.xy] = 0.0;
		OutSun[id.xy] = 0.0;
		if ( SunOnly == 0 )
		{
			OutDirect[id.xy] = 0.0;
			OutRefl[id.xy] = 0.0;
		}
		return;
	}

	float3 nC = normalize( nDataC.xyz );
	float4 giC = ( SkipGi == 0 && SunOnly == 0 ) ? InGi.Load( int3( id.xy, 0 ) ) : 0.0;
	float4 sunC = InSun.Load( int3( id.xy, 0 ) );
	float4 dirC = SunOnly == 0 ? InDirect.Load( int3( id.xy, 0 ) ) : 0.0;
	float4 reflC = SunOnly == 0 ? InRefl.Load( int3( id.xy, 0 ) ) : 0.0;
	float roughC = SunOnly == 0 ? lerp( InMat.Load( int3( id.xy, 0 ) ).x, 0.04, saturate( ForceGloss ) ) : 1.0;
	bool blurRefl = SunOnly == 0 && ( ( DenoiseStep <= 1 && roughC >= 0.08 )
		|| ( DenoiseStep <= 2 && roughC >= 0.18 ) );

	// Estimate local noise scale from SVGF temporal moments + history length.
	// On pass 1 (step == 1) use pure geometry edge-stopping (depth + normal) so raw 2-spp GI confetti
	// is always erased immediately; passes 2/4/8 add generous variance-guided luminance stopping to
	// preserve wide shadow/bounce gradients without re-introducing salt-and-pepper noise.
	float4 momC = InMoments.Load( int3( id.xy, 0 ) );
	float varC = max( 0.0, momC.y - momC.x * momC.x );
	float stdC = sqrt( varC );
	float histLen = max( momC.z, 1.0 );
	float lumaC = Luma( giC.rgb );
	float strength = clamp( DenoiseStrength, 0.25, 2.5 );
	float sigmaZ = max( linC * 0.08 * strength, 4.0 );
	float baseL = lerp( 0.55, 0.16, saturate( ( histLen - 1.0 ) / 10.0 ) );
	float sigmaL = max( stdC * 3.5 * strength + baseL * strength, 0.12 * strength );
	// Mild dark-region widening so near-black GI stays smooth without flattening shadow/bounce detail.
	float darkBoost = 1.0 + 1.0 * ( 1.0 - saturate( lumaC / 0.05 ) );
	sigmaL *= darkBoost;
	sigmaL = max( sigmaL, 0.04 );
	float sigmaAo = lerp( 0.16, 0.32, saturate( ( strength - 0.5 ) * 0.5 ) );
	bool filterAo = DenoiseStep <= 2;
	float normalPow = lerp( 16.0, 4.0, saturate( ( strength - 0.5 ) * 0.5 ) );
	bool useLumaStop = DenoiseStep > 1;

	// 3x3 A-Trous kernel weights: [1, 2, 1] x [1, 2, 1] / 16 (isotropic, 4 passes = 36 taps total).
	static const float kW[3] = { 1.0, 2.0, 1.0 };

	// Contact-hardening sun filter: dilate minimum blocker penumbra across the matching 3x3 neighborhood
	// so tight contact shadows (boots, poles, wall seams) stay razor-sharp on BOTH sides of the edge,
	// while distant casters (roof eaves, tall buildings, trees) denoise into wide silky-soft penumbras!
	float sunFilter = 1.0;
	if ( ContactHardening != 0 )
	{
		float effPen = InShadowPenumbra.Load( int3( id.xy, 0 ) ).r;
		[unroll]
		for ( int py = -1; py <= 1; py++ )
		{
			[unroll]
			for ( int px = -1; px <= 1; px++ )
			{
				if ( px == 0 && py == 0 ) continue;
				int2 pc = int2( id.xy ) + int2( px, py ) * DenoiseStep;
				if ( any( pc < 0 ) || any( pc > maxOut ) ) continue;
				float4 pn = InNormal.Load( int3( pc, 0 ) );
				if ( pn.w <= 0.0 || abs( pn.w - linC ) > max( 10.0, linC * 0.08 ) || dot( normalize( pn.xyz ), nC ) < 0.85 ) continue;
				effPen = min( effPen, InShadowPenumbra.Load( int3( pc, 0 ) ).r );
			}
		}
		if ( DenoiseStep <= 1 ) sunFilter = lerp( 0.70, 0.98, effPen );
		else if ( DenoiseStep <= 2 ) sunFilter = smoothstep( 0.14, 0.42, effPen );
		else if ( DenoiseStep <= 4 ) sunFilter = smoothstep( 0.40, 0.75, effPen );
		else sunFilter = smoothstep( 0.68, 0.98, effPen );
	}
	else
	{
		// Smooth tight 1-texel stair-stepping on crisp sun shadows without smearing across wider passes.
		sunFilter = DenoiseStep <= 1 ? 0.80 : 0.0;
	}

	bool filterDir = SunOnly == 0 && DenoiseStep <= 2;
	float dirLumaC = filterDir ? Luma( dirC.rgb ) : 0.0;
	// Step 1 uses pure geometry stopping (depth + normal ONLY, no luma stop) so hard binary 2x2
	// shadow staircases actually smooth out cleanly while walls/corners/trim remain razor sharp;
	// step 2 adds mild luma stopping to polish diagonal edges without flattening shadow contrast.
	bool dirLumaStop = DenoiseStep > 1;
	float sigmaDir = max( 0.35 * max( dirLumaC, 0.35 ), 0.14 );

	bool doGi = SkipGi == 0 && SunOnly == 0;
	float4 giSum = giC * 4.0;
	float4 sunSum = float4( sunC.rgb * 4.0, 0.0 ); // .r (sunVis) weighted x4 to match wSunSum; .g/.b/.a pass through raw below
	float3 dirSum = dirC.rgb * 4.0;
	float aoSum = dirC.a * 4.0;
	float4 reflSum = reflC * 4.0;
	float wGiSum = 4.0;
	float wGeoSum = 4.0;
	float wDirSum = 4.0;
	float wAoSum = 4.0;
	float wSunSum = 4.0;
	float4 giSumR = giC * 4.0;
	float wGiSumR = 4.0;

	[unroll]
	for ( int oy = -1; oy <= 1; oy++ )
	{
		[unroll]
		for ( int ox = -1; ox <= 1; ox++ )
		{
			if ( ox == 0 && oy == 0 )
				continue;

			int2 tc = int2( id.xy ) + int2( ox, oy ) * DenoiseStep;
			if ( any( tc < 0 ) || any( tc > maxOut ) )
				continue;

			float4 nDataN = InNormal.Load( int3( tc, 0 ) );
			if ( nDataN.w <= 0.0 )
				continue;

			float depthDiff = abs( nDataN.w - linC );
			float nDot = saturate( dot( normalize( nDataN.xyz ), nC ) );
			float wN = depthDiff < 3.0 ? max( pow( nDot, normalPow * 0.5 ), 0.18 ) : pow( nDot, normalPow );

			float4 giN = 0.0;
			float wL = 1.0;
			if ( doGi )
			{
				giN = InGi.Load( int3( tc, 0 ) );
				wL = useLumaStop ? exp( -abs( Luma( giN.rgb ) - lumaC ) / sigmaL ) : 1.0;
				float wZr = exp( -depthDiff / ( sigmaZ * 3.0 ) );
				float wGiR = kW[ox + 1] * kW[oy + 1] * wZr * max( wN, 0.30 ) * wL;
				giSumR += giN * wGiR;
				wGiSumR += wGiR;
			}

			float wZ = exp( -depthDiff / sigmaZ );
			if ( wZ < 0.01 )
				continue;

			float wGeo = kW[ox + 1] * kW[oy + 1] * wZ * wN;
			float wSun = wGeo * sunFilter;
			if ( doGi )
			{
				float wGi = wGeo * wL;
				giSum += giN * wGi;
				wGiSum += wGi;
			}
			sunSum += InSun.Load( int3( tc, 0 ) ) * wSun;
			if ( SunOnly == 0 && ( filterDir || filterAo ) )
			{
				float4 dN = InDirect.Load( int3( tc, 0 ) );
				if ( filterDir )
				{
					// Anti-alias half-res dynamic-light shadow edges without bleeding through walls or flattening contrast.
					float wDir = dirLumaStop ? ( wGeo * exp( -abs( Luma( dN.rgb ) - dirLumaC ) / sigmaDir ) ) : wGeo;
					dirSum += dN.rgb * wDir;
					wDirSum += wDir;
				}
				if ( filterAo )
				{
					float wAo = wGeo * exp( -abs( dN.a - dirC.a ) / sigmaAo );
					aoSum += dN.a * wAo;
					wAoSum += wAo;
				}
			}
			if ( blurRefl )
				reflSum += InRefl.Load( int3( tc, 0 ) ) * wGeo;
			wGeoSum += wGeo;
			wSunSum += wSun;
		}
	}

	float invGeo = 1.0 / max( wGeoSum, 1e-4 );
	if ( doGi )
	{
		float4 outGi = giSum / max( wGiSum, 1e-4 );
		if ( wGiSum <= 4.05 && wGiSumR > 4.1 )
			outGi = giSumR / max( wGiSumR, 1e-4 );
		OutGi[id.xy] = outGi;
	}
	// .r = sunVis (denoised), .g = per-texel NdotL, .b = linear depth (NEVER blur — SoftRTUpsample keys on it!), .a = GGX spec (crisp)
	OutSun[id.xy] = float4( sunSum.r / max( wSunSum, 1e-4 ), sunC.g, sunC.b, sunC.a );
	if ( SunOnly == 0 )
	{
		float3 outDirRgb = filterDir ? ( dirSum / max( wDirSum, 1e-4 ) ) : dirC.rgb;
		float outAo = filterAo ? ( aoSum / max( wAoSum, 1e-4 ) ) : dirC.a;
		OutDirect[id.xy] = float4( outDirRgb, outAo );
		OutRefl[id.xy] = blurRefl ? ( reflSum * invGeo ) : reflC;
	}
}
