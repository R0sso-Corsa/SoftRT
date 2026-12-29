// SoftRT full-resolution native bindless relief compute pass:
// Samples each static BVH material's ORIGINAL full-resolution (up to 4K!) g_tNormal,
// g_tAmbientOcclusion, g_tAnisoGloss, and g_tRma directly from Borealis's bindless texture
// table with exact analytic UV derivatives (SampleGrad + g_sAniso 8x anisotropic filtering),
// eliminating the 16x (4096 -> 256) atlas blur that flattened micro-relief and smeared roughness.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT native 4K bindless PBR relief & POM";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"
DynamicCombo( D_MSAA_NORMALS, 0..1, Sys( PC ) );
#include "sbox/classes/normals.slangh"
int HasNormalsGBuffer < Attribute( "HasNormalsGBuffer" ); Default( 0 ); >;
#include "sbox/classes/bvh.slangh"
#include "softrt_bvh_common.slangh"

// Per-slot native bindless descriptor table (4 uints per slot):
//   [s*4 + 0] = normalIdx (g_tNormal / g_tNormalA), 0 if none
//   [s*4 + 1] = aoIdx (g_tAmbientOcclusion), 0 if none
//   [s*4 + 2] = (packMode & 0xF) | ((extraFlags & 0xFF) << 4) | (hasBits << 12) | (f32tof16(roughScale) << 16)
//   [s*4 + 3] = auxIdx (g_tAnisoGloss for aniso, or g_tRma for blendable), 0 if none
StructuredBuffer<uint> g_BvhNativeTex < Attribute( "BvhNativeTex" ); >;
int HasBvhNativeTex < Attribute( "HasBvhNativeTex" ); Default( 0 ); >;
int BvhNativeSlotCount < Attribute( "BvhNativeSlotCount" ); Default( 0 ); >;

Texture2D<float4> InSun < Attribute( "InSun" ); >;
Texture2D<float4> InMat < Attribute( "InMat" ); >;
Texture2D<float4> InNormal < Attribute( "InNormal" ); >;
Texture2D<float4> InShadowPenumbra < Attribute( "InShadowPenumbra" ); >;
Texture2D<float4> InDomLight < Attribute( "InDomLight" ); >;

RWTexture2D<float4> OutReliefN < Attribute( "OutReliefN" ); >;     // rgb=shadingN (native 4K), a=roughness (-1 = no relief)
RWTexture2D<float4> OutReliefPom < Attribute( "OutReliefPom" ); >; // rg=screen-space UV off, b=native cavity/AO height, a=pomShadowSun
RWTexture2D<float4> OutReliefAux < Attribute( "OutReliefAux" ); >; // r=pomShadowDyn, g=metallic, b=emissive, a=usedNative (1=4K bindless, 0=atlas fallback)

float3 SunDirection < Attribute( "SunDirection" ); Default3( 0.45, 0.35, 0.82 ); >;
float RoughnessScale < Attribute( "RoughnessScale" ); Default( 1.0 ); >;

struct NativeSlotMeta
{
	uint NormalIdx;
	uint AoIdx;
	uint PackMode;
	uint ExtraFlags;
	uint AuxIdx;
	float RoughScale;
	bool HasNormal;
	bool HasAo;
	bool HasAux;
};

NativeSlotMeta LoadNativeMeta( uint slot )
{
	NativeSlotMeta m;
	m.NormalIdx = 0u;
	m.AoIdx = 0u;
	m.PackMode = 0u;
	m.ExtraFlags = 0u;
	m.AuxIdx = 0u;
	m.RoughScale = 1.0;
	m.HasNormal = false;
	m.HasAo = false;
	m.HasAux = false;
	if ( HasBvhNativeTex == 0 || (int)slot >= BvhNativeSlotCount )
		return m;
	uint nLen, stride;
	g_BvhNativeTex.GetDimensions( nLen, stride );
	uint bi = slot * 4u;
	if ( bi + 3u >= nLen )
		return m;
	m.NormalIdx = g_BvhNativeTex[bi + 0u];
	m.AoIdx = g_BvhNativeTex[bi + 1u];
	uint packed = g_BvhNativeTex[bi + 2u];
	m.AuxIdx = g_BvhNativeTex[bi + 3u];
	m.PackMode = packed & 0xFu;
	m.ExtraFlags = ( packed >> 4u ) & 0xFFu;
	uint hasBits = ( packed >> 12u ) & 0xFu;
	m.RoughScale = max( f16tof32( packed >> 16u ), 0.05 );
	m.HasNormal = ( hasBits & 1u ) != 0u && m.NormalIdx > 0u;
	m.HasAo = ( hasBits & 2u ) != 0u && m.AoIdx > 0u;
	m.HasAux = ( hasBits & 4u ) != 0u && m.AuxIdx > 0u;
	return m;
}

