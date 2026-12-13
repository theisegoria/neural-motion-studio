/* Neural Motion Studio. Apache-2.0. Whole-body return from a host NHOF.
   Keep the opened NMOT bytes alive. One caller-owned plan per character.
   See docs/NMOTION_FORMAT.md and docs/HANDOFF.md. */
#ifndef NMOTION_RECOVERY_H
#define NMOTION_RECOVERY_H
#include "nmotion_handoff.h"

typedef struct nmotion_recovery {
    nmotion_controller actor;       /* normal controller, live after the tag */
    nmotion_handoff visible;        /* world-root drawing state, including velocities */
    nmotion_inertial blend;
    uint32_t match, range, row, end, normal_ticks, blend_ticks;
    float world[7];                 /* root origin for normal motion, XYZ XYZW */
    float prior_world[7];           /* include host displacement in ordinary velocities */
    double distance_squared;
    const unsigned char *records;   /* refuse switching the model mid-plan */
} nmotion_recovery;

static inline const char *nmotion_recovery_status(const nmotion *m) {
    return !m || !m->recovery.frames ?
        "No recovery set. Tag a range of at least two frames as getup or include the demo get-ups." :
        "Recovery set available.";
}

static inline const unsigned char *nmr_row(const nmotion *m,uint32_t row) {
    return m->recovery.records+(size_t)row*(80+28*m->joints);
}

/* FK in world axes, angular velocities stored in parent axes. */
static inline int nmotion_recovery_features(const nmotion *m,const nmotion_handoff *pose,
                                             float floor_y,float *out) {
    if (!m || !m->recovery.frames || !out || !isfinite(floor_y) ||
        !nmotion_handoff_valid(pose) || !(pose->flags&NMOTION_HANDOFF_VELOCITY) ||
        pose->joints!=m->joints || pose->rig_id!=m->recovery.rig_id) return 0;
    nmotion_v3 p[NMOTION_MAX_JOINTS],w[NMOTION_MAX_JOINTS];
    nmotion_q4 q[NMOTION_MAX_JOINTS];
    for (uint32_t j=0;j<m->joints;j++) {
        const float *a=pose->values+13*j;
        p[j]=nmh_vec(a); q[j]=nmp_unit(nmh_quat(a+3)); w[j]=nmh_vec(a+10);
        if (j) {
            int k=nmp_parent(m,(int)j);
            if (k<0) return 0;
            p[j]=nmp_add(p[k],nmp_rotate(q[k],p[j]));
            q[j]=nmp_mul(q[k],q[j]);
            w[j]=nmp_add(w[k],nmp_rotate(q[k],w[j]));
        }
    }
    uint32_t t=m->recovery.joints[0];
    nmotion_q4 inverse=nmp_inv(q[t]);
    nmh_xyz(out,nmp_rotate(inverse,nmp_v(0,1,0)));
    out[3]=p[0].y-floor_y;
    for (int i=1;i<=4;i++)
        nmh_xyz(out+1+3*i,nmp_rotate(inverse,nmp_sub(p[m->recovery.joints[i]],p[t])));
    nmh_xyz(out+16,nmp_rotate(inverse,w[t]));
    for (int i=0;i<19;i++) if (!isfinite(out[i])) return 0;
    return 1;
}

/* Every row, including the end of a stand, is eligible. First row wins ties. */
static inline int nmotion_recovery_nearest(const nmotion *m,const nmotion_handoff *pose,
                                           float floor_y,double *distance_squared) {
    float f[19];
    if (!nmotion_recovery_features(m,pose,floor_y,f)) return -1;
    const nmotion_recovery_set *r=&m->recovery;
    double query[19],best=INFINITY;
    int match=-1;
    for (int k=0;k<19;k++) query[k]=((double)f[k]-nmotion_f32(r->center+4*k))*nmotion_f32(r->scale+4*k);
    for (uint32_t i=0;i<r->frames;i++) {
        const unsigned char *row=nmr_row(m,i);
        double d=0;
        for (int k=0;k<19;k++) {
            double x=query[k]-nmotion_f32(row+4*k);
            d+=x*x;
        }
        if (d<best) { best=d; match=(int)i; }
    }
    if (distance_squared) *distance_squared=best;
    return match;
}

/* Reconstruct one tagged sample at a host time. Never differentiate across a cut. */
static inline int nmotion_recovery_frame(const nmotion *m,uint32_t range,uint32_t row,
                                          const float *world,uint64_t tick,nmotion_handoff *out) {
    if (!m || range>=m->recovery.count || !out || !world) return 0;
    const unsigned char *r=m->recovery.ranges+16*range;
    uint32_t start=nmotion_u32(r),end=nmotion_u32(r+4);
    if (row<start || row>=end) return 0;
    float pose[7*NMOTION_MAX_JOINTS];
    nmotion_handoff pair[2];
    uint32_t first=row+1<end ? row:row-1;
    for (uint32_t k=0;k<2;k++) {
        const unsigned char *a=nmr_row(m,first+k);
        memcpy(pose,a+80,28*m->joints);
        if (!nmotion_handoff_capture(m,pose,world,m->recovery.rig_id,k,nmotion_u32(a+76),
                                      k ? &pair[0]:NULL,&pair[k])) return 0;
    }
    if (first==row && !nmotion_handoff_forward_velocity(&pair[0],&pair[1])) return 0;
    *out=pair[row-first]; out->tick=tick;
    return 1;
}

