// SoftRT BVH PBR composite: combines pure unlit PBR albedo (when baked lightmaps are overridden)
// with SVGF-denoised BVH sun shadows, GGX specular, dynamic lights (flashlight/weapons/lamps),
// 2-bounce colored GI, sky occlusion, emissives, and automatic material-driven BVH reflections.
// HEADER: Description = "SoftRT BVH PBR lighting composite";

import sbox.post.v1;

[Attribute( "SoftRTGi" )] Texture2D SoftRTGi;
[Attribute( "SoftRTSun" )] Texture2D SoftRTSun;
[Attribute( "SoftRTDirect" )] Texture2D SoftRTDirect;
[Attribute( "SoftRTRefl" )] Texture2D SoftRTRefl;
[Attribute( "SoftRTMat" )] Texture2D SoftRTMat;
[Attribute( "SoftRTAlbedo" )] Texture2D SoftRTAlbedo;
[Attribute( "SoftRTVmLight" )] Texture2D SoftRTVmLight;
[Attribute( "SoftRTVmTrace" )] Texture2D SoftRTVmTrace;
[Attribute( "SoftRTAmbShade" )] Texture2D SoftRTAmbShade;
[Attribute( "SoftRTNormalW" )] Texture2D SoftRTNormalW; // xyz=smooth normalWs, w=linDepth (half-res, bilinear-safe: vertex normals are smooth)

// ==== Composite-side full-resolution relief (self-contained; post-process dialect has no #include) ====
// The half-res trace buffers carry only SMOOTH lighting. All per-texel relief (normal-map NdotL,
// ambient-orientation lobe, parallax occlusion) is reconstructed here per FULL-RES pixel from the
// half-res surface identity (triangle index + atlas slot in SoftRTAmbShade.zw) plus the FULL-res
// depth — so high-frequency shading is synthesized at display resolution instead of magnified out
// of the 756x418 trace buffers (which displayed as 2x2 pixel blocks).
[Attribute( "BvhTriangles" )] StructuredBuffer<float4> g_BvhTrianglesRaw; // 3 float4s per tri: (A.xyz, Id), (AB.xyz, -), (AC.xyz, -)
[Attribute( "BvhTriUvs" )] StructuredBuffer<uint> g_BvhTriUvsRaw;          // 3 uints per tri: packed uv0/uv1/uv2 (f16 pairs)
[Attribute( "BvhBlendLayers" )] StructuredBuffer<float4> g_BvhBlendLayers;
[Attribute( "BvhTriBlends" )] StructuredBuffer<uint> g_BvhTriBlendsRaw;    // 3 uints per tri: packed rgb8 blend weights
[Attribute( "BvhLayerParams" )] StructuredBuffer<float4> g_BvhLayerParams;
[Attribute( "BvhNormalAtlas" )] Texture2D<float4> g_BvhNormalAtlas;
[Attribute( "BvhPbrAtlas" )] Texture2D<float4> g_BvhPbrAtlas;
[Attribute( "BvhAtlasParams" )] float4 BvhAtlasParams = float4( 1.0, 1.0, 1.0, 1.0 ); // grid, tileSize, invW, invH
[Attribute( "HasBvhNormalAtlas" )] int HasBvhNormalAtlas = 0;
[Attribute( "EnableTexturedRefl" )] int EnableTexturedRefl = 1;
[Attribute( "NormalStrength" )] float NormalStrength = 1.0;
[Attribute( "ParallaxStrength" )] float ParallaxStrength = 0.0;

float2 SoftRtCUnpackHalf2( uint p )
{
	return float2( f16tof32( p & 0xFFFFu ), f16tof32( p >> 16 ) );
}

float3 SoftRtCUnpackRgb8( uint p )
{
	return float3( float( p & 0xFFu ), float( ( p >> 8 ) & 0xFFu ), float( ( p >> 16 ) & 0xFFu ) ) * ( 1.0 / 255.0 );
}

float3 SoftRtCDecodeHemiOct( float2 vHemiOct )
{
	float2 vDiamond = float2( vHemiOct.x + vHemiOct.y - 1.00392163, vHemiOct.x - vHemiOct.y );
	float3 v = float3( vDiamond, 1.0 - abs( vDiamond.x ) - abs( vDiamond.y ) );
	return normalize( v );
}

float4 SoftRtCLayerParam( uint slot )
{
	uint n, stride;
	g_BvhLayerParams.GetDimensions( n, stride );
	return slot < n ? g_BvhLayerParams[slot] : float4( 1.0, 1.0, 0.5, 0.0 );
}

float2 SoftRtCAtlasUv( uint slot, float2 uv )
{
	uint grid = max( 1u, (uint)BvhAtlasParams.x );
	float tileSize = max( BvhAtlasParams.y, 4.0 );
	float inner = tileSize - 2.0;
	float tx = float( slot % grid );
	float ty = float( slot / grid );
	return ( float2( tx, ty ) * tileSize + 1.0 + frac( uv ) * inner ) * BvhAtlasParams.zw;
}

// Triangle fetch: returns A/AB/AC via out params from the raw float4 triplets.
void SoftRtCTri( uint triIdx, out float3 A, out float3 AB, out float3 AC )
{
	A = g_BvhTrianglesRaw[triIdx * 3u].xyz;
	AB = g_BvhTrianglesRaw[triIdx * 3u + 1u].xyz;
	AC = g_BvhTrianglesRaw[triIdx * 3u + 2u].xyz;
}

