// SoftRT GPU PBR-atlas tile packer: samples ANY GPU-resident source maps (BC7, BC5, BC1, BC3, RGBA8, etc.)
// directly into a unified RGBA8888 PBR tile matching SoftRT_AlbedoAtlas 1:1 (1px wrapped border):
//   R = Roughness [0.04..1.0]
//   G = Metalness [0.0..1.0]
//   B = BlendMask (blendable layers) or AmbientOcclusion (non-blendable, default 1.0)
//   A = EmissiveMask [0.0..1.0] (self-illum mask luminance / generic .g, default 0.0)
// Matches exact channel layouts of standard.shader, blendable.shader (v1 & v0), and foliage.shader.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT PBR atlas tile GPU packer";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"

Texture2D<float4> SrcColor < Attribute( "SrcColor" ); SrgbRead( false ); >;
Texture2D<float4> SrcNormal < Attribute( "SrcNormal" ); SrgbRead( false ); >;
Texture2D<float4> SrcRma < Attribute( "SrcRma" ); SrgbRead( false ); >;
Texture2D<float4> SrcMetal < Attribute( "SrcMetal" ); SrgbRead( false ); >;
Texture2D<float4> SrcRough < Attribute( "SrcRough" ); SrgbRead( false ); >;
Texture2D<float4> SrcAo < Attribute( "SrcAo" ); SrgbRead( false ); >;
Texture2D<float4> SrcEmissive < Attribute( "SrcEmissive" ); SrgbRead( false ); >;
RWTexture2D<float4> DstPbrAtlas < Attribute( "DstPbrAtlas" ); >;
RWTexture2D<float4> DstNormalAtlas < Attribute( "DstNormalAtlas" ); >;

float4 TileRect < Attribute( "TileRect" ); >;    // ox, oy, tileSize, inner
float4 PbrFlags < Attribute( "PbrFlags" ); >;      // packMode, srcMask, extraFlags, 0
float4 PbrScalars < Attribute( "PbrScalars" ); >; // defaultRough, defaultMetal, roughScaleFactor, minRoughFloor
float4 PbrRanges < Attribute( "PbrRanges" ); >;   // glossScale, glossBias, metalMin, metalMax

