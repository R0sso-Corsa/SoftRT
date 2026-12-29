using System.IO;
using System.Runtime.InteropServices;

namespace Sandbox.Rendering;

/// <summary>
/// A bounding volume hierarchy over triangles, traced in any shader by including <c>sbox/classes/bvh.slangh</c>
/// and calling <see cref="Bind"/>. It needs no hardware ray tracing.
/// </summary>
public sealed class Bvh : IDisposable
{
	/// <summary>
	/// Nodes are stored depth first: a node's first child follows it, and <see cref="Skip"/> is the node after its subtree.
	/// </summary>
	[StructLayout( LayoutKind.Sequential )]
	struct Node
	{
		public Vector3 Mins;

		/// <summary>
		/// The node to visit when this one is missed or finished, the node count at the end.
		/// </summary>
		public int Skip;

		public Vector3 Maxs;

		/// <summary>
		/// Triangle count in the low three bits and the first triangle above them, -1 for an inner node.
		/// </summary>
		public int Leaf;
	}

	[StructLayout( LayoutKind.Sequential )]
	struct Triangle
	{
		public Vector3 A;

		/// <summary>
		/// Its place in the list it was built from, which a hit returns.
		/// </summary>
		public uint Id;

		public Vector3 AB;
		public uint Unused0;
		public Vector3 AC;
		public uint Unused1;
	}

	[StructLayout( LayoutKind.Sequential )]
	public struct TriUv
	{
		public uint Uv0;
		public uint Uv1;
		public uint Uv2;
	}

	[StructLayout( LayoutKind.Sequential )]
	public struct TriBlend
	{
		public uint B0;
		public uint B1;
		public uint B2;
	}

	/// <summary>
	/// A triangle's three vertex normals, each an octahedral-encoded unit normal packed as two halfs
	/// (<c>UnpackHalf2</c> decodes them in shaders). Zero when none were supplied, and shaders fall back
	/// to the triangle's geometric normal.
	/// </summary>
	[StructLayout( LayoutKind.Sequential )]
	public struct TriNormal
	{
		public uint N0;
		public uint N1;
		public uint N2;
	}

	const int LeafSize = 7;

	readonly object cpuLock = new();
	List<Node> nodes;
	Triangle[] triangles;
	TriUv[] triangleUvs;
	TriBlend[] triangleBlends;
	TriNormal[] triangleNormals;
	int nodeCount;
	int activeSaves;
	bool uploaded;

	GpuBuffer<Node> nodeBuffer;
	GpuBuffer<Triangle> triangleBuffer;
	GpuBuffer<TriUv> uvBuffer;
	GpuBuffer<TriBlend> blendBuffer;
	GpuBuffer<TriNormal> normalBuffer;

