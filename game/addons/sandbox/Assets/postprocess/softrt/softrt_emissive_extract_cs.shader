// SoftRT live screen-space HDR emissive light extractor (single-group, zero atomics, zero artificial lights):
// Scans the pre-composite ColorBuffer (pure unlit albedo <= 1.0 + real HDR emissive/self-illum/unlit/additive > 1.35)
// across a 16x9 tile grid, merges adjacent emitters of similar color into up to 16 steady area-light clusters,
// and writes OutEmissiveLights[33] ([i*2+0]=(pos.xyz, radius), [i*2+1]=(rgb, isViewmodel), [32].x=count).
// Works automatically for the physgun when it lights up, beams, fire, map bulbs, and all workshop/addon emissive assets.
// HEADER: DevShader = true;
// HEADER: Description = "SoftRT live HDR emissive light cluster extractor";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/math.slangh"
#include "sbox/classes/depth.slangh"

StructuredBuffer<float4> g_DynamicLights < Attribute( "DynamicLights" ); >;
StructuredBuffer<float4> g_BeamSegments < Attribute( "BeamSegments" ); >;
Texture2D<float4> ColorBuffer < Attribute( "ColorBuffer" ); >;
RWStructuredBuffer<float4> OutEmissiveLights < Attribute( "OutEmissiveLights" ); >;

int DynamicLightCount < Attribute( "DynamicLightCount" ); Default( 0 ); >;
int BeamSegmentCount < Attribute( "BeamSegmentCount" ); Default( 0 ); >;
int ResetEmissiveHist < Attribute( "ResetEmissiveHist" ); Default( 1 ); >;
float EmissiveThreshold < Attribute( "EmissiveThreshold" ); Default( 1.35 ); >;
float CamZNear < Attribute( "CamZNear" ); Default( 1.0 ); >;

static const uint TILE_X = 24u;
static const uint TILE_Y = 14u;
static const uint TILE_COUNT = 336u;
static const uint MAX_EMISSIVE = 16u;

groupshared float4 gsPos[TILE_COUNT];
groupshared float4 gsRad[TILE_COUNT];

float EmLuma( float3 c )
{
	return dot( c, float3( 0.2126729, 0.7151522, 0.0721750 ) );
}

float3 SoftClampEm( float3 c, float maxLum )
{
	float l = EmLuma( c );
	float rolled = l / ( 1.0 + l / max( maxLum, 0.25 ) );
	return l > 1e-4 ? c * ( rolled / l ) : c;
}

