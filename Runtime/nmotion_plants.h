/* Neural Motion Studio. Apache-2.0. Optional post-process for root-relative
   poses. Call separately for two disjoint leg chains on a copy of c->pose. */
#ifndef NMOTION_PLANTS_H
#define NMOTION_PLANTS_H
#include "nmotion_controller.h"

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

static inline int nmp_leg(const nmotion *m,const float *pose,int ankle,int *chain,
                          nmotion_v3 *pos,nmotion_q4 *rot,nmotion_q4 *raw) {
    if (ankle<=0 || (unsigned)ankle>=m->joints) return 0;
    /* Only visit the ankle's ancestors. Rotations are XYZW, parent first. */
    int count=0;
    for (int j=ankle;j>=0;j=nmp_parent(m,j)) chain[count++]=j;
    if (count<4 || chain[count-1]!=0) return 0;
    nmotion_v3 x=nmp_v(0,0,0);
    nmotion_q4 q={{0,0,0},1};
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
    return 1;
}

/* Zero-initialize a separate state per ankle. Reset on cuts and teleports.
   dx,dz are actual host displacement in the previous facing frame (metres).
   yaw is the change about +Y in radians. Use ticks=1 for streaming. A seek
   may skip within a held or released interval using the net transform.
   Returns 0 on invalid input, 1 on success, 2 for a limited plant. */
