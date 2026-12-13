/* Neural Motion Studio. Apache-2.0. Optional C99, allocation-free NHOF v1.
   This adapter never owns or modifies a controller. See docs/HANDOFF.md. */
#ifndef NMOTION_HANDOFF_H
#define NMOTION_HANDOFF_H
#include "nmotion_controller.h"
#include "nmotion_plants.h"

enum {
    NMOTION_HANDOFF_LEFT=1, NMOTION_HANDOFF_RIGHT=2, NMOTION_HANDOFF_VELOCITY=4,
    NMOTION_HANDOFF_HEADER=32, NMOTION_HANDOFF_STRIDE=13,
    NMOTION_HANDOFF_MAX_BYTES=32+52*NMOTION_MAX_JOINTS
};

/* Row 0 is the actual world root. Remaining rows are joint-local in parent
   coordinates. XYZ metres, XYZW quaternion, XYZ m/s, XYZ radians/s. */
typedef struct nmotion_handoff {
    uint64_t rig_id, tick;
    uint32_t joints, flags;
    float values[NMOTION_HANDOFF_STRIDE*NMOTION_MAX_JOINTS];
} nmotion_handoff;

static inline nmotion_v3 nmh_vec(const float *p) { return nmp_v(p[0],p[1],p[2]); }
static inline nmotion_q4 nmh_quat(const float *p) {
    nmotion_q4 q={nmh_vec(p),p[3]}; return q;
}
static inline void nmh_xyz(float *p,nmotion_v3 v) { p[0]=v.x; p[1]=v.y; p[2]=v.z; }
static inline void nmh_xyzw(float *p,nmotion_q4 q) { nmh_xyz(p,q.v); p[3]=q.w; }
static inline int nmh_transform_valid(const float *p) {
    for (int k=0;k<7;k++) if (!isfinite(p[k])) return 0;
    nmotion_q4 q=nmh_quat(p+3);
    return fabsf(nmp_dot(q.v,q.v)+q.w*q.w-1.f)<=1.e-4f;
}
static inline int nmotion_handoff_valid(const nmotion_handoff *h) {
    if (!h || !h->rig_id || h->flags>7 || h->joints<3 || h->joints>NMOTION_MAX_JOINTS) return 0;
    for (uint32_t i=0;i<h->joints;i++) {
        const float *p=h->values+13*i;
        if (!nmh_transform_valid(p)) return 0;
        for (int j=7;j<13;j++) {
            if (!isfinite(p[j]) || (!(h->flags&NMOTION_HANDOFF_VELOCITY) && p[j]!=0)) return 0;
        }
    }
    return 1;
}

/* Little-endian IEEE-754 like NMOT. Do not send the native struct's padding. */
static inline size_t nmotion_handoff_encode(const nmotion_handoff *h,void *bytes,size_t capacity) {
    if (!bytes || !nmotion_handoff_valid(h)) return 0;
    size_t n=32+52*h->joints;
    if (capacity<n) return 0;
    unsigned char *p=(unsigned char *)bytes;
    uint32_t version=1;
    memcpy(p,"NHOF",4); memcpy(p+4,&version,4); memcpy(p+8,&h->joints,4);
    memcpy(p+12,&h->flags,4); memcpy(p+16,&h->tick,8); memcpy(p+24,&h->rig_id,8);
    memcpy(p+32,h->values,n-32);
    return n;
}
static inline int nmotion_handoff_decode(nmotion_handoff *out,const void *bytes,size_t n) {
    const unsigned char *p=(const unsigned char *)bytes;
    if (!out || !p || n<32 || memcmp(p,"NHOF",4) || nmotion_u32(p+4)!=1) return 0;
    nmotion_handoff h;
    memset(&h,0,sizeof h);
    h.joints=nmotion_u32(p+8); h.flags=nmotion_u32(p+12);
    if (h.joints<3 || h.joints>NMOTION_MAX_JOINTS || n!=32+52*h.joints) return 0;
    memcpy(&h.tick,p+16,8); memcpy(&h.rig_id,p+24,8); memcpy(h.values,p+32,n-32);
    if (!nmotion_handoff_valid(&h)) return 0;
    *out=h; return 1;
}