// Samples native height (smooth linear >4x4 g_tAmbientOcclusion when present, else gentle decoded normal Z).
// Callers pass wider derivatives (ddxUv * 2.5) during the march so fine concrete grit never produces jagged teeth.
float SampleSlotHeight( uint slot, NativeSlotMeta meta, float2 uvScaled, bool useGrad, float2 ddxUv, float2 ddyUv )
{
	if ( meta.HasAo && ( meta.PackMode == 0u || meta.PackMode == 1u || meta.PackMode == 4u ) )
	{
		Texture2D tAo = Bindless::GetTexture2D( (int)meta.AoIdx );
		uint aw, ah;
		tAo.GetDimensions( aw, ah );
		if ( aw > 4u && ah > 4u )
		{
			float aoVal = useGrad
				? tAo.SampleGrad( g_sAniso, uvScaled, ddxUv, ddyUv ).r
				: tAo.SampleLevel( g_sTrilinearWrap, uvScaled, 1.5 ).r;
			if ( isfinite( aoVal ) )
				return saturate( aoVal );
		}
	}
	if ( meta.HasNormal )
	{
		Texture2D tN = Bindless::GetTexture2D( (int)meta.NormalIdx );
		float2 rg = useGrad
			? tN.SampleGrad( g_sAniso, uvScaled, ddxUv, ddyUv ).rg
			: tN.SampleLevel( g_sTrilinearWrap, uvScaled, 1.5 ).rg;
		if ( all( isfinite( rg ) ) )
		{
			float3 dec = SoftRtDecodeHemiOct( saturate( rg ) );
			return saturate( 1.0 - ( 1.0 - saturate( dec.z ) ) * 1.8 );
		}
	}
	if ( HasBvhNormalAtlas != 0 )
		return saturate( g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, SoftRtAtlasUv( slot, uvScaled ), 0 ).b );
	return 1.0;
}

// Samples native 4K normal, roughness, and height (falling back to atlas if native descriptor missing).
void SampleSlotPbr( uint slot, NativeSlotMeta meta, float2 uvScaled, float2 ddxUv, float2 ddyUv,
	out float3 outNormalTs, out float outRough, out float outHeight, out bool outNativeUsed )
{
	outNormalTs = float3( 0.0, 0.0, 1.0 );
	outRough = 0.75;
	outHeight = 1.0;
	outNativeUsed = false;

	if ( meta.HasNormal )
	{
		Texture2D tN = Bindless::GetTexture2D( (int)meta.NormalIdx );
		float4 nt = tN.SampleGrad( g_sAniso, uvScaled, ddxUv, ddyUv );
		if ( all( isfinite( nt.rgb ) ) )
		{
			outNormalTs = SoftRtDecodeHemiOct( saturate( nt.rg ) );
			outHeight = saturate( 1.0 - ( 1.0 - saturate( outNormalTs.z ) ) * 1.8 );
			if ( meta.PackMode == 0u || meta.PackMode == 2u )
				outRough = pow( saturate( nt.b ), meta.RoughScale );
			outNativeUsed = true;
		}
	}
	if ( meta.HasAux )
	{
		Texture2D tAux = Bindless::GetTexture2D( (int)meta.AuxIdx );
		float4 ax = tAux.SampleGrad( g_sAniso, uvScaled, ddxUv, ddyUv );
		if ( meta.PackMode == 0u && ( meta.ExtraFlags & 1u ) != 0u )
		{
			outRough = 0.5 * ( pow( max( ax.x, 1e-4 ), meta.RoughScale ) + pow( max( ax.y, 1e-4 ), meta.RoughScale ) );
		}
		else if ( meta.PackMode == 3u )
		{
			outRough = saturate( ax.r );
		}
		else if ( meta.PackMode == 4u )
		{
			outRough = saturate( ax.r );
		}
	}
	if ( meta.HasAo && ( meta.PackMode == 0u || meta.PackMode == 1u || meta.PackMode == 4u ) )
	{
		Texture2D tAo = Bindless::GetTexture2D( (int)meta.AoIdx );
		uint aw, ah;
		tAo.GetDimensions( aw, ah );
		if ( aw > 4u && ah > 4u )
		{
			float aoVal = tAo.SampleGrad( g_sAniso, uvScaled, ddxUv, ddyUv ).r;
			if ( isfinite( aoVal ) )
				outHeight = saturate( aoVal );
		}
	}

	if ( !outNativeUsed && HasBvhNormalAtlas != 0 )
	{
		float2 aUv = SoftRtAtlasUv( slot, uvScaled );
		float4 nS = g_BvhNormalAtlas.SampleLevel( g_sBilinearClamp, aUv, 0 );
		outNormalTs = SoftRtDecodeHemiOct( nS.rg );
		outHeight = saturate( nS.b );
		if ( HasBvhPbrAtlas != 0 )
			outRough = saturate( g_BvhPbrAtlas.SampleLevel( g_sBilinearClamp, aUv, 0 ).r );
	}
	outRough = clamp( outRough * RoughnessScale, 0.04, 0.98 );
}

