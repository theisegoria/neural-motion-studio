/* Neural Motion Studio. Apache-2.0. Header-only C99, little-endian IEEE 754.
   The caller owns the file buffer and result arrays. No allocations or Swift ABI. */
#ifndef NMOTION_RUNTIME_H
#define NMOTION_RUNTIME_H
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#define NMOTION_FEATURES 27
#define NMOTION_LATENT 32
#define NMOTION_STATE 59
#define NMOTION_MAX_JOINTS 256
#define NMOTION_RECOVERY_FEATURES 19

typedef struct nmotion_recovery_set {
    uint32_t frames, count, joints[5];
    uint64_t rig_id;
    const unsigned char *center, *scale, *ranges, *records;
} nmotion_recovery_set;

typedef struct nmotion {
    uint32_t joints, frames, learned, segments;
    const unsigned char *ends;
    const unsigned char *parents, *names, *center, *scale, *records;
    const unsigned char *projector, *stepper, *decoder;
    nmotion_recovery_set recovery;
} nmotion;

static inline uint32_t nmotion_u32(const unsigned char *p) {
    uint32_t x; memcpy(&x,p,4); return x;
}
static inline float nmotion_f32(const unsigned char *p) {
    float x; memcpy(&x,p,4); return x;
}
static inline const char *nmotion_recovery_schema(void) {
    return "{\"recovery\":{\"tag\":\"getup\",\"width\":19,\"up\":0,\"hipHeight\":3,\"hands\":4,"
           "\"feet\":10,\"spin\":16,\"offsets\":0,\"scales\":76,\"ranges\":152,\"rangeBytes\":16}}";
}
static inline int nmotion_read_recovery(nmotion *m,const unsigned char *p,size_t n) {
    nmotion_recovery_set *r=&m->recovery;
    const char *schema=nmotion_recovery_schema();
    size_t bytes=strlen(schema);
    if (n<48+bytes || memcmp(p,"RCVR",4) || nmotion_u32(p+4)!=1 ||
        nmotion_u32(p+44)!=bytes || memcmp(p+48,schema,bytes)) return 0;
    r->frames=nmotion_u32(p+8); r->count=nmotion_u32(p+12);
    memcpy(&r->rig_id,p+36,8);
    if (!r->rig_id || !r->count || r->count>64 || r->frames<2 || r->frames>4096 ||
        r->frames*m->joints>524288) return 0;
    for (uint32_t j=1;j<m->joints;j++) if (!nmotion_u32(m->parents+4*j)) return 0;
    for (uint32_t i=0;i<5;i++) {
        uint32_t j=nmotion_u32(p+16+4*i);
        if (!j || j>=m->joints) return 0;
        for (uint32_t k=0;k<i;k++) if (r->joints[k]==j) return 0;
        r->joints[i]=j;
    }
    size_t stride=80+28*m->joints;
    if (n!=48+bytes+152+16*r->count+stride*r->frames) return 0;
    r->center=p+48+bytes; r->scale=r->center+76;
    r->ranges=r->scale+76; r->records=r->ranges+16*r->count;
    for (int i=0;i<19;i++) {
        float s=nmotion_f32(r->scale+4*i);
        if (!isfinite(nmotion_f32(r->center+4*i)) || !isfinite(s) || s<=0) return 0;
    }
    uint32_t end=0;
    for (uint32_t i=0;i<r->count;i++) {
        const unsigned char *a=r->ranges+16*i;
        uint32_t next=nmotion_u32(a+4),source=nmotion_u32(a+8),kind=nmotion_u32(a+12);
        if (nmotion_u32(a)!=end || next<end+2 || next>r->frames || kind>4 ||
            source>72000-(next-end) || (kind && source)) return 0;
        end=next;
    }
    if (end!=r->frames) return 0;
    for (uint32_t i=0;i<r->frames;i++) {
        const unsigned char *row=r->records+i*stride;
        for (int k=0;k<19;k++) if (!isfinite(nmotion_f32(row+4*k))) return 0;
        if (nmotion_u32(row+76)>3) return 0;
        for (uint32_t j=0;j<m->joints;j++) {
            const unsigned char *t=row+80+28*j;
            float norm=0;
            for (int k=0;k<7;k++) {
                float x=nmotion_f32(t+4*k);
                if (!isfinite(x)) return 0;
                if (k>=3) norm+=x*x;
            }
            if (fabsf(norm-1)>1.e-4f) return 0;
        }
    }
    return 1;
}
static inline int nmotion_read_mlp(const unsigned char **cursor, size_t *remaining,
                                   int first, int last, const unsigned char **weights) {
    const unsigned char *p = *cursor;
    size_t n = 16 + 4 * ((size_t)(first+1)*96 + 97*(size_t)last);
    if (*remaining < n || nmotion_u32(p)!=2 || nmotion_u32(p+4)!=(uint32_t)first ||
        nmotion_u32(p+8)!=96 || nmotion_u32(p+12)!=(uint32_t)last) return 0;
    *weights = p+16; *cursor += n; *remaining -= n; return 1;
}
static inline int nmotion_open(nmotion *out, const void *data, size_t length) {
    const unsigned char *p = (const unsigned char *)data;
    nmotion m; memset(&m,0,sizeof m);
    if (!out || !data || length<32 || memcmp(p,"NMOT",4) || nmotion_u32(p+4)<1 || nmotion_u32(p+4)>3 ||
        nmotion_u32(p+20)!=60 || nmotion_u32(p+24)!=27 || nmotion_u32(p+28)!=32) return 0;
    m.learned=nmotion_u32(p+8); m.joints=nmotion_u32(p+12); m.frames=nmotion_u32(p+16);
    if (m.learned>1 || m.joints<3 || m.joints>256 || m.frames<2 || m.frames>72000 ||
        length<32+4*m.joints) return 0;
    m.parents=p+32;
    for (uint32_t i=0;i<m.joints;i++) if (nmotion_u32(m.parents+4*i)>i) return 0;
    p+=32+4*m.joints; length-=32+4*m.joints; m.names=p;
    for (uint32_t i=0;i<m.joints;i++) {
        if (length<4) return 0;
        size_t n=nmotion_u32(p);
        if (n>length-4) return 0;
        length-=4+n; p+=4+n;
    }
    m.segments=1;
    uint32_t layout=nmotion_u32((const unsigned char *)data+4);
    if (layout>=2) {
        if (length<4) return 0;
        m.segments=nmotion_u32(p); m.ends=p+4;
        if (m.segments<(layout==2 ? 2u:1u) || m.segments>64 || length<4+4*m.segments) return 0;
        uint32_t previous=0;
        for (unsigned i=0;i<m.segments;i++) {
            uint32_t end=nmotion_u32(m.ends+4*i);
            if (end>m.frames || end<previous+2) return 0;
            previous=end;
        }
        if (previous!=m.frames) return 0;
        p+=4+4*m.segments; length-=4+4*m.segments;
    }
    if (length<216) return 0;
    m.center=p; m.scale=p+108; p+=216; length-=216;
    if (m.learned) {
        if (!nmotion_read_mlp(&p,&length,27,59,&m.projector) ||
            !nmotion_read_mlp(&p,&length,59,59,&m.stepper) ||
            !nmotion_read_mlp(&p,&length,59,7*(int)m.joints,&m.decoder)) return 0;
    } else {
        size_t bytes=(size_t)m.frames*4*(29+7*m.joints);
        if (length<bytes) return 0;
        m.records=p; p+=bytes; length-=bytes;
    }
    if (layout==3 ? !nmotion_read_recovery(&m,p,length) : length!=0) return 0;
    *out=m; return 1;
}
static inline void nmotion_normalize(const nmotion *m, const float *x, float *out) {
    for (int i=0;i<27;i++) out[i]=(x[i]-nmotion_f32(m->center+4*i))*nmotion_f32(m->scale+4*i);
}
/* Write joint-local tx,ty,tz,qx,qy,qz,qw tuples. Each of the 27 weights
   multiplies a squared standardized distance. Returns the selected row, or -1. */