// Reconstructs the material UV for a full-res pixel (ray/plane intersect + least-squares barycentric)
// and the raw world-per-UV tangents for the screen-space albedo displacement. UV is affine across a
// triangle, so this is exact per-pixel (up to raster/BVH LOD differences on curved meshes).
bool SoftRtCTriUvFromWorld( uint triIdx, float3 camPos, float3 worldPos, out float2 uv, out float3 rawT, out float3 rawB, out float2 bary )
{
	uv = 0.0;
	rawT = 0.0;
	rawB = 0.0;
	bary = 0.0;
	uint uvN, uvStride;
	g_BvhTriUvsRaw.GetDimensions( uvN, uvStride );
	uint tn, tStride;
	g_BvhTrianglesRaw.GetDimensions( tn, tStride );
	if ( triIdx * 3u + 2u >= uvN || triIdx * 3u + 2u >= tn )
		return false;

	float3 A, AB, AC;
	SoftRtCTri( triIdx, A, AB, AC );
	uint u0 = g_BvhTriUvsRaw[triIdx * 3u];
	uint u1 = g_BvhTriUvsRaw[triIdx * 3u + 1u];
	uint u2 = g_BvhTriUvsRaw[triIdx * 3u + 2u];
	float2 uv0 = SoftRtCUnpackHalf2( u0 );
	float2 uv1 = SoftRtCUnpackHalf2( u1 );
	float2 uv2 = SoftRtCUnpackHalf2( u2 );

	float3 n = cross( AB, AC );
	float nLen = length( n );
	if ( nLen < 1e-9 )
		return false;
	n /= nLen;

	float3 dir = worldPos - camPos;
	float dn = dot( dir, n );
	if ( abs( dn ) < 1e-6 )
		return false;
	float t = dot( A - camPos, n ) / dn;
	float3 p = camPos + dir * t;

	float3 w = p - A;
	float a00 = dot( AB, AB );
	float a01 = dot( AB, AC );
	float a11 = dot( AC, AC );
	float b0 = dot( w, AB );
	float b1 = dot( w, AC );
	float det = a00 * a11 - a01 * a01;
	if ( abs( det ) < 1e-12 )
		return false;
	float bx = ( b0 * a11 - b1 * a01 ) / det;
	float by = ( a00 * b1 - a01 * b0 ) / det;
	if ( bx < -0.06 || by < -0.06 || bx + by > 1.06 )
		return false;
	bary = float2( bx, by );
	uv = uv0 + ( uv1 - uv0 ) * bx + ( uv2 - uv0 ) * by;
	if ( !all( isfinite( uv ) ) )
		return false;

	float2 dU1 = uv1 - uv0;
	float2 dU2 = uv2 - uv0;
	float uvDet = dU1.x * dU2.y - dU2.x * dU1.y;
	if ( abs( uvDet ) < 1e-12 )
		return false;
	rawT = ( AB * dU2.y - AC * dU1.y ) / uvDet;
	rawB = ( AC * dU1.x - AB * dU2.x ) / uvDet;
	return true;
}

// Tangent basis for the composite (Gram-Schmidt against the smooth normal — identical math to the
// trace's SoftRtTangentBasis, duplicated here because the post-process dialect cannot include it).
bool SoftRtCTangentBasis( uint triIdx, float3 smoothN, out float3 outT, out float3 outB )
{
	outT = float3( 1.0, 0.0, 0.0 );
	outB = float3( 0.0, 1.0, 0.0 );
	uint uvN, uvStride;
	g_BvhTriUvsRaw.GetDimensions( uvN, uvStride );
	uint tn, tStride;
	g_BvhTrianglesRaw.GetDimensions( tn, tStride );
	if ( triIdx * 3u + 2u >= uvN || triIdx * 3u + 2u >= tn )
		return false;

	float3 A, AB, AC;
	SoftRtCTri( triIdx, A, AB, AC );
	float2 uv0 = SoftRtCUnpackHalf2( g_BvhTriUvsRaw[triIdx * 3u] );
	float2 uv1 = SoftRtCUnpackHalf2( g_BvhTriUvsRaw[triIdx * 3u + 1u] );
	float2 uv2 = SoftRtCUnpackHalf2( g_BvhTriUvsRaw[triIdx * 3u + 2u] );
	float2 dU1 = uv1 - uv0;
	float2 dU2 = uv2 - uv0;
	float det = dU1.x * dU2.y - dU2.x * dU1.y;
	if ( abs( det ) < 1e-12 || !isfinite( det ) )
		return false;

	float r = 1.0 / det;
	float3 T = ( AB * dU2.y - AC * dU1.y ) * r;
	float3 B = ( AC * dU1.x - AB * dU2.x ) * r;

	T -= smoothN * dot( smoothN, T );
	float tLen = length( T );
	if ( tLen < 1e-5 || !isfinite( tLen ) )
		return false;
	T /= tLen;
	B -= smoothN * dot( smoothN, B ) + T * dot( T, B );
	float bLen = length( B );
	if ( bLen < 1e-5 || !isfinite( bLen ) )
		return false;
	B /= bLen;

	outT = T;
	outB = B;
	return true;
}

// Source 2 tangent-space normal -> world space, NormalStrength-blended toward flat +Z (same as trace).
float3 SoftRtCNormalTsToWs( uint triIdx, float3 smoothN, float3 normalTs )
{
	float3 t, b;
	if ( !SoftRtCTangentBasis( triIdx, smoothN, t, b ) )
		return smoothN;
	float s = clamp( NormalStrength, 0.0, 2.0 );
	float3 tilted = normalize( float3( normalTs.xy * s, max( normalTs.z, 0.05 ) ) );
	float3 n = normalize( t * tilted.x - b * tilted.y + smoothN * tilted.z );
	if ( !all( isfinite( n ) ) || dot( n, smoothN ) < 0.05 )
		return smoothN;
	return n;
}

