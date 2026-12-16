/* Neural Motion Studio. Apache-2.0. Optional NMSG v1 body guidance.
   Build the guide in the editor or CLI from the same project as the NMOT.
   The public API accepts an initialized nmotion from nmotion_open. */
#ifndef NMOTION_STANCE_H
#define NMOTION_STANCE_H
#include "nmotion_runtime.h"

enum { NMOTION_STANCE_SAMPLES=17, NMOTION_STANCE_WIDTH=15, NMOTION_STANCE_BYTES=2088 };
typedef struct nmotion_stance_guide {
    uint32_t spans[2];
    float features[2][NMOTION_STANCE_SAMPLES][NMOTION_STANCE_WIDTH];
} nmotion_stance_guide;

static inline uint64_t nmotion_stance_hash(const unsigned char *bytes,size_t length) {
    uint64_t h=UINT64_C(14695981039346656037);
    for (size_t i=0;i<length;i++) h=(h^bytes[i])*UINT64_C(1099511628211);
    return h;
}

/* Copy into caller-owned storage. Reject a stale model/guide pairing before
   any sample can reach the actor. FNV is a consistency check, not a signature. */
static inline int nmotion_stance_open(nmotion_stance_guide *out,const nmotion *m,
                                      const void *data,size_t length) {
    const unsigned char *p=(const unsigned char *)data;
    if (!out || !m || !m->parents || !m->scale || !p || length!=NMOTION_STANCE_BYTES ||
        memcmp(p,"NMSG",4) || nmotion_u32(p+4)!=1 ||
        nmotion_u32(p+8)!=m->joints || nmotion_u32(p+12)!=m->frames) return 0;
    uint32_t left=nmotion_u32(p+16),right=nmotion_u32(p+20);
    if ((!left && !right) || left>m->frames/2 || right>m->frames/2) return 0;
    uint64_t metadata,contacts,checksum;
    memcpy(&metadata,p+24,8);
    memcpy(&contacts,p+32,8);
    memcpy(&checksum,p+length-8,8);
    if (nmotion_stance_hash(p,length-8)!=checksum ||
        nmotion_stance_hash(m->parents,(size_t)(m->scale+108-m->parents))!=metadata) return 0;
    if (!m->learned) {
        if (!m->records) return 0;
        uint64_t h=UINT64_C(14695981039346656037);
        size_t stride=(29+7*m->joints)*4;
        for (uint32_t f=0;f<m->frames;f++) {
            const unsigned char *row=m->records+f*stride+108;
            float a=nmotion_f32(row),b=nmotion_f32(row+4);
            if (!(a==0 || a==1) || !(b==0 || b==1)) return 0;
            unsigned mask=(a>0 ? 1u:0u)|(b>0 ? 2u:0u);
            h=(h^mask)*UINT64_C(1099511628211);
        }
        if (h!=contacts) return 0;
    }
    for (unsigned i=0;i<2*NMOTION_STANCE_SAMPLES*NMOTION_STANCE_WIDTH;i++)
        if (!isfinite(nmotion_f32(p+40+4*i))) return 0;
    out->spans[0]=left; out->spans[1]=right;
    memcpy(out->features,p+40,sizeof out->features);
    return 1;
}

/* Supply a raw query before normalization. contacts uses bit 0 for left and
   bit 1 for right. age is zero at touchdown. ticks includes both endpoints.
   Return 1 when guided, 2 when preserving the original body, or 0 for invalid
   input. Neither 0 nor 2 writes the query. Steering always stays intact. */
static inline int nmotion_stance_query(const nmotion_stance_guide *guide,float query[27],
                                       unsigned contacts,unsigned age,unsigned ticks) {
    if (!guide || !query || contacts>3) return 0;
    for (unsigned j=0;j<27;j++) if (!isfinite(query[j])) return 0;
    if (!contacts || contacts==3) return 2;
    if (!ticks || age>=ticks || ticks>3600) return 0;
    unsigned side=contacts-1;
    if (!guide->spans[side] || ticks==1) return 2;
    float t=(float)(age*(NMOTION_STANCE_SAMPLES-1))/(float)(ticks-1);
    unsigned i=(unsigned)t;
    if (i>=NMOTION_STANCE_SAMPLES-1) i=NMOTION_STANCE_SAMPLES-2;
    float weight=t-(float)i, sample[NMOTION_STANCE_WIDTH];
    for (unsigned j=0;j<NMOTION_STANCE_WIDTH;j++) {
        sample[j]=(1-weight)*guide->features[side][i][j]+weight*guide->features[side][i+1][j];
        if (!isfinite(sample[j])) return 0;
    }
    memcpy(query,sample,sizeof sample);
    return 1;
}
#endif
