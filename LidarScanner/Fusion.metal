// Fusione della profondità del LiDAR in una griglia di voxel (TSDF) a blocchi sparsi,
// estrazione della superficie (tetraedri marcianti) e disegno sopra la camera.
//
// Griglia: blocchi di 8x8x8 voxel. Un indice denso (blockIndex) dice per ogni blocco della zona
// coperta quale posto occupa nel serbatoio dei voxel (-1 libero, -2 in allocazione, -3 memoria piena).

#include <metal_stdlib>
using namespace metal;

struct FusionUniforms {
    float4x4 cameraToWorld;
    float4x4 worldToCamera;
    float4 depthIntrinsics;   // fx, fy, cx, cy in pixel della mappa di profondità
    float4 colorIntrinsics;   // fx, fy, cx, cy divisi per larghezza/altezza dell'immagine
    float4 gridOriginVoxel;   // xyz origine della griglia (m), w lato del voxel (m)
    int4 gridDims;            // xyz blocchi per asse
    float4 params;            // x troncamento (m), y peso massimo, z profondità minima, w massima
    uint4 counts;             // x numero fotogramma, y blocchi massimi, z visibili massimi, w vertici massimi
    uint4 sizes;              // x larghezza profondità, y altezza, z confidenza minima
};

struct Voxel {
    half tsdf;
    half weight;
    uchar4 color;             // a = 0 finché non ha un colore
};

struct MeshVertex {
    packed_float3 position;
    packed_float3 normal;
    uchar4 color;
};

struct DispatchArgs {
    uint x;
    uint y;
    uint z;
};

constant int BLOCK = 8;
constant uint BLOCK_VOXELS = 512;

// counters[0] blocchi allocati, counters[1] blocchi visibili nel fotogramma, counters[2] memoria piena

inline bool insideGrid(int3 b, int4 dims) {
    return b.x >= 0 && b.y >= 0 && b.z >= 0 && b.x < dims.x && b.y < dims.y && b.z < dims.z;
}

inline int linearBlockIndex(int3 b, int4 dims) {
    return (b.z * dims.y + b.y) * dims.x + b.x;
}

inline uint voxelOffset(int3 l) {
    return uint((l.z * BLOCK + l.y) * BLOCK + l.x);
}

// MARK: - Allocazione dei blocchi vicini alla superficie vista

kernel void allocateBlocks(texture2d<float, access::read> depth [[texture(0)]],
                           texture2d<uint, access::read> confidence [[texture(1)]],
                           constant FusionUniforms& u [[buffer(0)]],
                           device atomic_int* blockIndex [[buffer(1)]],
                           device int4* blockCoords [[buffer(2)]],
                           device atomic_int* counters [[buffer(3)]],
                           device atomic_uint* blockFrame [[buffer(4)]],
                           device int* visible [[buffer(5)]],
                           uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= u.sizes.x || gid.y >= u.sizes.y) return;
    float d = depth.read(gid).r;
    if (!(d > u.params.z && d < u.params.w)) return;
    if (confidence.read(gid).r < u.sizes.z) return;

    float4 K = u.depthIntrinsics;
    float2 pix = float2(gid) + 0.5f;
    // camera ARKit: x a destra, y in alto, guarda verso -z; punto a profondità 1
    float3 dirCam = float3((pix.x - K.z) / K.x, -(pix.y - K.w) / K.y, -1.0f);
    float blockSize = u.gridOriginVoxel.w * float(BLOCK);
    float trunc = u.params.x;

    for (int s = -1; s <= 1; s++) {
        float dist = d + float(s) * trunc;
        float4 pw = u.cameraToWorld * float4(dirCam * dist, 1.0f);
        int3 b = int3(floor((pw.xyz - u.gridOriginVoxel.xyz) / blockSize));
        if (!insideGrid(b, u.gridDims)) continue;
        int li = linearBlockIndex(b, u.gridDims);

        int slot = atomic_load_explicit(&blockIndex[li], memory_order_relaxed);
        if (slot == -1) {
            int expected = -1;
            if (!atomic_compare_exchange_weak_explicit(&blockIndex[li], &expected, -2,
                                                       memory_order_relaxed, memory_order_relaxed)) {
                continue; // un altro thread lo sta allocando
            }
            int newSlot = atomic_fetch_add_explicit(&counters[0], 1, memory_order_relaxed);
            if (newSlot >= int(u.counts.y)) {
                atomic_store_explicit(&blockIndex[li], -3, memory_order_relaxed);
                atomic_store_explicit(&counters[2], 1, memory_order_relaxed);
                continue;
            }
            blockCoords[newSlot] = int4(b, 0);
            atomic_store_explicit(&blockIndex[li], newSlot, memory_order_relaxed);
            slot = newSlot;
        }
        if (slot < 0) continue;

        // ogni blocco una sola volta per fotogramma nella lista dei visibili
        uint previous = atomic_exchange_explicit(&blockFrame[slot], u.counts.x, memory_order_relaxed);
        if (previous != u.counts.x) {
            int v = atomic_fetch_add_explicit(&counters[1], 1, memory_order_relaxed);
            if (v < int(u.counts.z)) visible[v] = slot;
        }
    }
}