// Parallax Occlusion Mapping with world tangents exposed (same march as the trace's, full-res here).
bool SoftRtCParallaxUv( uint slot, uint triIdx, float3 smoothN, float3 viewDirWs, float2 uv, float2 uvScale,
	out float2 outUv, out float3 outRawT, out float3 outRawB )
{
	outUv = uv;
	outRawT = 0.0;
	outRawB = 0.0;
	if ( ParallaxStrength <= 0.001 )
		return false;

	float3 t, b;
	if ( !SoftRtCTangentBasis( triIdx, smoothN, t, b ) )
		return false;

	float3 vTs = float3( dot( viewDirWs, t ), -dot( viewDirWs, b ), dot( viewDirWs, smoothN ) );
	vTs.z = abs( vTs.z );
	if ( vTs.z < 0.10 )
		return false;

	uint uvN, uvStride;
	g_BvhTriUvsRaw.GetDimensions( uvN, uvStride );
	uint tn, tStride;
	g_BvhTrianglesRaw.GetDimensions( tn, tStride );
	if ( triIdx * 3u + 2u >= uvN || triIdx * 3u + 2u >= tn )
		return false;
	float3 A, AB, AC;
	SoftRtCTri( triIdx, A, AB, AC );
	float2 uv0 = SoftRtCUnpackHalf2( g_BvhTriUvsRaw[triIdx * 3u] );
	float2 uv1 = SoftRtCUnpackHalf2( g_BvhTriUvsRaw[triIdx * 3u + 1u] );
	float2 uv2 = SoftRtCUnpackHalf2( g_BvhTriUvsRaw[triIdx * 3u + 2u] );
	float2 dU1 = uv1 - uv0;
	float2 dU2 = uv2 - uv0;
	float uvDet = dU1.x * dU2.y - dU2.x * dU1.y;
	if ( abs( uvDet ) < 1e-12 )
		return false;
	float3 rawT = ( AB * dU2.y - AC * dU1.y ) / uvDet;
	float3 rawB = ( AC * dU1.x - AB * dU2.x ) / uvDet;
	float worldPerUv = length( rawT );
	if ( worldPerUv < 1e-4 || !isfinite( worldPerUv ) )
		return false;
	outRawT = rawT;
	outRawB = rawB;

	float h0 = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, uv * uvScale ), 0 ).b;
	if ( h0 < 0.02 || h0 > 0.999 )
		return false;

	float depth = ( ParallaxStrength * 0.5 ) / worldPerUv;
	float2 delta = ( vTs.xy / max( vTs.z, 0.10 ) ) * depth;

	const int STEPS = 10;
	float2 stepUv = delta / float( STEPS );
	float2 curUv = uv + delta;
	float curLayer = 1.0;
	float stepL = 1.0 / float( STEPS );
	[unroll]
	for ( int i = 0; i < STEPS; i++ )
	{
		float h = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, curUv * uvScale ), 0 ).b;
		if ( h >= curLayer )
		{
			float hPrev = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, ( curUv + stepUv ) * uvScale ), 0 ).b;
			float after = h - curLayer;
			float before = ( curLayer + stepL ) - hPrev;
			float w = saturate( after / max( after + before, 1e-4 ) );
			outUv = curUv + stepUv * w;
			return true;
		}
		curLayer -= stepL;
		curUv -= stepUv;
	}
	return false;
}

// Blend-aware tangent-space normal fetch (layer 0 + optional B/C/D layers, matching the trace path).
float3 SoftRtCCompositeNormalTs( uint slot, uint triIdx, float2 bary, float2 uv )
{
	float4 lpA = SoftRtCLayerParam( slot );
	float2 aUvA = SoftRtCAtlasUv( slot, uv * lpA.xy );
	float3 normalTs = SoftRtCDecodeHemiOct( g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, aUvA, 0 ).rg );

	uint blN, blStride, tbN, tbStride;
	g_BvhBlendLayers.GetDimensions( blN, blStride );
	g_BvhTriBlendsRaw.GetDimensions( tbN, tbStride );
	if ( slot < blN && triIdx * 3u + 2u < tbN )
	{
		float4 layers = g_BvhBlendLayers[slot];
		if ( layers.y >= 0.0 || layers.z >= 0.0 || layers.w >= 0.0 )
		{
			float3 w0 = SoftRtCUnpackRgb8( g_BvhTriBlendsRaw[triIdx * 3u] );
			float3 w1 = SoftRtCUnpackRgb8( g_BvhTriBlendsRaw[triIdx * 3u + 1u] );
			float3 w2 = SoftRtCUnpackRgb8( g_BvhTriBlendsRaw[triIdx * 3u + 2u] );
			float3 bw = w0 * ( 1.0 - bary.x - bary.y ) + w1 * bary.x + w2 * bary.y;

			[unroll]
			for ( int li = 0; li < 3; li++ )
			{
				float bwv = li == 0 ? bw.x : ( li == 1 ? bw.y : bw.z );
				float layv = li == 0 ? layers.y : ( li == 1 ? layers.z : layers.w );
				if ( layv < 0.0 || bwv <= 0.004 )
					continue;
				uint sB = (uint)layv;
				float4 lpB = SoftRtCLayerParam( sB );
				float2 aUvB = SoftRtCAtlasUv( sB, uv * lpB.xy );
				float4 pbrB = g_BvhPbrAtlas.SampleLevel( g_sBilinearClamp, aUvB, 0 );
				// SoftRtBlendWeight (same curve as the trace): softness-biased mask reveal.
				float s = clamp( lpB.z, 0.1, 1.0 );
				float scaled = bwv * ( 1.0 + s * 2.0 ) - s;
				float wt = lpB.w > 0.5 ? ( 1.0 - saturate( ( pbrB.b - ( scaled - s ) ) / ( s * 2.0 ) ) ) : saturate( bwv );
				normalTs = lerp( normalTs, SoftRtCDecodeHemiOct( g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, aUvB, 0 ).rg ), wt );
			}
		}
	}
	return normalTs;
}

float SoftRTLoadRawZ( int2 cell, int2 maxCell )
{
	return g_tDepthChain.Load( int3( clamp( cell, int2( 0, 0 ), maxCell ), 0 ) ).r;
}

float SoftRTLinear( float2 uv, float normZ )
{
	float3 ndc = float3( uv.x * 2.0 - 1.0, ( 1.0 - uv.y ) * 2.0 - 1.0, normZ );
	float4 vs = mul( g_matProjectionToView, float4( ndc, 1.0 ) );
	return -( vs.z / vs.w );
}

