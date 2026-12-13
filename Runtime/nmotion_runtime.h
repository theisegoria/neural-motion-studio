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

typedef struct nmotion {
    uint32_t joints, frames, learned, segments;
    const unsigned char *ends;
    const unsigned char *parents, *names, *center, *scale, *records;
    const unsigned char *projector, *stepper, *decoder;
} nmotion;

static inline uint32_t nmotion_u32(const unsigned char *p) {
    uint32_t x; memcpy(&x,p,4); return x;
}
static inline float nmotion_f32(const unsigned char *p) {
    float x; memcpy(&x,p,4); return x;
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
    if (!out || !data || length<32 || memcmp(p,"NMOT",4) || (nmotion_u32(p+4)!=1 && nmotion_u32(p+4)!=2) ||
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
    if (nmotion_u32((const unsigned char *)data+4)==2) {
        if (length<4) return 0;
        m.segments=nmotion_u32(p); m.ends=p+4;
        if (m.segments<2 || m.segments>64 || length<4+4*m.segments) return 0;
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
            !nmotion_read_mlp(&p,&length,59,7*(int)m.joints,&m.decoder) || length) return 0;
    } else {
        if (length!=(size_t)m.frames*4*(29+7*m.joints)) return 0;
        m.records=p;
    }
    *out=m; return 1;
}
static inline void nmotion_normalize(const nmotion *m, const float *x, float *out) {
    for (int i=0;i<27;i++) out[i]=(x[i]-nmotion_f32(m->center+4*i))*nmotion_f32(m->scale+4*i);
}
/* Write joint-local tx,ty,tz,qx,qy,qz,qw tuples. Returns the selected row, or -1. */
static inline int nmotion_nearest(const nmotion *m, const float *query, float trajectory,
                                   float *out, float *contacts) {
    if (!m || m->learned || !query || !out || trajectory<0 || !isfinite(trajectory)) return -1;
    float best=INFINITY;
    int id=-1;
    size_t stride=(29+7*m->joints)*4;
    for (uint32_t j=0;j<m->frames;j++) {
        const unsigned char *row=m->records+stride*j;
        float d=0;
        for (int k=0;k<27;k++) {
            float delta=nmotion_f32(row+4*k)-query[k];
            d+=delta*delta*(k>=15 ? trajectory:1);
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