// MARK: - Argomenti per i dispatch indiretti

kernel void prepareArgs(device atomic_int* counters [[buffer(0)]],
                        device DispatchArgs* args [[buffer(1)]],
                        constant FusionUniforms& u [[buffer(2)]],
                        uint tid [[thread_position_in_grid]])
{
    if (tid != 0) return;
    int visibleCount = min(atomic_load_explicit(&counters[1], memory_order_relaxed), int(u.counts.z));
    int allocated = min(atomic_load_explicit(&counters[0], memory_order_relaxed), int(u.counts.y));
    args[0].x = uint(max(visibleCount, 0)); args[0].y = 1; args[0].z = 1; // integrazione
    args[1].x = uint(max(allocated, 0));    args[1].y = 1; args[1].z = 1; // superficie
}

// MARK: - Integrazione della profondità e del colore

kernel void integrate(texture2d<float, access::read> depth [[texture(0)]],
                      texture2d<uint, access::read> confidence [[texture(1)]],
                      texture2d<float, access::sample> lumaTex [[texture(2)]],
                      texture2d<float, access::sample> chromaTex [[texture(3)]],
                      constant FusionUniforms& u [[buffer(0)]],
                      device const int4* blockCoords [[buffer(1)]],
                      device const int* visible [[buffer(2)]],
                      device Voxel* voxels [[buffer(3)]],
                      uint3 group [[threadgroup_position_in_grid]],
                      uint3 local [[thread_position_in_threadgroup]])
{
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    int slot = visible[group.x];
    int3 b = blockCoords[slot].xyz;
    float voxel = u.gridOriginVoxel.w;
    float trunc = u.params.x;
    float4 K = u.depthIntrinsics;
    float4 C = u.colorIntrinsics;

    for (int z = 0; z < BLOCK; z++) {
        int3 lv = int3(int(local.x), int(local.y), z);
        float3 pw = u.gridOriginVoxel.xyz + (float3(b * BLOCK + lv) + 0.5f) * voxel;
        float4 pc = u.worldToCamera * float4(pw, 1.0f);
        float zc = -pc.z;
        if (zc < u.params.z) continue;

        float px = K.x * pc.x / zc + K.z;
        float py = K.y * (-pc.y) / zc + K.w;
        if (px < 0.0f || py < 0.0f || px >= float(u.sizes.x) || py >= float(u.sizes.y)) continue;
        uint2 pix = uint2(uint(px), uint(py));

        float d = depth.read(pix).r;
        if (!(d > u.params.z && d < u.params.w)) continue;
        if (confidence.read(pix).r < u.sizes.z) continue;

        float sdf = d - zc;           // positivo davanti alla superficie
        if (sdf < -trunc) continue;   // dietro la superficie: non visto
        float tsdf = min(1.0f, sdf / trunc);

        uint vi = uint(slot) * BLOCK_VOXELS + voxelOffset(lv);
        Voxel vox = voxels[vi];
        float w = float(vox.weight);
        vox.tsdf = half((float(vox.tsdf) * w + tsdf) / (w + 1.0f));

        if (fabs(sdf) < trunc * 0.5f) {
            float2 uv = float2(C.x * pc.x / zc + C.z, C.y * (-pc.y) / zc + C.w);
            float y = lumaTex.sample(linearSampler, uv).r;
            float2 cbcr = chromaTex.sample(linearSampler, uv).rg - 0.5f;
            float3 rgb = saturate(float3(y + 1.402f * cbcr.y,
                                         y - 0.344136f * cbcr.x - 0.714136f * cbcr.y,
                                         y + 1.772f * cbcr.x));
            float3 mixed = rgb;
            if (vox.color.a > 0) {
                float cw = min(w, 16.0f);
                mixed = (float3(vox.color.rgb) / 255.0f * cw + rgb) / (cw + 1.0f);
            }
            vox.color = uchar4(uchar3(mixed * 255.0f + 0.5f), uchar(255));
        }

        vox.weight = half(min(w + 1.0f, u.params.y));
        voxels[vi] = vox;
    }
}