void SoftRTUpsample( float2 uv, float linC, float2 depthSize, int2 maxCell, out float4 outGi, out float4 outSun, out float4 outDirect, out float4 outRefl, out float4 outBvhAlbedo, out float4 outMat, out float4 outReliefId )
{
	uint gW, gH;
	SoftRTGi.GetDimensions( gW, gH );
	if ( gW == 0 || gH == 0 )
	{
		outGi = float4( 0.0, 0.0, 0.0, 1.0 );
		outSun = float4( 1.0, 1.0, linC, 0.0 );
		outDirect = 0.0;
		outRefl = 0.0;
		outBvhAlbedo = 0.0;
		outMat = float4( 0.75, 0.0, 0.0, 1.0 );
		return;
	}

	float2 gSize = float2( gW, gH );
	float2 invG = 1.0 / gSize;
	// NOTE: no rounding of the bilinear tap positions — rounding uv*gSize to integer cells snaps
	// the 4 taps to a single half-res texel center, turning bilinear upsample into point sampling
	// (visible 4x4 pixel blocks / pixelated lighting after the NdotL passthrough made it visible).
	float2 base = uv * gSize - 0.5;
	float sigmaZ = max( linC * 0.03, 2.0 );

	float4 giSum = 0.0;
	float4 sunSum = 0.0;
	float4 dirSum = 0.0;
	float4 reflSum = 0.0;
	float3 albSum = 0.0;
	float albWSum = 0.0;
	float wSum = 0.0;
	float bestMatD = 1e9;
	outMat = float4( 0.75, 0.0, 0.0, -1.0 );
	outReliefId = float4( -1.0, -1.0, -1.0, 0.0 ); // x=triIdx>>10, y=triIdx&1023, z=atlas slot (-1 = no relief); point-selected, never bilinear

	[unroll]
	for ( int oy = 0; oy < 2; oy++ )
	{
		[unroll]
		for ( int ox = 0; ox < 2; ox++ )
		{
			float2 tUv = clamp( ( base + float2( ox, oy ) ) * invG, invG * 0.5, 1.0 - invG * 0.5 );
			float rawN = SoftRTLoadRawZ( int2( tUv * depthSize ), maxCell );
			if ( rawN <= 0.0 || rawN > 0.99 )
				continue;

			float4 sN = SoftRTSun.SampleLevel( g_sPointClamp, tUv, 0 );
			// Reject sky/viewmodel half-res texels (linDepth == 0) so they never bleed bright sun/sky halos around silhouettes.
			if ( sN.b <= 0.0 )
				continue;

			float linN = sN.b;
			float dZ = abs( linN - linC );
			// Bilinear fractions (weights by sub-cell position) restore smooth full-res reconstruction;
			// depth rejection still guards silhouettes. Without these, every pixel in a 2x2 half-res
			// cell gets the same block average -> 4x4 pixel blocks once NdotL relief became crisp.
			float2 f = uv * gSize - 0.5 - floor( uv * gSize - 0.5 );
			float2 fracW = float2( ox == 0 ? ( 1.0 - f.x ) : f.x, oy == 0 ? ( 1.0 - f.y ) : f.y );
			float w = exp( -dZ / sigmaZ ) * ( fracW.x * fracW.y ) * 4.0;
			giSum += SoftRTGi.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			sunSum += sN * w;
			dirSum += SoftRTDirect.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			reflSum += SoftRTRefl.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			float4 aN = SoftRTAlbedo.SampleLevel( g_sPointClamp, tUv, 0 );
			if ( aN.a > 0.5 )
			{
				albSum += aN.rgb * w;
				albWSum += w;
			}
			float4 mN = SoftRTMat.SampleLevel( g_sPointClamp, tUv, 0 );
			if ( mN.w >= -0.5 && dZ < bestMatD )
			{
				bestMatD = dZ;
				outMat = mN;
				float4 rN = SoftRTAmbShade.SampleLevel( g_sPointClamp, tUv, 0 );
				// identity split to survive RGBA16F: r=penumbra, g=slot, b=triIdx>>10, a=triIdx&1023
				outReliefId = float4( rN.b, rN.a, rN.g, 0.0 );
			}
			wSum += w;
		}
	}

	if ( wSum > 1e-4 )
	{
		float invW = 1.0 / wSum;
		outGi = giSum * invW;
		outSun = sunSum * invW;
		outDirect = dirSum * invW;
		outRefl = reflSum * invW;
		outBvhAlbedo = albWSum > 1e-4 ? float4( albSum / albWSum, 1.0 ) : 0.0;
	}
	else
	{
		// Fallback to nearest non-viewmodel/sky half-res texel (never bilinearly blend across a viewmodel sentinel).
		outGi = 0.0;
		outSun = 0.0;
		outDirect = 0.0;
		outRefl = 0.0;
		outBvhAlbedo = 0.0;
		float bestD = 1e9;
		[unroll]
		for ( int oy = -1; oy <= 1; oy++ )
		{
			[unroll]
			for ( int ox = -1; ox <= 1; ox++ )
			{
				float2 tUv = clamp( ( floor( uv * gSize ) + 0.5 + float2( ox, oy ) ) * invG, invG * 0.5, 1.0 - invG * 0.5 );
				float4 sN = SoftRTSun.SampleLevel( g_sPointClamp, tUv, 0 );
				if ( sN.b <= 0.0 )
					continue;
				float d = abs( sN.b - linC );
				if ( d < bestD )
				{
					bestD = d;
					outGi = SoftRTGi.SampleLevel( g_sPointClamp, tUv, 0 );
					outSun = sN;
					outDirect = SoftRTDirect.SampleLevel( g_sPointClamp, tUv, 0 );
					outRefl = SoftRTRefl.SampleLevel( g_sPointClamp, tUv, 0 );
					outBvhAlbedo = SoftRTAlbedo.SampleLevel( g_sPointClamp, tUv, 0 );
					float4 mN = SoftRTMat.SampleLevel( g_sPointClamp, tUv, 0 );
					if ( mN.w >= -0.5 )
						outMat = mN;
				}
			}
		}
	}
}

float SoftRTSkyHash21( float2 p )
{
	p = frac( p * float2( 123.34, 456.21 ) );
	p += dot( p, p + 45.32 );
	return frac( p.x * p.y );
}

float SoftRTSkyNoise( float2 p )
{
	float2 i = floor( p );
	float2 f = frac( p );
	float2 u = f * f * ( 3.0 - 2.0 * f );
	return lerp(
		lerp( SoftRTSkyHash21( i ), SoftRTSkyHash21( i + float2( 1.0, 0.0 ) ), u.x ),
		lerp( SoftRTSkyHash21( i + float2( 0.0, 1.0 ) ), SoftRTSkyHash21( i + float2( 1.0, 1.0 ) ), u.x ),
		u.y
	);
}

float SoftRTSkyFbm( float2 p )
{
	float v = 0.0;
	float a = 0.5;
	float2x2 rot = float2x2( 0.80, -0.60, 0.60, 0.80 );
	[unroll]
	for ( int i = 0; i < 4; i++ )
	{
		v += a * SoftRTSkyNoise( p );
		p = mul( rot, p ) * 2.05 + float2( 13.7, 7.3 );
		a *= 0.5;
	}
	return v;
}

