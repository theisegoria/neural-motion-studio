#include <metal_stdlib>
using namespace metal;
struct Vertex { float3 position, normal, color; };
struct Surface { float4 position [[position]]; float3 normal, color; };

float3 rotateScene(float3 p, float4 camera) {
    float s = sin(camera.x), c = cos(camera.x);
    float3 q = float3(c*p.x+s*p.z, p.y, -s*p.x+c*p.z);
    s = sin(camera.y); c = cos(camera.y);
    return float3(q.x, c*q.y-s*q.z, s*q.y+c*q.z);
}

float4 projectScene(float3 point, float4 camera) {
    float3 pos = rotateScene(point, camera);
    float scale = min(0.78f, 0.61f * camera.w) * camera.z;
    float w = 1.0f - 0.105f * pos.z;
    return float4(pos.x * scale / camera.w, pos.y * scale, 0.5f - 0.18f*pos.z, w);
}

vertex Surface sceneVertex(const device Vertex *vertices [[buffer(0)]], constant float4 &camera [[buffer(1)]],
                          uint index [[vertex_id]]) {
    Vertex in = vertices[index];
    return { projectScene(in.position, camera), rotateScene(in.normal, camera), in.color };
}

fragment float4 sceneFragment(Surface in [[stage_in]]) {
    float3 n = normalize(in.normal);
    if (n.z < 0) n = -n;
    float3 l = normalize(float3(-0.4, 0.75, 0.55));
    float diffuse = 0.48f + 0.54f * saturate(dot(n,l));
    float spec = 0.11f * pow(saturate(dot(n, normalize(l + float3(0,0,1)))), 30.0f);
    return float4(max(in.color,0.0f) * diffuse + spec,1);
}

// One rigid index per vertex. Correct the normal for non-uniform limb lengths
// and imported clips with the opposite left/right convention.
vertex Surface mannequinVertex(const device Vertex *vertices [[buffer(0)]],
                               constant float4 &camera [[buffer(1)]],
                               const device uchar *links [[buffer(2)]],
                               constant float4x4 *joints [[buffer(3)]], uint i [[vertex_id]]) {
    Vertex v = vertices[i];
    float4x4 m = joints[links[i]];
    float3 x = m[0].xyz, y = m[1].xyz, z = m[2].xyz;
    float3x3 normalMatrix(cross(y,z), cross(z,x), cross(x,y));
    float3 n = normalize(normalMatrix * v.normal) * sign(dot(x,normalMatrix[0]));
    return { projectScene((m * float4(v.position,1)).xyz, camera), rotateScene(n,camera), v.color };
}

fragment float4 mannequinFragment(Surface in [[stage_in]]) {
    float3 n = normalize(in.normal);
    float3 key = normalize(float3(-0.55, 0.82, 0.54));
    float3 light = mix(float3(0.17,0.18,0.22),float3(0.44,0.51,0.61),n.y*0.5+0.5);
    light += float3(0.72,0.69,0.63) * saturate(dot(n,key));
    float rim = pow(saturate(dot(n,normalize(float3(0.74,0.38,-0.48)))),3.0f);
    float spec = pow(saturate(dot(n,normalize(key+float3(0,0,1)))),52.0f);
    float edge = pow(1.0f-saturate(n.z),4.0f);
    float3 finish = in.color*light + float3(0.47,0.66,0.94)*(0.45*rim+0.09*edge) + 0.33*spec;
    return float4(finish,1);
}

struct Ground { float4 position [[position]]; float3 point; };

vertex Ground floorVertex(constant float4 &camera [[buffer(1)]], constant float &level [[buffer(2)]],
                          uint i [[vertex_id]]) {
    float3 p = float3((i & 1) ? 4.f : -4.f,level,(i & 2) ? 4.f : -4.f);
    return { projectScene(p,camera), p };
}

fragment float4 floorFragment(Ground in [[stage_in]], constant float4 *anchors [[buffer(0)]]) {
    float2 p = in.point.xz;
    float2 coord = p * 4.0f;
    float2 dist = abs(fract(coord+0.5f)-0.5f) / max(fwidth(coord),float2(0.00001f));
    float grid = 1.0f-smoothstep(0.2f,1.4f,min(dist.x, dist.y));
    float fade = 1.0f-smoothstep(1.0f,2.65f,length(p));
    // Contact occlusion tracks the boots independently. The upper links cast
    // broader shadows as they move away from the floor during a recovery.
    float occlusion = 0;
    for (int i=0;i<11;i++) {
        float height = max(anchors[i].y-in.point.y,0.f);
        float radius = (i<4 ? 0.085f : 0.145f) + 0.13f*height;
        float2 d = (p - anchors[i].xz - height*float2(0.27f,-0.19f)) / radius;
        occlusion += exp(-dot(d,d)) * (i<4 ? 0.67f : 0.33f) / (1.0f+height);
    }
    float3 base = float3(0.009f,0.013f,0.022f);
    float3 ground = float3(0.044f,0.059f,0.082f) + float3(0.04f,0.05f,0.07f)*grid;
    return float4(mix(base,ground*exp(-occlusion),fade),1);
}