// MARK: - Estrazione della superficie

struct EdgeHit {
    float3 p;
    float3 c;
};

constant int3 cornerOffsets[8] = {
    int3(0, 0, 0), int3(1, 0, 0), int3(1, 1, 0), int3(0, 1, 0),
    int3(0, 0, 1), int3(1, 0, 1), int3(1, 1, 1), int3(0, 1, 1)
};

// 6 tetraedri intorno alla diagonale 0-6: le facce coincidono tra celle vicine (superficie chiusa)
constant int tetrahedra[6][4] = {
    {0, 6, 1, 2}, {0, 6, 2, 3}, {0, 6, 3, 7}, {0, 6, 7, 4}, {0, 6, 4, 5}, {0, 6, 5, 1}
};

inline bool lexLess(int3 a, int3 b) {
    if (a.x != b.x) return a.x < b.x;
    if (a.y != b.y) return a.y < b.y;
    return a.z < b.z;
}

inline bool fetchVoxel(int3 g, constant FusionUniforms& u, device const int* blockIndex,
                       device const Voxel* voxels, thread float& tsdf, thread float3& color)
{
    int3 b = g / BLOCK; // g non è mai negativo
    if (!insideGrid(b, u.gridDims)) return false;
    int slot = blockIndex[linearBlockIndex(b, u.gridDims)];
    if (slot < 0) return false;
    Voxel v = voxels[uint(slot) * BLOCK_VOXELS + voxelOffset(g - b * BLOCK)];
    if (float(v.weight) < 2.0f) return false; // visto troppo poco
    tsdf = float(v.tsdf);
    color = v.color.a > 0 ? float3(v.color.rgb) / 255.0f : float3(0.6f);
    return true;
}

// Punto sullo spigolo: gli estremi sono sempre ordinati allo stesso modo, così celle vicine
// calcolano esattamente lo stesso vertice (serve per saldare la mesh all'export).
inline EdgeHit interpolateEdge(int3 ga, float fa, float3 ca, int3 gb, float fb, float3 cb,
                               float3 origin, float voxel)
{
    if (lexLess(gb, ga)) {
        int3 tg = ga; ga = gb; gb = tg;
        float tf = fa; fa = fb; fb = tf;
        float3 tc = ca; ca = cb; cb = tc;
    }
    float t = clamp(fa / (fa - fb), 0.0f, 1.0f);
    float3 pa = origin + (float3(ga) + 0.5f) * voxel;
    float3 pb = origin + (float3(gb) + 0.5f) * voxel;
    EdgeHit h;
    h.p = pa + (pb - pa) * t;
    h.c = ca + (cb - ca) * t;
    return h;
}

inline MeshVertex makeVertex(EdgeHit h, float3 n) {
    MeshVertex v;
    v.position = packed_float3(h.p);
    v.normal = packed_float3(n);
    v.color = uchar4(uchar3(saturate(h.c) * 255.0f + 0.5f), uchar(255));
    return v;
}

inline void emitTriangle(EdgeHit a, EdgeHit b, EdgeHit c, float3 towardFree,
                         device MeshVertex* out, device atomic_int* vertexCount, uint maxVertices)
{
    float3 n = cross(b.p - a.p, c.p - a.p);
    float len = length(n);
    if (len < 1e-10f) return;
    if (dot(n, towardFree) < 0.0f) { // normale verso lo spazio libero
        EdgeHit t = b; b = c; c = t;
        n = -n;
    }
    n /= len;
    int base = atomic_fetch_add_explicit(vertexCount, 3, memory_order_relaxed);
    if (base + 3 > int(maxVertices)) return;
    out[base] = makeVertex(a, n);
    out[base + 1] = makeVertex(b, n);
    out[base + 2] = makeVertex(c, n);
}