// Compute exact UV at pixel coordinate (pxf) intersected onto triangle plane (A, n).
bool TriPlaneUv( float2 pxf, float3 camPos, float3 A, float3 AB, float3 AC, float3 n, float2 uv0, float2 uv1, float2 uv2, float a00, float a01, float a11, float invDet, out float2 outUv )
{
	outUv = 0.0;
	float3 wp = Depth::GetWorldPosition( pxf );
	float3 dir = wp - camPos;
	float dn = dot( dir, n );
	if ( abs( dn ) < 1e-6 )
		return false;
	float t = dot( A - camPos, n ) / dn;
	if ( t <= 0.0 )
		return false;
	float3 p = camPos + dir * t;
	float3 w = p - A;
	float b0 = dot( w, AB );
	float b1 = dot( w, AC );
	float bx = ( b0 * a11 - b1 * a01 ) * invDet;
	float by = ( a00 * b1 - a01 * b0 ) * invDet;
	outUv = uv0 + ( uv1 - uv0 ) * bx + ( uv2 - uv0 ) * by;
	return all( isfinite( outUv ) );
}

// Samples full-res rasterized normal-mapped normal & authored roughness from Borealis's Normals G-buffer
// (ForwardNormalsPack: rg=octahedral world normal, b=roughness, a=validity).
float3 DecodeGbufferOct( float2 enc )
{
	float2 e = enc * 2.0 - 1.0;
	float3 n = float3( e, 1.0 - abs( e.x ) - abs( e.y ) );
	float t = saturate( -n.z );
	n.xy += float2( n.x >= 0.0 ? -t : t, n.y >= 0.0 ? -t : t );
	return normalize( n );
}