static inline int nmp_step(const nmotion *m,nmotion_plant *state,float *pose,
                                     int ankle,int contact,float dx,float dz,float yaw,unsigned ticks,float pull) {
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
    int chain[NMOTION_MAX_JOINTS];
    nmotion_v3 pos[3]; nmotion_q4 rot[4], raw[3];
    if (!nmp_leg(m,pose,ankle,chain,pos,rot,raw)) return 0;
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
    float distance=nmp_len(delta), cap=pull*(a+b);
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

/* Original independent one-leg API, unchanged drawing root and ankle orientation. */
static inline int nmotion_plant_step(const nmotion *m,nmotion_plant *state,float *pose,
                                     int ankle,int contact,float dx,float dz,float yaw,unsigned ticks) {
    return nmp_step(m,state,pose,ankle,contact,dx,dz,yaw,ticks,0.25f);
}

/* Coupled support, separate from nmotion_controller to avoid feeding the
   drawing solution back into the search. Hosts provide the gait phase. */
typedef struct nmotion_support {
    nmotion_plant leg[2];
    nmotion_q4 facing[2], twist[2];
    float trail[6], drop;
    unsigned held[2], limited, history;
} nmotion_support;

/* Optional phase cue per ankle. Y is the ankle centre above the host
   origin, advance is the desired horizontal offset from the hip in the
   current facing axes (metres). Ramp weight over approach. During stance
   the captured anchor wins. */
typedef struct nmotion_landing { float y, weight, advance_x, advance_z; } nmotion_landing;

/* Optional causal cue for a host gait clock. stance_ticks includes touchdown.
   ticks_until is zero during contact. Predict half the stance displacement
   assuming the current motion request is held, then use the actual travel
   after touchdown. No future poses or database contacts are required. */
static inline int nmotion_plan_landing(nmotion_landing *out,float ankle_y,
                                        unsigned stance_ticks,unsigned ticks_until,
                                        float dx,float dz,float yaw) {
    if (!out || !stance_ticks || stance_ticks>3600 || !isfinite(ankle_y) ||
        !isfinite(dx) || !isfinite(dz) || !isfinite(yaw) || fabsf(yaw)>3.141593f) return 0;
    float n=(float)(stance_ticks-1), a=0.5f*yaw;
    float r=0.5f*(fabsf(a)<1.e-10f ? n:sinf(n*a)/sinf(a));
    float c=cosf(a*(n-1)),s=sinf(a*(n-1));
    float t=ticks_until>=7 ? 0.f:(7.f-(float)ticks_until)/7.f;
    nmotion_landing cue={ankle_y,t*t*(3-2*t),r*(c*dx+s*dz),r*(c*dz-s*dx)};
    if (!isfinite(cue.advance_x) || !isfinite(cue.advance_z)) return 0;
    *out=cue;
    return 1;
}

/* Enter an already active stance after a seek or cut. Rebuild the original
   halfway target and transform it to the current facing frame using the same
   constant request for the elapsed travel. At touchdown this is identical to
   nmotion_plan_landing. For a future landing supply age zero. */
static inline int nmotion_plan_stance(nmotion_landing *out,float ankle_y,unsigned stance_ticks,
                                      unsigned age,unsigned ticks_until,float dx,float dz,float yaw) {
    nmotion_landing cue;
    if (!out || age>=stance_ticks || (age && ticks_until) ||
        !nmotion_plan_landing(&cue,ankle_y,stance_ticks,ticks_until,dx,dz,yaw)) return 0;
    if (age) {
        nmotion_landing elapsed;
        if (!nmotion_plan_landing(&elapsed,ankle_y,age+1,0,dx,dz,yaw)) return 0;
        nmotion_v3 delta=nmp_v(cue.advance_x-2*elapsed.advance_x,0,cue.advance_z-2*elapsed.advance_z);
        nmotion_v3 local=nmp_unturn(delta,yaw*(float)age);
        if (!isfinite(local.x) || !isfinite(local.z)) return 0;
        cue.advance_x=local.x; cue.advance_z=local.z;
    }
    *out=cue;
    return 1;
}

/* A learned decoder can scale constant offsets together when extrapolating.
   On a rigid skeleton, recover that common scale by a least-squares fit on
   nonroot offsets and re-bind those translations. Do not use for stretch rigs.
   The array contains XYZ per joint in NMOT order. Root XYZ is ignored. */
static inline int nmotion_support_bind(const nmotion *m,float *pose,const float *xyz,size_t count) {
    if (!m || !pose || !xyz || count!=3*m->joints || m->joints>NMOTION_MAX_JOINTS) return 0;
    double sum=0,length=0;
    for (uint32_t j=1;j<m->joints;j++) for (int k=0;k<3;k++) {
        double x=xyz[3*j+k];
        sum+=x*pose[7*j+k]; length+=x*x;
    }
    if (!(length>0 && isfinite(length) && isfinite(sum))) return 0;
    double scale=sum/length;
    if (scale<0.5 || scale>1.5 || !isfinite((float)(pose[1]/scale))) return 0;
    pose[1]=(float)(pose[1]/scale);
    for (uint32_t j=1;j<m->joints;j++) memcpy(pose+7*j,xyz+3*j,12);
    return 1;
}

static inline void nmp_travel(nmotion_support *s,int i,float dx,float dz,float yaw) {
    s->leg[i].anchor=nmp_unturn(nmp_sub(s->leg[i].anchor,nmp_v(dx,0,dz)),yaw);
    nmotion_q4 turn={{0,-sinf(yaw/2),0},cosf(yaw/2)};
    s->facing[i]=nmp_mul(turn,s->facing[i]);
}

/* Seed a random-access evaluation with its raw touchdown, advanced by
   the caller's net displacement to the tick before bounded warm-up. */
static inline int nmotion_support_seed(const nmotion *m,nmotion_support *s,int side,
                                       const float *pose,int ankle,float dx,float dz,float yaw,
                                       const nmotion_landing *cue) {
    if (!m || !m->parents || !s || !pose || side<0 || side>1 || m->joints>NMOTION_MAX_JOINTS ||
        !isfinite(dx) || !isfinite(dz) || !isfinite(yaw)) return 0;
    int chain[NMOTION_MAX_JOINTS];
    nmotion_v3 pos[3]; nmotion_q4 rot[4], raw[3];
    if (!nmp_leg(m,pose,ankle,chain,pos,rot,raw)) return 0;
    nmotion_v3 up=nmp_sub(pos[1],pos[2]), d=nmp_sub(pos[0],pos[2]);
    float len=nmp_len(up);
    if (!(len>1.e-6f && isfinite(len))) return 0;
    nmotion_v3 axis=nmp_len(d)>1.e-6f ? nmp_scale(d,1/nmp_len(d)):nmp_scale(up,1/len);
    nmotion_v3 bend=nmp_sub(up,nmp_scale(axis,nmp_dot(up,axis)));
    nmotion_plant *leg=&s->leg[side];
    memset(leg,0,sizeof *leg);
    /* A learned knee near extension can reverse its tiny bend from tick to
       tick. Keep the pole on the anatomical +Z side throughout approach. */
    nmotion_v3 front=nmp_perp(axis);
    leg->pole=nmp_dot(front,bend)>0.04f*len ? nmp_scale(bend,1/nmp_len(bend)):front;
    leg->anchor=pos[0]; leg->active=1;
    if (cue) {
        if (!isfinite(cue->y) || !isfinite(cue->advance_x) || !isfinite(cue->advance_z) ||
            !(cue->weight>=0 && cue->weight<=1)) return 0;
        leg->anchor.x+=cue->weight*(pos[2].x+cue->advance_x-leg->anchor.x);
        leg->anchor.z+=cue->weight*(pos[2].z+cue->advance_z-leg->anchor.z);
        leg->anchor.y+=cue->weight*(cue->y-leg->anchor.y);
    }
    leg->correction[0].w=leg->correction[1].w=1;
    s->facing[side]=rot[0]; s->held[side]=1;
    nmotion_q4 identity={{0,0,0},1}; s->twist[side]=identity;
    nmp_travel(s,side,dx,dz,yaw);
    return 1;
}

/* Call on a fresh drawing pose once per 60 Hz tick. Contacts use bits
   1 (left) and 2 (right). max_drop is a nonnegative host budget in metres.
   Returns 0 on invalid data, 1 on success or 2 for a limited plant. */
static inline int nmotion_support_step(const nmotion *m,nmotion_support *state,float *pose,
                                       int left,int right,unsigned contacts,
                                       float dx,float dz,float yaw,float max_drop,const nmotion_landing *cues) {
    if (!m || !m->parents || !state || !pose || m->joints>NMOTION_MAX_JOINTS || contacts>3 ||
        !isfinite(dx) || !isfinite(dz) || !isfinite(yaw) || !isfinite(max_drop) || max_drop<0) return 0;
    nmotion_support s=*state;
    const int ankles[2]={left,right};
    int prior[3]={0,0,0};
    float need=0;
    unsigned approach=0;
    s.limited=0;
    /* Compute the common hip height before either chain changes. */
    for (int i=0;i<2;i++) {
        int ankle=ankles[i], chain[NMOTION_MAX_JOINTS];
        nmotion_v3 p[3]; nmotion_q4 q[4], raw[3];
        if (!nmp_leg(m,pose,ankle,chain,p,q,raw)) return 0;
        for (int j=0;j<3;j++) {
            if (!i) prior[j]=chain[j];
            else for (int k=0;k<3;k++) if (prior[k]==chain[j]) return 0;
        }
        float reach=nmp_len(nmp_sub(p[0],p[1]))+nmp_len(nmp_sub(p[1],p[2]));
        if (!isfinite(reach) || reach<1.e-6f) return 0;
        const nmotion_landing *cue=cues ? cues+i:NULL;
        if (cue && (!isfinite(cue->y) || !isfinite(cue->advance_x) || !isfinite(cue->advance_z) ||
                    !(cue->weight>=0 && cue->weight<=1))) return 0;
        if (!(contacts&(1u<<i))) {
            s.held[i]=0;
            if (!cue || !cue->weight || s.leg[i].active || s.leg[i].released) continue;
            approach|=1u<<i;
        }
        if (!s.leg[i].active) {
            if (!nmotion_support_seed(m,&s,i,pose,ankle,0,0,0,cue)) return 0;
        } else {
            nmp_travel(&s,i,dx,dz,yaw);
            if (s.held[i]<UINT32_MAX) s.held[i]++;
        }
        nmotion_v3 d=nmp_sub(p[2],s.leg[i].anchor);
        float vertical=sqrtf(fmaxf(0,reach*reach-d.x*d.x-d.z*d.z));
        float margin=d.y-vertical, soft=0.025f*reach;
        /* The exact extension clamp has an infinite angular derivative at
           straight knees. A quadratic shoulder eases the last 2.5% of reach. */
        if (margin>-soft && margin<soft) margin=(margin+soft)*(margin+soft)/(4*soft);
        need=fmaxf(need,margin);
        nmotion_q4 twist=nmp_mul(nmp_inv(q[0]),s.facing[i]);
        if (twist.w<0) { twist.v=nmp_scale(twist.v,-1); twist.w=-twist.w; }
        s.twist[i]=twist;
    }
    /* Remember feasible heights rather than drops. If a decoder suddenly
       crouches, carrying over a previous descent would bend the knee twice. */
    need=fminf(need,max_drop);
    s.drop=need;
    for (int i=5;i>=0;i--) {
        float x=(6-i)/7.f;
        if (s.history&(1u<<i))
            s.drop=fmaxf(s.drop,(pose[1]-s.trail[i])*x*x*(3-2*x));
        s.trail[i]=i ? s.trail[i-1]:pose[1]-need;
    }
    s.history=((s.history<<1)|(need>0))&63u;
    s.drop=fminf(s.drop,max_drop);
    pose[1]-=s.drop;
    for (int i=0;i<2;i++) {
        int ankle=ankles[i], held=((contacts|approach)>>i)&1;
        int status=nmp_step(m,&s.leg[i],pose,ankle,held,0,0,0,1,0.5f);
        if (!status) return 0;
        if (status==2) s.limited|=1u<<i;
        if (!held && !s.leg[i].released) continue;
        float t=held ? 1.f:s.leg[i].released/8.f;
        float w=t*t*(3-2*t);
        nmotion_q4 delta=s.twist[i];
        delta.v=nmp_scale(delta.v,w); delta.w=1+w*(delta.w-1);
        float *a=pose+7*ankle+3;
        nmotion_q4 local={{a[0],a[1],a[2]},a[3]};
        local=nmp_mul(local,delta);
        a[0]=local.v.x; a[1]=local.v.y; a[2]=local.v.z; a[3]=local.w;
        if (approach&(1u<<i)) {
            memset(s.leg+i,0,sizeof s.leg[i]); s.held[i]=0;
        }
    }
    *state=s;
    return s.limited ? 2:1;
}

/* Keep matching and support phases in lockstep. No allocations. Reset both
   objects after a cut. On failure discard the output and reset both states. */
static inline int nmotion_tick_supported(const nmotion *m,nmotion_controller *actor,nmotion_support *support,
        const float *query,float emphasis,unsigned interval,float half_life,
        int left,int right,unsigned contacts,float dx,float dz,float yaw,float max_drop,
        const nmotion_landing *cues,const float *fixed_xyz,size_t fixed_count,float *drawing,size_t capacity) {
    if (!m || !actor || !support || !drawing || drawing==actor->pose || capacity<7*m->joints ||
        !nmotion_tick(m,actor,query,emphasis,interval,half_life)) return 0;
    memcpy(drawing,actor->pose,28*m->joints);
    if (fixed_count && !nmotion_support_bind(m,drawing,fixed_xyz,fixed_count)) return 0;
    return nmotion_support_step(m,support,drawing,left,right,contacts,dx,dz,yaw,max_drop,cues);
}
#endif
