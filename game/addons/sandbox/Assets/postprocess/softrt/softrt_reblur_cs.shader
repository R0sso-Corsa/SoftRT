// SoftRT ReBLUR-lite recurrent GI denoiser (compute, runs at GI resolution):
// Inspired by NVIDIA NRD ReBLUR: replaces the heavy 4-pass half-res 4-buffer A-Trous GI chain with
// 2 lightweight GI-res passes using:
//   - 3x3 anti-firefly clamping (destroys isolated bright skylight/seam sparkles before accumulation)
//   - YCoCg luminance/chroma separation (prevents cyan/grey mottled blotches in dark interiors)
//   - hit-distance (hitT) & history-scaled 8-tap stochastically rotated Poisson disks
//   - world-space plane-distance edge stopping (razor-sharp corners & creases, no grazing-floor leaks)
//   - fast vs. slow history anti-lag fed back recurrently into PrevGi for rapid convergence w/o ghosting
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT ReBLUR-lite recurrent GI denoiser";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"

Texture2D<float4> InGi < Attribute( "InGi" ); >;                 // GI-res: rgb=gi, a=skyVis
Texture2D<float4> InMoments < Attribute( "InMoments" ); >;       // GI-res: m1, m2, histLen, dynLum
Texture2D<float4> InResPos < Attribute( "InResPos" ); >;         // GI-res: xyz=hitPos (or sky dir), w=M
Texture2D<float4> InResNorm < Attribute( "InResNorm" ); >;       // GI-res: xyz=hitNorm, w=isSky
Texture2D<float4> InReproj < Attribute( "InReproj" ); >;         // GI-res: xy=prevUv, z=valid, w=prevSkyVis
Texture2D<float4> InNormal < Attribute( "InNormal" ); >;         // half-res: xyz=normalWs, w=linDepth
Texture2D<float4> PrevNormal < Attribute( "PrevNormal" ); >;     // half-res: xyz=normalWs, w=linDepth
Texture2D<float4> InDirect < Attribute( "InDirect" ); >;         // half-res: rgb=dynDiffuse, a=ao
Texture2D<float4> PrevGi < Attribute( "PrevGi" ); >;             // GI-res recurrent output from last frame
Texture2D<float4> PrevMoments < Attribute( "PrevMoments" ); >;   // GI-res moments from last frame

RWTexture2D<float4> OutGi < Attribute( "OutGi" ); >;
RWTexture2D<float4> OutMoments < Attribute( "OutMoments" ); >;

int BlurPass < Attribute( "BlurPass" ); Default( 0 ); >;         // 0 = prefilter + temporal + tight Poisson, 1 = wide recurrent Poisson
float DenoiseStrength < Attribute( "DenoiseStrength" ); Default( 1.0 ); >;
float TemporalAlpha < Attribute( "TemporalAlpha" ); Default( 0.10 ); >;
float MaxBounceLuminance < Attribute( "MaxBounceLuminance" ); Default( 3.5 ); >;
float FramePhase < Attribute( "FramePhase" ); Default( 0.0 ); >;

static const float REBLUR_PI = 3.14159265;
static const float REBLUR_GOLDEN = 2.39996323;

// Low-discrepancy 8-tap Poisson disk inside unit circle (no grid banding, great radial coverage).
static const float2 kPoisson[8] =
{
	float2( -0.326, -0.406 ),
	float2( -0.840, -0.074 ),
	float2( -0.696,  0.457 ),
	float2( -0.203,  0.621 ),
	float2(  0.962, -0.195 ),
	float2(  0.473, -0.480 ),
	float2(  0.519,  0.767 ),
	float2(  0.185, -0.893 )
};

float3 RgbToYCoCg( float3 rgb )
{
	float co = rgb.r - rgb.b;
	float t = rgb.b + co * 0.5;
	float cg = rgb.g - t;
	float y = t + cg * 0.5;
	return float3( y, co, cg );
}

float3 YCoCgToRgb( float3 ycc )
{
	float t = ycc.x - ycc.z * 0.5;
	float g = ycc.z + t;
	float b = t - ycc.y * 0.5;
	float r = b + ycc.y;
	return max( float3( r, g, b ), 0.0 );
}

