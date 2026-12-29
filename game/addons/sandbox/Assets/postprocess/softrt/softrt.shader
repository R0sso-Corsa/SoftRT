// SoftRT BVH PBR composite: combines pure unlit PBR albedo (when baked lightmaps are overridden)
// with SVGF-denoised BVH sun shadows, GGX specular, dynamic lights (flashlight/weapons/lamps),
// 2-bounce colored GI, sky occlusion, emissives, and automatic material-driven BVH reflections.
// HEADER: Description = "SoftRT BVH PBR lighting composite";

import sbox.post.v1;

[Attribute( "SoftRTGi" )] Texture2D SoftRTGi;
[Attribute( "SoftRTSun" )] Texture2D SoftRTSun;
[Attribute( "SoftRTDirect" )] Texture2D SoftRTDirect;
[Attribute( "SoftRTRefl" )] Texture2D SoftRTRefl;
[Attribute( "SoftRTRefr" )] Texture2D SoftRTRefr; // rgb=Snell refracted radiance, a: 0=none, (0..1]=water edge, (1..2]=1+glass transmit weight
[Attribute( "SoftRTMat" )] Texture2D SoftRTMat;
[Attribute( "SoftRTAlbedo" )] Texture2D SoftRTAlbedo;
[Attribute( "SoftRTVmLight" )] Texture2D SoftRTVmLight;
[Attribute( "SoftRTVmTrace" )] Texture2D SoftRTVmTrace;
[Attribute( "SoftRTAmbShade" )] Texture2D SoftRTAmbShade;
[Attribute( "SoftRTDomLight" )] Texture2D SoftRTDomLight; // rgb=shadowed dominant dyn light dir (len=directivity), a=weight
[Attribute( "SoftRTSpec" )] Texture2D SoftRTSpec;         // rgb=colored dynamic-light GGX specular
[Attribute( "SoftRTVol" )] Texture2D SoftRTVol;           // rgb=in-scattered volumetric radiance, a=transmittance
[Attribute( "SoftRTReliefN" )] Texture2D SoftRTReliefN;   // rgb=native 4K shadingN, a=roughness (-1 = no relief)
[Attribute( "SoftRTReliefPom" )] Texture2D SoftRTReliefPom; // rg=screen-space UV offset, b=native AO height, a=pomShadowSun
[Attribute( "SoftRTReliefAux" )] Texture2D SoftRTReliefAux; // r=pomShadowDyn, g=metallic, b=emissive, a=usedNative
[Attribute( "SoftRTNormalW" )] Texture2D SoftRTNormalW; // xyz=smooth normalWs, w=linDepth (half-res, bilinear-safe: vertex normals are smooth)

// ==== Composite-side full-resolution relief (self-contained; post-process dialect has no #include) ====
// The half-res trace buffers carry only SMOOTH lighting. All per-texel relief (normal-map NdotL,
// ambient-orientation lobe, parallax occlusion) is reconstructed here per FULL-RES pixel from the
// half-res surface identity (triangle index + atlas slot in SoftRTAmbShade.zw) plus the FULL-res
// depth — so high-frequency shading is synthesized at display resolution instead of magnified out
// of the 756x418 trace buffers (which displayed as 2x2 pixel blocks).
// THE RELIEF BUG FIX: these were flat StructuredBuffer<float4>/<uint> reinterpretations, and
// Borealis REJECTS StructuredBuffer bindings whose element struct doesn't match the bound
// GpuBuffer's type (boot warning: "reads 16-byte elements, and was given 'BvhTriangles' of
// 48-byte elements") — the buffers were left UNBOUND, GetDimensions returned 0, every bounds
// check failed, and the whole normal-map/POM relief chain silently never ran (measured: ~76%
// of the screen stuck at the UV-reconstruction stage in the ReliefDebug view). ByteAddressBuffer
// has no element type to mismatch, so it binds raw — the engine's own material shaders use it.
// Layouts (must match bvh.slangh / softrt_bvh_common.slangh):
//   BvhTriangle = 48B: A.xyz(f12) + Id(u4) | AB.xyz(f12) + pad(u4) | AC.xyz(f12) + pad(u4)
//   BvhTriUv    = 12B: Uv0, Uv1, Uv2 (packed f16 uv pairs)     BvhTriBlend = 12B: B0, B1, B2 (rgb8)
[Attribute( "BvhTriangles" )] ByteAddressBuffer g_BvhTrianglesRaw;
[Attribute( "BvhTriUvs" )] ByteAddressBuffer g_BvhTriUvsRaw;
[Attribute( "BvhBlendLayers" )] StructuredBuffer<float4> g_BvhBlendLayers;
[Attribute( "BvhTriBlends" )] ByteAddressBuffer g_BvhTriBlendsRaw;
[Attribute( "BvhLayerParams" )] StructuredBuffer<float4> g_BvhLayerParams;
[Attribute( "BvhMaterials" )] StructuredBuffer<float4> g_BvhMaterials;
[Attribute( "BvhAtlas" )] Texture2D<float4> g_BvhAtlas;
[Attribute( "BvhNormalAtlas" )] Texture2D<float4> g_BvhNormalAtlas;
[Attribute( "BvhPbrAtlas" )] Texture2D<float4> g_BvhPbrAtlas;
[Attribute( "BvhAtlasParams" )] float4 BvhAtlasParams = float4( 1.0, 1.0, 1.0, 1.0 ); // grid, tileSize, invW, invH
[Attribute( "HasBvhAtlas" )] int HasBvhAtlas = 0;
[Attribute( "HasBvhPbrAtlas" )] int HasBvhPbrAtlas = 0;
[Attribute( "HasBvhNormalAtlas" )] int HasBvhNormalAtlas = 0;
[Attribute( "EnableTexturedRefl" )] int EnableTexturedRefl = 1;
[Attribute( "NormalStrength" )] float NormalStrength = 1.0;
[Attribute( "ParallaxStrength" )] float ParallaxStrength = 0.0;
[Attribute( "RoughnessScale" )] float RoughnessScale = 1.0;

float2 SoftRtCUnpackHalf2( uint p )
{
	return float2( f16tof32( p & 0xFFFFu ), f16tof32( p >> 16 ) );
}

float3 SoftRtCUnpackRgb8( uint p )
{
	return float3( float( p & 0xFFu ), float( ( p >> 8 ) & 0xFFu ), float( ( p >> 16 ) & 0xFFu ) ) * ( 1.0 / 255.0 );
}