	/// <summary>
	/// Build from a triangle list, three vertices each. Optionally supply per-triangle <paramref name="triangleIds"/>
	/// (packed into <see cref="Triangle.Id"/>), <paramref name="uvs"/>, <paramref name="blends"/>, and
	/// <paramref name="normals"/> (all reordered with the BVH).
	/// </summary>
	public Bvh( ReadOnlySpan<Vector3> vertices, ReadOnlySpan<uint> triangleIds = default, ReadOnlySpan<TriUv> uvs = default, ReadOnlySpan<TriBlend> blends = default, ReadOnlySpan<TriNormal> normals = default )
	{
		if ( vertices.Length % 3 != 0 )
			throw new ArgumentException( "Expected three vertices per triangle", nameof( vertices ) );

		var triCount = vertices.Length / 3;
		if ( !triangleIds.IsEmpty && triangleIds.Length != triCount )
			throw new ArgumentException( "Expected one triangle id per triangle", nameof( triangleIds ) );
		if ( !uvs.IsEmpty && uvs.Length != triCount )
			throw new ArgumentException( "Expected one uv entry per triangle", nameof( uvs ) );
		if ( !blends.IsEmpty && blends.Length != triCount )
			throw new ArgumentException( "Expected one blend entry per triangle", nameof( blends ) );
		if ( !normals.IsEmpty && normals.Length != triCount )
			throw new ArgumentException( "Expected one normal entry per triangle", nameof( normals ) );

		var source = new Triangle[triCount];
		var boxes = new (Vector3 Mins, Vector3 Maxs)[source.Length];
		var centroids = new Vector3[source.Length];

		for ( var i = 0; i < source.Length; i++ )
		{
			Vector3 a = vertices[i * 3], b = vertices[i * 3 + 1], c = vertices[i * 3 + 2];
			var id = triangleIds.IsEmpty ? (uint)i : triangleIds[i];
			source[i] = new Triangle { A = a, AB = b - a, AC = c - a, Id = id };
			boxes[i] = (Vector3.Min( a, Vector3.Min( b, c ) ), Vector3.Max( a, Vector3.Max( b, c ) ));
			centroids[i] = (boxes[i].Mins + boxes[i].Maxs) * 0.5f;
		}

		var order = Enumerable.Range( 0, source.Length ).ToArray();
		nodes = Build( boxes, centroids, order, 0, source.Length );
		nodeCount = nodes.Count;

		// Built as how many nodes each subtree is
		var built = CollectionsMarshal.AsSpan( nodes );
		for ( var i = 0; i < built.Length; i++ )
			built[i].Skip += i;

		triangles = new Triangle[order.Length];
		for ( var i = 0; i < order.Length; i++ )
			triangles[i] = source[order[i]];

		if ( !uvs.IsEmpty )
		{
			triangleUvs = new TriUv[order.Length];
			for ( var i = 0; i < order.Length; i++ )
				triangleUvs[i] = uvs[order[i]];
		}

		if ( !blends.IsEmpty )
		{
			triangleBlends = new TriBlend[order.Length];
			for ( var i = 0; i < order.Length; i++ )
				triangleBlends[i] = blends[order[i]];
		}

		if ( !normals.IsEmpty )
		{
			triangleNormals = new TriNormal[order.Length];
			for ( var i = 0; i < order.Length; i++ )
				triangleNormals[i] = normals[order[i]];
		}
	}

	// A subtree's nodes, skips counted from its first
	static List<Node> Build( (Vector3 Mins, Vector3 Maxs)[] source, Vector3[] centroids, int[] order, int first, int count )
	{
		var mins = new Vector3( float.MaxValue );
		var maxs = new Vector3( float.MinValue );
		var centroidMins = mins;
		var centroidMaxs = maxs;

		for ( var i = first; i < first + count; i++ )
		{
			var (lo, hi) = source[order[i]];
			mins = Vector3.Min( mins, lo );
			maxs = Vector3.Max( maxs, hi );
			centroidMins = Vector3.Min( centroidMins, centroids[order[i]] );
			centroidMaxs = Vector3.Max( centroidMaxs, centroids[order[i]] );
		}

		if ( count <= LeafSize )
			return [new Node { Mins = mins, Maxs = maxs, Leaf = first << 3 | count, Skip = 1 }];

		var (axis, plane) = Split( source, centroids, order, first, count, centroidMins, centroidMaxs - centroidMins );
		var half = count / 2;

		if ( plane > 0 )
		{
			// Triangles in bins before the plane go first
			var scale = Bins / (centroidMaxs[axis] - centroidMins[axis]);
			half = 0;
			for ( var i = first; i < first + count; i++ )
			{
				if ( Bin( centroids[order[i]][axis], centroidMins[axis], scale ) >= plane ) continue;
				(order[i], order[first + half]) = (order[first + half], order[i]);
				half++;
			}
		}

		// The two sides build at once, until they're too small to be worth a thread
		List<Node> left = null, right = null;
		if ( count > 4096 )
			Parallel.Invoke( () => left = Build( source, centroids, order, first, half ), () => right = Build( source, centroids, order, first + half, count - half ) );
		else
			(left, right) = (Build( source, centroids, order, first, half ), Build( source, centroids, order, first + half, count - half ));

		var nodes = new List<Node>( 1 + left.Count + right.Count ) { new Node { Mins = mins, Maxs = maxs, Leaf = -1, Skip = 1 + left.Count + right.Count } };
		nodes.AddRange( left );
		nodes.AddRange( right );
		return nodes;
	}