float4 SampleMip( Texture2D<float4> tex, float2 uv, int inner )
{
	uint sw, sh, sLevels;
	tex.GetDimensions( 0, sw, sh, sLevels );
	float ratio = max( float( sw ), float( sh ) ) / float( max( inner, 1 ) );
	float mip = clamp( log2( max( ratio, 1.0 ) ), 0.0, float( max( (int)sLevels - 1, 0 ) ) );
	return tex.SampleLevel( g_sBilinearClamp, uv, mip );
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	int tileSize = (int)TileRect.z;
	if ( (int)id.x >= tileSize || (int)id.y >= tileSize )
		return;

	int inner = max( (int)TileRect.w, 1 );
	float2 uv = float2(
		frac( ( float( (int)id.x - 1 ) + 0.5 ) / float( inner ) ),
		frac( ( float( (int)id.y - 1 ) + 0.5 ) / float( inner ) )
	);

	int packMode = (int)PbrFlags.x;   // 0=complex/simple, 1=generic, 2=blendableV1, 3=blendableV0, 4=foliage, 5=fallback
	int srcMask = (int)PbrFlags.y;    // 1=color, 2=normal, 4=rma, 8=metal, 16=rough, 32=ao, 64=emissive
	int extra = (int)PbrFlags.z;      // 1=anisoGloss, 2=metalFromColorAlpha, 4=aoFromColorAlpha, 8=genericSpec, 16=useMetalTex

	float rough = PbrScalars.x;
	float metal = PbrScalars.y;
	float roughScale = max( PbrScalars.z, 0.05 );
	float minFloor = clamp( PbrScalars.w, 0.04, 0.98 );
	float bChan = ( packMode == 2 || packMode == 3 ) ? 0.5 : 1.0; // blendMask default 0.5, AO default 1.0
	float emissive = 0.0;

	if ( packMode == 0 ) // standard.shader: complex / simple
	{
		if ( ( extra & 1 ) != 0 && ( srcMask & 16 ) != 0 )
		{
			float2 ag = SampleMip( SrcRough, uv, inner ).rg;
			rough = 0.5 * ( pow( max( ag.x, 1e-4 ), roughScale ) + pow( max( ag.y, 1e-4 ), roughScale ) );
		}
		else if ( ( srcMask & 2 ) != 0 )
		{
			float nb = SampleMip( SrcNormal, uv, inner ).b;
			if ( isfinite( nb ) )
				rough = pow( saturate( nb ), roughScale );
		}

		if ( ( extra & 2 ) != 0 && ( srcMask & 1 ) != 0 )
		{
			metal = SampleMip( SrcColor, uv, inner ).a;
		}
		else if ( ( extra & 16 ) != 0 && ( srcMask & 8 ) != 0 )
		{
			metal = SampleMip( SrcMetal, uv, inner ).g;
		}

		if ( ( srcMask & 32 ) != 0 )
		{
			bChan = SampleMip( SrcAo, uv, inner ).r;
		}
		else if ( ( extra & 4 ) != 0 && ( srcMask & 1 ) != 0 )
		{
			bChan = SampleMip( SrcColor, uv, inner ).a;
		}

		if ( ( srcMask & 64 ) != 0 )
		{
			float3 e = SampleMip( SrcEmissive, uv, inner ).rgb;
			emissive = max( e.r, max( e.g, e.b ) );
		}
	}
	else if ( packMode == 1 ) // standard.shader: generic (Packing == 2)
	{
		if ( ( extra & 8 ) != 0 )
		{
			if ( ( srcMask & 16 ) != 0 )
			{
				float4 r = SampleMip( SrcRough, uv, inner );
				rough = saturate( ( r.b + r.a ) * 0.5 * PbrRanges.x + PbrRanges.y + ( r.r + r.g ) * 0.5 );
			}
			if ( ( srcMask & 8 ) != 0 )
			{
				float m = SampleMip( SrcMetal, uv, inner ).r;
				metal = saturate( m * ( PbrRanges.w - PbrRanges.z ) + PbrRanges.z );
			}
		}
		else
		{
			rough = 0.95;
			metal = 0.0;
		}

		if ( ( srcMask & 64 ) != 0 )
		{
			float3 e = SampleMip( SrcEmissive, uv, inner ).rgb;
			emissive = max( e.r, max( e.g, e.b ) );
		}
	}
	else if ( packMode == 2 ) // blendable.shader Version >= 1: normal.b=rough, rma=(metal, ao, blendMask)
	{
		if ( ( srcMask & 2 ) != 0 )
		{
			float nb = SampleMip( SrcNormal, uv, inner ).b;
			if ( isfinite( nb ) )
				rough = saturate( nb );
		}
		if ( ( srcMask & 4 ) != 0 )
		{
			float4 rma = SampleMip( SrcRma, uv, inner );
			metal = saturate( rma.r );
			bChan = saturate( rma.b );
		}
	}
	else if ( packMode == 3 ) // blendable.shader Legacy Version 0: rma=(rough, metal, ao, blendMask)
	{
		if ( ( srcMask & 4 ) != 0 )
		{
			float4 rma = SampleMip( SrcRma, uv, inner );
			rough = saturate( rma.r );
			metal = saturate( rma.g );
			bChan = saturate( rma.a );
		}
	}
	else if ( packMode == 4 ) // foliage.shader: rma=(rough, metal, ao)
	{
		if ( ( srcMask & 4 ) != 0 )
		{
			float4 rma = SampleMip( SrcRma, uv, inner );
			rough = max( saturate( rma.r ), minFloor );
			metal = saturate( rma.g );
			bChan = saturate( rma.b );
		}
	}

	if ( !isfinite( rough ) ) rough = PbrScalars.x;
	if ( !isfinite( metal ) ) metal = PbrScalars.y;
	if ( !isfinite( bChan ) ) bChan = ( packMode == 2 || packMode == 3 ) ? 0.5 : 1.0;
	if ( !isfinite( emissive ) ) emissive = 0.0;

	rough = clamp( rough, max( 0.04, minFloor ), 0.98 );
	metal = saturate( metal );
	bChan = saturate( bChan );
	emissive = saturate( emissive );

	DstPbrAtlas[uint2( (int)TileRect.x + (int)id.x, (int)TileRect.y + (int)id.y )] = float4( rough, metal, bChan, emissive );

	// Source 2 normal maps store a 0..1 hemi-octahedral normal in RG; (128, 128) decodes to exactly +Z.
	// .b packs a parallax height proxy: the material's real AO when present (mortar grooves/crevices
	// are dark = low height), else the decoded normal's Z (flat = high, tilted relief = lower).
	// Default 1.0 (no normal map) doubles as the "nothing to parallax" sentinel in SoftRtParallaxUv.
	float2 normalRg = float2( 128.0 / 255.0, 128.0 / 255.0 );
	float heightB = 1.0;
	if ( ( srcMask & 2 ) != 0 )
	{
		float2 nr = SampleMip( SrcNormal, uv, inner ).rg;
		if ( all( isfinite( nr ) ) )
			normalRg = saturate( nr );
		// hemi-oct decode (matches SoftRtDecodeHemiOct) -> use contrast-expanded Z as a fallback height proxy
		float dx = normalRg.x + normalRg.y - 1.00392163;
		float dy = normalRg.x - normalRg.y;
		float dz = saturate( 1.0 - abs( dx ) - abs( dy ) );
		float invLen = 1.0 / sqrt( dx * dx + dy * dy + dz * dz + 1e-6 );
		float nZ = saturate( dz * invLen );
		heightB = saturate( 1.0 - ( 1.0 - nZ ) * 3.0 );
	}
	if ( ( srcMask & 32 ) != 0 )
	{
		// Real AO texture: a better coherent height field (grooves dark). Only for non-blendable packs
		// where a real (>4x4) AO texture is bound — skip 1x1 default white AO so it never overwrites dz!
		if ( ( packMode == 0 || packMode == 1 || packMode == 4 ) && ( srcMask & 2 ) != 0 )
		{
			uint aoW, aoH;
			SrcAo.GetDimensions( aoW, aoH );
			if ( aoW > 4u && aoH > 4u )
			{
				float aoHVal = SampleMip( SrcAo, uv, inner ).r;
				if ( isfinite( aoHVal ) )
					heightB = pow( saturate( aoHVal ), 2.2 );
			}
		}
	}
	DstNormalAtlas[uint2( (int)TileRect.x + (int)id.x, (int)TileRect.y + (int)id.y )] = float4( normalRg, heightB, 1.0 );
}
