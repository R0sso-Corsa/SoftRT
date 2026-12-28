// SoftRT GPU texture-atlas tile blit: copies ANY GPU-resident texture (BC7Unorm, BC1, BC3, RGBA8, etc.)
// straight into its atlas slot with a 1px wrapped border — zero CPU readback, zero CopyPixels limitations!
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT atlas tile GPU blit";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"

Texture2D<float4> SrcTex < Attribute( "SrcTex" ); SrgbRead( false ); >;
RWTexture2D<float4> DstAtlas < Attribute( "DstAtlas" ); >;
float4 TileRect < Attribute( "TileRect" ); >; // ox, oy, tileSize, inner

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	int tileSize = (int)TileRect.z;
	if ( (int)id.x >= tileSize || (int)id.y >= tileSize )
		return;

	int inner = max( (int)TileRect.w, 1 );
	float u = frac( ( float( (int)id.x - 1 ) + 0.5 ) / float( inner ) );
	float v = frac( ( float( (int)id.y - 1 ) + 0.5 ) / float( inner ) );
	uint sw, sh, sLevels;
	SrcTex.GetDimensions( 0, sw, sh, sLevels );
	float ratio = max( float( sw ), float( sh ) ) / float( inner );
	float mip = clamp( log2( max( ratio, 1.0 ) ), 0.0, float( max( (int)sLevels - 1, 0 ) ) );
	float4 c = SrcTex.SampleLevel( g_sBilinearClamp, float2( u, v ), mip );
	if ( !all( isfinite( c ) ) )
		c = float4( 0.5, 0.5, 0.5, 1.0 );
	DstAtlas[uint2( (int)TileRect.x + (int)id.x, (int)TileRect.y + (int)id.y )] = saturate( c );
}