	const int Bins = 16;

	static int Bin( float centroid, float mins, float scale ) => Math.Min( Bins - 1, (int)((centroid - mins) * scale) );

	static float Area( Vector3 mins, Vector3 maxs )
	{
		var size = Vector3.Max( maxs - mins, Vector3.Zero );
		return size.x * size.y + size.y * size.z + size.z * size.x;
	}

	/// <summary>
	/// The surface area heuristic over binned centroids: the axis and bin to split before where the two sides' areas times
	/// their triangles add up least. Plane 0 if every centroid is in one place.
	/// </summary>
	static (int Axis, int Plane) Split( (Vector3 Mins, Vector3 Maxs)[] source, Vector3[] centroids, int[] order, int first, int count, Vector3 mins, Vector3 extent )
	{
		var best = (Axis: 0, Plane: 0, Cost: float.MaxValue);
		Span<int> counts = stackalloc int[Bins];
		Span<Vector3> binMins = stackalloc Vector3[Bins];
		Span<Vector3> binMaxs = stackalloc Vector3[Bins];
		Span<float> rightCost = stackalloc float[Bins];

		for ( var axis = 0; axis < 3; axis++ )
		{
			if ( extent[axis] <= 0 ) continue;

			counts.Clear();
			binMins.Fill( new Vector3( float.MaxValue ) );
			binMaxs.Fill( new Vector3( float.MinValue ) );

			for ( var i = first; i < first + count; i++ )
			{
				var b = Bin( centroids[order[i]][axis], mins[axis], Bins / extent[axis] );
				var (lo, hi) = source[order[i]];
				counts[b]++;
				binMins[b] = Vector3.Min( binMins[b], lo );
				binMaxs[b] = Vector3.Max( binMaxs[b], hi );
			}

			var (rMins, rMaxs, rCount) = (new Vector3( float.MaxValue ), new Vector3( float.MinValue ), 0);
			for ( var p = Bins - 1; p > 0; p-- )
			{
				(rMins, rMaxs, rCount) = (Vector3.Min( rMins, binMins[p] ), Vector3.Max( rMaxs, binMaxs[p] ), rCount + counts[p]);
				rightCost[p] = Area( rMins, rMaxs ) * rCount;
			}

			var (lMins, lMaxs, lCount) = (new Vector3( float.MaxValue ), new Vector3( float.MinValue ), 0);
			for ( var p = 1; p < Bins; p++ )
			{
				(lMins, lMaxs, lCount) = (Vector3.Min( lMins, binMins[p - 1] ), Vector3.Max( lMaxs, binMaxs[p - 1] ), lCount + counts[p - 1]);
				var cost = Area( lMins, lMaxs ) * lCount + rightCost[p];
				if ( lCount > 0 && lCount < count && cost < best.Cost ) best = (axis, p, cost);
			}
		}

		return (best.Axis, best.Plane);
	}

	Bvh( List<Node> nodes, Triangle[] triangles, TriUv[] triangleUvs, TriBlend[] triangleBlends, TriNormal[] triangleNormals )
	{
		this.nodes = nodes;
		this.nodeCount = nodes.Count;
		this.triangles = triangles;
		this.triangleUvs = triangleUvs;
		this.triangleBlends = triangleBlends;
		this.triangleNormals = triangleNormals;
	}

	static void WriteSpanChunked( BinaryWriter w, ReadOnlySpan<byte> data )
	{
		const int chunk = 16 * 1024 * 1024;
		for ( int offset = 0; offset < data.Length; offset += chunk )
			w.Write( data.Slice( offset, Math.Min( chunk, data.Length - offset ) ) );
	}

	static bool ReadSpanChunked( BinaryReader r, Span<byte> dest )
	{
		const int chunk = 16 * 1024 * 1024;
		for ( int offset = 0; offset < dest.Length; offset += chunk )
		{
			int want = Math.Min( chunk, dest.Length - offset );
			var slice = dest.Slice( offset, want );
			int filled = 0;
			while ( filled < want )
			{
				int got = r.Read( slice.Slice( filled ) );
				if ( got <= 0 ) return false;
				filled += got;
			}
		}
		return true;
	}

