/* Neural Motion Studio. Apache-2.0. Optional post-process for root-relative
   poses. Call separately for two disjoint leg chains on a copy of c->pose. */
#ifndef NMOTION_PLANTS_H
#define NMOTION_PLANTS_H
#include "nmotion_runtime.h"

typedef struct nmotion_v3 { float x,y,z; } nmotion_v3;
typedef struct nmotion_q4 { nmotion_v3 v; float w; } nmotion_q4;
typedef struct nmotion_plant {
    nmotion_v3 anchor, pole;
    nmotion_q4 correction[2];
    unsigned active, released;
} nmotion_plant;

static inline nmotion_v3 nmp_v(float x,float y,float z) {
    nmotion_v3 p={x,y,z}; return p;
}
static inline nmotion_v3 nmp_add(nmotion_v3 a,nmotion_v3 b) { return nmp_v(a.x+b.x,a.y+b.y,a.z+b.z); }
static inline nmotion_v3 nmp_sub(nmotion_v3 a,nmotion_v3 b) { return nmp_v(a.x-b.x,a.y-b.y,a.z-b.z); }
static inline nmotion_v3 nmp_scale(nmotion_v3 a,float f) { return nmp_v(a.x*f,a.y*f,a.z*f); }
static inline float nmp_dot(nmotion_v3 a,nmotion_v3 b) { return a.x*b.x+a.y*b.y+a.z*b.z; }
static inline float nmp_len(nmotion_v3 a) { return sqrtf(nmp_dot(a,a)); }
static inline nmotion_v3 nmp_cross(nmotion_v3 a,nmotion_v3 b) {
    return nmp_v(a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x);
}
static inline nmotion_q4 nmp_unit(nmotion_q4 q) {
    float f=1/sqrtf(nmp_dot(q.v,q.v)+q.w*q.w);
    q.v=nmp_scale(q.v,f); q.w*=f; return q;
}
static inline nmotion_q4 nmp_inv(nmotion_q4 q) { q.v=nmp_scale(q.v,-1); return q; }
static inline nmotion_q4 nmp_mul(nmotion_q4 a,nmotion_q4 b) {
    nmotion_q4 q={nmp_add(nmp_add(nmp_scale(a.v,b.w),nmp_scale(b.v,a.w)),nmp_cross(a.v,b.v)),
                  a.w*b.w-nmp_dot(a.v,b.v)};
    return nmp_unit(q);
}
static inline nmotion_v3 nmp_rotate(nmotion_q4 q,nmotion_v3 v) {
    return nmp_add(v,nmp_scale(nmp_cross(q.v,nmp_add(nmp_cross(q.v,v),nmp_scale(v,q.w))),2));
}
static inline nmotion_v3 nmp_perp(nmotion_v3 axis) {
    nmotion_v3 v=fabsf(axis.z)<0.9f ? nmp_v(0,0,1):nmp_v(1,0,0);
    v=nmp_sub(v,nmp_scale(axis,nmp_dot(v,axis)));
    return nmp_scale(v,1/nmp_len(v));
}
static inline nmotion_q4 nmp_between(nmotion_v3 a,nmotion_v3 b) {
    a=nmp_scale(a,1/nmp_len(a)); b=nmp_scale(b,1/nmp_len(b));
    nmotion_q4 q={nmp_cross(a,b),1+nmp_dot(a,b)};
    if (q.w<1.e-7f && nmp_dot(q.v,q.v)<1.e-12f) { q.v=nmp_perp(a); q.w=0; }
    return nmp_unit(q);
}
static inline nmotion_v3 nmp_unturn(nmotion_v3 p,float yaw) {
    float c=cosf(yaw),s=sinf(yaw);
    return nmp_v(c*p.x-s*p.z,p.y,s*p.x+c*p.z);
}
static inline int nmp_parent(const nmotion *m,int j) {
    if (j<=0 || (unsigned)j>=m->joints) return -1;
    uint32_t n=nmotion_u32(m->parents+4*j);
    return n && n<=(uint32_t)j ? (int)n-1:-1;
}

/* Zero-initialize a separate state per ankle. Reset on cuts and teleports.
   dx,dz are actual host displacement in the previous facing frame (metres).
   yaw is the change about +Y in radians. Use ticks=1 for streaming. A seek
   may skip within a held or released interval using the net transform.
   Returns 0 on invalid input, 1 on success, 2 for a limited plant. */