float Hash01( uint2 p, uint seed )
{
	uint h = p.x * 1664525u ^ p.y * 1013904223u ^ seed * 374761393u;
	h = ( h ^ ( h >> 15 ) ) * 2246822519u;
	h = ( h ^ ( h >> 13 ) ) * 3266489917u;
	h = h ^ ( h >> 16 );
	return float( h & 0x00FFFFFFu ) / 16777216.0;
}

float3 ReconstructPosAtGi( float2 uv, float linDepth, uint dW, uint dH )
{
	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
	float3 depthPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
	float3 viewDir = normalize( g_vCameraPositionWs - depthPos );
	float camDist = linDepth / max( dot( -viewDir, g_vCameraDirWs.xyz ), 0.05 );
	return g_vCameraPositionWs - viewDir * camDist;
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint w, h;
	OutGi.GetDimensions( w, h );
	if ( id.x >= w || id.y >= h )
		return;

	int2 maxOut = int2( w, h ) - 1;
	uint nW, nH;
	InNormal.GetDimensions( nW, nH );
	float2 invW = 1.0 / float2( w, h );
	float2 uvC = ( float2( id.xy ) + 0.5 ) * invW;
	int2 nPxC = clamp( int2( uvC * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
	float4 nDataC = InNormal.Load( int3( nPxC, 0 ) );
	float linC = nDataC.w;

	if ( linC <= 0.0 )
	{
		OutGi[id.xy] = float4( 0.0, 0.0, 0.0, 1.0 );
		OutMoments[id.xy] = float4( 0.0, 0.0, 1.0, 0.0 );
		return;
	}

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	float3 nC = normalize( nDataC.xyz );
	float3 worldPosC = ReconstructPosAtGi( uvC, linC, dW, dH );

	float4 giC = InGi.Load( int3( id.xy, 0 ) );
	float4 momC = InMoments.Load( int3( id.xy, 0 ) );
	float4 resPos = InResPos.Load( int3( id.xy, 0 ) );
	float4 resNorm = InResNorm.Load( int3( id.xy, 0 ) );
	float strength = clamp( DenoiseStrength, 0.25, 2.5 );

	// Hit-distance scaling: keep tight crevices/contact corners razor sharp, open wide dark rooms smoothly!
	float hitT = ( resNorm.w > 0.5 ) ? ( linC * 2.0 ) : length( resPos.xyz - worldPosC );
	float normHitT = saturate( hitT / max( linC * 0.55, 24.0 ) );
	float hitScale = lerp( 0.42, 1.0, normHitT );

	// Scale pixel radius gently when GI grid is coarser/finer relative to half-res.
	float gridScale = clamp( float( nW ) / max( float( w ), 1.0 ), 0.75, 2.0 );
	float sigmaPlane = max( linC * 0.020 * strength, 2.0 );
	uint seed = uint( FramePhase * 2048.0 );
	float rot = Hash01( id.xy, seed + ( BlurPass == 0 ? 73u : 293u ) ) * ( 2.0 * REBLUR_PI ) + float( BlurPass ) * REBLUR_GOLDEN;
	float cs = cos( rot ), sn = sin( rot );
	float2x2 rotMat = float2x2( cs, -sn, sn, cs );

	if ( BlurPass == 0 )
	{
		// ---- Pass 0: 3x3 anti-firefly clamp + YCoCg tight Poisson preblur + fast/slow temporal feedback ----
		float3 yccC = RgbToYCoCg( max( giC.rgb, 0.0 ) );
		float skyC = saturate( giC.a );

		// 3x3 plane-aware anti-firefly neighborhood (suppresses isolated skylight/seam pinpricks BEFORE temporal EMA).
		float3 nbSum = yccC;
		float nbYSum = yccC.x;
		float nbYSqSum = yccC.x * yccC.x;
		float nbCnt = 1.0;
		[unroll]
		for ( int oy = -1; oy <= 1; oy++ )
		{
			[unroll]
			for ( int ox = -1; ox <= 1; ox++ )
			{
				if ( ox == 0 && oy == 0 ) continue;
				int2 tc = clamp( int2( id.xy ) + int2( ox, oy ), int2( 0, 0 ), maxOut );
				float2 tUv = ( float2( tc ) + 0.5 ) * invW;
				int2 nTc = clamp( int2( tUv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
				float4 nN = InNormal.Load( int3( nTc, 0 ) );
				if ( nN.w <= 0.0 || abs( nN.w - linC ) > max( 14.0, linC * 0.14 ) || dot( normalize( nN.xyz ), nC ) < 0.80 )
					continue;
				float3 yccN = RgbToYCoCg( max( InGi.Load( int3( tc, 0 ) ).rgb, 0.0 ) );
				nbSum += yccN;
				nbYSum += yccN.x;
				nbYSqSum += yccN.x * yccN.x;
				nbCnt += 1.0;
			}
		}
		float meanY = nbYSum / nbCnt;
		float stdY = sqrt( max( 0.0, nbYSqSum / nbCnt - meanY * meanY ) );
		float fireflyCap = min( MaxBounceLuminance, max( meanY + max( stdY * 2.2, 0.12 ), 0.18 ) );
		if ( yccC.x > fireflyCap )
		{
			float sc = fireflyCap / max( yccC.x, 1e-4 );
			yccC *= sc;
		}

		// Tight 8-tap rotated Poisson preblur (smooths raw 1-spp GI before history blend).
		float radius0 = clamp( ( 3.2 + 2.8 * hitScale ) * strength * ( gridScale > 1.25 ? 0.85 : 1.0 ), 2.0, 9.0 );
		float3 yccAccum = yccC * 1.5;
		float skyAccum = skyC * 1.5;
		float wAccum = 1.5;
		[unroll]
		for ( int i = 0; i < 8; i++ )
		{
			float2 off = mul( rotMat, kPoisson[i] ) * radius0;
			int2 tc = int2( round( float2( id.xy ) + off ) );
			if ( any( tc < 0 ) || any( tc > maxOut ) )
				continue;
			float2 tUv = ( float2( tc ) + 0.5 ) * invW;
			int2 nTc = clamp( int2( tUv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
			float4 nDataN = InNormal.Load( int3( nTc, 0 ) );
			if ( nDataN.w <= 0.0 )
				continue;
			float3 nN = normalize( nDataN.xyz );
			float nDot = dot( nN, nC );
			if ( nDot < 0.72 )
				continue;
			float3 pN = ReconstructPosAtGi( tUv, nDataN.w, dW, dH );
			float planeDist = abs( dot( pN - worldPosC, nC ) );
			float wPlane = exp( -planeDist / ( sigmaPlane * 1.4 ) );
			if ( wPlane < 0.02 )
				continue;
			float4 giN = InGi.Load( int3( tc, 0 ) );
			float3 yccN = RgbToYCoCg( max( giN.rgb, 0.0 ) );
			if ( yccN.x > fireflyCap )
				yccN *= fireflyCap / max( yccN.x, 1e-4 );
			float wt = wPlane * pow( saturate( nDot ), 8.0 );
			yccAccum += yccN * wt;
			skyAccum += saturate( giN.a ) * wt;
			wAccum += wt;
		}
		float3 curYcc = yccAccum / max( wAccum, 1e-4 );
		float curSky = skyAccum / max( wAccum, 1e-4 );

		// Recurrent temporal accumulation with plane-gated 2x2 bilateral gather + fast/slow anti-lag.
		float4 reproj = InReproj.Load( int3( id.xy, 0 ) );
		float dynLum = dot( InDirect.Load( int3( nPxC, 0 ) ).rgb, float3( 0.2126729, 0.7151522, 0.0721750 ) );
		float histLen = 1.0;
		float m1 = curYcc.x;
		float m2 = curYcc.x * curYcc.x;

		if ( reproj.z > 0.5 )
		{
			float2 gSize = float2( w, h );
			float2 pPos = reproj.xy * gSize - 0.5;
			float2 pFloor = floor( pPos );
			float2 pFrac = pPos - pFloor;
			float maxDz = max( 6.0, linC * 0.07 );
			float sigmaZHist = max( 2.5, linC * 0.035 );

			float4 pGi = 0.0;
			float4 pMom = 0.0;
			float wSum = 0.0;
			[unroll]
			for ( int oy = 0; oy < 2; oy++ )
			{
				[unroll]
				for ( int ox = 0; ox < 2; ox++ )
				{
					int2 tc = int2( pFloor ) + int2( ox, oy );
					if ( any( tc < 0 ) || any( tc > maxOut ) )
						continue;
					float2 tUv = ( float2( tc ) + 0.5 ) * invW;
					int2 nTc = clamp( int2( tUv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
					float4 tNorm = PrevNormal.Load( int3( nTc, 0 ) );
					if ( tNorm.w <= 0.0 )
						continue;
					float nDot = dot( normalize( tNorm.xyz ), nC );
					float dZ = abs( tNorm.w - linC );
					if ( nDot <= 0.86 || dZ > maxDz )
						continue;
					float bw = ( ox == 0 ? ( 1.0 - pFrac.x ) : pFrac.x ) * ( oy == 0 ? ( 1.0 - pFrac.y ) : pFrac.y );
					float wt = bw * exp( -dZ / sigmaZHist ) * pow( saturate( nDot ), 4.0 );
					if ( wt <= 1e-5 )
						continue;
					pGi += PrevGi.Load( int3( tc, 0 ) ) * wt;
					pMom += PrevMoments.Load( int3( tc, 0 ) ) * wt;
					wSum += wt;
				}
			}

			if ( wSum > 1e-4 )
			{
				float invS = 1.0 / wSum;
				pGi *= invS;
				pMom *= invS;
				float3 prevYcc = RgbToYCoCg( max( pGi.rgb, 0.0 ) );

				// Fast vs. slow history anti-lag: dark noise never falsely resets history, real light/beam changes respond immediately.
				float dynAbs = abs( dynLum - pMom.w );
				float dynDelta = dynAbs < 0.06 ? 0.0 : ( dynAbs / max( max( dynLum, pMom.w ), 0.25 ) );
				float curYDelta = abs( curYcc.x - prevYcc.x ) / max( max( curYcc.x, prevYcc.x ), 0.22 );
				bool fastReset = dynDelta > 0.35;
				histLen = fastReset ? 2.0 : min( pMom.z + 1.0, 32.0 );
				float baseAlpha = fastReset ? 0.38 : clamp( TemporalAlpha, 0.04, 0.5 );
				// Slightly accelerate convergence on genuine large macro shifts while keeping dark low-SNR super stable.
				float shiftBoost = ( curYDelta > 0.65 && pMom.z > 6.0 ) ? 0.14 : 0.0;
				float aGi = max( baseAlpha + shiftBoost, 1.0 / histLen );
				float aChroma = max( baseAlpha * 0.75, 1.0 / histLen );
				float aMom = max( 0.14, 1.0 / histLen );

				// Soft YCoCg history clamp keeps extreme old outliers out without boiling dark scenes.
				float clampStd = max( stdY * 3.0, 0.14 );
				prevYcc.x = clamp( prevYcc.x, max( 0.0, meanY - clampStd ), meanY + clampStd * 1.4 );

				curYcc.x = lerp( prevYcc.x, curYcc.x, aGi );
				curYcc.yz = lerp( prevYcc.yz, curYcc.yz, aChroma );
				curSky = lerp( pGi.a, curSky, aGi );
				m1 = lerp( pMom.x, curYcc.x, aMom );
				m2 = lerp( pMom.y, curYcc.x * curYcc.x, aMom );
			}
		}

		OutGi[id.xy] = float4( YCoCgToRgb( curYcc ), saturate( curSky ) );
		OutMoments[id.xy] = float4( m1, m2, histLen, dynLum );
		return;
	}

	// ---- Pass 1: Wide recurrent YCoCg 8-tap rotated Poisson stabilizer (exponential multi-frame footprint!) ----
	float3 yccC = RgbToYCoCg( max( giC.rgb, 0.0 ) );
	float skyC = saturate( giC.a );
	float histLen = max( momC.z, 1.0 );
	float varY = max( 0.0, momC.y - momC.x * momC.x );
	float stdY = sqrt( varY );

	// Wider radius when history is short or room is open (high hitT); tight in converged corners.
	float histBoost = lerp( 1.65, 1.0, saturate( ( histLen - 1.0 ) / 14.0 ) );
	float radius1 = clamp( ( 6.5 + 8.5 * hitScale ) * histBoost * strength * ( gridScale > 1.25 ? 0.85 : 1.0 ), 4.0, 22.0 );

	// Variance-guided YCoCg stopping — generous in dark low-SNR rooms so concrete floors/ceilings never blotch.
	float darkBoost = 1.0 + 1.4 * ( 1.0 - saturate( yccC.x / 0.07 ) );
	float sigmaY = max( ( stdY * 3.8 + lerp( 0.45, 0.14, saturate( ( histLen - 1.0 ) / 12.0 ) ) ) * strength * darkBoost, 0.08 );
	float sigmaC = sigmaY * 1.45;

	float ySum = yccC.x * 1.4;
	float2 cSum = yccC.yz * 1.4;
	float skySum = skyC * 1.4;
	float wY = 1.4;
	float wC = 1.4;

	// Relaxed rescue gather for depth-isolated texels seen through chainlink/grate holes.
	float3 yccRescue = yccC * 1.4;
	float skyRescue = skyC * 1.4;
	float wRescue = 1.4;

	[unroll]
	for ( int i = 0; i < 8; i++ )
	{
		float2 off = mul( rotMat, kPoisson[i] ) * radius1;
		int2 tc = int2( round( float2( id.xy ) + off ) );
		if ( any( tc < 0 ) || any( tc > maxOut ) )
			continue;
		float2 tUv = ( float2( tc ) + 0.5 ) * invW;
		int2 nTc = clamp( int2( tUv * float2( nW, nH ) ), int2( 0, 0 ), int2( nW, nH ) - 1 );
		float4 nDataN = InNormal.Load( int3( nTc, 0 ) );
		if ( nDataN.w <= 0.0 )
			continue;

		float3 nN = normalize( nDataN.xyz );
		float nDot = saturate( dot( nN, nC ) );
		float3 pN = ReconstructPosAtGi( tUv, nDataN.w, dW, dH );
		float planeDist = abs( dot( pN - worldPosC, nC ) );

		float4 giN = InGi.Load( int3( tc, 0 ) );
		float3 yccN = RgbToYCoCg( max( giN.rgb, 0.0 ) );

		float wPr = exp( -planeDist / ( sigmaPlane * 4.0 ) );
		float wr = wPr * max( pow( nDot, 4.0 ), 0.25 );
		yccRescue += yccN * wr;
		skyRescue += saturate( giN.a ) * wr;
		wRescue += wr;

		if ( nDot < 0.78 )
			continue;
		float wPlane = exp( -planeDist / sigmaPlane );
		if ( wPlane < 0.015 )
			continue;

		float wGeo = wPlane * pow( nDot, 10.0 );
		float dy = abs( yccN.x - yccC.x );
		float dc = length( yccN.yz - yccC.yz );
		float wy = wGeo * exp( -dy / sigmaY );
		float wc = wGeo * exp( -dc / sigmaC );
		ySum += yccN.x * wy;
		cSum += yccN.yz * wc;
		skySum += saturate( giN.a ) * wy;
		wY += wy;
		wC += wc;
	}

	float3 outYcc = float3( ySum / max( wY, 1e-4 ), cSum / max( wC, 1e-4 ) );
	float outSky = skySum / max( wY, 1e-4 );
	if ( wY <= 1.45 && wRescue > 1.5 )
	{
		outYcc = yccRescue / max( wRescue, 1e-4 );
		outSky = skyRescue / max( wRescue, 1e-4 );
	}

	OutGi[id.xy] = float4( YCoCgToRgb( outYcc ), saturate( outSky ) );
	OutMoments[id.xy] = momC;
}
