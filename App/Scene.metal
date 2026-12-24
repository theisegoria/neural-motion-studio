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

struct Panel {
    float4 position [[position]];
    float3 normal, color, eye;
    uint finish [[flat]];
};

// One rigid index per vertex. Correct the normal for non-uniform limb lengths
// and imported clips with the opposite left/right convention.
vertex Panel mannequinVertex(const device Vertex *vertices [[buffer(0)]],
                             constant float4 &camera [[buffer(1)]],
                             const device uchar2 *bindings [[buffer(2)]],
                             constant float4x4 *joints [[buffer(3)]], uint i [[vertex_id]]) {
    Vertex v = vertices[i];
    float4x4 m = joints[bindings[i].x];
    float3 x = m[0].xyz, y = m[1].xyz, z = m[2].xyz;
    float3x3 normalMatrix(cross(y,z), cross(z,x), cross(x,y));
    float3 n = normalize(normalMatrix * v.normal) * sign(dot(x,normalMatrix[0]));
    float3 p = (m * float4(v.position,1)).xyz;
    return { projectScene(p,camera), rotateScene(n,camera), v.color,
             float3(0,0,1.0f/0.105f) - rotateScene(p,camera), uint(bindings[i].y) };
}

// Physical finish order is defined by the NBSCOAT1 asset. Preserve the baked
// occlusion in the base colour and add a view-dependent softbox reflection.
constant float2 finishParams[] = {
    {0.29f,0.05f}, {0.72f,0.0f}, {0.265f,0.78f}, {0.14f,0.22f},
    {0.33f,0.12f}, {0.33f,0.12f}, {0.38f,0.48f}
};

fragment float4 mannequinFragment(Panel in [[stage_in]]) {
    float3 n = normalize(in.normal);
    float3 eye = normalize(in.eye);
    float3 r = reflect(-eye,n);
    float rough = finishParams[in.finish].x, metallic = finishParams[in.finish].y;
    float3 key = normalize(float3(-0.56,0.83,0.46));
    float3 rear = normalize(float3(0.84,0.48,-0.44));
    float3 hemi = mix(float3(0.105,0.122,0.15),float3(0.34,0.425,0.53),n.y*0.5+0.5);
    float3 diffuse = hemi + float3(0.77,0.723,0.643)*saturate(dot(n,key));
    float rim = pow(saturate(dot(n,rear)),3.0f);
    float3 f0 = mix(float3(0.04),in.color,metallic);
    float3 fresnel = f0 + (max(float3(1.0f-rough),f0)-f0)*pow(1.0f-saturate(dot(eye,n)),5.0f);
    float3 softbox = float3(1.0,0.94,0.84)*pow(saturate(dot(r,key)), 2.0f/(rough*rough));
    float strip = (1.0f - smoothstep(0.05f,0.05f+rough*0.45f,abs(r.x-0.39f))) *
                  (1.0f - smoothstep(0.17f,0.17f+rough,abs(r.y-0.14f))) * saturate(2*r.z);
    float3 cooler = float3(0.50,0.75,1.0);
    float3 reflected = hemi + (1.0f-rough)*(5.8f*softbox + 2.1f*strip*cooler + 1.45f*rim*cooler);
    float3 lit = (1.0f-metallic)*in.color*(diffuse+0.31f*rim*cooler) + fresnel*reflected;
    // Roll off bright highlights without compressing the visor or rubber.
    float peak = max(max(lit.r,lit.g),lit.b);
    float shoulder = 0.74f + 0.26f*(1.0f-exp(-max(peak-0.74f,0.0f)/0.26f));
    return float4(lit * min(1.0f,shoulder/max(peak,0.001f)),1);
}

struct Wall { float4 position [[position]]; float2 uv; };

float3 wallColor(float2 ndc) {
    float2 p = ndc - float2(-0.04f,0.15f);
    float3 base = mix(float3(0.045f,0.068f,0.099f),float3(0.004f,0.007f,0.014f),0.5f+0.5f*ndc.y);
    return base + float3(0.022f,0.037f,0.053f)*exp(-2.0f*dot(p,p));
}

vertex Wall wallVertex(uint i [[vertex_id]]) {
    float2 p = float2(i == 1 ? 3.f : -1.f, i == 2 ? 3.f : -1.f);
    return {float4(p,0.99999f,1),p};
}

fragment float4 wallFragment(Wall in [[stage_in]]) {
    return float4(wallColor(in.uv),1);
}

struct Ground { float4 position [[position]]; float3 point; float3 clip; };

vertex Ground floorVertex(constant float4 &camera [[buffer(1)]], constant float &level [[buffer(2)]],
                          uint i [[vertex_id]]) {
    float3 p = float3((i & 1) ? 5.f : -5.f,level,(i & 2) ? 5.f : -5.f);
    float4 clip = projectScene(p,camera);
    return {clip, p, clip.xyw};
}

float2 gridLine(float2 coordinate, float halfWidth) {
    float2 width = max(fwidth(coordinate),float2(0.00001f));
    float2 dist = abs(fract(coordinate+0.5f)-0.5f) / width;
    return (1.0f-smoothstep(halfWidth-0.45f,halfWidth+0.55f,dist)) *
           (1.0f-smoothstep(0.25f,0.65f,width));
}

fragment float4 floorFragment(Ground in [[stage_in]], constant float4 *anchors [[buffer(0)]],
                              constant float4 &source [[buffer(1)]]) {
    float2 p = in.point.xz;
    float2 world = float2(dot(p,source.wz), dot(p,float2(-source.z,source.w))) + source.xy;
    float2 minor = gridLine(world*4.0f,0.43f);
    float2 major = gridLine(world,0.70f);
    float2 mark = gridLine(world,1.65f);
    float radius = length(p);
    float fade = 1.0f-smoothstep(1.15f,3.1f,radius);
    float grid = max(0.32f*max(minor.x,minor.y),max(major.x,major.y)) + 0.6f*min(mark.x,mark.y);
    float3 ground = float3(0.049f,0.077f,0.107f) + float3(0.037f,0.051f,0.060f)*grid;
    // Contact occlusion tracks the boots independently. The upper links cast
    // broader shadows as they move away from the floor during a recovery.
    float occlusion = 0;
    for (int i=0;i<11;i++) {
        float height = max(anchors[i].y-in.point.y,0.f);
        float spread = (i<4 ? 0.071f : 0.114f) + 0.165f*height;
        float2 d = (p - anchors[i].xz - height*float2(0.29f,-0.20f)) / spread;
        occlusion += exp(-dot(d,d)) * (i<4 ? 0.92f : 0.42f) / (1.0f+height);
    }
    return float4(mix(wallColor(in.clip.xy/in.clip.z),ground*exp(-occlusion),fade),1);
}