float3 SoftRtCSrgbToLinearVec( float3 s )
{
	float3 lo = s / 12.92;
	float3 hi = pow( max( ( s + 0.055 ) / 1.055, 0.0 ), 2.4 );
	return select( s <= 0.04045, lo, hi );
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
	float4 lp = slot < n ? g_BvhLayerParams[slot] : float4( 1.0, 1.0, 0.5, 0.0 );
	lp.x = ( isfinite( lp.x ) && abs( lp.x ) > 0.001 ) ? lp.x : 1.0;
	lp.y = ( isfinite( lp.y ) && abs( lp.y ) > 0.001 ) ? lp.y : 1.0;
	return lp;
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

// Triangle fetch via raw byte loads (48 bytes per BvhTriangle).
void SoftRtCTri( uint triIdx, out float3 A, out float3 AB, out float3 AC )
{
	uint4 a4 = g_BvhTrianglesRaw.Load4( triIdx * 48u );
	uint4 b4 = g_BvhTrianglesRaw.Load4( triIdx * 48u + 16u );
	uint4 c4 = g_BvhTrianglesRaw.Load4( triIdx * 48u + 32u );
	A = asfloat( a4.xyz );
	AB = asfloat( b4.xyz );
	AC = asfloat( c4.xyz );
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
	uint uvBytes, triBytes;
	g_BvhTriUvsRaw.GetDimensions( uvBytes );
	g_BvhTrianglesRaw.GetDimensions( triBytes );
	if ( triBytes == 0u || uvBytes == 0u || triIdx * 48u + 32u >= triBytes || triIdx * 12u + 8u >= uvBytes )
		return false;

	float3 A, AB, AC;
	SoftRtCTri( triIdx, A, AB, AC );
	uint u0 = g_BvhTriUvsRaw.Load( triIdx * 12u );
	uint u1 = g_BvhTriUvsRaw.Load( triIdx * 12u + 4u );
	uint u2 = g_BvhTriUvsRaw.Load( triIdx * 12u + 8u );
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
	float rayLen = length( dir );
	// t is a dimensionless fraction of dir (t == 1.0 when the triangle lies on worldPos).
	if ( t <= 0.0 || abs( ( t - 1.0 ) * rayLen ) > max( 4.0, rayLen * 0.03 ) )
		return false;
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
	uint uvBytes, triBytes;
	g_BvhTriUvsRaw.GetDimensions( uvBytes );
	g_BvhTrianglesRaw.GetDimensions( triBytes );
	if ( triIdx * 48u + 32u >= triBytes || triIdx * 12u + 8u >= uvBytes )
		return false;

	float3 A, AB, AC;
	SoftRtCTri( triIdx, A, AB, AC );
	uint tu0 = g_BvhTriUvsRaw.Load( triIdx * 12u );
	uint tu1 = g_BvhTriUvsRaw.Load( triIdx * 12u + 4u );
	uint tu2 = g_BvhTriUvsRaw.Load( triIdx * 12u + 8u );
	float2 uv0 = SoftRtCUnpackHalf2( tu0 );
	float2 uv1 = SoftRtCUnpackHalf2( tu1 );
	float2 uv2 = SoftRtCUnpackHalf2( tu2 );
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

// Full-res Cook-Torrance GGX specular BRDF with Schlick Fresnel (returns irradiance multiplier for a single light).
float SoftRtCEvalGgxFresnel( float3 n, float3 v, float3 l, float roughness, float3 f0, out float3 outTint )
{
	float ndotl = saturate( dot( n, l ) );
	float ndotv = max( saturate( dot( n, v ) ), 1e-4 );
	outTint = f0;
	if ( ndotl <= 0.0 )
		return 0.0;
	float3 h = normalize( l + v );
	float ndoth = saturate( dot( n, h ) );
	float vdoth = saturate( dot( v, h ) );
	float a = max( roughness * roughness, 0.004 );
	float a2 = a * a;
	float denom = ndoth * ndoth * ( a2 - 1.0 ) + 1.0;
	float D = a2 / max( 3.14159265 * denom * denom, 1e-5 );
	float k = ( roughness + 1.0 );
	k = ( k * k ) * 0.125;
	float vis = 0.25 / max( ( ndotv * ( 1.0 - k ) + k ) * ( ndotl * ( 1.0 - k ) + k ), 1e-4 );
	float fres = pow( 1.0 - vdoth, 5.0 );
	outTint = f0 + ( 1.0 - f0 ) * fres;
	// Match SoftRT's un-divided diffuse irradiance (albedo * E instead of albedo / PI * E)
	// so Cook-Torrance specular keeps its exact physical ratio against diffuse (PI * D*G*F)!
	return min( D * vis * ndotl * 3.14159265, 12.0 );
}

// Parallax Occlusion Mapping with world tangents and recessed hit height exposed.
// effStrength = ParallaxStrength pre-multiplied by the caller's distance fade.
bool SoftRtCParallaxUv( uint slot, uint triIdx, float3 smoothN, float3 viewDirWs, float2 uv, float2 uvScale, float effStrength,
	out float2 outUv, out float3 outRawT, out float3 outRawB, out float outHitHeight )
{
	outUv = uv;
	outRawT = 0.0;
	outRawB = 0.0;
	outHitHeight = 1.0;
	if ( effStrength <= 0.001 )
		return false;

	float3 t, b;
	if ( !SoftRtCTangentBasis( triIdx, smoothN, t, b ) )
		return false;

	// +U = +T, +V = +B: moving along the incoming view ray (-viewDirWs) shifts both U and V by -dot(viewDirWs, T/B).
	float3 vTs = float3( dot( viewDirWs, t ), dot( viewDirWs, b ), dot( viewDirWs, smoothN ) );
	vTs.z = abs( vTs.z );
	float pFade = smoothstep( 0.08, 0.28, vTs.z );
	if ( pFade <= 0.002 )
		return false;

	uint uvBytes, triBytes;
	g_BvhTriUvsRaw.GetDimensions( uvBytes );
	g_BvhTrianglesRaw.GetDimensions( triBytes );
	if ( triIdx * 48u + 32u >= triBytes || triIdx * 12u + 8u >= uvBytes )
		return false;
	float3 A, AB, AC;
	SoftRtCTri( triIdx, A, AB, AC );
	uint pu0 = g_BvhTriUvsRaw.Load( triIdx * 12u );
	uint pu1 = g_BvhTriUvsRaw.Load( triIdx * 12u + 4u );
	uint pu2 = g_BvhTriUvsRaw.Load( triIdx * 12u + 8u );
	float2 uv0 = SoftRtCUnpackHalf2( pu0 );
	float2 uv1 = SoftRtCUnpackHalf2( pu1 );
	float2 uv2 = SoftRtCUnpackHalf2( pu2 );
	float2 dU1 = uv1 - uv0;
	float2 dU2 = uv2 - uv0;
	float uvDet = dU1.x * dU2.y - dU2.x * dU1.y;
	if ( abs( uvDet ) < 1e-12 )
		return false;
	float3 rawT = ( AB * dU2.y - AC * dU1.y ) / uvDet;
	float3 rawB = ( AC * dU1.x - AB * dU2.x ) / uvDet;
	float lenT = length( rawT );
	float lenB = length( rawB );
	if ( lenT < 1e-4 || lenB < 1e-4 || !isfinite( lenT ) || !isfinite( lenB ) )
		return false;
	outRawT = rawT;
	outRawB = rawB;

	// Depth in world units (~1.2u at ParallaxStrength=1, ~0.6u at default 0.5) with smooth grazing clamp.
	float2 depthUv = float2( ( effStrength * 1.2 * pFade ) / lenT, ( effStrength * 1.2 * pFade ) / lenB );
	float2 delta = ( vTs.xy / max( vTs.z, 0.55 ) ) * depthUv;

	// Skip truly uniform-flat tiles (1.0 everywhere), without bailing out on flat brick faces near mortar
	// or rays that land directly inside deep black grout (h0 near 0.0).
	float h0 = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, uv * uvScale ), 0 ).b;
	outHitHeight = h0;
	if ( h0 >= 0.999 )
	{
		float hMid = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, ( uv - delta * 0.5 ) * uvScale ), 0 ).b;
		float hEnd = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, ( uv - delta ) * uvScale ), 0 ).b;
		if ( hMid >= 0.999 && hEnd >= 0.999 )
			return false;
	}

	// Pin surface tops (h=1.0) at uv and march grooves strictly INTO the wall (-delta).
	const int STEPS = 16;
	float2 stepUv = delta / float( STEPS );
	float2 curUv = uv;
	float curLayer = 1.0;
	float stepL = 1.0 / float( STEPS );
	float prevH = h0;
	[unroll]
	for ( int i = 0; i < STEPS; i++ )
	{
		float h = ( i == 0 ) ? h0 : g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, curUv * uvScale ), 0 ).b;
		if ( h >= curLayer )
		{
			if ( i == 0 )
				return false;
			float after = h - curLayer;
			float before = ( curLayer + stepL ) - prevH;
			float w = saturate( after / max( after + before, 1e-4 ) );
			outUv = curUv + stepUv * w;
			outHitHeight = lerp( h, prevH, w );
			return true;
		}
		prevH = h;
		curLayer -= stepL;
		curUv -= stepUv;
	}
	outUv = curUv + stepUv;
	outHitHeight = prevH;
	return true;
}

// Soft tangent-space parallax self-shadow march from a recessed hit toward the dominant shadowed light.
float SoftRtCParallaxShadow( uint slot, uint triIdx, float3 smoothN, float2 uvUse, float2 uvScale, float hitH, float3 lightDirWs, float3 rawT, float3 rawB, float effStrength )
{
	if ( effStrength <= 0.01 || hitH >= 0.97 )
		return 1.0;
	float3 t, b;
	if ( !SoftRtCTangentBasis( triIdx, smoothN, t, b ) )
		return 1.0;
	float3 lTs = float3( dot( lightDirWs, t ), dot( lightDirWs, b ), dot( lightDirWs, smoothN ) );
	if ( lTs.z <= 0.05 )
		return 1.0;
	float lenT = length( rawT );
	float lenB = length( rawB );
	if ( lenT < 1e-4 || lenB < 1e-4 )
		return 1.0;
	float2 depthUv = float2( ( effStrength * 4.5 ) / lenT, ( effStrength * 4.5 ) / lenB );
	float2 lStep = ( lTs.xy / max( lTs.z, 0.25 ) ) * depthUv;
	const int SH_STEPS = 8;
	float layerRange = max( 1.0 - hitH, 0.02 );
	float stepL = layerRange / float( SH_STEPS );
	float2 stepUv = lStep * ( layerRange / float( SH_STEPS ) );
	float curL = hitH;
	float2 curUv = uvUse;
	float occ = 0.0;
	[unroll]
	for ( int i = 1; i <= SH_STEPS; i++ )
	{
		curL += stepL;
		curUv += stepUv;
		float h = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtCAtlasUv( slot, curUv * uvScale ), 0 ).b;
		float diff = h - curL;
		if ( diff > 0.0 )
			occ = max( occ, diff * ( 1.0 - float( i - 1 ) / float( SH_STEPS ) ) * 4.5 );
	}
	return saturate( 1.0 - saturate( occ ) * 0.85 );
}