/* Start or replace a plan, even from its current visible sample. Align about
   gravity with the twist of the relative root orientation, not projected
   forward, which is undefined for a character lying on its face. */
static inline int nmotion_controller_recover(const nmotion *m,const nmotion_handoff *input,
                                              float floor_y,uint32_t blend_ticks,nmotion_recovery *out) {
    if (!out || blend_ticks<4 || blend_ticks>120) return 0;
    nmotion_recovery s;
    memset(&s,0,sizeof s);
    int match=nmotion_recovery_nearest(m,input,floor_y,&s.distance_squared);
    if (match<0) return 0;
    s.match=s.row=(uint32_t)match;
    while (s.range<m->recovery.count) {
        s.end=nmotion_u32(m->recovery.ranges+16*s.range+4);
        if (s.row<s.end) break;
        s.range++;
    }
    if (s.range>=m->recovery.count || input->tick>UINT64_MAX-(s.end-s.row)-blend_ticks-1) return 0;
    const unsigned char *row=nmr_row(m,s.row);
    float root[7]; memcpy(root,row+80,sizeof root);
    nmotion_q4 q=nmp_mul(nmh_quat(input->values+3),nmp_inv(nmh_quat(root+3)));
    float h=hypotf(q.v.y,q.w);
    nmotion_q4 yaw={ {0,h>1.e-6f ? q.v.y/h:0,0},h>1.e-6f ? q.w/h:1 };
    nmotion_v3 translated=nmp_sub(nmh_vec(input->values),nmp_rotate(yaw,nmh_vec(root)));
    translated.y=floor_y;
    nmh_xyz(s.world,translated); nmh_xyzw(s.world+3,yaw);
    s.blend_ticks=blend_ticks; s.visible=*input; s.records=m->recovery.records;
    uint32_t length=s.end-s.row;
    uint32_t frames=length<4 ? 4:(length<blend_ticks ? length:blend_ticks);
    nmotion_handoff first;
    if (!nmotion_recovery_frame(m,s.range,s.row,s.world,input->tick+1,&first) ||
        !nmotion_inertial_begin_next(&s.blend,input,&first,frames)) return 0;
    *out=s;
    return 1;
}

/* One 60 Hz sample. Return 1 inside the tag, 2 under normal matching, 0 on
   failure. Once the final tagged frame has been drawn, the host may advance
   world before each normal tick. Contacts in normal play are host inputs. */
static inline int nmotion_recovery_tick(const nmotion *m,nmotion_recovery *s,const float *query,
                                         float emphasis,unsigned interval,float half_life,uint32_t contacts) {
    if (!m || !s || !s->records || s->records!=m->recovery.records || s->visible.tick==UINT64_MAX ||
        !query || contacts>3 || s->row>s->end || s->range>=m->recovery.count ||
        !interval || interval>120 || !isfinite(half_life) || half_life<0 || !isfinite(emphasis) || emphasis<0) return 0;
    for (int k=0;k<27;k++) if (!isfinite(query[k])) return 0;
    nmotion_handoff target,visible;
    uint64_t t=s->visible.tick+1;
    if (s->row<s->end) {
        if (!nmotion_recovery_frame(m,s->range,s->row,s->world,t,&target) ||
            !nmotion_inertial_sample(&s->blend,&target,0,&visible)) return 0;
        s->row++;
        if (s->row==s->end) {
            /* Continue at the animation's final horizontal root and heading. */
            s->world[0]=target.values[0]; s->world[2]=target.values[2];
            nmotion_v3 f=nmp_rotate(nmh_quat(target.values+3),nmp_v(0,0,1));
            if (hypotf(f.x,f.z)>1.e-5f) nmh_xyzw(s->world+3,nmh_exp(nmp_v(0,atan2f(f.x,f.z),0)));
        }
        s->visible=visible;
        return 1;
    }
    nmotion_controller actor=s->actor;
    if (!nmotion_tick(m,&actor,query,emphasis,interval,half_life)) return 0;
    if (!s->normal_ticks) {
        nmotion_controller preview=actor;
        nmotion_handoff next;
        if (t==UINT64_MAX || !nmotion_controller_handoff_out(m,&actor,s->world,s->visible.rig_id,t,contacts,NULL,&target) ||
            !nmotion_tick(m,&preview,query,emphasis,interval,half_life) ||
            !nmotion_controller_handoff_out(m,&preview,s->world,s->visible.rig_id,t+1,contacts,NULL,&next) ||
            !nmotion_handoff_forward_velocity(&target,&next) ||
            !nmotion_inertial_begin_next(&s->blend,&s->visible,&target,s->blend_ticks)) return 0;
    } else {
        nmotion_handoff previous;
        if (!nmotion_controller_handoff_out(m,&s->actor,s->prior_world,s->visible.rig_id,t-1,0,NULL,&previous) ||
            !nmotion_controller_handoff_out(m,&actor,s->world,s->visible.rig_id,t,contacts,&previous,&target)) return 0;
    }
    if (!nmotion_inertial_sample(&s->blend,&target,0,&visible)) return 0;
    s->actor=actor; s->visible=visible;
    memcpy(s->prior_world,s->world,sizeof s->world);
    if (s->normal_ticks<UINT32_MAX) s->normal_ticks++;
    return 2;
}
#endif