float3 DepthSmoothNormal( int2 px, int2 maxPx, float3 worldPos, float3 viewDir, bool vmOnly )
{
	float3 dx = 0.0;
	int2 pL = int2( max( px.x - 1, 0 ), px.y );
	int2 pR = int2( min( px.x + 1, maxPx.x ), px.y );
	float zL = g_tDepthChain.Load( int3( pL, 0 ) ).r;
	float zR = g_tDepthChain.Load( int3( pR, 0 ) ).r;
	bool vL = vmOnly ? ( zL > 0.99 ) : ( zL > 0.0 && zL <= 0.99 );
	bool vR = vmOnly ? ( zR > 0.99 ) : ( zR > 0.0 && zR <= 0.99 );
	if ( vL && vR )
	{
		float3 d = Depth::GetWorldPosition( float2( pR ) + 0.5 ) - Depth::GetWorldPosition( float2( pL ) + 0.5 );
		if ( dot( d, d ) < ( vmOnly ? 25.0 : 64.0 ) ) dx = d;
	}
	else if ( vL )
	{
		float3 d = worldPos - Depth::GetWorldPosition( float2( pL ) + 0.5 );
		if ( dot( d, d ) < ( vmOnly ? 16.0 : 36.0 ) ) dx = d;
	}
	else if ( vR )
	{
		float3 d = Depth::GetWorldPosition( float2( pR ) + 0.5 ) - worldPos;
		if ( dot( d, d ) < ( vmOnly ? 16.0 : 36.0 ) ) dx = d;
	}

	float3 dy = 0.0;
	int2 pU = int2( px.x, max( px.y - 1, 0 ) );
	int2 pD = int2( px.x, min( px.y + 1, maxPx.y ) );
	float zU = g_tDepthChain.Load( int3( pU, 0 ) ).r;
	float zD = g_tDepthChain.Load( int3( pD, 0 ) ).r;
	bool vU = vmOnly ? ( zU > 0.99 ) : ( zU > 0.0 && zU <= 0.99 );
	bool vD = vmOnly ? ( zD > 0.99 ) : ( zD > 0.0 && zD <= 0.99 );
	if ( vU && vD )
	{
		float3 d = Depth::GetWorldPosition( float2( pD ) + 0.5 ) - Depth::GetWorldPosition( float2( pU ) + 0.5 );
		if ( dot( d, d ) < ( vmOnly ? 25.0 : 64.0 ) ) dy = d;
	}
	else if ( vU )
	{
		float3 d = worldPos - Depth::GetWorldPosition( float2( pU ) + 0.5 );
		if ( dot( d, d ) < ( vmOnly ? 16.0 : 36.0 ) ) dy = d;
	}
	else if ( vD )
	{
		float3 d = Depth::GetWorldPosition( float2( pD ) + 0.5 ) - worldPos;
		if ( dot( d, d ) < ( vmOnly ? 16.0 : 36.0 ) ) dy = d;
	}

	float3 n = cross( dy, dx );
	if ( dot( n, n ) < 1e-8 || !all( isfinite( n ) ) )
		return viewDir;
	n = normalize( n );
	return dot( n, viewDir ) < 0.0 ? -n : n;
}