// Blend-aware full-res material + tangent-space normal/roughness/height fetch (matches softrt_bvh_common.slangh).
void SoftRtCCompositeMaterial( uint slot, uint triIdx, float2 bary, float2 uv,
	out float3 outAlbedo, out float outRoughness, out float outMetallic, out float outEmissive, out float outHeight, out float3 outNormalTs, out bool outHasAlbedo, out bool outHasPbr )
{
	outAlbedo = 0.0;
	outRoughness = 0.75;
	outMetallic = 0.0;
	outEmissive = 0.0;
	outHeight = 1.0;
	outNormalTs = float3( 0.0, 0.0, 1.0 );
	outHasAlbedo = false;
	outHasPbr = false;

	uint mN, mStride;
	g_BvhMaterials.GetDimensions( mN, mStride );
	float emissiveScale = 0.0;
	float emissiveMaskMode = 0.0;
	if ( slot * 2u + 1u < mN )
	{
		float4 m0 = g_BvhMaterials[slot * 2u];
		float4 m1 = g_BvhMaterials[slot * 2u + 1u];
		outAlbedo = max( m0.rgb, 0.01 );
		outRoughness = clamp( m0.w * RoughnessScale, 0.04, 0.98 );
		outMetallic = saturate( m1.x );
		emissiveScale = max( m1.y, 0.0 );
		emissiveMaskMode = m1.z;
		outEmissive = emissiveMaskMode > 0.5 ? 0.0 : emissiveScale;
	}

	bool canAlbedo = HasBvhAtlas != 0 && EnableTexturedRefl != 0;
	bool canPbr = HasBvhPbrAtlas != 0 && EnableTexturedRefl != 0;
	bool canNormal = HasBvhNormalAtlas != 0 && EnableTexturedRefl != 0;

	float4 lpA = SoftRtCLayerParam( slot );
	float2 aUvA = SoftRtCAtlasUv( slot, uv * lpA.xy );
	float3 srgb = canAlbedo ? g_BvhAtlas.SampleLevel( g_sBilinearClamp, aUvA, 0 ).rgb : 0.0;
	float4 pbr = canPbr ? g_BvhPbrAtlas.SampleLevel( g_sBilinearClamp, aUvA, 0 ) : float4( 0.75, outMetallic, 1.0, 0.0 );
	float4 nSample = canNormal ? g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, aUvA, 0 ) : float4( 0.50196, 0.50196, 1.0, 1.0 );
	float3 normalTs = canNormal ? SoftRtCDecodeHemiOct( nSample.rg ) : float3( 0.0, 0.0, 1.0 );
	outHeight = canNormal ? saturate( nSample.b ) : 1.0;

	uint blN, blStride;
	g_BvhBlendLayers.GetDimensions( blN, blStride );
	uint blendBytes;
	g_BvhTriBlendsRaw.GetDimensions( blendBytes );
	if ( slot < blN && triIdx * 12u + 8u < blendBytes )
	{
		float4 layers = g_BvhBlendLayers[slot];
		if ( layers.y >= 0.0 || layers.z >= 0.0 || layers.w >= 0.0 )
		{
			float3 w0 = SoftRtCUnpackRgb8( g_BvhTriBlendsRaw.Load( triIdx * 12u ) );
			float3 w1 = SoftRtCUnpackRgb8( g_BvhTriBlendsRaw.Load( triIdx * 12u + 4u ) );
			float3 w2 = SoftRtCUnpackRgb8( g_BvhTriBlendsRaw.Load( triIdx * 12u + 8u ) );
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
				float4 pbrB = canPbr ? g_BvhPbrAtlas.SampleLevel( g_sBilinearClamp, aUvB, 0 ) : pbr;
				// SoftRtBlendWeight (same curve as the trace): softness-biased mask reveal.
				float s = clamp( lpB.z, 0.1, 1.0 );
				float scaled = bwv * ( 1.0 + s * 2.0 ) - s;
				float wt = ( canPbr && lpB.w > 0.5 ) ? ( 1.0 - saturate( ( pbrB.b - ( scaled - s ) ) / ( s * 2.0 ) ) ) : saturate( bwv );
				if ( canAlbedo ) srgb = lerp( srgb, g_BvhAtlas.SampleLevel( g_sBilinearClamp, aUvB, 0 ).rgb, wt );
				if ( canPbr ) pbr = lerp( pbr, pbrB, wt );
				if ( canNormal )
				{
					float4 nB = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, aUvB, 0 );
					normalTs = lerp( normalTs, SoftRtCDecodeHemiOct( nB.rg ), wt );
					outHeight = lerp( outHeight, saturate( nB.b ), wt );
				}
			}
		}
	}

	if ( canAlbedo )
	{
		outAlbedo = max( SoftRtCSrgbToLinearVec( srgb ), 0.03 );
		outHasAlbedo = true;
	}
	if ( canPbr )
	{
		outRoughness = clamp( pbr.r * RoughnessScale, 0.04, 0.98 );
		outMetallic = saturate( pbr.g );
		outEmissive = ( emissiveMaskMode > 0.5 && emissiveMaskMode < 1.5 ) ? ( emissiveScale * pbr.a ) : ( emissiveMaskMode > 1.5 ? 0.0 : emissiveScale );
		outHasPbr = true;
	}
	if ( canNormal )
	{
		float nLen = length( normalTs );
		outNormalTs = ( nLen > 0.001 && isfinite( nLen ) ) ? normalTs / nLen : float3( 0.0, 0.0, 1.0 );
	}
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