float3 SoftRTEvalProceduralSky( float3 dir, float3 sunDir, float3 sunColor, float3 skyZenith, float3 skyHorizon, float cloudiness, float starStrength, float skyTime )
{
	float3 d = normalize( dir );
	float3 s = normalize( sunDir );

	float up = saturate( d.z );
	float horizonBand = pow( 1.0 - up, 5.0 );
	float3 sky = lerp( skyHorizon, skyZenith, pow( up, 0.52 ) );

	float sunCos = saturate( dot( d, s ) );
	float miePower = cloudiness > 0.7 ? 6.0 : 12.0;
	float mieStrength = cloudiness > 0.7 ? 0.14 : ( starStrength > 0.1 ? 0.18 : 0.32 );
	sky += sunColor * ( pow( sunCos, miePower ) * mieStrength );

	if ( s.z < 0.35 && starStrength < 0.2 )
	{
		float lowSun = saturate( 1.0 - s.z / 0.35 );
		sky = lerp( sky, skyHorizon * 1.15 + sunColor * 0.10, horizonBand * lowSun * 0.45 );
	}

	if ( d.z < 0.0 )
		sky = lerp( skyHorizon * 0.85, skyHorizon * 0.28, saturate( -d.z * 3.0 ) );

	if ( starStrength > 0.01 && d.z > 0.01 )
	{
		float2 starUv = d.xy / max( d.z + 0.35, 0.15 ) * 210.0;
		float2 cell = floor( starUv );
		float2 f = frac( starUv ) - 0.5;
		float rnd = SoftRTSkyHash21( cell );
		if ( rnd > 0.992 )
		{
			float twinkle = 0.72 + 0.28 * sin( skyTime * 1.8 + rnd * 91.0 );
			float star = smoothstep( 0.26, 0.02, length( f ) ) * twinkle * smoothstep( 0.01, 0.22, d.z );
			float3 starCol = lerp( float3( 0.78, 0.86, 1.0 ), float3( 1.0, 0.92, 0.80 ), frac( rnd * 37.0 ) );
			sky += starCol * ( star * starStrength * 2.2 );
		}
	}

	if ( d.z > -0.02 )
	{
		float diskFade = smoothstep( -0.02, 0.03, d.z );
		float overcastFade = saturate( 1.0 - cloudiness * 0.85 );
		if ( starStrength > 0.1 )
		{
			float moon = smoothstep( 0.9991, 0.99955, sunCos ) * diskFade;
			float moonHalo = pow( sunCos, 160.0 ) * 0.35 * diskFade;
			sky += float3( 0.82, 0.88, 1.0 ) * ( moon * 2.8 + moonHalo ) * overcastFade;
		}
		else
		{
			float sunDisc = smoothstep( 0.99915, 0.9996, sunCos ) * diskFade;
			float sunCorona = pow( sunCos, 96.0 ) * 0.85 * diskFade;
			sky += sunColor * ( sunDisc * 4.5 + sunCorona * 0.55 ) * overcastFade;
		}
	}

	if ( cloudiness > 0.01 && d.z > 0.01 )
	{
		float domeScale = 1.0 / max( d.z + 0.18, 0.18 );
		float2 cloudUv = d.xy * domeScale * 1.15 + float2( skyTime * 0.012, skyTime * 0.005 );
		float n = SoftRTSkyFbm( cloudUv );
		float cover = lerp( 0.66, 0.24, saturate( cloudiness ) );
		float density = smoothstep( cover, min( cover + 0.34, 0.98 ), n ) * smoothstep( 0.01, 0.20, d.z ) * lerp( 0.72, 0.96, saturate( cloudiness ) );
		float nSun = SoftRTSkyFbm( cloudUv + s.xy * 0.09 );
		float silver = saturate( ( n - nSun ) * 2.8 + 0.55 );
		float3 cloudDark = cloudiness > 0.7 ? lerp( skyZenith * 0.65, float3( 0.26, 0.29, 0.33 ), 0.55 ) : lerp( skyZenith * 0.55, skyHorizon * 0.58, 0.45 );
		float3 cloudBright = cloudiness > 0.7 ? lerp( skyHorizon * 0.92, float3( 0.62, 0.66, 0.72 ), 0.55 ) : lerp( skyHorizon * 1.20, sunColor * 0.82, starStrength > 0.1 ? 0.35 : 0.65 );
		float3 cloudCol = lerp( cloudDark, cloudBright, silver );
		cloudCol += sunColor * ( pow( sunCos, 10.0 ) * 0.28 * ( 1.0 - density * 0.55 ) );
		sky = lerp( sky, cloudCol, density );
	}

	return max( sky, 0.0 );
}

public struct SoftRT : IPostProcess
{
	int OverrideLighting = 1;
	int ViewMode = 0;
	int ViewmodelLighting = 1;
	int EnablePbrMaterials = 1;
	int EnableRTAO = 1;
	int EnableSSS = 1;
	int SkyOverride = 0;

	float3 SunDirection = float3( 0.45, 0.35, 0.82 );
	// NOTE: NormalStrength / ParallaxStrength are declared (attribute-bound) by softrt_bvh_common.slangh below.
	float3 SunColor = float3( 2.8, 2.6, 2.25 );
	float3 SkyZenith = float3( 0.28, 0.42, 0.65 );
	float3 SkyHorizon = float3( 0.62, 0.66, 0.70 );
	float SkyCloudiness = 0.35;
	float SkyStars = 0.0;
	float SkyTime = 0.0;
	float SunIntensity = 1.0;
	float GiIntensity = 0.95;
	float AmbientStrength = 0.12;
	float AoStrength = 0.85;
	float SssStrength = 0.65;
	float ReflectionStrength = 1.0;
	float SpecularStrength = 1.0;
	float Exposure = 1.0;