kernel void extractMesh(constant FusionUniforms& u [[buffer(0)]],
                        device const int* blockIndex [[buffer(1)]],
                        device const int4* blockCoords [[buffer(2)]],
                        device const Voxel* voxels [[buffer(3)]],
                        device MeshVertex* outVertices [[buffer(4)]],
                        device atomic_int* vertexCount [[buffer(5)]],
                        uint3 group [[threadgroup_position_in_grid]],
                        uint3 local [[thread_position_in_threadgroup]])
{
    int3 b = blockCoords[group.x].xyz;
    float voxel = u.gridOriginVoxel.w;
    float3 origin = u.gridOriginVoxel.xyz;

    for (int z = 0; z < BLOCK; z++) {
        int3 g0 = b * BLOCK + int3(int(local.x), int(local.y), z);
        int3 g[8];
        float f[8];
        float3 c[8];
        bool complete = true;
        bool anyNeg = false;
        bool anyPos = false;
        for (int k = 0; k < 8; k++) {
            g[k] = g0 + cornerOffsets[k];
            if (!fetchVoxel(g[k], u, blockIndex, voxels, f[k], c[k])) { complete = false; break; }
            if (f[k] < 0.0f) anyNeg = true; else anyPos = true;
        }
        if (!complete || !anyNeg || !anyPos) continue;

        for (int t = 0; t < 6; t++) {
            int neg[4];
            int pos[4];
            int nn = 0;
            int np = 0;
            for (int q = 0; q < 4; q++) {
                int id = tetrahedra[t][q];
                if (f[id] < 0.0f) { neg[nn] = id; nn++; } else { pos[np] = id; np++; }
            }
            if (nn == 0 || nn == 4) continue;

            float3 posCenter = float3(0.0f);
            float3 negCenter = float3(0.0f);
            for (int q = 0; q < np; q++) posCenter += float3(g[pos[q]]);
            for (int q = 0; q < nn; q++) negCenter += float3(g[neg[q]]);
            float3 towardFree = posCenter / float(np) - negCenter / float(nn);

            if (nn == 1 || nn == 3) {
                int lone = (nn == 1) ? neg[0] : pos[0];
                int o0 = (nn == 1) ? pos[0] : neg[0];
                int o1 = (nn == 1) ? pos[1] : neg[1];
                int o2 = (nn == 1) ? pos[2] : neg[2];
                EdgeHit h0 = interpolateEdge(g[lone], f[lone], c[lone], g[o0], f[o0], c[o0], origin, voxel);
                EdgeHit h1 = interpolateEdge(g[lone], f[lone], c[lone], g[o1], f[o1], c[o1], origin, voxel);
                EdgeHit h2 = interpolateEdge(g[lone], f[lone], c[lone], g[o2], f[o2], c[o2], origin, voxel);
                emitTriangle(h0, h1, h2, towardFree, outVertices, vertexCount, u.counts.w);
            } else {
                int a = neg[0], bb = neg[1], cc = pos[0], dd = pos[1];
                EdgeHit ac = interpolateEdge(g[a], f[a], c[a], g[cc], f[cc], c[cc], origin, voxel);
                EdgeHit ad = interpolateEdge(g[a], f[a], c[a], g[dd], f[dd], c[dd], origin, voxel);
                EdgeHit bd = interpolateEdge(g[bb], f[bb], c[bb], g[dd], f[dd], c[dd], origin, voxel);
                EdgeHit bc = interpolateEdge(g[bb], f[bb], c[bb], g[cc], f[cc], c[cc], origin, voxel);
                emitTriangle(ac, ad, bd, towardFree, outVertices, vertexCount, u.counts.w);
                emitTriangle(ac, bd, bc, towardFree, outVertices, vertexCount, u.counts.w);
            }
        }
    }
}

// MARK: - Disegno sopra la camera

struct RenderUniforms {
    float4x4 viewProjection;
    float4 lightDir;
    float4 params;            // x trasparenza
};

struct RasterVertex {
    float4 position [[position]];
    float3 color;
    float3 normal;
};

vertex RasterVertex meshVertex(uint vid [[vertex_id]],
                               device const MeshVertex* vertices [[buffer(0)]],
                               constant RenderUniforms& r [[buffer(1)]])
{
    MeshVertex v = vertices[vid];
    RasterVertex o;
    o.position = r.viewProjection * float4(float3(v.position), 1.0f);
    o.color = float3(v.color.rgb) / 255.0f;
    o.normal = float3(v.normal);
    return o;
}

fragment float4 meshFragment(RasterVertex in [[stage_in]],
                             constant RenderUniforms& r [[buffer(0)]])
{
    float shade = 0.55f + 0.45f * fabs(dot(normalize(in.normal), r.lightDir.xyz));
    float a = r.params.x;
    return float4(in.color * shade * a, a); // alfa premoltiplicato
}