static inline int nmotion_nearest_weighted(const nmotion *m, const float *query, const float *weights,
                                            float *out, float *contacts) {
    if (!m || m->learned || !query || !weights || !out) return -1;
    for (int k=0;k<NMOTION_FEATURES;k++)
        if (weights[k]<0 || !isfinite(weights[k]) || !isfinite(query[k])) return -1;
    float best=INFINITY;
    int id=-1;
    size_t stride=(29+7*m->joints)*4;
    for (uint32_t j=0;j<m->frames;j++) {
        const unsigned char *row=m->records+stride*j;
        float d=0;
        for (int k=0;k<27;k++) {
            float delta=nmotion_f32(row+4*k)-query[k];
            d+=delta*delta*weights[k];
            if (d>best) break;
        }
        if (d<best) { best=d; id=(int)j; }
    }
    if (id>=0) {
        const unsigned char *row=m->records+stride*(size_t)id;
        if (contacts) memcpy(contacts,row+108,8);
        memcpy(out,row+116,28*m->joints);
    }
    return id;
}
static inline int nmotion_nearest(const nmotion *m, const float *query, float trajectory,
                                   float *out, float *contacts) {
    float weights[NMOTION_FEATURES];
    for (int k=0;k<NMOTION_FEATURES;k++) weights[k]=k>=15 ? trajectory:1;
    return nmotion_nearest_weighted(m,query,weights,out,contacts);
}
static inline void nmotion_network(const unsigned char *w, const float *x, unsigned in,
                                    float *y, unsigned out) {
    float h[96];
    for (unsigned i=0;i<96;i++) {
        float z=nmotion_f32(w+4*(in*96+i));
        for (unsigned j=0;j<in;j++) z+=x[j]*nmotion_f32(w+4*(j*96+i));
        h[i]=tanhf(z);
    }
    w+=4*(in+1)*96;
    for (unsigned i=0;i<out;i++) {
        float z=nmotion_f32(w+4*(96*out+i));
        for (unsigned j=0;j<96;j++) z+=h[j]*nmotion_f32(w+4*(j*out+i));
        y[i]=z;
    }
}
static inline int nmotion_predict(const nmotion *m,const float *query,unsigned steps,float *out) {
    if (!m || !m->learned || !query || !out || steps>120) return 0;
    float state[59];
    nmotion_network(m->projector,query,27,state,59);
    for (unsigned i=0;i<steps;i++) nmotion_network(m->stepper,state,59,state,59);
    nmotion_network(m->decoder,state,59,out,7*m->joints);
    for (uint32_t j=0;j<m->joints;j++) {
        float *q=out+7*j+3;
        float n=q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3];
        if (n>1e-8f) { float s=1/sqrtf(n); for (int k=0;k<4;k++) q[k]*=s; }
        else { q[0]=q[1]=q[2]=0; q[3]=1; }
    }
    for (uint32_t i=0;i<7*m->joints;i++) if (!isfinite(out[i])) return 0;
    return 1;
}
#endif