	internal void WriteTo( BinaryWriter w )
	{
		var nodeSpan = CollectionsMarshal.AsSpan( nodes );
		w.Write( nodeSpan.Length );
		w.Write( triangles.Length );
		w.Write( triangleUvs?.Length ?? 0 );
		w.Write( triangleBlends?.Length ?? 0 );
		w.Write( triangleNormals?.Length ?? 0 );
		WriteSpanChunked( w, MemoryMarshal.AsBytes( nodeSpan ) );
		if ( triangles.Length > 0 )
			WriteSpanChunked( w, MemoryMarshal.AsBytes( triangles.AsSpan() ) );
		if ( triangleUvs is { Length: > 0 } )
			WriteSpanChunked( w, MemoryMarshal.AsBytes( triangleUvs.AsSpan() ) );
		if ( triangleBlends is { Length: > 0 } )
			WriteSpanChunked( w, MemoryMarshal.AsBytes( triangleBlends.AsSpan() ) );
		if ( triangleNormals is { Length: > 0 } )
			WriteSpanChunked( w, MemoryMarshal.AsBytes( triangleNormals.AsSpan() ) );
	}

	internal static Bvh ReadFrom( BinaryReader r )
	{
		int nodeCount = r.ReadInt32();
		int triCount = r.ReadInt32();
		int uvCount = r.ReadInt32();
		int blendCount = r.ReadInt32();
		int normalCount = r.ReadInt32();
		if ( nodeCount < 0 || triCount < 0 || uvCount < 0 || blendCount < 0 || normalCount < 0 )
			return null;

		var nodeArr = new Node[nodeCount];
		if ( nodeCount > 0 && !ReadSpanChunked( r, MemoryMarshal.AsBytes( nodeArr.AsSpan() ) ) )
			return null;
		var tris = new Triangle[triCount];
		if ( triCount > 0 && !ReadSpanChunked( r, MemoryMarshal.AsBytes( tris.AsSpan() ) ) )
			return null;
		TriUv[] uvs = null;
		if ( uvCount > 0 )
		{
			uvs = new TriUv[uvCount];
			if ( !ReadSpanChunked( r, MemoryMarshal.AsBytes( uvs.AsSpan() ) ) )
				return null;
		}
		TriBlend[] blends = null;
		if ( blendCount > 0 )
		{
			blends = new TriBlend[blendCount];
			if ( !ReadSpanChunked( r, MemoryMarshal.AsBytes( blends.AsSpan() ) ) )
				return null;
		}
		TriNormal[] normals = null;
		if ( normalCount > 0 )
		{
			normals = new TriNormal[normalCount];
			if ( !ReadSpanChunked( r, MemoryMarshal.AsBytes( normals.AsSpan() ) ) )
				return null;
		}

		var nodeList = new List<Node>( nodeCount );
		nodeList.AddRange( nodeArr );
		return new Bvh( nodeList, tris, uvs, blends, normals );
	}

	internal int NodeCount => nodeCount;

	internal void BeginSave()
	{
		lock ( cpuLock ) activeSaves++;
	}

	internal void EndSave()
	{
		lock ( cpuLock )
		{
			activeSaves = Math.Max( 0, activeSaves - 1 );
			if ( activeSaves == 0 && uploaded )
				ReleaseCpuDataLocked();
		}
	}

	void ReleaseCpuDataLocked()
	{
		nodes = null;
		triangles = null;
		triangleUvs = null;
		triangleBlends = null;
		triangleNormals = null;
	}