	public float4 Shade( PostInput i )
	{
		float4 baseSample = i.Scene( i.Uv );
		float3 albedo = max( baseSample.rgb, 0.0 );

		if ( ViewMode == 1 )
			return baseSample;

		uint dW, dH, dLevels;
		g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
		if ( dW == 0 || dH == 0 )
			return baseSample;

		float2 depthSize = float2( dW, dH );
		int2 maxCell = int2( dW, dH ) - 1;
		int2 cell = clamp( int2( i.Uv * depthSize ), int2( 0, 0 ), maxCell );
		float rawZ = SoftRTLoadRawZ( cell, maxCell );

		// Render matching procedural Time-of-Day sky when overridden; keep original map sky on MapDefault.
		if ( rawZ <= 0.0 )
		{
			if ( OverrideLighting == 0 || SkyOverride == 0 )
				return baseSample;
			float2 ndc = float2( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0 );
			float4 vs = mul( g_matProjectionToView, float4( ndc, 0.5, 1.0 ) );
			float3 rayDirWs = normalize( Vector3VsToWs( vs.xyz / vs.w ) );
			float3 skyCol = SoftRTEvalProceduralSky( rayDirWs, SunDirection, SunColor, SkyZenith, SkyHorizon, SkyCloudiness, SkyStars, SkyTime );
			return float4( max( skyCol * Exposure, 0.0 ), baseSample.a );
		}

		// Light first-person weapon & hands (0.99-1.0 depth slice) with per-pixel ray-traced BVH shadows
		// and dynamic lights from SoftRTVmTrace (so shadow edges & lamps sweep smoothly across fingers & gun!),
		// combined with balanced smooth bounce GI from the camera probe (SoftRTVmLight) so hands never overexpose.
		if ( rawZ > 0.99 )
		{
			if ( OverrideLighting == 0 || ViewMode != 0 || ViewmodelLighting == 0 )
				return baseSample;

			float4 vmSunSky = SoftRTVmLight.Load( int3( 0, 0, 0 ) );
			float3 vmGi = max( SoftRTVmLight.Load( int3( 1, 0, 0 ) ).rgb, 0.0 );
			float3 vmDynFallback = max( SoftRTVmLight.Load( int3( 2, 0, 0 ) ).rgb, 0.0 );
			float vmSkyVis = saturate( vmSunSky.y );

			// Depth-aware 3x3 Gaussian gather strictly over viewmodel-only texels (turns 2-tap ordered Bayer
			// into a grain-free, silky-smooth sweeping penumbra across fingers & gun with zero world-edge bleed!).
			uint vW, vH;
			SoftRTVmTrace.GetDimensions( vW, vH );
			float3 vmDirect = 0.0;
			float vmSunVis = saturate( vmSunSky.x );
			bool gotVmTrace = false;
			if ( vW > 0 && vH > 0 )
			{
				float2 vSize = float2( vW, vH );
				float2 invV = 1.0 / vSize;
				float2 cBase = floor( i.Uv * vSize ) + 0.5;
				float3 dirSum = 0.0;
				float visSum = 0.0;
				float wSum = 0.0;
				static const float kVm[3] = { 1.0, 2.0, 1.0 };
				[unroll]
				for ( int oy = -1; oy <= 1; oy++ )
				{
					[unroll]
					for ( int ox = -1; ox <= 1; ox++ )
					{
						float2 tUv = clamp( ( cBase + float2( ox, oy ) ) * invV, invV * 0.5, 1.0 - invV * 0.5 );
						float4 vt = SoftRTVmTrace.SampleLevel( g_sPointClamp, tUv, 0 );
						if ( vt.a < -0.5 ) continue;
						float zN = SoftRTLoadRawZ( int2( tUv * depthSize ), maxCell );
						if ( zN <= 0.99 ) continue;
						float zW = exp( -abs( zN - rawZ ) * 1800.0 );
						float w = kVm[ox + 1] * kVm[oy + 1] * max( zW, 0.05 );
						dirSum += max( vt.rgb, 0.0 ) * w;
						visSum += saturate( vt.a ) * w;
						wSum += w;
					}
				}
				if ( wSum > 1e-4 )
				{
					vmDirect = dirSum / wSum;
					vmSunVis = visSum / wSum;
					gotVmTrace = true;
				}
			}

			if ( !gotVmTrace )
				vmDirect = SunColor * ( SunIntensity * vmSunVis * 0.45 ) + vmDynFallback * 0.65;

			float nightDark = saturate( SkyStars );
			float3 vmSkyFill = lerp( SkyHorizon, SkyZenith, 0.45 );
			float3 vmIndirect = vmGi * ( GiIntensity * 0.48 )
				+ vmSkyFill * ( vmSkyVis * AmbientStrength * lerp( 0.60, 0.14, nightDark ) );
			float3 vmLight = max( vmDirect + vmIndirect, lerp( float3( 0.025, 0.025, 0.028 ), float3( 0.003, 0.004, 0.007 ), nightDark ) );
			// Gentle outdoor highlight shoulder so skin & white gun plastics keep full detail in bright sunlight.
			float vmL = dot( vmLight, float3( 0.2126729, 0.7151522, 0.0721750 ) );
			if ( vmL > 0.001 )
				vmLight *= ( vmL / ( 1.0 + vmL / 3.2 ) ) / vmL;

			float3 vmLit = baseSample.rgb * vmLight + max( baseSample.rgb - 0.98, 0.0 );
			return float4( max( vmLit * Exposure, 0.0 ), baseSample.a );
		}

		float normZ = Depth::Normalize( rawZ );
		float linC = SoftRTLinear( i.Uv, normZ );

		float4 gi, sun, dynDirect, refl, bvhAlbedo, mat, reliefId;
		SoftRTUpsample( i.Uv, linC, depthSize, maxCell, gi, sun, dynDirect, refl, bvhAlbedo, mat, reliefId );
		// Avoid sentinel matKind=-1 (sky/viewmodel texels) flipping adjacent dark world edges into dynamic wrap lighting!
		if ( mat.w < -0.5 )
		{
			uint mW, mH;
			SoftRTMat.GetDimensions( mW, mH );
			float2 invM = mW > 0 && mH > 0 ? ( 1.0 / float2( mW, mH ) ) : 0.0;
			bool foundMat = false;
			[unroll]
			for ( int my = -1; my <= 1 && !foundMat; my++ )
			{
				[unroll]
				for ( int mx = -1; mx <= 1 && !foundMat; mx++ )
				{
					float4 mn = SoftRTMat.SampleLevel( g_sPointClamp, clamp( i.Uv + float2( mx, my ) * invM, 0.0, 1.0 ), 0 );
					if ( mn.w >= -0.5 )
					{
						mat = mn;
						foundMat = true;
					}
				}
			}
			if ( !foundMat )
				mat.w = 1.0;
		}

		float metallic = EnablePbrMaterials != 0 ? saturate( mat.y ) : 0.0;
		float emissive = EnablePbrMaterials != 0 ? max( mat.z, 0.0 ) : 0.0;
		float matKind = mat.w; // 0 = dynamic prop/player, 1 = static BVH, 2 = water

		float sunVis = saturate( sun.r );
		float ndotl = saturate( sun.g );
		float ggxSpec = max( sun.a, 0.0 );
		float skyVis = saturate( gi.a );
		float3 giColor = max( gi.rgb, 0.0 );
		float ambShade = 1.0;

		// ==== FULL-RES SURFACE RELIEF (the pixelation fix) ====
		// Every half-res buffer now carries only SMOOTH lighting. All per-texel relief — normal-map
		// NdotL, the ambient-orientation lobe, and parallax occlusion — is reconstructed here, per
		// full-res display pixel, from the half-res surface identity (triangle + atlas slot) plus the
		// FULL-res depth. High-frequency shading is synthesized at display resolution instead of being
		// magnified out of the 756x418 trace buffers (which displayed as 2x2 pixel blocks).
		float3 smoothN = float3( 0.0, 0.0, 1.0 );
		{
			uint nW, nH;
			SoftRTNormalW.GetDimensions( nW, nH );
			if ( nW > 0 && nH > 0 )
			{
				float4 nS = SoftRTNormalW.SampleLevel( g_sBilinearClamp, i.Uv, 0 );
				if ( nS.w > 0.0 && all( isfinite( nS.xyz ) ) )
				{
					float3 n = normalize( nS.xyz );
					if ( n.z != 0.0 || n.x != 0.0 || n.y != 0.0 )
						smoothN = n;
				}
			}
		}
		uint reliefSlot = (uint)max( reliefId.z, 0.0 );
		bool reliefOk = reliefId.x >= 0.0 && reliefId.y >= 0.0 && reliefId.z >= 0.0 && matKind > 0.5 && matKind < 1.5
			&& HasBvhNormalAtlas != 0 && EnableTexturedRefl != 0 && all( isfinite( smoothN ) );
		if ( reliefOk )
		{
			uint triIdx = (uint)reliefId.x * 1024u + (uint)reliefId.y;
			// Full-res world position from the full-res depth chain.
			float3 ndc = float3( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0, normZ );
			float4 wp4 = mul( g_matProjectionToWorld, float4( ndc, 1.0 ) );
			float3 worldPos = wp4.xyz / wp4.w;
			float3 toEye = g_vCameraPositionWs - worldPos;
			float toEyeDist = length( toEye );
			float3 viewToEye = toEyeDist > 1e-4 ? toEye / toEyeDist : -normalize( SunDirection );

			float2 uvTri; float3 rawT, rawB; float2 bary;
			if ( SoftRtCTriUvFromWorld( triIdx, g_vCameraPositionWs, worldPos, uvTri, rawT, rawB, bary ) )
			{
				float4 lpA = SoftRtCLayerParam( reliefSlot );
				float2 uvScale = lpA.xy;

				// Parallax Occlusion Mapping at full res: shift the UV along the tangent-space view ray.
				float2 uvUse = uvTri;
				bool parallaxHit = false;
				if ( ParallaxStrength > 0.001 )
				{
					float2 pUv;
					float3 prT, prB;
					if ( SoftRtCParallaxUv( reliefSlot, triIdx, smoothN, viewToEye, uvTri, uvScale, pUv, prT, prB ) )
					{
						uvUse = pUv;
						parallaxHit = true;
					}
				}

				// Textured normal at the (parallax-shifted) UV, with blend-layer lerps.
				float3 normalTs = SoftRtCCompositeNormalTs( reliefSlot, triIdx, bary, uvUse );
				float3 shadingN = SoftRtCNormalTsToWs( triIdx, smoothN, normalTs );

				if ( all( isfinite( shadingN ) ) )
				{
					ndotl = saturate( dot( shadingN, normalize( SunDirection ) ) );
					// Ambient-orientation lobe (same curve as before, now per full-res pixel):
					// flat texels stay untouched, tilted relief darkens progressively.
					float az = saturate( dot( shadingN, smoothN ) );
					float lobe = pow( az, lerp( 2.0, 10.0, saturate( NormalStrength * 0.5 ) ) );
					ambShade = lerp( 1.0, lobe, 0.85 );

					// POM on the VISIBLE albedo: the composite displays the full-res raster frame, so
					// displace its sample position by the screen-space projection of the UV shift
					// (rawT/rawB are world-per-UV tangents -> the offset is exact on planar regions).
					if ( parallaxHit )
					{
						float3 dWorld = rawT * ( uvUse.x - uvTri.x ) + rawB * ( uvUse.y - uvTri.y );
						if ( all( isfinite( dWorld ) ) )
						{
							float4 sP = mul( g_matWorldToProjection, float4( worldPos, 1.0 ) );
							float4 sQ = mul( g_matWorldToProjection, float4( worldPos + dWorld, 1.0 ) );
							if ( sP.w > 1e-4 && sQ.w > 1e-4 )
							{
								float2 uvP = float2( sP.x / sP.w * 0.5 + 0.5, 0.5 - sP.y / sP.w * 0.5 );
								float2 uvQ = float2( sQ.x / sQ.w * 0.5 + 0.5, 0.5 - sQ.y / sQ.w * 0.5 );
								float2 off = uvQ - uvP;
								float2 maxOff = 6.0 / float2( dW, dH ); // clamp the displacement to ~6 screen pixels
								off = clamp( off, -maxOff, maxOff );
								float2 shiftedUv = i.Uv + off;
								if ( all( shiftedUv > 0.0 ) && all( shiftedUv < 1.0 ) )
								{
									// Depth guard: only borrow albedo from the same surface (linear depth compare).
									int2 sPix = int2( shiftedUv * depthSize );
									float rawNs = SoftRTLoadRawZ( sPix, maxCell );
									if ( rawNs > 0.0 && rawNs < 0.99 && abs( SoftRTLinear( shiftedUv, Depth::Normalize( rawNs ) ) - linC ) < max( 4.0, linC * 0.02 ) )
									{
										float3 shiftedAlbedo = max( i.Scene( shiftedUv ).rgb, 0.0 );
										if ( all( isfinite( shiftedAlbedo ) ) )
											albedo = shiftedAlbedo;
									}
								}
							}
						}
					}
				}
			}
		}
		float3 dynColor = max( dynDirect.rgb, 0.0 );
		float rtao = EnableRTAO != 0 ? saturate( dynDirect.a ) : 1.0;
		float aoFactor = lerp( 1.0, rtao, clamp( AoStrength, 0.0, 1.0 ) );

		if ( ViewMode == 2 ) // DirectSunShadow — sun visibility + dynamic lights (normal maps live in NdotL = sun.g)
			return float4( saturate( sunVis.xxx + dynColor ), baseSample.a );
		if ( ViewMode == 3 )
			return float4( giColor * GiIntensity, baseSample.a );
		if ( ViewMode == 4 )
			return float4( skyVis.xxx, baseSample.a );
		if ( ViewMode == 5 )
			return float4( refl.rgb * refl.a * ReflectionStrength, baseSample.a );
		if ( ViewMode == 6 )
			return float4( giColor, baseSample.a ); // Primary BVH albedo debug (set by trace shader)
		if ( ViewMode == 7 )
			return float4( rtao.xxx, baseSample.a );

		if ( OverrideLighting == 0 )
			return baseSample;

		// Water: keep underwater refraction/tint from baseSample and layer crisp Hybrid SSR+BVH reflection + sun sparkle!
		if ( matKind > 1.5 )
		{
			float waterEdge = smoothstep( 0.0, 1.0, saturate( matKind - 2.0 ) );
			float3 waterLit = albedo * ( giColor * GiIntensity * 0.45 + 0.55 );
			if ( refl.a > 0.001 )
				waterLit = lerp( waterLit, refl.rgb, saturate( refl.a * ReflectionStrength ) );
			if ( ggxSpec > 0.001 )
				waterLit += float3( 1.0, 0.96, 0.90 ) * ( ggxSpec * SpecularStrength * 0.65 * waterEdge );
			return float4( max( waterLit * Exposure, 0.0 ), baseSample.a );
		}

		float nightDark = saturate( SkyStars );
		float3 skyFillCol = lerp( SkyHorizon, SkyZenith, 0.45 );
		float skyFillScale = lerp( 1.0, 0.18, nightDark );

		// Dynamic meshes (third-person player, ragdolls, spawned props, vehicles, particles): smooth wrapped diffuse so
		// half-res depth normals never make curved characters look faceted/low-poly, while keeping HDR fire/sparks/lasers glowing!
		if ( matKind < 0.5 )
		{
			// Recover conductor base color from SoftRT_DynAtlas because Borealis's AmbientLight sets
			// DiffuseColor = Albedo * (1 - Metalness), turning metallic workshop props #000000 in ColorBuffer.
			float3 dynBase = albedo;
			if ( EnablePbrMaterials != 0 && metallic > 0.02 && bvhAlbedo.a > 0.5 )
			{
				float recover = smoothstep( 0.02, 0.30, metallic );
				dynBase = lerp( albedo, bvhAlbedo.rgb, recover );
			}
			float dynNdotL = saturate( ndotl * 0.75 + 0.25 );
			float dynSunVis = lerp( 0.15, 1.0, sunVis );
			float dynAo = lerp( 0.45, 1.0, aoFactor );
			float3 dynEnv = SunColor * SunIntensity * ( dynNdotL * dynSunVis * 0.42 )
				+ ( giColor * ( GiIntensity * 0.85 ) + skyFillCol * ( skyVis * AmbientStrength * skyFillScale * 1.4 ) ) * dynAo
				+ dynColor;
			float3 dynLit = dynBase * max( dynEnv, lerp( 0.14, 0.010, nightDark ) * dynAo );
			// Preserve genuinely HDR emissive particles/beams/masked SelfIllum bulbs (>1.5)
			// without unmasked scalar emission or per-channel subtraction blotches.
			float maxC = max( albedo.r, max( albedo.g, albedo.b ) );
			float hdrGlow = smoothstep( 1.50, 2.50, maxC );
			dynLit = lerp( dynLit, albedo, hdrGlow );
			return float4( max( dynLit * Exposure, 0.0 ), baseSample.a );
		}

		// Borealis's AmbientLight only feeds DiffuseColor = Albedo * (1 - Metalness) (final_combiner.slangh:201),
		// so conductors (wire_cage_b, steel frames, bumpers, doorframes, shelves) arrive as #000000 in ColorBuffer
		// while EnvmapProbes are disabled! Recover exact per-texel linear base color from SoftRT's BVH albedo atlas.
		float3 baseColor = albedo;
		if ( EnablePbrMaterials != 0 && metallic > 0.02 && bvhAlbedo.a > 0.5 )
		{
			float recover = smoothstep( 0.02, 0.30, metallic );
			baseColor = lerp( albedo, bvhAlbedo.rgb, recover );
		}

		// Static map BVH PBR dielectric/conductor split:
		// Smooth reflective metals keep pure conductor diffuse drop (0.35), while rough metals without an
		// active specular reflection (gates, railings, shelves, frames) retain a soft IBL-equivalent diffuse
		// response (0.78) so they don't collapse into pitch-black silhouettes in dark interiors.
		float reflActive = saturate( refl.a * ReflectionStrength );
		float3 diffAlbedo = baseColor * lerp( 1.0, lerp( 0.78, 0.35, reflActive ), metallic );
		float3 f0Tint = lerp( float3( 1.0, 1.0, 1.0 ), max( baseColor * 1.6, float3( 0.34, 0.34, 0.34 ) ), metallic );

		float3 direct = diffAlbedo * ( SunColor * SunIntensity * ( ndotl * sunVis ) + dynColor ) * lerp( 0.82, 1.0, aoFactor );
		float3 indirect = diffAlbedo * ( giColor * GiIntensity + skyFillCol * ( skyVis * AmbientStrength * skyFillScale ) ) * aoFactor * ambShade;
		float3 lit = direct + indirect;

		// Add crisp GGX specular highlights from sun & dynamic lights (flashlight glinting on concrete & steel).
		if ( EnablePbrMaterials != 0 && ggxSpec > 0.001 )
			lit += f0Tint * ( ggxSpec * SpecularStrength * 0.45 * lerp( 0.35, 1.0, aoFactor ) );

		// Add material-driven Hybrid SSR+BVH specular reflections.
		if ( refl.a > 0.001 )
		{
			float3 reflTinted = refl.rgb * f0Tint;
			lit = lerp( lit, reflTinted, saturate( refl.a * ReflectionStrength ) );
		}

		// Emissive surfaces (lamps, bulbs, exit signs, fire, neon, unlit textures) glow cleanly via emissive,
		// while preserving genuinely HDR additive fire/spark/explosion particles (>1.5) using peak-scaled lerp
		// (per-channel `albedo - 0.98` amplified tiny 2% tints on >1.0 white/peeling concrete into neon blotches!).
		if ( emissive > 0.01 )
			lit += baseColor * emissive;
		float aPeak = max( albedo.r, max( albedo.g, albedo.b ) );
		if ( aPeak > 1.50 )
			lit = lerp( lit, albedo, smoothstep( 1.50, 2.50, aPeak ) );

		return float4( max( lit * Exposure, 0.0 ), baseSample.a );
	}
}