/* Principal rotation vector. q and -q agree, including at exactly pi. */
static inline nmotion_v3 nmh_log(nmotion_q4 q) {
    if (q.w<0 || (q.w==0 && (q.v.x<0 || (q.v.x==0 && (q.v.y<0 || (q.v.y==0 && q.v.z<0)))))) {
        q.w=-q.w; q.v=nmp_scale(q.v,-1);
    }
    float length=nmp_len(q.v);
    return nmp_scale(q.v,length<1.e-7f ? 2.f:2.f*atan2f(length,q.w)/length);
}
static inline nmotion_q4 nmh_exp(nmotion_v3 v) {
    float t=nmp_len(v);
    nmotion_q4 q={nmp_scale(v,t<1.e-7f ? .5f:sinf(.5f*t)/t),cosf(.5f*t)};
    return nmp_unit(q);
}

/* Source pose can be the actual visible, plant-corrected pose. The host's
   world transform is XYZ XYZW, excluding the root already present in pose.
   Previous may alias out. Pass NULL after a cut to invalidate velocity. */
static inline int nmotion_handoff_capture(const nmotion *m,const float *pose,const float *world,
        uint64_t rig_id,uint64_t tick,uint32_t contacts,const nmotion_handoff *previous,nmotion_handoff *out) {
    if (!m || !pose || !world || !out || !rig_id || contacts>3 || !nmh_transform_valid(world) ||
        m->joints<3 || m->joints>NMOTION_MAX_JOINTS || !m->parents) return 0;
    if (previous && (!nmotion_handoff_valid(previous) || previous->rig_id!=rig_id ||
        previous->joints!=m->joints || tick==0 || previous->tick!=tick-1)) return 0;
    nmotion_handoff h;
    memset(&h,0,sizeof h);
    h.tick=tick; h.rig_id=rig_id; h.joints=m->joints;
    h.flags=contacts|(previous ? NMOTION_HANDOFF_VELOCITY:0);
    for (uint32_t i=0;i<m->joints;i++) {
        const float *src=pose+7*i;
        if (!nmh_transform_valid(src) || ((nmotion_u32(m->parents+4*i)==0)!=(i==0))) return 0;
        float *p=h.values+13*i;
        memcpy(p,src,7*sizeof(float));
        if (!i) {
            nmotion_q4 root=nmp_unit(nmh_quat(world+3));
            nmh_xyz(p,nmp_add(nmh_vec(world),nmp_rotate(root,nmh_vec(src))));
            nmh_xyzw(p+3,nmp_mul(root,nmh_quat(src+3)));
        }
        if (previous) {
            const float *old=previous->values+13*i;
            nmh_xyz(p+7,nmp_scale(nmp_sub(nmh_vec(p),nmh_vec(old)),60));
            nmotion_q4 dq=nmp_mul(nmh_quat(p+3),nmp_inv(nmh_quat(old+3)));
            nmh_xyz(p+10,nmp_scale(nmh_log(dq),60));
        }
    }
    if (!nmotion_handoff_valid(&h)) return 0;
    *out=h; return 1;
}
static inline int nmotion_controller_handoff_out(const nmotion *m,const nmotion_controller *c,
        const float *world,uint64_t rig_id,uint64_t tick,uint32_t contacts,
        const nmotion_handoff *previous,nmotion_handoff *out) {
    return c && c->initialized && nmotion_handoff_capture(m,c->pose,world,rig_id,tick,contacts,previous,out);
}

/* At a search boundary the backward sample can straddle two unrelated
   selections. Given one tick of lookahead, measure the new segment's own
   forward velocity. Neither pose nor timestamp is changed. */
