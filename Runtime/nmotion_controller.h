/* Animation instance for the NMOT sampler. Call once per 60 Hz tick.
   Include nmotion_runtime.h alone when the host already owns transitions. */
#ifndef NMOTION_CONTROLLER_H
#define NMOTION_CONTROLLER_H
#include "nmotion_runtime.h"

typedef struct nmotion_controller {
    float state[NMOTION_STATE];
    float pose[7*NMOTION_MAX_JOINTS];
    float prior[7*NMOTION_MAX_JOINTS];
    uint32_t row, limit, age, initialized;
} nmotion_controller;

static inline void nmotion_reset(nmotion_controller *c) {
    memset(c,0,sizeof(*c));
}
static inline void nmotion_unit(float *q) {
    float length=sqrtf(q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3]);
    if (length>1.e-8f) { for (int j=0;j<4;j++) q[j]/=length; }
    else { q[0]=q[1]=q[2]=0; q[3]=1; }
}
/* The caller supplies raw 27-D features. Use one instance per character and
   reset on a change of model. Read c->pose after success. Root world motion
   and contact constraints remain under the host's control. */
static inline int nmotion_tick_weighted(const nmotion *m, nmotion_controller *c,
                                        const float *query, const float *weights, unsigned interval,
                                        float half_life) {
    if (!m || !c || !query || !interval || interval>120 || !weights ||
        !isfinite(half_life) || half_life<0) return 0;
    for (int k=0;k<NMOTION_FEATURES;k++)
        if (weights[k]<0 || !isfinite(weights[k])) return 0;
    int search=!c->initialized || c->age>=interval ||
               (!m->learned && c->row+1>=c->limit);
    int startup=!c->initialized;
    if (search) {
        float x[27];
        nmotion_normalize(m,query,x);
        for (int j=0;j<27;j++) if (!isfinite(x[j])) return 0;
        if (c->initialized) memcpy(c->prior,c->pose,28*m->joints);
        if (m->learned) {
            nmotion_network(m->projector,x,27,c->state,59);
        } else {
            int row=nmotion_nearest_weighted(m,x,weights,c->pose,NULL);
            if (row<0) return 0;
            c->row=(uint32_t)row; c->limit=m->frames;
            if (m->ends) for (unsigned j=0;j<m->segments;j++) {
                uint32_t end=nmotion_u32(m->ends+4*j);
                if (end>c->row) { c->limit=end; break; }
            }
        }
        c->age=0;
    } else if (m->learned) {
        nmotion_network(m->stepper,c->state,59,c->state,59);
    } else {
        c->row++;
        const unsigned char *row=m->records+(size_t)c->row*4*(29+7*m->joints);
        memcpy(c->pose,row+116,28*m->joints);
    }
    if (m->learned) nmotion_network(m->decoder,c->state,59,c->pose,7*m->joints);
    if (startup) {
        memcpy(c->prior,c->pose,28*m->joints);
        c->initialized=1;
    }
    float weight=half_life>0 ? exp2f(-(float)(c->age+1)/half_life):0;
    for (uint32_t i=0;i<m->joints;i++) {
        float *p=c->pose+i*7;
        const float *old=c->prior+i*7;
        for (int j=0;j<7;j++) if (!isfinite(p[j])) { nmotion_reset(c); return 0; }
        for (int j=0;j<3;j++) p[j]+=weight*(old[j]-p[j]);
        nmotion_unit(p+3);
        float dot=p[3]*old[3]+p[4]*old[4]+p[5]*old[5]+p[6]*old[6];
        for (int j=3;j<7;j++) p[j]=(1-weight)*p[j]+weight*(dot<0 ? -old[j] : old[j]);
        nmotion_unit(p+3);
    }
    c->age++;
    return 1;
}
static inline int nmotion_tick(const nmotion *m, nmotion_controller *c,
                               const float *query, float emphasis, unsigned interval,
                               float half_life) {
    float weights[NMOTION_FEATURES];
    for (int k=0;k<NMOTION_FEATURES;k++) weights[k]=k>=15 ? emphasis:1;
    return nmotion_tick_weighted(m,c,query,weights,interval,half_life);
}
#endif
