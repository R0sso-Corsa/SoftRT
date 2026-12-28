// SoftRT half-res compute copy of ColorBuffer into PrevLitColor for Hybrid SSR (no render-target switch!).
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT prev-lit frame copy";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"

Texture2D<float4> ColorBuffer < Attribute( "ColorBuffer" ); >;
RWTexture2D<float4> OutPrevLit < Attribute( "OutPrevLit" ); >;

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint w, h;
	OutPrevLit.GetDimensions( w, h );
	if ( id.x >= w || id.y >= h )
		return;

	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( w, h );
	float3 c = ColorBuffer.SampleLevel( g_sBilinearClamp, uv, 0 ).rgb;
	if ( !all( isfinite( c ) ) )
		c = 0.0;
	OutPrevLit[id.xy] = float4( clamp( c, 0.0, 64.0 ), 1.0 );
}