	/// <summary>
	/// Packs 2 material traversal flags into the high bits (30..31) of each triangle's Id
	/// (0 = opaque, 1 = alpha-tested, 2 = skip) so shaders avoid random material buffer fetches on opaque hits.
	/// </summary>
	internal void PatchMaterialFlags( ReadOnlySpan<uint> flagsByMatId )
	{
		if ( triangles is null ) return;
		for ( int i = 0; i < triangles.Length; i++ )
		{
			uint matId = triangles[i].Id & 0x3FFFFFFFu;
			uint flag = matId < (uint)flagsByMatId.Length ? (flagsByMatId[(int)matId] & 3u) : 0u;
			triangles[i].Id = matId | (flag << 30);
		}
	}

	internal (GpuBuffer Nodes, GpuBuffer Triangles, GpuBuffer Uvs, GpuBuffer Blends, GpuBuffer Normals) GetBuffers()
	{
		EnsureUploaded();
		return (nodeBuffer, triangleBuffer, uvBuffer, blendBuffer, normalBuffer);
	}

	void EnsureUploaded()
	{
		if ( nodeBuffer is not null ) return;

		List<Node> localNodes;
		Triangle[] localTris;
		TriUv[] localUvs;
		TriBlend[] localBlends;
		TriNormal[] localNormals;
		lock ( cpuLock )
		{
			localNodes = nodes;
			localTris = triangles;
			localUvs = triangleUvs;
			localBlends = triangleBlends;
			localNormals = triangleNormals;
		}
		if ( localNodes is null ) return;

		nodeBuffer = new GpuBuffer<Node>( Math.Max( 1, localNodes.Count ), debugName: "BvhNodes" );
		if ( localNodes.Count > 0 )
			nodeBuffer.SetData( CollectionsMarshal.AsSpan( localNodes ) );

		// A buffer can't be empty
		triangleBuffer = new GpuBuffer<Triangle>( Math.Max( 1, localTris?.Length ?? 0 ), debugName: "BvhTriangles" );
		if ( localTris is { Length: > 0 } )
			triangleBuffer.SetData( localTris.AsSpan() );

		if ( localUvs is { Length: > 0 } )
		{
			uvBuffer = new GpuBuffer<TriUv>( localUvs.Length, debugName: "BvhTriUvs" );
			uvBuffer.SetData( localUvs.AsSpan() );
		}
		else
		{
			uvBuffer = new GpuBuffer<TriUv>( 1, debugName: "BvhTriUvs" );
		}

		if ( localBlends is { Length: > 0 } )
		{
			blendBuffer = new GpuBuffer<TriBlend>( localBlends.Length, debugName: "BvhTriBlends" );
			blendBuffer.SetData( localBlends.AsSpan() );
		}
		else
		{
			blendBuffer = new GpuBuffer<TriBlend>( 1, debugName: "BvhTriBlends" );
		}

		if ( localNormals is { Length: > 0 } )
		{
			normalBuffer = new GpuBuffer<TriNormal>( localNormals.Length, debugName: "BvhTriNormals" );
			normalBuffer.SetData( localNormals.AsSpan() );
		}
		else
		{
			normalBuffer = new GpuBuffer<TriNormal>( 1, debugName: "BvhTriNormals" );
		}

		// Drop hundreds of MB of dead CPU BVH arrays immediately once uploaded (and no async cache save is reading them).
		lock ( cpuLock )
		{
			uploaded = true;
			if ( activeSaves == 0 )
				ReleaseCpuDataLocked();
		}
	}

	/// <summary>
	/// Set the buffers <c>sbox/classes/bvh.slangh</c> reads, uploading them on first use.
	/// </summary>
	public void Bind( RenderAttributes attributes )
	{
		EnsureUploaded();
		attributes.Set( "BvhNodes", nodeBuffer );
		attributes.Set( "BvhTriangles", triangleBuffer );
	}

	public void Dispose()
	{
		lock ( cpuLock )
		{
			uploaded = true;
			if ( activeSaves == 0 )
				ReleaseCpuDataLocked();
		}
		nodeBuffer?.Dispose();
		triangleBuffer?.Dispose();
		uvBuffer?.Dispose();
		blendBuffer?.Dispose();
		normalBuffer?.Dispose();
		nodeBuffer = null;
		triangleBuffer = null;
		uvBuffer = null;
		blendBuffer = null;
		normalBuffer = null;
	}
}