float3 ScaleNormalTilt( float3 gN, float3 baseN, float strength )
{
	float s = clamp( strength, 0.0, 2.0 );
	if ( s <= 0.001 )
		return baseN;
	if ( abs( s - 1.0 ) < 0.001 )
		return gN;
	float3 n = normalize( lerp( baseN, gN, s ) );
	return ( all( isfinite( n ) ) && dot( n, baseN ) > 0.05 ) ? n : gN;
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	if ( id.x >= dW || id.y >= dH )
		return;

	OutReliefN[id.xy] = float4( 0.0, 0.0, 0.0, -1.0 );
	OutReliefPom[id.xy] = float4( 0.0, 0.0, 1.0, 1.0 );
	OutReliefAux[id.xy] = float4( 1.0, 0.0, 0.0, 0.0 );

	float rawZ = g_tDepthChain.Load( int3( id.xy, 0 ) ).r;
	if ( rawZ <= 0.0 )
		return;

	int2 maxPx = int2( dW, dH ) - 1;
	float2 fPx = float2( id.xy ) + 0.5;
	float2 uv = fPx / float2( dW, dH );

	// First-person viewmodel (0.99..1.0 depth slice): recover full-resolution normal-mapped normals
	// & authored PBR roughness from Borealis's Normals G-buffer (with NormalStrength & RoughnessScale!).
	// OutReliefAux.a = 3.0 identifies viewmodel G-buffer output.
	if ( rawZ > 0.99 )
	{
		float3 vmPos = Depth::GetWorldPosition( fPx );
		float3 vmToCam = g_vCameraPositionWs - vmPos;
		float vmDist = length( vmToCam );
		float3 vmViewDir = vmDist > 1e-4 ? ( vmToCam / vmDist ) : -normalize( g_vCameraDirWs.xyz );
		float3 smoothVmN = DepthSmoothNormal( int2( id.xy ), maxPx, vmPos, vmViewDir, true );
		float3 vmN = smoothVmN;
		float vmRough = clamp( 0.45 * RoughnessScale, 0.04, 0.98 );
		bool hasGbuf = false;
		if ( HasNormalsGBuffer != 0 )
		{
			float4 gn = Normals::Load( int2( id.xy ) );
			if ( gn.a >= 0.5 && all( isfinite( gn.xy ) ) )
			{
				float3 gN = DecodeGbufferOct( gn.xy );
				if ( dot( gN, vmViewDir ) < 0.0 )
					gN = -gN;
				vmN = ScaleNormalTilt( gN, smoothVmN, NormalStrength );
				if ( isfinite( gn.z ) )
					vmRough = clamp( gn.z * RoughnessScale, 0.04, 0.98 );
				hasGbuf = true;
			}
		}
		OutReliefN[id.xy] = float4( vmN, vmRough );
		OutReliefPom[id.xy] = float4( 0.0, 0.0, 1.0, 1.0 );
		OutReliefAux[id.xy] = float4( 1.0, 0.0, 0.0, hasGbuf ? 3.0 : 4.0 );
		return;
	}

	float linC = Depth::Linearize( Depth::Normalize( rawZ ), fPx );

	uint gW, gH;
	InSun.GetDimensions( gW, gH );
	if ( gW == 0 || gH == 0 )
		return;

	// Closest-depth 2x2 half-res surface identity lookup (matches SoftRTUpsample exact centers).
	float2 gSize = float2( gW, gH );
	float2 invG = 1.0 / gSize;
	float2 base = uv * gSize - 0.5;
	float2 baseFloor = floor( base );
	float bestMatD = 1e9;
	float4 mat = float4( 0.75, 0.0, 0.0, -1.0 );
	float4 reliefId = float4( -1.0, -1.0, -1.0, 0.0 );
	float sunVis = 0.0;
	float4 domLight = 0.0;
	float wSum = 0.0;
	float sigmaZ = max( linC * 0.03, 2.0 );
	float2 f = base - baseFloor;

	[unroll]
	for ( int oy = 0; oy < 2; oy++ )
	{
		[unroll]
		for ( int ox = 0; ox < 2; ox++ )
		{
			float2 tUv = clamp( ( baseFloor + float2( ox, oy ) + 0.5 ) * invG, invG * 0.5, 1.0 - invG * 0.5 );
			float4 sN = InSun.SampleLevel( g_sPointClamp, tUv, 0 );
			if ( sN.b <= 0.0 )
				continue;
			float dZ = abs( sN.b - linC );
			float2 fracW = float2( ox == 0 ? ( 1.0 - f.x ) : f.x, oy == 0 ? ( 1.0 - f.y ) : f.y );
			float w = exp( -dZ / sigmaZ ) * ( fracW.x * fracW.y ) * 4.0;
			sunVis += saturate( sN.r ) * w;
			domLight += InDomLight.SampleLevel( g_sPointClamp, tUv, 0 ) * w;
			wSum += w;
			float4 mN = InMat.SampleLevel( g_sPointClamp, tUv, 0 );
			if ( mN.w >= -0.5 && dZ < bestMatD )
			{
				bestMatD = dZ;
				mat = mN;
				float4 rN = InShadowPenumbra.SampleLevel( g_sPointClamp, tUv, 0 );
				reliefId = float4( rN.b, rN.a, rN.g, 0.0 );
			}
		}
	}
	if ( wSum > 1e-4 )
	{
		sunVis /= wSum;
		domLight /= wSum;
	}
	// Dynamic props, doors, chairs, vehicles, players (mat.w < 0.5): recover full-resolution rasterized
	// normal-mapped normals & authored PBR roughness from Borealis's Normals G-buffer (OutReliefAux.a = 2.0).
	if ( mat.w >= -0.5 && mat.w < 0.5 )
	{
		float3 dPos = Depth::GetWorldPosition( fPx );
		float3 dToCam = g_vCameraPositionWs - dPos;
		float dLen = length( dToCam );
		float3 dViewDir = dLen > 1e-4 ? ( dToCam / dLen ) : -normalize( g_vCameraDirWs.xyz );
		float3 smoothDN = DepthSmoothNormal( int2( id.xy ), maxPx, dPos, dViewDir, false );
		float3 dynN = smoothDN;
		float dynRough = clamp( mat.x, 0.04, 0.98 );
		bool hasGbuf = false;
		if ( HasNormalsGBuffer != 0 )
		{
			float4 gn = Normals::Load( int2( id.xy ) );
			if ( gn.a >= 0.5 && all( isfinite( gn.xy ) ) )
			{
				float3 gN = DecodeGbufferOct( gn.xy );
				if ( dot( gN, dViewDir ) < 0.0 )
					gN = -gN;
				dynN = ScaleNormalTilt( gN, smoothDN, NormalStrength );
				if ( isfinite( gn.z ) )
					dynRough = clamp( gn.z * RoughnessScale, 0.04, 0.98 );
				hasGbuf = true;
			}
		}
		OutReliefN[id.xy] = float4( dynN, dynRough );
		OutReliefPom[id.xy] = float4( 0.0, 0.0, 1.0, 1.0 );
		OutReliefAux[id.xy] = float4( 1.0, saturate( mat.y ), max( mat.z, 0.0 ), hasGbuf ? 2.0 : 0.0 );
		return;
	}
	if ( EnableTexturedRefl == 0 || ( HasBvhNativeTex == 0 && HasBvhNormalAtlas == 0 ) )
		return;
	// Distant surfaces (>1600u) have sub-pixel 4K micro-relief; skip expensive TriPlaneUv & SampleGrad fetches.
	if ( mat.w <= 0.5 || mat.w >= 1.5 || linC > 1600.0 || reliefId.x < 0.0 || reliefId.y < 0.0 || reliefId.z < 0.0 )
		return;

	uint triIdx = (uint)reliefId.x * 1024u + (uint)reliefId.y;
	uint slot = (uint)max( reliefId.z, 0.0 );

	uint triN, triStride, uvN, uvStride;
	g_BvhTriangles.GetDimensions( triN, triStride );
	g_BvhTriUvs.GetDimensions( uvN, uvStride );
	if ( triIdx >= triN || triIdx >= uvN )
		return;

	float3 smoothN = InNormal.SampleLevel( g_sBilinearClamp, uv, 0 ).xyz;
	if ( !all( isfinite( smoothN ) ) || dot( smoothN, smoothN ) < 1e-5 )
		return;
	smoothN = normalize( smoothN );

	float3 worldPos = Depth::GetWorldPosition( fPx );
	float3 relPos = worldPos - g_vCameraPositionWs;
	float3 toEye = -relPos;
	float toEyeDist = length( toEye );
	float3 viewToEye = toEyeDist > 1e-4 ? toEye / toEyeDist : -normalize( SunDirection );

	BvhTriangle tri = g_BvhTriangles[triIdx];
	BvhTriUv pUv = g_BvhTriUvs[triIdx];
	float2 uv0 = SoftRtUnpackHalf2( pUv.Uv0 );
	float2 uv1 = SoftRtUnpackHalf2( pUv.Uv1 );
	float2 uv2 = SoftRtUnpackHalf2( pUv.Uv2 );

	float3 fn = cross( tri.AB, tri.AC );
	float fnLen = length( fn );
	if ( fnLen < 1e-9 )
		return;
	fn /= fnLen;
	float3 rayDir = worldPos - g_vCameraPositionWs;
	float dn = dot( rayDir, fn );
	if ( abs( dn ) < 1e-6 )
		return;
	float tRay = dot( tri.A - g_vCameraPositionWs, fn ) / dn;
	float rayLen = length( rayDir );
	if ( tRay <= 0.0 || abs( ( tRay - 1.0 ) * rayLen ) > max( 4.0, rayLen * 0.03 ) )
		return;
	float3 hitP = g_vCameraPositionWs + rayDir * tRay;
	float3 wVec = hitP - tri.A;
	float a00 = dot( tri.AB, tri.AB );
	float a01 = dot( tri.AB, tri.AC );
	float a11 = dot( tri.AC, tri.AC );
	float b0 = dot( wVec, tri.AB );
	float b1 = dot( wVec, tri.AC );
	float det = a00 * a11 - a01 * a01;
	if ( abs( det ) < 1e-12 )
		return;
	float invDet = 1.0 / det;
	float bx = ( b0 * a11 - b1 * a01 ) * invDet;
	float by = ( a00 * b1 - a01 * b0 ) * invDet;
	if ( bx < -0.06 || by < -0.06 || bx + by > 1.06 )
		return;
	float2 uvTri = uv0 + ( uv1 - uv0 ) * bx + ( uv2 - uv0 ) * by;
	if ( !all( isfinite( uvTri ) ) )
		return;

	float2 dU1 = uv1 - uv0;
	float2 dU2 = uv2 - uv0;
	float uvDet = dU1.x * dU2.y - dU2.x * dU1.y;
	if ( abs( uvDet ) < 1e-12 )
		return;
	float3 rawT = ( tri.AB * dU2.y - tri.AC * dU1.y ) / uvDet;
	float3 rawB = ( tri.AC * dU1.x - tri.AB * dU2.x ) / uvDet;
	float lenT = length( rawT );
	float lenB = length( rawB );
	if ( lenT < 1e-4 || lenB < 1e-4 || !isfinite( lenT ) || !isfinite( lenB ) )
		return;

	// Analytic screen-space UV derivatives for exact hardware 8x anisotropic mip selection on 4K textures!
	float2 uvR, uvD;
	float2 ddxUv = 0.0;
	float2 ddyUv = 0.0;
	if ( TriPlaneUv( fPx + float2( 1.0, 0.0 ), g_vCameraPositionWs, tri.A, tri.AB, tri.AC, fn, uv0, uv1, uv2, a00, a01, a11, invDet, uvR ) )
	{
		float2 d = uvR - uvTri;
		if ( dot( d, d ) < 0.08 ) ddxUv = d;
	}
	if ( TriPlaneUv( fPx + float2( 0.0, 1.0 ), g_vCameraPositionWs, tri.A, tri.AB, tri.AC, fn, uv0, uv1, uv2, a00, a01, a11, invDet, uvD ) )
	{
		float2 d = uvD - uvTri;
		if ( dot( d, d ) < 0.08 ) ddyUv = d;
	}

	uint bmN, bmStride;
	g_BvhMaterials.GetDimensions( bmN, bmStride );
	float alphaCut = ( slot * 2u + 1u < bmN ) ? g_BvhMaterials[slot * 2u + 1u].w : 0.0;
	float4 lpA = SoftRtLayerParam( slot );
	float2 uvScale = lpA.xy;
	NativeSlotMeta metaA = LoadNativeMeta( slot );

	// 1. Subtle centered parallax offset (Welch/Kaneko style) instead of deep AO-proxy raymarching.
	// Source 2 materials ship AO maps rather than monotonic height maps: deep POM raymarching treats
	// dark plastic folds / concrete grime as steep cliffs, causing tearing, stripes, and charred blobs.
	// A bounded, grazing-faded centered offset adds mild depth when ParallaxStrength > 0 with zero artifacts.
	float2 uvUse = uvTri;
	bool parallaxHit = false;
	float pomDist = ( 1.0 - smoothstep( 380.0, 1200.0, toEyeDist ) ) * smoothstep( 16.0, 48.0, toEyeDist );
	float effParallax = ParallaxStrength * pomDist;
	float2 hDdx = ddxUv * uvScale * 2.0;
	float2 hDdy = ddyUv * uvScale * 2.0;
	if ( alphaCut <= 0.01 && effParallax > 0.001 )
	{
		float3 tFrame, bFrame;
		if ( SoftRtTangentBasis( triIdx, smoothN, tFrame, bFrame ) )
		{
			float3 vTs = float3( dot( viewToEye, tFrame ), dot( viewToEye, bFrame ), abs( dot( viewToEye, smoothN ) ) );
			float pFade = smoothstep( 0.35, 0.72, vTs.z );
			if ( pFade > 0.002 )
			{
				float h0 = SampleSlotHeight( slot, metaA, uvTri * uvScale, true, hDdx, hDdy );
				// Centered around 0.75 so flat/lit faces stay anchored and only recessed grooves nudge slightly.
				float hOff = clamp( ( h0 - 0.75 ), -0.5, 0.25 );
				float worldDepth = effParallax * 0.45 * pFade;
				float2 depthUv = float2( worldDepth / lenT, worldDepth / lenB );
				float2 shift = ( vTs.xy / max( vTs.z, 0.70 ) ) * depthUv * hOff;
				uvUse = uvTri + shift;
				parallaxHit = true;
			}
		}
	}

	// 2. Native-4K blend-aware normal, roughness, and height/AO fetch.
	float3 normalTs;
	float fullRough, fullHeight;
	bool usedNative;
	SampleSlotPbr( slot, metaA, uvUse * uvScale, ddxUv * uvScale, ddyUv * uvScale, normalTs, fullRough, fullHeight, usedNative );

	uint blN, blStride, tbN, tbStride;
	g_BvhBlendLayers.GetDimensions( blN, blStride );
	g_BvhTriBlends.GetDimensions( tbN, tbStride );
	if ( slot < blN && triIdx < tbN )
	{
		float4 layers = g_BvhBlendLayers[slot];
		if ( layers.y >= 0.0 || layers.z >= 0.0 || layers.w >= 0.0 )
		{
			BvhTriBlend tb = g_BvhTriBlends[triIdx];
			float3 w0 = SoftRtUnpackRgb8( tb.B0 );
			float3 w1 = SoftRtUnpackRgb8( tb.B1 );
			float3 w2 = SoftRtUnpackRgb8( tb.B2 );
			float3 bw = w0 * ( 1.0 - bx - by ) + w1 * bx + w2 * by;
			[unroll]
			for ( int li = 0; li < 3; li++ )
			{
				float bwv = li == 0 ? bw.x : ( li == 1 ? bw.y : bw.z );
				float layv = li == 0 ? layers.y : ( li == 1 ? layers.z : layers.w );
				if ( layv < 0.0 || bwv <= 0.004 )
					continue;
				uint sB = (uint)layv;
				float4 lpB = SoftRtLayerParam( sB );
				NativeSlotMeta metaB = LoadNativeMeta( sB );
				float2 bUv = uvUse * lpB.xy;
				float reveal = 0.5;
				if ( metaB.HasAux && ( metaB.PackMode == 2u || metaB.PackMode == 3u ) )
				{
					float4 rmaB = Bindless::GetTexture2D( (int)metaB.AuxIdx ).SampleGrad( g_sAniso, bUv, ddxUv * lpB.xy, ddyUv * lpB.xy );
					reveal = metaB.PackMode == 2u ? rmaB.b : rmaB.a;
				}
				else if ( HasBvhPbrAtlas != 0 )
				{
					reveal = g_BvhPbrAtlas.SampleLevel( g_sBilinearClamp, SoftRtAtlasUv( sB, bUv ), 0 ).b;
				}
				float wt = lpB.w > 0.5 ? SoftRtBlendWeight( bwv, lpB.z, reveal ) : saturate( bwv );
				float3 nB; float rB, hB; bool natB;
				SampleSlotPbr( sB, metaB, bUv, ddxUv * lpB.xy, ddyUv * lpB.xy, nB, rB, hB, natB );
				normalTs = lerp( normalTs, nB, wt );
				fullRough = lerp( fullRough, rB, wt );
				fullHeight = lerp( fullHeight, hB, wt );
				usedNative = usedNative || natB;
			}
		}
	}
	float nLen = length( normalTs );
	normalTs = ( nLen > 0.001 && isfinite( nLen ) ) ? ( normalTs / nLen ) : float3( 0.0, 0.0, 1.0 );

	float3 shadingN = SoftRtNormalTsToWs( triIdx, smoothN, normalTs );
	if ( !all( isfinite( shadingN ) ) )
		shadingN = smoothN;

	// 3. Keep self-shadowing disabled on AO-proxy maps (hard raymarched AO shadows darkened white crates
	// and brick edges into jagged soot patches; native 4K AO cavity shading handles groove contrast cleanly).
	float pomShadowSun = 1.0;
	float pomShadowDyn = 1.0;

	// 4. Screen-space UV offset for shifting the visible full-res raster albedo (strict 3px cap).
	float2 screenOff = 0.0;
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
				float2 maxOff = 3.0 / float2( dW, dH );
				screenOff = clamp( uvQ - uvP, -maxOff, maxOff );
			}
		}
	}

	OutReliefN[id.xy] = float4( shadingN, fullRough );
	OutReliefPom[id.xy] = float4( screenOff, saturate( fullHeight ), pomShadowSun );
	OutReliefAux[id.xy] = float4( pomShadowDyn, saturate( mat.y ), max( mat.z, 0.0 ), usedNative ? 1.0 : 0.0 );
}