static inline int nmotion_plant_step(const nmotion *m,nmotion_plant *state,float *pose,
                                     int ankle,int contact,float dx,float dz,float yaw,unsigned ticks) {
    if (!m || !m->parents || !state || !pose || m->joints>NMOTION_MAX_JOINTS ||
        !ticks || !isfinite(dx) || !isfinite(dz) || !isfinite(yaw)) return 0;
    int knee=nmp_parent(m,ankle), hip=nmp_parent(m,knee), parent=nmp_parent(m,hip);
    if (parent<0) return 0;
    nmotion_plant s=*state;
    if (!contact && !s.active && s.released==0) return 1;
    if (!contact) {
        unsigned left=s.active ? 8:s.released;
        if (ticks>=left) { memset(state,0,sizeof(*state)); return 1; }
        s.released=left-ticks;
    }
    /* Only visit the ankle's ancestors. Rotations are XYZW, parent first. */
    int chain[NMOTION_MAX_JOINTS], count=0;
    for (int j=ankle;j>=0;j=nmp_parent(m,j)) chain[count++]=j;
    if (chain[count-1]!=0) return 0;
    nmotion_v3 x=nmp_v(0,0,0), pos[3];
    nmotion_q4 q={{0,0,0},1}, rot[4], raw[3];
    for (int i=count-1;i>=0;i--) {
        const float *p=pose+7*chain[i];
        for (int k=0;k<7;k++) if (!isfinite(p[k])) return 0;
        nmotion_q4 local={{p[3],p[4],p[5]},p[6]};
        if (nmp_dot(local.v,local.v)+local.w*local.w<1.e-12f) return 0;
        x=nmp_add(x,nmp_rotate(q,nmp_v(p[0],p[1],p[2])));
        q=nmp_mul(q,local);
        if (i<4) rot[i]=q;
        if (i<3) { pos[i]=x; raw[i]=nmp_unit(local); }
    }
    const nmotion_v3 upper=nmp_sub(pos[1],pos[2]), lower=nmp_sub(pos[0],pos[1]);
    float a=nmp_len(upper), b=nmp_len(lower);
    if (!(a>1.e-6f && b>1.e-6f && isfinite(a+b))) return 0;
    nmotion_v3 old=nmp_add(upper,lower);
    if (contact && !s.active) {
        /* Hold the knee plane through straight-leg singularities. If the
           contact starts nearly straight, prefer the character's +Z facing. */
        nmotion_v3 axis=nmp_len(old)>1.e-6f ? nmp_scale(old,1/nmp_len(old)):nmp_scale(upper,1/a);
        nmotion_v3 bend=nmp_sub(upper,nmp_scale(axis,nmp_dot(upper,axis)));
        s.pole=nmp_len(bend)>0.04f*a ? nmp_scale(bend,1/nmp_len(bend)):nmp_perp(axis);
        s.anchor=pos[0]; s.active=1; s.released=0;
        for (int i=0;i<2;i++) { s.correction[i].v=nmp_v(0,0,0); s.correction[i].w=1; }
        *state=s; return 1;
    }
    if (!contact) {
        /* Ease the actual local rotation offsets, avoiding a second IK solve
           on a changing swing pose. Cancel their product at the ankle. */
        s.active=0;
        float t=s.released/8.f, weight=t*t*(3-2*t);
        nmotion_q4 local[3];
        for (int i=1;i<=2;i++) {
            nmotion_q4 r=s.correction[i-1];
            r.v=nmp_scale(r.v,weight); r.w=1+weight*(r.w-1);
            local[i]=nmp_mul(r,raw[i]);
        }
        local[0]=nmp_mul(nmp_inv(nmp_mul(local[2],local[1])),nmp_mul(nmp_inv(rot[3]),rot[0]));
        for (int j=0;j<3;j++) {
            float *p=pose+7*chain[j]+3;
            p[0]=local[j].v.x; p[1]=local[j].v.y; p[2]=local[j].v.z; p[3]=local[j].w;
        }
        *state=s; return 1;
    }
    s.anchor=nmp_unturn(nmp_sub(s.anchor,nmp_v(dx,0,dz)),yaw);
    nmotion_v3 delta=nmp_sub(s.anchor,pos[0]);
    /* Bound excessive pulls from mismatched gait or stale contact input. */
    float distance=nmp_len(delta), cap=0.25f*(a+b);
    if (!isfinite(distance)) return 0;
    if (distance<1.e-7f) {
        for (int i=0;i<2;i++) { s.correction[i].v=nmp_v(0,0,0); s.correction[i].w=1; }
        *state=s; return 1;
    }
    if (distance>cap) delta=nmp_scale(delta,cap/distance);
    nmotion_v3 goal=nmp_add(old,delta);
    float d=nmp_len(goal), span=fminf(a+b,fmaxf(d,fmaxf(fabsf(a-b),1.e-6f)));
    nmotion_v3 axis=d>1.e-7f ? nmp_scale(goal,1/d):nmp_scale(upper,1/a);
    nmotion_v3 bend=nmp_sub(s.pole,nmp_scale(axis,nmp_dot(axis,s.pole)));
    nmotion_v3 pole=nmp_len(bend)>1.e-5f ? nmp_scale(bend,1/nmp_len(bend)):nmp_perp(axis);
    float along=fminf(a,fmaxf(-a,(a*a-b*b+span*span)/(2*span)));
    float height=sqrtf(fmaxf(0,a*a-along*along));
    nmotion_v3 first=nmp_add(nmp_scale(axis,along),nmp_scale(pole,height));
    nmotion_v3 second=nmp_sub(nmp_scale(axis,span),first);
    nmotion_q4 thigh=nmp_mul(nmp_between(upper,first),rot[2]);
    nmotion_q4 shin=nmp_mul(nmp_between(lower,second),rot[1]);
    nmotion_q4 local[3]={nmp_mul(nmp_inv(shin),rot[0]),nmp_mul(nmp_inv(thigh),shin),
                         nmp_mul(nmp_inv(rot[3]),thigh)};
    for (int j=0;j<3;j++)
        if (!isfinite(nmp_dot(local[j].v,local[j].v)+local[j].w*local[j].w)) return 0;
    for (int j=0;j<3;j++) {
        float *p=pose+7*chain[j]+3;
        p[0]=local[j].v.x; p[1]=local[j].v.y; p[2]=local[j].v.z; p[3]=local[j].w;
    }
    for (int i=1;i<=2;i++) {
        nmotion_q4 r=nmp_mul(local[i],nmp_inv(raw[i]));
        if (r.w<0) { r.w=-r.w; r.v=nmp_scale(r.v,-1); }
        s.correction[i-1]=r;
    }
    *state=s;
    return contact && (distance>cap || fabsf(d-span)>0.0001f) ? 2:1;
}
#endif
