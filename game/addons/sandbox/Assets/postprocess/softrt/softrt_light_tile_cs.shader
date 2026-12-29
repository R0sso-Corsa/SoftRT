// SoftRT 16x16 half-res screen-space tiled dynamic light culler:
// Computes each tile's tight world-space AABB from g_tDepthChain and records up to 31 overlapping
// dynamic lights per tile (writing 0xFFFFFFFF sentinel on overflow so trace_cs falls back safely).
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT 16x16 tiled dynamic light culler";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"

StructuredBuffer<float4> g_DynamicLights < Attribute( "DynamicLights" ); >;
RWStructuredBuffer<uint> OutTileLights < Attribute( "OutTileLights" ); >;

int DynamicLightCount < Attribute( "DynamicLightCount" ); Default( 0 ); >;
float4 TileParams < Attribute( "TileParams" ); Default4( 1, 1, 1, 1 ); >; // halfW, halfH, tilesX, tilesY

static const uint TILE_STRIDE = 32u;
static const uint MAX_TILE_LIGHTS = 31u;

groupshared float3 gsMin[64];
groupshared float3 gsMax[64];
groupshared uint gsHasGeo[64];
groupshared uint gsCount;
groupshared uint gsIndices[31];

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 groupId : SV_GroupID, uint3 localId : SV_GroupThreadID, uint localIdx : SV_GroupIndex )
{
	uint halfW = (uint)max( (int)TileParams.x, 1 );
	uint halfH = (uint)max( (int)TileParams.y, 1 );
	uint tilesX = (uint)max( (int)TileParams.z, 1 );
	uint tilesY = (uint)max( (int)TileParams.w, 1 );
	if ( groupId.x >= tilesX || groupId.y >= tilesY )
		return;

	uint tileBase = ( groupId.y * tilesX + groupId.x ) * TILE_STRIDE;
	int dlCount = clamp( DynamicLightCount, 0, 256 );
	if ( dlCount <= 0 )
	{
		if ( localIdx == 0u )
			OutTileLights[tileBase] = 0u;
		return;
	}

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	if ( dW == 0u || dH == 0u )
	{
		if ( localIdx == 0u )
			OutTileLights[tileBase] = 0xFFFFFFFFu;
		return;
	}

	int2 maxD = int2( dW, dH ) - 1;
	float2 invHalf = 1.0 / float2( halfW, halfH );
	float2 dSize = float2( dW, dH );

	float3 lMin = float3( 1e20, 1e20, 1e20 );
	float3 lMax = float3( -1e20, -1e20, -1e20 );
	uint hasGeo = 0u;

	uint2 baseHp = groupId.xy * 16u + localId.xy * 2u;
	[unroll]
	for ( uint oy = 0u; oy < 2u; oy++ )
	{
		[unroll]
		for ( uint ox = 0u; ox < 2u; ox++ )
		{
			uint2 hp = baseHp + uint2( ox, oy );
			if ( hp.x >= halfW || hp.y >= halfH )
				continue;
			float2 uv = ( float2( hp ) + 0.5 ) * invHalf;
			int2 px = clamp( int2( uv * dSize ), int2( 0, 0 ), maxD );
			float rawZ = g_tDepthChain.Load( int3( px, 0 ) ).r;
			if ( rawZ <= 0.0 || rawZ > 0.99 )
				continue;
			float3 wp = Depth::GetWorldPosition( float2( px ) + 0.5 );
			if ( !all( isfinite( wp ) ) )
				continue;
			lMin = min( lMin, wp );
			lMax = max( lMax, wp );
			hasGeo = 1u;
		}
	}

	gsMin[localIdx] = lMin;
	gsMax[localIdx] = lMax;
	gsHasGeo[localIdx] = hasGeo;
	if ( localIdx == 0u )
		gsCount = 0u;
	GroupMemoryBarrierWithGroupSync();

	[unroll]
	for ( uint stride = 32u; stride > 0u; stride >>= 1u )
	{
		if ( localIdx < stride )
		{
			gsMin[localIdx] = min( gsMin[localIdx], gsMin[localIdx + stride] );
			gsMax[localIdx] = max( gsMax[localIdx], gsMax[localIdx + stride] );
			gsHasGeo[localIdx] |= gsHasGeo[localIdx + stride];
		}
		GroupMemoryBarrierWithGroupSync();
	}

	if ( gsHasGeo[0] == 0u )
	{
		if ( localIdx == 0u )
			OutTileLights[tileBase] = 0u;
		return;
	}

	float3 tMin = gsMin[0] - 4.0;
	float3 tMax = gsMax[0] + 4.0;

	[loop]
	for ( int i = (int)localIdx; i < dlCount; i += 64 )
	{
		float4 v0 = g_DynamicLights[i * 4];
		float r = max( v0.w, 1.0 );
		float3 c = clamp( v0.xyz, tMin, tMax );
		float3 d = v0.xyz - c;
		if ( dot( d, d ) <= r * r )
		{
			uint slot;
			InterlockedAdd( gsCount, 1u, slot );
			if ( slot < MAX_TILE_LIGHTS )
				gsIndices[slot] = (uint)i;
		}
	}
	GroupMemoryBarrierWithGroupSync();

	uint finalCount = gsCount;
	if ( localIdx == 0u )
		OutTileLights[tileBase] = finalCount > MAX_TILE_LIGHTS ? 0xFFFFFFFFu : finalCount;
	if ( localIdx < min( finalCount, MAX_TILE_LIGHTS ) )
		OutTileLights[tileBase + 1u + localIdx] = gsIndices[localIdx];
}