void SoftRTUpsample( float2 uv, float linC, float2 depthSize, int2 maxCell, out float4 outGi, out float4 outSun, out float4 outDirect, out float4 outDomLight, out float4 outRefl, out float4 outBvhAlbedo, out float4 outMat, out float4 outReliefId, out float outMatDz )
{
	uint gW, gH;
	SoftRTGi.GetDimensions( gW, gH );
	if ( gW == 0 || gH == 0 )
	{
		outGi = float4( 0.0, 0.0, 0.0, 1.0 );
		outSun = float4( 1.0, 1.0, linC, 0.0 );
		outDirect = 0.0;
		outDomLight = 0.0;
		outRefl = 0.0;
		outBvhAlbedo = 0.0;
		outMat = float4( 0.75, 0.0, 0.0, 1.0 );
		outReliefId = float4( -1.0, -1.0, -1.0, 0.0 );
		outMatDz = 1e9;
		return;
	}

	float2 gSize = float2( gW, gH );
	float2 invG = 1.0 / gSize;
	// Continuous bilinear tap coordinates centered on exact half-res texel centers so depth probes
	// hit the exact full-res pixel the trace shader sampled (fixes thin-edge misalignment).
	float2 base = uv * gSize - 0.5;
	float2 baseFloor = floor( base );
	float2 f = base - baseFloor;
	float sigmaZ = max( linC * 0.03, 2.0 );

	float4 giSum = 0.0;
	float4 sunSum = 0.0;
	float4 dirSum = 0.0;
	float4 domSum = 0.0;
	float4 reflSum = 0.0;
	float3 albSum = 0.0;
	float albWSum = 0.0;
	float wSum = 0.0;
	float bestMatD = 1e9;
	// Parallel un-weighted bilinear accumulators: on thin alpha-tested geometry (chainlink fences,
	// scaffolding, foliage cards) every depth-keyed tap underflows exp(-dZ/sigmaZ) to zero because
	// the half-res texels alternate between foreground and the far surface behind. When wSum hits
	// zero the old fallback point-sampled ONE raw half-res texel, which displayed as hard 2x2
	// blocks / speckle on fences. This bilinear blend is the fallback for that case.
	float4 giBil = 0.0;
	float4 sunBil = 0.0;
	float4 dirBil = 0.0;
	float4 domBil = 0.0;
	float4 reflBil = 0.0;
	float bilW = 0.0;
	outMat = float4( 0.75, 0.0, 0.0, -1.0 );
	outReliefId = float4( -1.0, -1.0, -1.0, 0.0 ); // x=triIdx>>10, y=triIdx&1023, z=atlas slot (-1 = no relief); point-selected, never bilinear
	outMatDz = 1e9;

	[unroll]
	for ( int oy = 0; oy < 2; oy++ )
	{
		[unroll]
		for ( int ox = 0; ox < 2; ox++ )
		{
			float2 tUv = clamp( ( baseFloor + float2( ox, oy ) + 0.5 ) * invG, invG * 0.5, 1.0 - invG * 0.5 );

			float4 sN = SoftRTSun.SampleLevel( g_sPointClamp, tUv, 0 );
			// Reject sky/viewmodel half-res texels (linDepth == 0) so they never bleed bright sun/sky halos around silhouettes.
			if ( sN.b <= 0.0 )
				continue;

			// Bilinear fractions (weights by sub-cell position) restore smooth full-res reconstruction;
			// depth rejection still guards silhouettes.
			float2 fracW = float2( ox == 0 ? ( 1.0 - f.x ) : f.x, oy == 0 ? ( 1.0 - f.y ) : f.y );
			float bw = ( fracW.x * fracW.y ) * 4.0;

			// Depth-keyed bilinear (primary path).
			float rawN = SoftRTLoadRawZ( int2( tUv * depthSize ), maxCell );
			if ( rawN <= 0.0 || rawN > 0.99 )
			{
				// Full-res sky/viewmodel at this tap position: excluded from the depth blend, but
				// still counts toward the thin-geometry bilinear fallback.
				giBil += SoftRTGi.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
				sunBil += sN * bw;
				dirBil += SoftRTDirect.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
				domBil += SoftRTDomLight.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
				reflBil += SoftRTRefl.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
				bilW += bw;
				continue;
			}
			giBil += SoftRTGi.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
			sunBil += sN * bw;
			dirBil += SoftRTDirect.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
			domBil += SoftRTDomLight.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
			reflBil += SoftRTRefl.SampleLevel( g_sPointClamp, tUv, 0 ) * bw;
			bilW += bw;

			float linN = sN.b;
			float dZ = abs( linN - linC );
			float w = exp( -dZ / sigmaZ ) * bw;
			giSum += SoftRTGi.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			sunSum += sN * w;
			dirSum += SoftRTDirect.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			domSum += SoftRTDomLight.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			reflSum += SoftRTRefl.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			float4 aN = SoftRTAlbedo.SampleLevel( g_sPointClamp, tUv, 0 );
			if ( aN.a > 0.5 && dZ <= max( 4.0, linC * 0.03 ) )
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

	outMatDz = bestMatD;

	if ( wSum > 1e-4 )
	{
		float invW = 1.0 / wSum;
		outGi = giSum * invW;
		outSun = sunSum * invW;
		outDirect = dirSum * invW;
		outDomLight = domSum * invW;
		outRefl = reflSum * invW;
		outBvhAlbedo = albWSum > 1e-4 ? float4( albSum / albWSum, 1.0 ) : 0.0;
	}
	else if ( bilW > 1e-4 )
	{
		// Thin-geometry fallback: every depth-keyed tap was rejected (chainlink fences, scaffolding,
		// foliage cards — the half-res texels alternate foreground/background so exp(-dZ/sigmaZ)
		// underflows to zero). Blend the same 4 taps bilinearly WITHOUT the depth key so a single
		// raw half-res texel never point-samples onto the screen as a 2x2 block.
		float invB = 1.0 / bilW;
		outGi = giBil * invB;
		outSun = sunBil * invB;
		outDirect = dirBil * invB;
		outDomLight = domBil * invB;
		outRefl = reflBil * invB;
		outBvhAlbedo = 0.0; // mat/relief stay point-selected from the main loop (or sentinel; the 3x3 search below fills mat)
	}
	else
	{
		// All four taps were sky/viewmodel sentinels: nearest non-viewmodel/sky half-res texel
		// (never bilinearly blend across a viewmodel sentinel).
		outGi = 0.0;
		outSun = 0.0;
		outDirect = 0.0;
		outDomLight = 0.0;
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
					outDomLight = SoftRTDomLight.SampleLevel( g_sPointClamp, tUv, 0 );
					outRefl = SoftRTRefl.SampleLevel( g_sPointClamp, tUv, 0 );
					float4 aN = SoftRTAlbedo.SampleLevel( g_sPointClamp, tUv, 0 );
					outBvhAlbedo = d <= max( 4.0, linC * 0.03 ) ? aN : 0.0;
					float4 mN = SoftRTMat.SampleLevel( g_sPointClamp, tUv, 0 );
					if ( mN.w >= -0.5 )
					{
						outMat = mN;
						outMatDz = d;
						float4 rN = SoftRTAmbShade.SampleLevel( g_sPointClamp, tUv, 0 );
						outReliefId = float4( rN.b, rN.a, rN.g, 0.0 );
					}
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
	int EnableVolumetrics = 1;
	int EnableRefraction = 1;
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
	float VolumetricIntensity = 1.0;
	float Exposure = 1.0;

	float3 ApplySoftRTVolumetrics( float2 uv, float3 col, float linC )
	{
		if ( EnableVolumetrics == 0 || VolumetricIntensity <= 0.001 )
			return col;
		uint vW, vH;
		SoftRTVol.GetDimensions( vW, vH );
		if ( vW == 0 || vH == 0 )
			return col;
		float4 vol = 0.0;
		if ( linC > 0.0 )
		{
			// Depth-keyed 2x2 gather prevents bright fog behind foreground railings/doorframes from haloing across silhouettes.
			float2 vSize = float2( vW, vH );
			float2 invV = 1.0 / vSize;
			float2 base = uv * vSize - 0.5;
			float2 fl = floor( base );
			float2 f = base - fl;
			float sigmaZ = max( linC * 0.12, 8.0 );
			float wSum = 0.0;
			[unroll]
			for ( int oy = 0; oy < 2; oy++ )
			{
				[unroll]
				for ( int ox = 0; ox < 2; ox++ )
				{
					float2 tUv = clamp( ( fl + float2( ox, oy ) + 0.5 ) * invV, invV * 0.5, 1.0 - invV * 0.5 );
					float zN = SoftRTSun.SampleLevel( g_sPointClamp, tUv, 0 ).b;
					if ( zN <= 0.0 ) continue;
					float bw = ( ox == 0 ? ( 1.0 - f.x ) : f.x ) * ( oy == 0 ? ( 1.0 - f.y ) : f.y );
					float w = bw * exp( -abs( zN - linC ) / sigmaZ );
					vol += SoftRTVol.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
					wSum += w;
				}
			}
			vol = wSum > 1e-4 ? ( vol / wSum ) : SoftRTVol.SampleLevel( g_sBilinearClamp, uv, 0 );
		}
		else
		{
			vol = SoftRTVol.SampleLevel( g_sBilinearClamp, uv, 0 );
		}
		if ( !all( isfinite( vol ) ) )
			return col;
		float trans = lerp( 1.0, saturate( vol.a ), saturate( VolumetricIntensity ) );
		return max( col * trans + max( vol.rgb, 0.0 ) * VolumetricIntensity, 0.0 );
	}

	float4 SampleSoftRTRefr( float2 uv, bool wantGlass )
	{
		if ( EnableRefraction == 0 )
			return 0.0;
		uint rW, rH;
		SoftRTRefr.GetDimensions( rW, rH );
		if ( rW == 0 || rH == 0 )
			return 0.0;
		float2 rSize = float2( rW, rH );
		float2 invR = 1.0 / rSize;
		float2 base = uv * rSize - 0.5;
		float2 fl = floor( base );
		float2 f = base - fl;
		float3 colSum = 0.0;
		float aSum = 0.0;
		float wSum = 0.0;
		[unroll]
		for ( int oy = 0; oy < 2; oy++ )
		{
			[unroll]
			for ( int ox = 0; ox < 2; ox++ )
			{
				float2 tUv = clamp( ( fl + float2( ox, oy ) + 0.5 ) * invR, invR * 0.5, 1.0 - invR * 0.5 );
				float4 s = SoftRTRefr.SampleLevel( g_sPointClamp, tUv, 0 );
				bool match = wantGlass ? ( s.a > 1.001 ) : ( s.a > 0.001 && s.a <= 1.001 );
				if ( !match || !all( isfinite( s ) ) )
					continue;
				float bw = ( ox == 0 ? ( 1.0 - f.x ) : f.x ) * ( oy == 0 ? ( 1.0 - f.y ) : f.y );
				colSum += max( s.rgb, 0.0 ) * bw;
				aSum += ( wantGlass ? ( s.a - 1.0 ) : s.a ) * bw;
				wSum += bw;
			}
		}
		if ( wSum <= 1e-4 )
			return 0.0;
		return float4( colSum / wSum, aSum / wSum );
	}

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
			if ( OverrideLighting == 0 )
				return baseSample;
			if ( SkyOverride == 0 )
			{
				if ( ViewMode != 0 )
					return baseSample;
				return float4( ApplySoftRTVolumetrics( i.Uv, max( baseSample.rgb, 0.0 ), 0.0 ), baseSample.a );
			}
			float2 ndc = float2( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0 );
			float4 vs = mul( g_matProjectionToView, float4( ndc, 0.5, 1.0 ) );
			float3 rayDirWs = normalize( Vector3VsToWs( vs.xyz / vs.w ) );
			float3 skyCol = SoftRTEvalProceduralSky( rayDirWs, SunDirection, SunColor, SkyZenith, SkyHorizon, SkyCloudiness, SkyStars, SkyTime );
			skyCol = ApplySoftRTVolumetrics( i.Uv, skyCol, 0.0 );
			return float4( max( skyCol * Exposure, 0.0 ), baseSample.a );
		}

		// Light first-person weapon & hands (0.99-1.0 depth slice) with per-pixel ray-traced BVH shadows,
		// dynamic lights from SoftRTVmTrace, full-res normal-mapped normals & authored roughness from SoftRTReliefN,
		// Cook-Torrance Fresnel+GGX specular highlights, and conductor sheen recovery for bare gun metal!
		if ( rawZ > 0.99 )
		{
			if ( OverrideLighting == 0 || ViewmodelLighting == 0 )
				return baseSample;

			uint rnW, rnH;
			SoftRTReliefN.GetDimensions( rnW, rnH );
			float4 vmReliefN = ( rnW > 0 && rnH > 0 ) ? SoftRTReliefN.Load( int3( cell, 0 ) ) : float4( 0.0, 0.0, 0.0, -1.0 );
			float4 vmReliefAux = ( rnW > 0 && rnH > 0 ) ? SoftRTReliefAux.Load( int3( cell, 0 ) ) : 0.0;
			bool hasVmN = vmReliefN.w >= 0.0 && all( isfinite( vmReliefN.xyz ) );
			float3 vmN = hasVmN ? normalize( vmReliefN.xyz ) : -normalize( g_vCameraDirWs.xyz );
			float vmRough = hasVmN ? clamp( vmReliefN.w, 0.04, 0.98 ) : 0.45;

			if ( ViewMode == 8 )
			{
				if ( vmReliefAux.a > 2.5 && vmReliefAux.a < 3.5 )
					return float4( vmN * 0.5 + 0.5, 1.0 ); // Live G-buffer normal-map relief on viewmodel
				return float4( 1.0, 0.5, 0.0, 1.0 );       // Orange: depth-derived normal fallback (no G-buffer texel)
			}
			if ( ViewMode != 0 )
				return baseSample;

			float4 vmSunSky = SoftRTVmLight.Load( int3( 0, 0, 0 ) );
			float3 vmGi = max( SoftRTVmLight.Load( int3( 1, 0, 0 ) ).rgb, 0.0 );
			float3 vmDynFallback = max( SoftRTVmLight.Load( int3( 2, 0, 0 ) ).rgb, 0.0 );
			float4 vmDomLight = SoftRTVmLight.Load( int3( 3, 0, 0 ) );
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

			float normZVm = Depth::Normalize( rawZ );
			float3 ndcVm = float3( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0, normZVm );
			float4 wpVm = mul( g_matProjectionToWorld, float4( ndcVm, 1.0 ) );
			float3 relVm = wpVm.xyz / max( wpVm.w, 1e-10 );
			float vmToEyeDist = length( relVm );
			float3 vmViewToEye = vmToEyeDist > 1e-4 ? ( -relVm / vmToEyeDist ) : -normalize( g_vCameraDirWs.xyz );

			// Subtle normal-map bump response on direct light so fingers, leather, metal seams & scratches pop!
			float3 sunDirVm = normalize( SunDirection );
			float3 vmDomDir = length( vmDomLight.rgb ) > 0.05 ? normalize( vmDomLight.rgb ) : sunDirVm;
			float vmBump = 1.0;
			if ( hasVmN && NormalStrength > 0.001 )
			{
				float vmNdL = saturate( dot( vmN, vmDomDir ) );
				vmBump = lerp( 1.0, clamp( vmNdL * 1.15 + 0.35, 0.45, 1.40 ), saturate( NormalStrength ) * 0.65 );
			}

			float nightDark = saturate( SkyStars );
			float3 vmSkyFill = lerp( SkyHorizon, SkyZenith, 0.45 );
			float3 vmIndirect = vmGi * ( GiIntensity * 0.52 )
				+ vmSkyFill * ( vmSkyVis * AmbientStrength * lerp( 0.62, 0.14, nightDark ) );
			float3 vmLight = max( vmDirect * vmBump + vmIndirect, lerp( float3( 0.025, 0.025, 0.028 ), float3( 0.003, 0.004, 0.007 ), nightDark ) );
			// Gentle outdoor highlight shoulder so skin & white gun plastics keep full detail in bright sunlight.
			float vmL = dot( vmLight, float3( 0.2126729, 0.7151522, 0.0721750 ) );
			if ( vmL > 0.001 )
				vmLight *= ( vmL / ( 1.0 + vmL / 3.2 ) ) / vmL;

			// Recover pitch-black steel/chrome conductors on viewmodels killed by AmbientLight*(1-Metalness)
			// without brightening matte black rubber/plastic gun grips at low RoughnessScale.
			float3 vmBase = baseSample.rgb;
			float vmPeak = max( vmBase.r, max( vmBase.g, vmBase.b ) );
			float vmMetalGuess = ( EnablePbrMaterials != 0 ) ? ( 1.0 - smoothstep( 0.004, 0.024, vmPeak ) ) * ( 1.0 - smoothstep( 0.30, 0.52, vmRough ) ) : 0.0;
			float vmGlow = smoothstep( 1.18, 1.85, vmPeak );
			float3 vmLit = lerp( vmBase * vmLight, vmBase, vmGlow );

			// Full-res Cook-Torrance Fresnel + GGX specular highlights + roughness-aware environment Fresnel sheen!
			if ( SpecularStrength > 0.001 )
			{
				float3 vmF0 = lerp( float3( 0.04, 0.04, 0.04 ), float3( 0.42, 0.44, 0.48 ), vmMetalGuess );
				float3 vmSpec = 0.0;
				if ( vmSunVis > 0.001 )
				{
					float3 fSun = vmF0;
					float sG = SoftRtCEvalGgxFresnel( vmN, vmViewToEye, sunDirVm, vmRough, vmF0, fSun );
					vmSpec += fSun * ( SunColor * SunIntensity * ( vmSunVis * sG ) );
				}
				if ( vmDomLight.a > 0.01 )
				{
					float3 fDyn = vmF0;
					float dG = SoftRtCEvalGgxFresnel( vmN, vmViewToEye, vmDomDir, vmRough, vmF0, fDyn );
					vmSpec += fDyn * ( vmDirect * ( dG * lerp( 0.55, 1.0, saturate( vmDomLight.a / 2.0 ) ) ) );
				}
				float vmNdotV = saturate( dot( vmN, vmViewToEye ) );
				float3 vmFenv = vmF0 + ( max( ( 1.0 - vmRough ).xxx, vmF0 ) - vmF0 ) * pow( 1.0 - vmNdotV, 5.0 );
				float envAmt = lerp( 0.25, 0.78, vmMetalGuess ) * ( 1.0 - vmRough * 0.65 );
				vmSpec += vmFenv * ( vmIndirect + vmDirect * 0.14 ) * envAmt;
				float spL = dot( vmSpec, float3( 0.2126729, 0.7151522, 0.0721750 ) );
				if ( spL > 0.001 )
					vmSpec *= ( spL / ( 1.0 + spL / 3.2 ) ) / spL;
				vmLit += vmSpec * SpecularStrength;
			}

			return float4( max( vmLit * Exposure, 0.0 ), baseSample.a );
		}

		float normZ = Depth::Normalize( rawZ );
		float linC = SoftRTLinear( i.Uv, normZ );

		float4 gi, sun, dynDirect, domLight, refl, bvhAlbedo, mat, reliefId;
		float matDz;
		SoftRTUpsample( i.Uv, linC, depthSize, maxCell, gi, sun, dynDirect, domLight, refl, bvhAlbedo, mat, reliefId, matDz );
		// Avoid sentinel matKind=-1 (sky/viewmodel texels) flipping adjacent dark world edges into dynamic wrap lighting!
		// Pick the closest-depth neighbor instead of the first row-major hit.
		if ( mat.w < -0.5 )
		{
			uint mW, mH;
			SoftRTMat.GetDimensions( mW, mH );
			float2 invM = mW > 0 && mH > 0 ? ( 1.0 / float2( mW, mH ) ) : 0.0;
			float bestFallbackD = 1e9;
			bool foundMat = false;
			[unroll]
			for ( int my = -1; my <= 1; my++ )
			{
				[unroll]
				for ( int mx = -1; mx <= 1; mx++ )
				{
					float2 mUv = clamp( i.Uv + float2( mx, my ) * invM, 0.0, 1.0 );
					float4 mn = SoftRTMat.SampleLevel( g_sPointClamp, mUv, 0 );
					if ( mn.w >= -0.5 )
					{
						float4 sn = SoftRTSun.SampleLevel( g_sPointClamp, mUv, 0 );
						float d = sn.b > 0.0 ? abs( sn.b - linC ) : 1e8;
						if ( d < bestFallbackD )
						{
							bestFallbackD = d;
							mat = mn;
							matDz = d;
							foundMat = true;
						}
					}
				}
			}
			if ( !foundMat )
				mat.w = 1.0;
		}

		float matDzLimit = max( 4.0, linC * 0.03 );
		float metallic = EnablePbrMaterials != 0 ? saturate( mat.y ) : 0.0;
		float emissive = EnablePbrMaterials != 0 ? max( mat.z, 0.0 ) : 0.0;
		float matKind = mat.w; // 0 = dynamic prop/player, 1 = static BVH, 2 = water
		bool fullAlbedoValid = false;
		bool fullPbrValid = false;
		float3 fullBaseColor = 0.0;
		float fullRoughness = clamp( mat.x, 0.04, 0.98 );
		float fullMetallic = metallic;
		float fullEmissive = emissive;

		float sunVis = saturate( sun.r );
		float ndotl = saturate( sun.g );
		float ggxSpec = max( sun.a, 0.0 );
		float skyVis = saturate( gi.a );
		float3 giColor = max( gi.rgb, 0.0 );
		float3 dynColor = max( dynDirect.rgb, 0.0 );
		float ambShade = 1.0;
		float matCavityAo = 1.0;
		float pomShadowSun = 1.0;
		float pomShadowDyn = 1.0;
		float3 fullSpec = 0.0;
		bool useFullSpec = false;

		// ==== FULL-RES NATIVE 4K RELIEF (from softrt_relief_cs.shader via bindless texture heap) ====
		// Samples each material's native 4096x4096 g_tNormal, g_tAmbientOcclusion, g_tAnisoGloss, and
		// g_tRma with 8x anisotropic filtering — zero 16x atlas blur! Falls back to the inline atlas
		// path if the native pass didn't run or returned sentinel (-1).
		float3 smoothN = float3( 0.0, 0.0, 1.0 );
		float dynBumpRatio = 1.0;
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
		float3 dbgNormalTs = float3( 0.0, 0.0, 1.0 );
		bool dbgReliefRan = false;
		bool dbgUsedNative = false;
		bool reliefOk = reliefId.x >= 0.0 && reliefId.y >= 0.0 && reliefId.z >= 0.0 && matKind > 0.5 && matKind < 1.5
			&& ( HasBvhNormalAtlas != 0 || HasBvhAtlas != 0 || HasBvhPbrAtlas != 0 ) && EnableTexturedRefl != 0 && all( isfinite( smoothN ) );

		// Try native 4K relief output from softrt_relief_cs first (also supplies full-res G-buffer normals for dynamic props!).
		uint rnW, rnH;
		SoftRTReliefN.GetDimensions( rnW, rnH );
		float4 natN = ( rnW > 0 && rnH > 0 ) ? SoftRTReliefN.Load( int3( cell, 0 ) ) : float4( 0.0, 0.0, 0.0, -1.0 );
		float4 natAuxAny = ( rnW > 0 && rnH > 0 ) ? SoftRTReliefAux.Load( int3( cell, 0 ) ) : 0.0;
		bool dynGbufOk = matKind < 0.5 && natN.w >= 0.0 && all( isfinite( natN.xyz ) );
		if ( dynGbufOk )
		{
			float3 ndcD = float3( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0, normZ );
			float4 wpD = mul( g_matProjectionToWorld, float4( ndcD, 1.0 ) );
			float3 relD = wpD.xyz / max( wpD.w, 1e-10 );
			float3 viewToEyeD = length( relD ) > 1e-4 ? normalize( -relD ) : -normalize( SunDirection );
			float3 shadingN = normalize( natN.xyz );
			fullRoughness = clamp( natN.w, 0.04, 0.98 );
			dbgNormalTs = shadingN;
			dbgReliefRan = natAuxAny.a > 1.5;

			float3 sunDirN = normalize( SunDirection );
			ndotl = saturate( dot( shadingN, sunDirN ) );
			float domLen = length( domLight.rgb );
			bool hasDomDyn = domLight.a > 0.001 && domLen > 0.05;
			float domDirectivity = saturate( domLen );
			float3 dynLDir = hasDomDyn ? ( domLight.rgb / max( domLen, 1e-4 ) ) : smoothN;

			if ( NormalStrength > 0.001 && hasDomDyn )
			{
				float sNdotL = max( dot( smoothN, dynLDir ), 0.12 );
				float bNdotL = saturate( dot( shadingN, dynLDir ) );
				float domRatio = clamp( bNdotL / sNdotL, 0.30, 1.65 );
				dynBumpRatio = lerp( 1.0, domRatio, saturate( domDirectivity * 0.90 ) );
			}

			if ( SpecularStrength > 0.001 )
			{
				// Dynamic-light specular comes from per-light Fresnel+GGX OutSpec (never from vector-averaged
				// domLight, which cancels opposite lights and lights up inside cast shadows!).
				float3 specF0 = lerp( float3( 0.04, 0.04, 0.04 ), max( albedo, float3( 0.04, 0.04, 0.04 ) ), metallic );
				float3 fSunTint = specF0;
				float sGgx = sunVis > 0.001 ? SoftRtCEvalGgxFresnel( shadingN, viewToEyeD, sunDirN, fullRoughness, specF0, fSunTint ) : 0.0;
				fullSpec += fSunTint * ( SunColor * SunIntensity * ( sunVis * sGgx ) );
				float spL = dot( fullSpec, float3( 0.2126729, 0.7151522, 0.0721750 ) );
				if ( spL > 0.001 )
					fullSpec *= ( spL / ( 1.0 + spL / 3.5 ) ) / spL;
				useFullSpec = true;
			}
		}
		else if ( reliefOk && natN.w >= 0.0 && all( isfinite( natN.xyz ) ) )
		{
			float4 natPom = SoftRTReliefPom.Load( int3( cell, 0 ) );
			float4 natAux = SoftRTReliefAux.Load( int3( cell, 0 ) );
			float3 ndc = float3( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0, normZ );
			float4 wp4 = mul( g_matProjectionToWorld, float4( ndc, 1.0 ) );
			float3 relPos = wp4.xyz / max( wp4.w, 1e-10 );
			float3 toEye = -relPos;
			float toEyeDist = length( toEye );
			float3 viewToEye = toEyeDist > 1e-4 ? toEye / toEyeDist : -normalize( SunDirection );

			uint bmN, bmStride;
			g_BvhMaterials.GetDimensions( bmN, bmStride );
			float alphaCut = ( reliefSlot * 2u + 1u < bmN ) ? g_BvhMaterials[reliefSlot * 2u + 1u].w : 0.0;

			float3 shadingN = normalize( natN.xyz );
			fullRoughness = clamp( natN.w, 0.04, 0.98 );
			float reliefHeight = saturate( natPom.b );
			pomShadowSun = saturate( natPom.a );
			pomShadowDyn = saturate( natAux.r );
			fullMetallic = saturate( natAux.g );
			fullEmissive = max( natAux.b, 0.0 );
			dbgUsedNative = natAux.a > 0.5;
			dbgNormalTs = shadingN;
			dbgReliefRan = true;

			float3 sunDirN = normalize( SunDirection );
			ndotl = saturate( dot( shadingN, sunDirN ) );

			float domLen = length( domLight.rgb );
			bool hasDomDyn = domLight.a > 0.001 && domLen > 0.05;
			float domDirectivity = saturate( domLen );
			float3 dynLDir = hasDomDyn ? ( domLight.rgb / max( domLen, 1e-4 ) ) : smoothN;

			if ( NormalStrength > 0.001 && hasDomDyn )
			{
				float sNdotL = max( dot( smoothN, dynLDir ), 0.12 );
				float bNdotL = saturate( dot( shadingN, dynLDir ) );
				float domRatio = clamp( bNdotL / sNdotL, 0.30, 1.65 );
				dynBumpRatio = lerp( 1.0, domRatio, saturate( domDirectivity * 0.90 ) );
			}

			// Gentle full-res crevice AO and subtle normal orientation (no dark zebra/soot crushing in shadow).
			float reliefScale = saturate( NormalStrength );
			if ( reliefScale > 0.001 && alphaCut <= 0.01 )
				matCavityAo = lerp( 1.0, reliefHeight, clamp( 0.25 * reliefScale, 0.0, 0.32 ) );

			float az = saturate( dot( shadingN, smoothN ) );
			float lobe = lerp( 0.82, 1.0, az );
			float dUp = shadingN.z - smoothN.z;
			float hemiShade = clamp( 1.0 + dUp * 0.16 * saturate( NormalStrength ), 0.88, 1.12 );
			ambShade = lerp( 1.0, lobe, clamp( saturate( NormalStrength ), 0.0, 1.0 ) ) * hemiShade;

			// Exact Cook-Torrance Fresnel + GGX sun specular using NATIVE 4K normal & roughness!
			// Dynamic-light specular is computed per light with exact Fresnel+GGX in OutSpec so opposite
			// lights never cancel out or flip on inside shadows.
			if ( EnablePbrMaterials != 0 && SpecularStrength > 0.001 && alphaCut <= 0.01 )
			{
				float3 specBase = albedo;
				float3 specF0 = lerp( float3( 0.04, 0.04, 0.04 ), max( specBase, float3( 0.04, 0.04, 0.04 ) ), fullMetallic );
				float3 fSunTint = specF0;
				float sGgx = sunVis > 0.001 ? SoftRtCEvalGgxFresnel( shadingN, viewToEye, sunDirN, fullRoughness, specF0, fSunTint ) : 0.0;
				fullSpec += fSunTint * ( SunColor * SunIntensity * ( sunVis * pomShadowSun * sGgx ) );
				float spL = dot( fullSpec, float3( 0.2126729, 0.7151522, 0.0721750 ) );
				if ( spL > 0.001 )
					fullSpec *= ( spL / ( 1.0 + spL / 3.5 ) ) / spL;
				useFullSpec = true;
			}

			// Native-4K POM displacement on the visible raster albedo with strict depth AND normal
			// seam guards so vertical brick walls never slice across horizontal concrete ledges!
			float2 off = natPom.rg;
			if ( dot( off, off ) > 1e-10 )
			{
				float2 shiftedUv = i.Uv + off;
				if ( all( shiftedUv > 0.0 ) && all( shiftedUv < 1.0 ) )
				{
					int2 sPix = int2( shiftedUv * depthSize );
					float rawNs = SoftRTLoadRawZ( sPix, maxCell );
					float4 nShift = SoftRTNormalW.SampleLevel( g_sBilinearClamp, shiftedUv, 0 );
					bool samePlane = rawNs > 0.0 && rawNs < 0.99
						&& abs( SoftRTLinear( shiftedUv, Depth::Normalize( rawNs ) ) - linC ) < min( 1.5, linC * 0.015 )
						&& ( nShift.w <= 0.0 || dot( normalize( nShift.xyz ), smoothN ) > 0.90 );
					if ( samePlane )
					{
						float3 shiftedAlbedo = max( i.Scene( shiftedUv ).rgb, 0.0 );
						if ( all( isfinite( shiftedAlbedo ) ) )
							albedo = shiftedAlbedo;
					}
				}
			}

			// Recover conductor base color at full res if blackened.
			float albPeak = max( albedo.r, max( albedo.g, albedo.b ) );
			if ( albPeak < 0.045 && fullMetallic > 0.10 )
			{
				uint triIdx = (uint)reliefId.x * 1024u + (uint)reliefId.y;
				float2 uvTri; float3 rawT, rawB; float2 bary;
				if ( SoftRtCTriUvFromWorld( triIdx, g_vCameraPositionWs, relPos + g_vCameraPositionWs, uvTri, rawT, rawB, bary ) )
				{
					float3 uN; float uR, uH;
					SoftRtCCompositeMaterial( reliefSlot, triIdx, bary, uvTri, fullBaseColor, uR, fullMetallic, fullEmissive, uH, uN, fullAlbedoValid, fullPbrValid );
				}
			}
		}
		else if ( reliefOk )
		{
			uint triIdx = (uint)reliefId.x * 1024u + (uint)reliefId.y;
			// Full-res world position from the full-res depth chain (camera-relative matrices!).
			float3 ndc = float3( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0, normZ );
			float4 wp4 = mul( g_matProjectionToWorld, float4( ndc, 1.0 ) );
			float3 relPos = wp4.xyz / max( wp4.w, 1e-10 );
			float3 worldPos = relPos + g_vCameraPositionWs;
			float3 toEye = -relPos;
			float toEyeDist = length( toEye );
			float3 viewToEye = toEyeDist > 1e-4 ? toEye / toEyeDist : -normalize( SunDirection );

			float2 uvTri; float3 rawT, rawB; float2 bary;
			if ( SoftRtCTriUvFromWorld( triIdx, g_vCameraPositionWs, worldPos, uvTri, rawT, rawB, bary ) )
			{
				float4 lpA = SoftRtCLayerParam( reliefSlot );
				float2 uvScale = lpA.xy;

				uint bmN, bmStride;
				g_BvhMaterials.GetDimensions( bmN, bmStride );
				float alphaCut = ( reliefSlot * 2u + 1u < bmN ) ? g_BvhMaterials[reliefSlot * 2u + 1u].w : 0.0;

				// Parallax Occlusion Mapping at full res: shift the UV along the tangent-space view ray.
				// Skip alpha-tested cutout cards (chainlink fences, foliage) so thin wires never shimmer.
				float2 uvUse = uvTri;
				bool parallaxHit = false;
				float pomHitHeight = 1.0;
				float pomDist = 1.0 - smoothstep( 600.0, 2000.0, toEyeDist );
				float effParallax = ParallaxStrength * pomDist;
				if ( alphaCut <= 0.01 && HasBvhNormalAtlas != 0 && effParallax > 0.001 )
				{
					float2 pUv;
					float3 prT, prB;
					float pH;
					if ( SoftRtCParallaxUv( reliefSlot, triIdx, smoothN, viewToEye, uvTri, uvScale, effParallax, pUv, prT, prB, pH ) )
					{
						uvUse = pUv;
						pomHitHeight = pH;
						parallaxHit = true;
					}
				}

				// Full-res material (sampled at un-shifted geometric uvTri so curved pipes never streak!)
				// and textured normal/roughness/height (at parallax-shifted uvUse) with blend-layer lerps.
				float3 unusedNormalTs;
				float unusedRough, unusedHeight;
				SoftRtCCompositeMaterial( reliefSlot, triIdx, bary, uvTri, fullBaseColor, unusedRough, fullMetallic, fullEmissive, unusedHeight, unusedNormalTs, fullAlbedoValid, fullPbrValid );
				float3 normalTs = unusedNormalTs;
				fullRoughness = unusedRough;
				float reliefHeight = unusedHeight;
				if ( parallaxHit && HasBvhNormalAtlas != 0 )
				{
					float3 pAlb; float pR, pMet, pEmi, pH; bool pHA, pHP;
					SoftRtCCompositeMaterial( reliefSlot, triIdx, bary, uvUse, pAlb, pR, pMet, pEmi, pH, normalTs, pHA, pHP );
					fullRoughness = pR;
					reliefHeight = min( pH, pomHitHeight );
				}
				dbgNormalTs = normalTs;
				dbgReliefRan = HasBvhNormalAtlas != 0;
				if ( HasBvhNormalAtlas != 0 )
				{
					float3 shadingN = SoftRtCNormalTsToWs( triIdx, smoothN, normalTs );

					if ( all( isfinite( shadingN ) ) )
					{
						float3 sunDirN = normalize( SunDirection );
						ndotl = saturate( dot( shadingN, sunDirN ) );

						// Decode shadowed dominant dynamic light direction from trace buffer (zero wall leaks!).
						float domLen = length( domLight.rgb );
						bool hasDomDyn = domLight.a > 0.001 && domLen > 0.05;
						float domDirectivity = saturate( domLen );
						float3 dynLDir = hasDomDyn ? ( domLight.rgb / max( domLen, 1e-4 ) ) : smoothN;

						// Full-res shadowed dynamic light diffuse bump ratio.
						if ( NormalStrength > 0.001 && hasDomDyn )
						{
							float sNdotL = max( dot( smoothN, dynLDir ), 0.12 );
							float bNdotL = saturate( dot( shadingN, dynLDir ) );
							float domRatio = clamp( bNdotL / sNdotL, 0.30, 1.65 );
							dynBumpRatio = lerp( 1.0, domRatio, saturate( domDirectivity * 0.90 ) );
						}

						// Parallax self-shadowing from sun & shadowed dominant dynamic light (only inside recessed grooves).
						if ( alphaCut <= 0.01 && effParallax > 0.01 && reliefHeight < 0.97 )
						{
							if ( sunVis > 0.01 )
								pomShadowSun = SoftRtCParallaxShadow( reliefSlot, triIdx, smoothN, uvUse, uvScale, reliefHeight, sunDirN, rawT, rawB, effParallax );
							if ( hasDomDyn )
								pomShadowDyn = SoftRtCParallaxShadow( reliefSlot, triIdx, smoothN, uvUse, uvScale, reliefHeight, dynLDir, rawT, rawB, effParallax );
						}

						// Gentle full-res crevice AO and subtle normal orientation (no dark zebra/soot crushing in shadow).
						float reliefScale = saturate( max( NormalStrength, ParallaxStrength ) );
						if ( reliefScale > 0.001 && alphaCut <= 0.01 )
							matCavityAo = lerp( 1.0, saturate( reliefHeight ), clamp( 0.25 * reliefScale, 0.0, 0.32 ) );

						float az = saturate( dot( shadingN, smoothN ) );
						float lobe = lerp( 0.82, 1.0, az );
						float dUp = shadingN.z - smoothN.z;
						float hemiShade = clamp( 1.0 + dUp * 0.16 * saturate( NormalStrength ), 0.88, 1.12 );
						ambShade = lerp( 1.0, lobe, clamp( saturate( NormalStrength ), 0.0, 1.0 ) ) * hemiShade;

						// Full-res Cook-Torrance Fresnel + GGX sun specular from shadingN (dynamic lights use per-light OutSpec).
						if ( EnablePbrMaterials != 0 && SpecularStrength > 0.001 && alphaCut <= 0.01 )
						{
							float3 specBase = ( fullAlbedoValid && fullPbrValid ) ? fullBaseColor : albedo;
							float3 specF0 = lerp( float3( 0.04, 0.04, 0.04 ), max( specBase, float3( 0.04, 0.04, 0.04 ) ), fullMetallic );
							float3 fSunTint = specF0;
							float sGgx = sunVis > 0.001 ? SoftRtCEvalGgxFresnel( shadingN, viewToEye, sunDirN, fullRoughness, specF0, fSunTint ) : 0.0;
							fullSpec += fSunTint * ( SunColor * SunIntensity * ( sunVis * pomShadowSun * sGgx ) );
							useFullSpec = true;
						}

						// POM on the VISIBLE albedo: displace sample position by the screen-space projection of the UV shift.
						if ( parallaxHit )
						{
							float3 dWorld = rawT * ( uvUse.x - uvTri.x ) + rawB * ( uvUse.y - uvTri.y );
							if ( all( isfinite( dWorld ) ) )
							{
								float4 sP = mul( g_matWorldToProjection, float4( relPos, 1.0 ) );
								float4 sQ = mul( g_matWorldToProjection, float4( relPos + dWorld, 1.0 ) );
								if ( sP.w > 1e-4 && sQ.w > 1e-4 )
								{
									float2 uvP = float2( sP.x / sP.w * 0.5 + 0.5, 0.5 - sP.y / sP.w * 0.5 );
									float2 uvQ = float2( sQ.x / sQ.w * 0.5 + 0.5, 0.5 - sQ.y / sQ.w * 0.5 );
									float2 off = uvQ - uvP;
									float2 maxOff = 24.0 / float2( dW, dH );
									off = clamp( off, -maxOff, maxOff );
									float2 shiftedUv = i.Uv + off;
									if ( all( shiftedUv > 0.0 ) && all( shiftedUv < 1.0 ) )
									{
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
		}
		float rtao = EnableRTAO != 0 ? saturate( dynDirect.a ) : 1.0;
		float aoFactor = lerp( 1.0, rtao, clamp( AoStrength, 0.0, 1.0 ) ) * matCavityAo;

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
		if ( ViewMode == 8 ) // ReliefDebug: which stage of the relief chain fails per pixel?
		{
			if ( matKind > 1.5 )
				return float4( 0.0, 1.0, 1.0, 1.0 );          // cyan: water (no relief by design)
			if ( matKind < 0.5 )
				return dbgReliefRan ? float4( dbgNormalTs * 0.5 + 0.5, 1.0 ) : float4( 0.0, 0.0, 0.25, 1.0 ); // dynamic G-buffer normal or dark blue fallback
			if ( HasBvhNormalAtlas == 0 || EnableTexturedRefl == 0 )
				return float4( 1.0, 0.0, 1.0, 1.0 );          // magenta: atlas missing / textured mode disabled
			if ( reliefId.x < 0.0 || reliefId.y < 0.0 || reliefId.z < 0.0 )
				return float4( 1.0, 0.0, 0.0, 1.0 );          // RED: no BVH surface identity (trace never matched OR upsample dropped it)
			if ( !dbgReliefRan )
				return float4( 1.0, 1.0, 0.0, 1.0 );          // YELLOW: identity ok but UV-reconstruction (TriUvFromWorld) failed
			return float4( dbgNormalTs * 0.5 + 0.5, 1.0 );   // tangent-space normal: uniform (0.5,0.5,~1)=FLAT ATLAS DATA; varied color = LIVE relief
		}

		if ( OverrideLighting == 0 )
			return baseSample;

		// Water: custom wave/ocean shaders (matKind >= 3.5, e.g. ocean_sot / GrandLagon) keep their own waves, foam,
		// refraction, and reflections intact with soft RT cast-shadow grounding; flat .vmap / WaterBody slabs (2..3)
		// layer crisp Hybrid SSR+BVH reflection + sun sparkle!
		if ( matKind > 1.5 )
		{
			if ( matKind >= 3.5 )
			{
				// Custom water/ocean shaders receive live sun + sky ambient during TranslucentLayer,
				// so preserve their foam, scattering, refraction, and reflections without double-darkening.
				float3 oceanCol = ApplySoftRTVolumetrics( i.Uv, albedo, linC );
				return float4( max( oceanCol * Exposure, 0.0 ), baseSample.a );
			}
			float waterEdge = smoothstep( 0.0, 1.0, saturate( matKind - 2.0 ) );
			float3 waterLit = albedo * ( giColor * GiIntensity * 0.45 + 0.55 );
			float4 waterRefr = SampleSoftRTRefr( i.Uv, false );
			if ( waterRefr.a > 0.001 )
				waterLit = lerp( waterLit, waterRefr.rgb, saturate( waterRefr.a * waterEdge ) );
			if ( refl.a > 0.001 )
				waterLit = lerp( waterLit, refl.rgb, saturate( refl.a * ReflectionStrength ) );
			if ( ggxSpec > 0.001 )
				waterLit += float3( 1.0, 0.96, 0.90 ) * ( ggxSpec * SpecularStrength * 0.65 * waterEdge );
			waterLit = ApplySoftRTVolumetrics( i.Uv, waterLit, linC );
			return float4( max( waterLit * Exposure, 0.0 ), baseSample.a );
		}

		float nightDark = saturate( SkyStars );
		float3 skyFillCol = lerp( SkyHorizon, SkyZenith, 0.45 );
		float skyFillScale = lerp( 1.0, 0.18, nightDark );

		// Exact per-light Fresnel+GGX dynamic-light specular from SoftRTSpec (already scaled by SpecularStrength
		// and exact F0 per light — strictly monotonic under shadows, zero domLight cancellation!).
		float3 coloredSpec = max( SoftRTSpec.SampleLevel( g_sBilinearClamp, i.Uv, 0 ).rgb, 0.0 );
		float3 worldRelV = mul( g_matProjectionToWorld, float4( float3( i.Uv.x * 2.0 - 1.0, ( 1.0 - i.Uv.y ) * 2.0 - 1.0, normZ ), 1.0 ) ).xyz;
		float3 viewToEyeW = length( worldRelV ) > 1e-4 ? normalize( -worldRelV ) : -normalize( SunDirection );

		// Dynamic meshes (doors, chairs, crates, vehicles, third-person player, ragdolls, particles):
		// Physically matched to the static world lighting (no 0.14 fullbright glow floor & no 15% sun leak through roofs!),
		// with full-res G-buffer normal-mapped diffuse bump, Cook-Torrance Fresnel+GGX specular, env sheen & reflections!
		if ( matKind < 0.5 )
		{
			// Recover conductor base color from SoftRT_DynAtlas only where AmbientLight*(1-metalness)
			// actually blackened ColorBuffer, and only on a tight depth match so silhouettes never bleed 4x4 blocks.
			float3 dynBase = albedo;
			float dynAlbPeak = max( albedo.r, max( albedo.g, albedo.b ) );
			float dynLost = 1.0 - smoothstep( 0.008, 0.045, dynAlbPeak );
			if ( EnablePbrMaterials != 0 && matDz <= matDzLimit && dynLost > 0.01 && metallic > 0.10 && bvhAlbedo.a > 0.5 )
			{
				float recover = smoothstep( 0.10, 0.55, metallic ) * dynLost;
				dynBase = lerp( albedo, bvhAlbedo.rgb, recover );
			}
			float dynReflActive = saturate( refl.a * ReflectionStrength );
			float3 dynDiff = dynBase * lerp( 1.0, lerp( 0.78, 0.35, dynReflActive ), metallic );
			float3 dynF0 = lerp( float3( 0.04, 0.04, 0.04 ), max( dynBase, float3( 0.04, 0.04, 0.04 ) ), metallic );
			float3 dynF0Tint = lerp( float3( 1.0, 1.0, 1.0 ), max( dynBase * 1.6, float3( 0.34, 0.34, 0.34 ) ), metallic );
			float dynNdotL = lerp( ndotl, saturate( ndotl * 0.82 + 0.18 ), 0.30 );
			float3 dynDirect = dynDiff * ( SunColor * SunIntensity * ( dynNdotL * sunVis ) + dynColor * dynBumpRatio ) * lerp( 0.82, 1.0, aoFactor );
			float3 dynIndirect = dynDiff * ( giColor * GiIntensity + skyFillCol * ( skyVis * AmbientStrength * skyFillScale ) ) * aoFactor;
			float3 dynLit = dynDirect + dynIndirect;

			if ( useFullSpec )
				dynLit += fullSpec * ( SpecularStrength * lerp( 0.35, 1.0, aoFactor ) );
			else if ( SpecularStrength > 0.001 && ggxSpec > 0.001 )
				dynLit += dynF0Tint * ( ggxSpec * SpecularStrength * 0.45 * lerp( 0.35, 1.0, aoFactor ) );
			if ( SpecularStrength > 0.001 )
			{
				float3 dynEnvN = dynGbufOk ? normalize( natN.xyz ) : smoothN;
				float dynNdotV = saturate( dot( dynEnvN, viewToEyeW ) );
				float3 dynFenv = dynF0 + ( max( ( 1.0 - fullRoughness ).xxx, dynF0 ) - dynF0 ) * pow( 1.0 - dynNdotV, 5.0 );
				dynLit += dynFenv * ( giColor * GiIntensity + skyFillCol * ( skyVis * AmbientStrength * skyFillScale ) ) * ( ( 1.0 - dynReflActive ) * ( 1.0 - fullRoughness * 0.65 ) * SpecularStrength * aoFactor );
				dynLit += coloredSpec * lerp( 0.35, 1.0, aoFactor );
			}
			float4 dynGlassRefr = SampleSoftRTRefr( i.Uv, true );
			if ( dynGlassRefr.a > 0.001 )
				dynLit = lerp( dynLit, dynGlassRefr.rgb, saturate( dynGlassRefr.a ) );
			if ( refl.a > 0.001 )
				dynLit = lerp( dynLit, dynGlassRefr.a > 0.001 ? refl.rgb : ( refl.rgb * dynF0Tint ), dynReflActive );

			// Preserve authored emissives and genuinely HDR glowing pixels (>1.18) on workshop props, weapons,
			// beams, screens, particles, and masked SelfIllum surfaces without washing out matte white paint.
			if ( emissive > 0.01 )
				dynLit += dynBase * emissive;
			float maxC = max( albedo.r, max( albedo.g, albedo.b ) );
			float hdrGlow = smoothstep( 1.18, 1.85, maxC );
			dynLit = lerp( dynLit, albedo, hdrGlow );
			dynLit = ApplySoftRTVolumetrics( i.Uv, dynLit, linC );
			return float4( max( dynLit * Exposure, 0.0 ), baseSample.a );
		}

		// Borealis's AmbientLight only feeds DiffuseColor = Albedo * (1 - Metalness) (final_combiner.slangh:201),
		// so pure conductors arrive near #000000 in ColorBuffer while EnvmapProbes are disabled. Recover linear
		// base color at FULL display resolution (un-shifted uvTri) and only proportionally to how blackened
		// ColorBuffer actually is — keeping decals, painted pipes, and silhouettes razor-sharp with zero 4x4 blocks.
		float3 baseColor = albedo;
		if ( EnablePbrMaterials != 0 )
		{
			float albPeak = max( albedo.r, max( albedo.g, albedo.b ) );
			float lost = 1.0 - smoothstep( 0.008, 0.045, albPeak );
			if ( fullAlbedoValid && fullPbrValid )
			{
				metallic = fullMetallic;
				emissive = fullEmissive;
				if ( lost > 0.01 && metallic > 0.10 )
				{
					float recover = smoothstep( 0.10, 0.55, metallic ) * lost;
					baseColor = lerp( albedo, fullBaseColor, recover );
				}
			}
			else if ( matDz <= matDzLimit && lost > 0.01 && metallic > 0.10 && bvhAlbedo.a > 0.5 )
			{
				float recover = smoothstep( 0.10, 0.55, metallic ) * lost;
				baseColor = lerp( albedo, bvhAlbedo.rgb, recover );
			}
			else if ( matDz > matDzLimit )
			{
				metallic = 0.0;
				emissive = 0.0;
			}
		}

		// Static map BVH PBR dielectric/conductor split:
		// Smooth reflective metals keep pure conductor diffuse drop (0.35), while rough metals without an
		// active specular reflection (gates, railings, shelves, frames) retain a soft IBL-equivalent diffuse
		// response (0.78) so they don't collapse into pitch-black silhouettes in dark interiors.
		float reflActive = saturate( refl.a * ReflectionStrength );
		float3 diffAlbedo = baseColor * lerp( 1.0, lerp( 0.78, 0.35, reflActive ), metallic );
		float3 f0Tint = lerp( float3( 1.0, 1.0, 1.0 ), max( baseColor * 1.6, float3( 0.34, 0.34, 0.34 ) ), metallic );

		float3 direct = diffAlbedo * ( SunColor * SunIntensity * ( ndotl * sunVis * pomShadowSun ) + dynColor * ( dynBumpRatio * pomShadowDyn ) ) * lerp( 0.82, 1.0, aoFactor );
		float3 indirect = diffAlbedo * ( giColor * GiIntensity + skyFillCol * ( skyVis * AmbientStrength * skyFillScale ) ) * aoFactor * ambShade;
		float3 lit = direct + indirect;

		// Add crisp full-res Cook-Torrance Fresnel + GGX specular from shadingN (sun + dominant dynamic light),
		// plus colored secondary-light specular from SoftRTSpec and roughness-aware IBL Fresnel sheen!
		if ( useFullSpec )
			lit += fullSpec * ( SpecularStrength * lerp( 0.35, 1.0, aoFactor ) );
		else if ( EnablePbrMaterials != 0 && ggxSpec > 0.001 )
			lit += f0Tint * ( ggxSpec * SpecularStrength * 0.45 * lerp( 0.35, 1.0, aoFactor ) );
		if ( EnablePbrMaterials != 0 && SpecularStrength > 0.001 )
		{
			float3 envN = ( reliefOk && natN.w >= 0.0 && all( isfinite( natN.xyz ) ) ) ? normalize( natN.xyz ) : smoothN;
			float3 specF0 = lerp( float3( 0.04, 0.04, 0.04 ), max( baseColor, float3( 0.04, 0.04, 0.04 ) ), metallic );
			float sNdotV = saturate( dot( envN, viewToEyeW ) );
			float3 fEnv = specF0 + ( max( ( 1.0 - fullRoughness ).xxx, specF0 ) - specF0 ) * pow( 1.0 - sNdotV, 5.0 );
			lit += fEnv * ( giColor * GiIntensity + skyFillCol * ( skyVis * AmbientStrength * skyFillScale ) ) * ( ( 1.0 - reflActive ) * ( 1.0 - fullRoughness * 0.65 ) * SpecularStrength * aoFactor );
			lit += coloredSpec * ( pomShadowDyn * lerp( 0.55, 1.0, matCavityAo ) * lerp( 0.35, 1.0, aoFactor ) );
		}

		// Add material-driven Hybrid SSR+BVH specular reflections + Snell glass refraction.
		float4 glassRefr = SampleSoftRTRefr( i.Uv, true );
		if ( glassRefr.a > 0.001 )
			lit = lerp( lit, glassRefr.rgb, saturate( glassRefr.a ) );
		if ( refl.a > 0.001 )
		{
			float3 reflTinted = glassRefr.a > 0.001 ? refl.rgb : ( refl.rgb * f0Tint );
			lit = lerp( lit, reflTinted, saturate( refl.a * ReflectionStrength ) );
		}

		// Emissive surfaces (lamps, bulbs, exit signs, fire, neon, unlit textures) glow cleanly via emissive,
		// while preserving genuinely HDR additive fire/spark/explosion particles (>1.5) using peak-scaled lerp
		// (per-channel `albedo - 0.98` amplified tiny 2% tints on >1.0 white/peeling concrete into neon blotches!).
		if ( emissive > 0.01 )
			lit += baseColor * emissive;
		float aPeak = max( albedo.r, max( albedo.g, albedo.b ) );
		if ( aPeak > 1.18 )
			lit = lerp( lit, albedo, smoothstep( 1.18, 1.85, aPeak ) );

		lit = ApplySoftRTVolumetrics( i.Uv, lit, linC );
		return float4( max( lit * Exposure, 0.0 ), baseSample.a );
	}
}