static inline int nmotion_handoff_forward_velocity(nmotion_handoff *first,const nmotion_handoff *next) {
    if (!nmotion_handoff_valid(first) || !nmotion_handoff_valid(next) ||
        first->rig_id!=next->rig_id || first->joints!=next->joints ||
        !next->tick || first->tick!=next->tick-1) return 0;
    nmotion_handoff value=*first;
    value.flags|=NMOTION_HANDOFF_VELOCITY;
    for (uint32_t i=0;i<value.joints;i++) {
        float *a=value.values+13*i;
        const float *b=next->values+13*i;
        nmh_xyz(a+7,nmp_scale(nmp_sub(nmh_vec(b),nmh_vec(a)),60));
        nmotion_q4 delta=nmp_mul(nmh_quat(b+3),nmp_inv(nmh_quat(a+3)));
        nmh_xyz(a+10,nmp_scale(nmh_log(delta),60));
    }
    if (!nmotion_handoff_valid(&value)) return 0;
    *first=value; return 1;
}

/* Remove the supplied host transform to draw through the existing pose path. */
static inline int nmotion_handoff_pose(const nmotion_handoff *state,const float *world,
                                       float *pose,size_t float_count) {
    if (!nmotion_handoff_valid(state) || !world || !nmh_transform_valid(world) ||
        !pose || float_count<7*state->joints) return 0;
    nmotion_q4 inv=nmp_inv(nmp_unit(nmh_quat(world+3)));
    nmotion_v3 position=nmp_rotate(inv,nmp_sub(nmh_vec(state->values),nmh_vec(world)));
    if (!isfinite(position.x) || !isfinite(position.y) || !isfinite(position.z)) return 0;
    nmh_xyz(pose,position);
    nmh_xyzw(pose+3,nmp_mul(inv,nmh_quat(state->values+3)));
    for (uint32_t i=1;i<state->joints;i++) memcpy(pose+7*i,state->values+13*i,7*sizeof(float));
    return 1;
}

/* Offset and derivative in R^3 and in the rotation-vector tangent space. */
typedef struct nmotion_inertial_joint { nmotion_v3 p,v,r,dr; } nmotion_inertial_joint;
typedef struct nmotion_inertial {
    uint64_t start,rig_id;
    uint32_t joints,frames,contacts;
    nmotion_inertial_joint offset[NMOTION_MAX_JOINTS];
} nmotion_inertial;

/* SO(3) left Jacobian maps rotation-vector rates to parent-space angular
   velocity. Its inverse is used only at the initial principal rotation. */
static inline nmotion_v3 nmh_jacobian(nmotion_v3 r,nmotion_v3 x,int inverse) {
    double theta2=nmp_dot(r,r), theta=sqrt(theta2);
    double a,b;
    if (inverse) {
        a=-.5;
        b=theta2<1.e-6 ? 1./12+theta2/720:(1-.5*theta/tan(.5*theta))/theta2;
    } else {
        a=theta2<1.e-6 ? .5-theta2/24:(1-cos(theta))/theta2;
        b=theta2<1.e-6 ? 1./6-theta2/120:(theta-sin(theta))/(theta*theta2);
    }
    nmotion_v3 cross=nmp_cross(r,x);
    return nmp_add(x,nmp_add(nmp_scale(cross,(float)a),nmp_scale(nmp_cross(r,cross),(float)b)));
}

/* The host selects and aligns a target at the same absolute tick. Calling
   begin again with the currently visible state restarts an interrupted blend. */
static inline int nmotion_inertial_begin(nmotion_inertial *out,const nmotion_handoff *source,
                                          const nmotion_handoff *target,uint32_t frames) {
    if (!out || frames<2 || frames>120 || !nmotion_handoff_valid(source) || !nmotion_handoff_valid(target) ||
        !(source->flags & target->flags & NMOTION_HANDOFF_VELOCITY) || source->rig_id!=target->rig_id ||
        source->joints!=target->joints || source->tick!=target->tick || target->tick>UINT64_MAX-frames) return 0;
    nmotion_inertial plan;
    memset(&plan,0,sizeof plan);
    plan.start=target->tick; plan.frames=frames; plan.rig_id=target->rig_id;
    plan.joints=target->joints; plan.contacts=source->flags&3;
    for (uint32_t i=0;i<plan.joints;i++) {
        const float *s=source->values+13*i, *t=target->values+13*i;
        nmotion_q4 offset=nmp_mul(nmh_quat(s+3),nmp_inv(nmh_quat(t+3)));
        nmotion_inertial_joint *j=plan.offset+i;
        j->p=nmp_sub(nmh_vec(s),nmh_vec(t));
        j->v=nmp_sub(nmh_vec(s+7),nmh_vec(t+7));
        j->r=nmh_log(offset);
        j->dr=nmh_jacobian(j->r,nmp_sub(nmh_vec(s+10),nmp_rotate(offset,nmh_vec(t+10))),1);
        if (!isfinite(nmp_len(j->p)+nmp_len(j->v)+nmp_len(j->dr))) return 0;
    }
    *out=plan; return 1;
}
/* Causal, discrete entry for 60 Hz playback. Call when the first new
   animation sample arrives, one tick after the last displayed host pose.
   Both endpoint intervals are reserved for the incoming/outgoing slopes.
   No prediction of a future matching decision or state mutation is needed. */
