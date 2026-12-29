// SoftRT standalone Ray-Traced Ambient Occlusion (RTAO) pass (half-res):
// Split out of the trace_cs mega-kernel so register pressure stays minimal and M3/GPU occupancy climbs.
// Uses alternating-pixel checkerboard tracing with plane-gated temporal reuse (4x fewer BVH rays at AoRays<=2).
// Input InDirect carries (directDyn.rgb, pAo) from trace_cs; outputs (directDyn.rgb, rtao) to dirCur.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT standalone checkerboard RTAO";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"
#include "sbox/classes/bvh.slangh"
#include "softrt_bvh_common.slangh"
#include "softrt_dyn_common.slangh"

StructuredBuffer<float4> g_PlayerCapsules < Attribute( "PlayerCapsules" ); >;

Texture2D<float4> InNormal < Attribute( "InNormal" ); >;
Texture2D<float4> InMat < Attribute( "InMat" ); >;
Texture2D<float4> InDirect < Attribute( "InDirect" ); >;
Texture2D<float4> PrevNormal < Attribute( "PrevNormal" ); >;
Texture2D<float4> PrevDirect < Attribute( "PrevDirect" ); >;

RWTexture2D<float4> OutDirect < Attribute( "OutDirect" ); >;

int EnableRTAO < Attribute( "EnableRTAO" ); Default( 1 ); >;
float AoRadius < Attribute( "AoRadius" ); Default( 96.0 ); >;
int AoRays < Attribute( "AoRays" ); Default( 2 ); >;
int EnableDynamicShadows < Attribute( "EnableDynamicShadows" ); Default( 1 ); >;
int UseTemporal < Attribute( "UseTemporal" ); Default( 0 ); >;
float FramePhase < Attribute( "FramePhase" ); Default( 0.0 ); >;
float4 PlayerCapsuleBase < Attribute( "PlayerCapsuleBase" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;
float4 PlayerCapsuleTop < Attribute( "PlayerCapsuleTop" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;
float4 PlayerBounds < Attribute( "PlayerBounds" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;
int PlayerCapsuleCount < Attribute( "PlayerCapsuleCount" ); Default( 0 ); >;

static const float RTAO_PI = 3.14159265;
static const float RTAO_GOLDEN = 2.39996323;

float RtaoIgn( uint2 p, float frameSeed )
{
	float2 q = float2( p ) + 5.588238 * frameSeed;
	return frac( 52.9829189 * frac( dot( q, float2( 0.06711056, 0.00583715 ) ) ) );
}

void RtaoBasis( float3 n, out float3 t, out float3 b )
{
	float3 up = abs( n.z ) < 0.999 ? float3( 0, 0, 1 ) : float3( 1, 0, 0 );
	t = normalize( cross( up, n ) );
	b = cross( n, t );
}

bool RtaoHitsCapsule( float3 o, float3 d, float maxT )
{
	if ( PlayerCapsuleBase.w < 0.5 )
		return false;
	float3 bc = PlayerBounds.xyz;
	float br = max( PlayerBounds.w, 12.0 );
	float3 oc = o - bc;
	float tb = dot( -oc, d );
	float3 cl = oc + d * clamp( tb, 0.0, maxT );
	if ( dot( cl, cl ) > br * br )
		return false;
	int cnt = clamp( PlayerCapsuleCount, 0, 24 );
	for ( int i = 0; i < cnt; i++ )
	{
		float4 a = g_PlayerCapsules[i * 2];
		float4 b = g_PlayerCapsules[i * 2 + 1];
		if ( b.w < 0.5 )
			continue;
		float3 ab = b.xyz - a.xyz;
		float abLen = dot( ab, ab );
		float3 mid = a.xyz + ab * 0.5;
		float r = max( a.w, 0.5 ) + sqrt( abLen ) * 0.5;
		float3 om = o - mid;
		float tm = dot( -om, d );
		if ( tm < -r || tm > maxT + r )
			continue;
		float3 p = om + d * clamp( tm, 0.0, maxT );
		if ( dot( p, p ) <= r * r )
			return true;
	}
	return false;
}

[numthreads( 8, 8, 1 )]
[shader( "compute" )] void MainCs( uint3 id : SV_DispatchThreadID )
{
	uint outW, outH;
	OutDirect.GetDimensions( outW, outH );
	if ( id.x >= outW || id.y >= outH )
		return;

	float4 dirIn = InDirect.Load( int3( id.xy, 0 ) );
	float4 nData = InNormal.Load( int3( id.xy, 0 ) );
	float linDepth = nData.w;
	if ( linDepth <= 0.0 )
	{
		OutDirect[id.xy] = float4( dirIn.rgb, 1.0 );
		return;
	}

	float4 matData = InMat.Load( int3( id.xy, 0 ) );
	float matKind = matData.w;
	if ( EnableRTAO == 0 || matKind > 1.5 )
	{
		OutDirect[id.xy] = float4( dirIn.rgb, 1.0 );
		return;
	}

	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	float2 uv = ( float2( id.xy ) + 0.5 ) / float2( outW, outH );
	int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
	float3 depthPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
	float3 viewDir = normalize( g_vCameraPositionWs - depthPos );
	float camDist = linDepth / max( dot( -viewDir, g_vCameraDirWs.xyz ), 0.05 );
	if ( camDist >= 3500.0 )
	{
		OutDirect[id.xy] = float4( dirIn.rgb, 1.0 );
		return;
	}

	float3 worldPos = g_vCameraPositionWs - viewDir * camDist;
	float3 normalWs = normalize( nData.xyz );
	float bias = matKind < 0.5 ? max( 0.75, min( camDist * 0.0015, 1.6 ) ) : max( 0.60, min( camDist * 0.0012, 1.5 ) );
	float3 origin = worldPos + normalWs * bias;

	float prevAo = 1.0;
	float histLen = 1.0;
	bool hasPrev = false;
	if ( UseTemporal != 0 )
	{
		float2 pxBias = ( float2( px ) + 0.5 ) - uv * float2( dW, dH );
		float3 prevSs = ReprojectFromLastFrameSs( worldPos );
		float2 prevUv = ( prevSs.xy - pxBias ) * g_vInvViewportSize;
		if ( all( isfinite( prevUv ) ) && all( prevUv >= 0.0 ) && all( prevUv <= 1.0 ) && prevSs.z >= 0.0 && prevSs.z <= 1.0 )
		{
			float2 pPos = prevUv * float2( outW, outH ) - 0.5;
			float2 pFloor = floor( pPos );
			float2 pFrac = pPos - pFloor;
			int2 maxOut = int2( outW, outH ) - 1;
			float maxDz = max( 4.0, linDepth * 0.06 );
			float sigmaZ = max( 2.0, linDepth * 0.03 );
			float aoSumP = 0.0;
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
					float4 tNorm = PrevNormal.Load( int3( tc, 0 ) );
					if ( tNorm.w <= 0.0 )
						continue;
					float nDot = dot( normalize( tNorm.xyz ), normalWs );
					float dZ = abs( tNorm.w - linDepth );
					if ( nDot <= 0.90 || dZ > maxDz )
						continue;
					float bw = ( ox == 0 ? ( 1.0 - pFrac.x ) : pFrac.x ) * ( oy == 0 ? ( 1.0 - pFrac.y ) : pFrac.y );
					float w = bw * exp( -dZ / sigmaZ ) * pow( saturate( nDot ), 4.0 );
					if ( w <= 1e-5 )
						continue;
					aoSumP += PrevDirect.Load( int3( tc, 0 ) ).a * w;
					wSum += w;
				}
			}
			if ( wSum > 1e-4 )
			{
				prevAo = aoSumP / wSum;
				histLen = 10.0;
				hasPrev = true;
			}
		}
	}

	float frameIdx = FramePhase * 64.0;
	bool cbInactive = UseTemporal != 0 && hasPrev && ( ( ( id.x + id.y + (uint)frameIdx ) & 1u ) != 0u );
	if ( cbInactive )
	{
		OutDirect[id.xy] = float4( dirIn.rgb, prevAo );
		return;
	}

	int aoCount = camDist > 1200.0 ? 1 : clamp( AoRays, 1, 4 );
	if ( UseTemporal != 0 && hasPrev )
		aoCount = max( 1, aoCount / 2 );
	float aoRad = max( AoRadius, 12.0 );
	float3 at, ab;
	RtaoBasis( normalWs, at, ab );
	float rndC = RtaoIgn( id.xy + uint2( 47u, 13u ), frameIdx + 23.0 );
	float aoBasePhi = rndC * ( 2.0 * RTAO_PI );
	float aoSum = 0.0;

	[loop]
	for ( int ai = 0; ai < aoCount; ai++ )
	{
		float au = ( float( ai ) + RtaoIgn( id.xy + uint2( uint( ai ) * 19u, uint( ai ) * 7u ), frameIdx + 37.0 + float( ai ) * 13.0 ) ) / float( aoCount );
		float aphi = aoBasePhi + float( ai ) * RTAO_GOLDEN;
		float asinT = sqrt( saturate( au ) );
		float acosT = sqrt( saturate( 1.0 - au ) );
		float3 adir = normalize( at * ( cos( aphi ) * asinT ) + ab * ( sin( aphi ) * asinT ) + normalWs * acosT );

		float bestAoT = aoRad;
		Bvh::Hit aoHit;
		uint aoTri;
		if ( TraceBvhAlphaTested( origin, adir, bestAoT, aoHit, aoTri, false ) )
			bestAoT = min( bestAoT, aoHit.Distance );
		if ( EnableDynamicShadows != 0 && HasDynScene != 0 )
			TraceDynClosestDist( origin, adir, matKind < 0.5 ? 2.5 : 0.5, bestAoT );
		else if ( matKind >= 0.5 && RtaoHitsCapsule( origin, adir, bestAoT ) )
			bestAoT = min( bestAoT, aoRad * 0.4 );

		aoSum += smoothstep( 0.0, 1.0, saturate( bestAoT / aoRad ) );
	}

	float pAo = saturate( dirIn.a );
	float rtao = ( aoSum / float( aoCount ) ) * lerp( 0.65, 1.0, pAo );
	if ( hasPrev )
		rtao = lerp( prevAo, rtao, max( 0.10, 1.0 / histLen ) );

	OutDirect[id.xy] = float4( dirIn.rgb, rtao );
}