[numthreads( 24, 14, 1 )]
[shader( "compute" )] void MainCs( uint3 tid : SV_GroupThreadID )
{
	uint idx = tid.y * TILE_X + tid.x;
	uint dW, dH, dLevels;
	g_tDepthChain.GetDimensions( 0, dW, dH, dLevels );
	if ( dW == 0 || dH == 0 )
	{
		if ( idx == 0u )
			OutEmissiveLights[MAX_EMISSIVE * 2u] = 0.0;
		return;
	}

	float2 tileMin = float2( tid.x, tid.y ) / float2( TILE_X, TILE_Y );
	float2 tileStep = 1.0 / ( float2( TILE_X, TILE_Y ) * 6.0 );
	float thresh = max( EmissiveThreshold, 1.08 );
	float threshFull = thresh + 0.85;

	float3 camFwd = normalize( g_vCameraDirWs.xyz );
	float3 posSum = 0.0;
	float3 radSum = 0.0;
	float3 rawRadSum = 0.0;
	float wSum = 0.0;
	float vmWSum = 0.0;
	float vmHitCount = 0.0;
	float worldHitCount = 0.0;

	[loop]
	for ( int sy = 0; sy < 6; sy++ )
	{
		[loop]
		for ( int sx = 0; sx < 6; sx++ )
		{
			float2 uv = tileMin + ( float2( sx, sy ) + 0.5 ) * tileStep;
			float edge = min( min( uv.x, 1.0 - uv.x ), min( uv.y, 1.0 - uv.y ) );
			float edgeFade = smoothstep( 0.0, 0.10, edge );
			if ( edgeFade <= 0.001 )
				continue;

			int2 px = clamp( int2( uv * float2( dW, dH ) ), int2( 0, 0 ), int2( dW, dH ) - 1 );
			float rawZ = g_tDepthChain.Load( int3( px, 0 ) ).r;
			if ( rawZ <= 0.0 )
				continue; // skip skybox (handled by ray-traced sky GI & sun)

			float3 col = ColorBuffer.SampleLevel( g_sBilinearClamp, uv, 0 ).rgb;
			if ( !all( isfinite( col ) ) )
				continue;

			float maxC = max( col.r, max( col.g, col.b ) );
			if ( maxC <= thresh )
				continue;

			bool isVm = rawZ > 0.99;
			// Soft ramp prevents matte white walls/doors (<= 1.0) and tiny concrete tints (~1.02) from emitting.
			// Preserve exact hue via proportional scalar excess instead of subtracting 0.85 per channel
			// (which shifted warm orange -> red and cyan -> deep blue!).
			float gate = isVm ? smoothstep( thresh - 0.15, threshFull + 0.5, maxC ) : smoothstep( thresh, threshFull, maxC );
			float exScale = max( maxC - 0.85, 0.0 ) / max( maxC, 1e-4 );
			float3 excess = col * ( exScale * gate );
			excess = SoftClampEm( excess, 18.0 );
			float wRaw = max( max( excess.r, max( excess.g, excess.b ) ), 0.0 );
			float w = wRaw * edgeFade;
			if ( w <= 0.005 )
				continue;

			float3 wPos;
			if ( isVm )
			{
				// Unproject exact GameOverlay [0.99..1.0] reverse-Z depth using CamZNear (ViewModel uses the same
				// camera projection matrix with forward X scaled in FollowCameraEffects, not a separate FOV matrix!).
				float2 ndc = float2( uv.x * 2.0 - 1.0, ( 1.0 - uv.y ) * 2.0 - 1.0 );
				float4 vs = mul( g_matProjectionToView, float4( ndc, 0.5, 1.0 ) );
				float3 rayDir = normalize( Vector3VsToWs( vs.xyz / max( vs.w, 1e-4 ) ) );
				float s = saturate( ( rawZ - 0.99 ) * 100.0 );
				float linZ = clamp( max( CamZNear, 0.1 ) / max( s, 0.02 ), 4.0, 32.0 );
				float euclidDist = clamp( linZ / max( dot( rayDir, camFwd ), 0.25 ), 4.0, 36.0 );
				wPos = g_vCameraPositionWs + rayDir * euclidDist;
				vmWSum += w;
				vmHitCount += 1.0;
			}
			else
			{
				wPos = Depth::GetWorldPosition( float2( px ) + 0.5 );
				worldHitCount += 1.0;
			}

			// World-space solid-angle compensation: rectilinear pixels subtend cos^3(theta) / d^2 solid angle,
			// so multiplying by (d^2 / 160^2) * cos^3(theta) removes both distance zoom AND wide-FOV edge stretch!
			float3 toSample = wPos - g_vCameraPositionWs;
			float camDist = max( length( toSample ), 1e-4 );
			float cosTheta = max( dot( toSample / camDist, camFwd ), 0.30 );
			float solidAngleComp = cosTheta * cosTheta * cosTheta;
			float distComp = isVm ? 1.0 : clamp( ( camDist * camDist ) / ( 160.0 * 160.0 ) * solidAngleComp, 0.08, 6.0 );

			posSum += wPos * w;
			rawRadSum += excess;
			radSum += excess * ( distComp * edgeFade );
			wSum += w;
		}
	}

	// Preserve exact per-screen-fraction units across 24x14 (336 tiles) vs previous 16x9 (144 tiles):
	// worldNorm = (1/36) * (144/336) = 1/84 so merged world emissive energy stays identical.
	float rawAvg = max( max( rawRadSum.r, max( rawRadSum.g, rawRadSum.b ) ), 0.0 ) / 36.0;
	float avgScore = max( max( radSum.r, max( radSum.g, radSum.b ) ), 0.0 ) / 84.0;
	bool isTileVm = vmWSum > wSum * 0.5;
	// Also keep single-tap bright blue ring spots when raw intensity is high (> 0.06 avg over the 6x6 tile).
	bool passTile = isTileVm
		? ( ( vmHitCount >= 1.0 && rawAvg >= 0.030 ) || ( vmHitCount >= 2.0 && rawAvg >= 0.015 ) ) && ( avgScore >= 0.008 )
		: ( worldHitCount >= 2.0 && rawAvg >= 0.012 && avgScore >= 0.012 );
	if ( wSum > 0.01 && passTile )
	{
		gsPos[idx] = float4( posSum / wSum, isTileVm ? 1.0 : 0.0 );
		// Keep weapon ring spots crisp without collapsing brightness into the smaller tile count.
		float invNorm = isTileVm ? ( 1.0 / 36.0 ) : ( 1.0 / 84.0 );
		float tileScore = isTileVm ? ( max( max( radSum.r, max( radSum.g, radSum.b ) ), 0.0 ) / 36.0 ) : avgScore;
		gsRad[idx] = float4( radSum * invNorm, tileScore );
	}
	else
	{
		gsPos[idx] = 0.0;
		gsRad[idx] = 0.0;
	}

	GroupMemoryBarrierWithGroupSync();

	if ( idx != 0u )
		return;

	int dlCount = clamp( DynamicLightCount, 0, 256 );
	float4 selPos[MAX_EMISSIVE];
	float4 selRad[MAX_EMISSIVE];

	uint outCount = 0u;
	for ( uint slot = 0u; slot < MAX_EMISSIVE; slot++ )
	{
		int bestIdx = -1;
		float bestScore = 0.011;
		for ( uint t = 0u; t < TILE_COUNT; t++ )
		{
			float sc = gsRad[t].a;
			if ( sc > bestScore )
			{
				bestScore = sc;
				bestIdx = (int)t;
			}
		}
		if ( bestIdx < 0 )
			break;

		float3 cPos = gsPos[bestIdx].xyz;
		float cVm = gsPos[bestIdx].w;
		float3 cRad = gsRad[bestIdx].rgb;
		float cWeight = gsRad[bestIdx].a;
		gsRad[bestIdx].a = 0.0;
		float3 cDirCol = normalize( cRad + 1e-4 );
		// Keep distinct glowing spots inside tight weapon rings (e.g. ~7.25u physgun ring) separated!
		float mergeDist = cVm > 0.5 ? 1.5 : 64.0;

		// Merge neighboring tiles from the same glowing prop/physgun spot/neon sign into one stable area emitter.
		float3 accPos = cPos * cWeight;
		float3 accRad = cRad;
		float accW = cWeight;
		for ( uint t2 = 0u; t2 < TILE_COUNT; t2++ )
		{
			if ( gsRad[t2].a <= 0.011 )
				continue;
			if ( abs( gsPos[t2].w - cVm ) > 0.25 )
				continue;
			if ( distance( gsPos[t2].xyz, cPos ) > mergeDist )
				continue;
			float3 nCol = normalize( gsRad[t2].rgb + 1e-4 );
			if ( dot( nCol, cDirCol ) < 0.72 )
				continue;
			float tw = gsRad[t2].a;
			accPos += gsPos[t2].xyz * tw;
			accRad += gsRad[t2].rgb;
			accW += tw;
			gsRad[t2].a = 0.0;
		}

		float3 finalPos = accPos / max( accW, 1e-4 );

		// Skip world emissive bulbs that already correspond to an active map light OR an analytic emissive beam
		// (prevents beaded point dots along the physgun/toolgun beam trail and duplicate light behind lamp shades).
		if ( cVm < 0.5 && BeamSegmentCount > 0 )
		{
			bool onBeam = false;
			int bsCount = clamp( BeamSegmentCount, 0, 16 );
			for ( int bi = 0; bi < bsCount; bi++ )
			{
				float3 bA = g_BeamSegments[bi * 3 + 0].xyz;
				float3 bB = g_BeamSegments[bi * 3 + 1].xyz;
				float3 ab = bB - bA;
				float abLenSq = max( dot( ab, ab ), 1e-4 );
				float bt = saturate( dot( finalPos - bA, ab ) / abLenSq );
				float3 q = bA + ab * bt;
				if ( bt > 0.03 && bt < 0.97 && distance( finalPos, q ) < 32.0 )
				{
					onBeam = true;
					break;
				}
			}
			if ( onBeam )
				continue;
		}
		if ( cVm < 0.5 && dlCount > 0 )
		{
			bool isMapLamp = false;
			for ( int li = 0; li < dlCount; li++ )
			{
				int baseIdx = li * 4;
				float4 lv0 = g_DynamicLights[baseIdx + 0];
				float4 lv1 = g_DynamicLights[baseIdx + 1];
				int lFlags = (int)( lv1.w + 0.5 );
				if ( ( lFlags & 4 ) != 0 )
					continue;
				if ( max( lv1.r, max( lv1.g, lv1.b ) ) <= 0.01 )
					continue;
				float lRad = max( lv0.w, 1.0 );
				if ( distance( finalPos, lv0.xyz ) < min( lRad, 64.0 ) )
				{
					isMapLamp = true;
					break;
				}
			}
			if ( isMapLamp )
				continue;
		}

		float3 finalRad = SoftClampEm( accRad, 18.0 );
		if ( cVm > 0.5 )
		{
			// Sublinear curve keeps thin glowing barrel arcs/particles audible on close walls & hands
			// without turning full-tile firing barrels into room-filling floodlights.
			float vmMag = max( finalRad.r, max( finalRad.g, finalRad.b ) );
			if ( vmMag > 1e-4 )
				finalRad *= pow( vmMag, 0.65 ) / vmMag;
		}
		float finalScore = max( finalRad.r, max( finalRad.g, finalRad.b ) );
		float radius = cVm > 0.5
			? clamp( 34.0 + sqrt( finalScore ) * 38.0, 34.0, 108.0 )
			: clamp( 150.0 + sqrt( finalScore ) * 45.0, 150.0, 280.0 );

		selPos[outCount] = float4( finalPos, radius );
		selRad[outCount] = float4( finalRad, cVm );
		outCount++;
	}

	// Temporal EMA + soft fade-in/decay (single-threaded on idx == 0 after sync barrier).
	uint prevCount = ( ResetEmissiveHist != 0 ) ? 0u : min( (uint)max( OutEmissiveLights[MAX_EMISSIVE * 2u].x, 0.0 ), MAX_EMISSIVE );
	float4 prevPos[MAX_EMISSIVE];
	float4 prevRad[MAX_EMISSIVE];
	bool prevMatched[MAX_EMISSIVE];
	[loop]
	for ( uint pi = 0u; pi < MAX_EMISSIVE; pi++ )
	{
		if ( pi < prevCount )
		{
			prevPos[pi] = OutEmissiveLights[pi * 2u + 0u];
			prevRad[pi] = OutEmissiveLights[pi * 2u + 1u];
		}
		else
		{
			prevPos[pi] = 0.0;
			prevRad[pi] = 0.0;
		}
		prevMatched[pi] = false;
	}

	float4 finalPosArr[MAX_EMISSIVE];
	float4 finalRadArr[MAX_EMISSIVE];
	uint finalCount = 0u;

	for ( uint ci = 0u; ci < outCount; ci++ )
	{
		float3 cPos = selPos[ci].xyz;
		float cRadius = selPos[ci].w;
		float3 cRad = selRad[ci].rgb;
		float cVm = selRad[ci].w;
		float3 cDir = normalize( cRad + 1e-4 );
		float matchDist = cVm > 0.5 ? 2.2 : 48.0;

		int matchIdx = -1;
		float bestD = matchDist;
		for ( uint pi = 0u; pi < prevCount; pi++ )
		{
			if ( prevMatched[pi] )
				continue;
			if ( abs( prevRad[pi].w - cVm ) > 0.25 )
				continue;
			float d = distance( prevPos[pi].xyz, cPos );
			if ( d >= bestD )
				continue;
			float3 pDir = normalize( prevRad[pi].rgb + 1e-4 );
			if ( dot( pDir, cDir ) < 0.60 )
				continue;
			bestD = d;
			matchIdx = (int)pi;
		}

		if ( matchIdx >= 0 )
		{
			prevMatched[matchIdx] = true;
			float alpha = cVm > 0.5 ? 0.85 : 0.45;
			finalPosArr[finalCount] = float4( lerp( prevPos[matchIdx].xyz, cPos, alpha ), lerp( prevPos[matchIdx].w, cRadius, alpha ) );
			finalRadArr[finalCount] = float4( lerp( prevRad[matchIdx].rgb, cRad, alpha ), cVm );
		}
		else
		{
			float startScale = ( ResetEmissiveHist != 0 ) ? 1.0 : ( cVm > 0.5 ? 0.90 : 0.50 );
			finalPosArr[finalCount] = float4( cPos, cRadius );
			finalRadArr[finalCount] = float4( cRad * startScale, cVm );
		}
		finalCount++;
	}

	for ( uint pi = 0u; pi < prevCount && finalCount < MAX_EMISSIVE; pi++ )
	{
		if ( prevMatched[pi] )
			continue;
		float pVm = prevRad[pi].w;
		// Drop vanished weapon/beam lights immediately (no lingering ghost pool after releasing trigger);
		// keep only a ~2-frame tail on world emitters to absorb single-frame occlusion blips.
		if ( pVm > 0.5 )
			continue;
		float3 decRad = prevRad[pi].rgb * 0.30;
		if ( max( decRad.r, max( decRad.g, decRad.b ) ) < 0.04 )
			continue;
		finalPosArr[finalCount] = prevPos[pi];
		finalRadArr[finalCount] = float4( decRad, pVm );
		finalCount++;
	}

	for ( uint i = 0u; i < MAX_EMISSIVE; i++ )
	{
		if ( i < finalCount )
		{
			OutEmissiveLights[i * 2u + 0u] = finalPosArr[i];
			OutEmissiveLights[i * 2u + 1u] = finalRadArr[i];
		}
		else
		{
			OutEmissiveLights[i * 2u + 0u] = 0.0;
			OutEmissiveLights[i * 2u + 1u] = 0.0;
		}
	}
	OutEmissiveLights[MAX_EMISSIVE * 2u] = float4( float( finalCount ), 0.0, 0.0, 0.0 );
}