static inline int nmotion_inertial_begin_next(nmotion_inertial *out,const nmotion_handoff *host,
                                               const nmotion_handoff *next,uint32_t frames) {
    if (!out || !nmotion_handoff_valid(host) || !next || frames<4 || frames>120 ||
        host->tick>UINT64_MAX-frames || next->tick!=host->tick+1) return 0;
    nmotion_handoff first=*host;
    first.tick++;
    for (uint32_t i=0;i<host->joints;i++) {
        float *p=first.values+13*i;
        nmh_xyz(p,nmp_add(nmh_vec(p),nmp_scale(nmh_vec(p+7),1.f/60.f)));
        nmotion_q4 delta=nmh_exp(nmp_scale(nmh_vec(p+10),1.f/60.f));
        nmh_xyzw(p+3,nmp_mul(delta,nmh_quat(p+3)));
    }
    return nmotion_inertial_begin(out,&first,next,frames-2);
}

static inline nmotion_v3 nmh_combine(nmotion_v3 p,float a,nmotion_v3 v,float b) {
    return nmp_add(nmp_scale(p,a),nmp_scale(v,b));
}

/* Supply the evolving target, with state and velocity evaluated at tick+phase.
   phase=0 on whole ticks. Once complete, output equals target exactly. */
static inline int nmotion_inertial_sample(const nmotion_inertial *plan,const nmotion_handoff *target,
                                          float phase,nmotion_handoff *out) {
    if (!plan || !out || !(phase>=0 && phase<1) || !nmotion_handoff_valid(target) ||
        !(target->flags&NMOTION_HANDOFF_VELOCITY) || target->tick<plan->start || plan->frames<2 ||
        plan->frames>120 || plan->rig_id!=target->rig_id || plan->joints!=target->joints) return 0;
    uint64_t age=target->tick-plan->start;
    if (age>=plan->frames) { *out=*target; return 1; }
    double duration=plan->frames/60., u=(age+(double)phase)/plan->frames, t=1-u;
    float a=(float)(t*t*(1+2*u)), b=(float)(duration*u*t*t);
    float da=(float)(-6*u*t/duration), db=(float)(t*(1-3*u));
    nmotion_handoff h=*target;
    if (!age && !phase) h.flags=plan->contacts|NMOTION_HANDOFF_VELOCITY;
    for (uint32_t i=0;i<h.joints;i++) {
        const float *src=target->values+13*i;
        float *dst=h.values+13*i;
        const nmotion_inertial_joint *j=plan->offset+i;
        nmh_xyz(dst,nmp_add(nmh_vec(src),nmh_combine(j->p,a,j->v,b)));
        nmh_xyz(dst+7,nmp_add(nmh_vec(src+7),nmh_combine(j->p,da,j->v,db)));
        nmotion_v3 r=nmh_combine(j->r,a,j->dr,b);
        nmotion_v3 dr=nmh_combine(j->r,da,j->dr,db);
        nmotion_q4 delta=nmh_exp(r);
        nmh_xyzw(dst+3,nmp_mul(delta,nmh_quat(src+3)));
        nmh_xyz(dst+10,nmp_add(nmh_jacobian(r,dr,0),nmp_rotate(delta,nmh_vec(src+10))));
    }
    if (!nmotion_handoff_valid(&h)) return 0;
    *out=h; return 1;
}
#endif
