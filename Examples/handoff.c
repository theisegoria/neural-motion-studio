/* Run on either NMOT payload, optionally save the host packet for interop.
   This example feeds two real controller instances, no external simulation. */
#include "nmotion_handoff.h"
#include <stdio.h>
#include <stdlib.h>

static int run(const nmotion *m,const char *path) {
    nmotion_controller animation[2];
    nmotion_handoff state[2], visible, outgoing;
    nmotion_inertial plan, discrete;
    nmotion_handoff previous;
    float held_speed=0,held_spin=0,peak_speed=0,peak_spin=0;
    const uint64_t rig=UINT64_C(0xabcde43210000001); /* caller-assigned ID for this demo */
    float query[2][27];
    for (int side=0;side<2;side++) {
        nmotion_reset(&animation[side]);
        for (int k=0;k<27;k++) query[side][k]=nmotion_f32(m->center+4*k);
        query[side][2]+=side ? .18f:-.18f;
        query[side][5]+=side ? -.18f:.18f;
    }
    const int transfer=19, duration=18;
    float raw_distance=0,raw_angle=0,entry_distance=0,entry_angle=0,entry_speed=0,entry_spin=0;
    float next_speed=0,next_spin=0;
    for (int frame=0;frame<=transfer+duration;frame++) {
        /* The host drives a common moving world origin. */
        float angle=.005f*frame;
        float world[7]={.004f*frame,0,.018f*frame,0,sinf(.5f*angle),0,cosf(.5f*angle)};
        for (int side=0;side<2;side++) {
            nmotion_controller *actor=&animation[side];
            if (!nmotion_tick(m,actor,query[side],.9f,10,2.5f)) return 0;
            /* Example host gait cue. The networks have no contact output. */
            uint32_t contacts=(frame/15)%2 ? NMOTION_HANDOFF_LEFT:NMOTION_HANDOFF_RIGHT;
            if (!nmotion_controller_handoff_out(m,actor,world,rig,(uint64_t)frame,contacts,
                                                 frame ? &state[side]:NULL,&state[side])) return 0;
        }
        if (frame<transfer) continue;
        if (frame==transfer) {
            outgoing=state[0];
            if (!nmotion_inertial_begin(&plan,&state[0],&state[1],duration)) return 0;
            if (path) {
                unsigned char bytes[NMOTION_HANDOFF_MAX_BYTES];
                size_t n=nmotion_handoff_encode(&state[0],bytes,sizeof bytes);
                FILE *file=n ? fopen(path,"wbx"):NULL;
                if (!file) return 0;
                size_t written=fwrite(bytes,1,n,file);
                if (fclose(file) || written!=n) return 0;
            }
        }
        if (!nmotion_inertial_sample(&plan,&state[1],0,&visible)) return 0;
        float local[7*NMOTION_MAX_JOINTS];
        if (!nmotion_handoff_pose(&visible,world,local,7*m->joints)) return 0;
        if (frame==transfer) {
            for (uint32_t i=0;i<m->joints;i++) {
                const float *s=state[0].values+13*i, *t=state[1].values+13*i, *o=visible.values+13*i;
                raw_distance=fmaxf(raw_distance,nmp_len(nmp_sub(nmh_vec(s),nmh_vec(t))));
                raw_angle=fmaxf(raw_angle,nmp_len(nmh_log(nmp_mul(nmh_quat(s+3),nmp_inv(nmh_quat(t+3))))));
                entry_distance=fmaxf(entry_distance,nmp_len(nmp_sub(nmh_vec(s),nmh_vec(o))));
                entry_angle=fmaxf(entry_angle,nmp_len(nmh_log(nmp_mul(nmh_quat(s+3),nmp_inv(nmh_quat(o+3))))));
                entry_speed=fmaxf(entry_speed,nmp_len(nmp_sub(nmh_vec(s+7),nmh_vec(o+7))));
                entry_spin=fmaxf(entry_spin,nmp_len(nmp_sub(nmh_vec(s+10),nmh_vec(o+10))));
            }
        } else if (frame==transfer+1) {
            nmotion_handoff measured;
            if (!nmotion_handoff_capture(m,local,world,rig,(uint64_t)frame,visible.flags&3,&outgoing,&measured)) return 0;
            for (uint32_t i=0;i<m->joints;i++) {
                const float *s=outgoing.values+13*i, *o=measured.values+13*i;
                next_speed=fmaxf(next_speed,nmp_len(nmp_sub(nmh_vec(s+7),nmh_vec(o+7))));
                next_spin=fmaxf(next_spin,nmp_len(nmp_sub(nmh_vec(s+10),nmh_vec(o+10))));
            }
        }
        if (frame==transfer) previous=outgoing;
        else {
            if (frame==transfer+1) {
                /* A search occurred at this tick. Preview one tick on a copy,
                   so the new target does not inherit the old segment's jump. */
                nmotion_controller preview=animation[1];
                nmotion_handoff next;
                float a=.005f*(frame+1);
                float origin[7]={.004f*(frame+1),0,.018f*(frame+1),0,sinf(.5f*a),0,cosf(.5f*a)};
                if (!nmotion_tick(m,&preview,query[1],.9f,10,2.5f) ||
                    !nmotion_controller_handoff_out(m,&preview,origin,rig,(uint64_t)frame+1,0,NULL,&next) ||
                    !nmotion_handoff_forward_velocity(&state[1],&next) ||
                    !nmotion_inertial_begin_next(&discrete,&outgoing,&state[1],duration)) return 0;
            }
            nmotion_handoff adjusted,step;
            if (!nmotion_inertial_sample(&discrete,&state[1],0,&adjusted) ||
                !nmotion_handoff_pose(&adjusted,world,local,7*m->joints) ||
                !nmotion_handoff_capture(m,local,world,rig,(uint64_t)frame,adjusted.flags&3,&previous,&step)) return 0;
            for (uint32_t i=0;i<m->joints;i++) {
                const float *s=previous.values+13*i, *o=step.values+13*i;
                float v=nmp_len(nmp_sub(nmh_vec(s+7),nmh_vec(o+7)));
                float w=nmp_len(nmp_sub(nmh_vec(s+10),nmh_vec(o+10)));
                if (frame==transfer+1) { held_speed=fmaxf(held_speed,v); held_spin=fmaxf(held_spin,w); }
                peak_speed=fmaxf(peak_speed,v); peak_spin=fmaxf(peak_spin,w);
            }
            if (frame>=transfer+duration-1 && memcmp(adjusted.values,state[1].values,52*m->joints)) return 0;
            previous=step;
        }
        if (frame==transfer+duration && memcmp(visible.values,state[1].values,52*m->joints)) return 0;
    }
    printf("%s · %u joints · raw gap %.7g m, %.7g rad · entry %.7g m, %.7g rad, %.7g m/s, %.7g rad/s"
           " · next 60 Hz difference %.7g m/s, %.7g rad/s · exact target at tick %d\n",
           m->learned ? "Learned":"Database",m->joints,raw_distance,raw_angle,entry_distance,entry_angle,
           entry_speed,entry_spin,next_speed,next_spin,transfer+duration);
    printf("Discrete · first tick change %.7g m/s, %.7g rad/s · max change across transition %.7g m/s, %.7g rad/s\n",
           held_speed,held_spin,peak_speed,peak_spin);
    return held_speed<1.e-4f && held_spin<1.e-4f && entry_distance<1.e-5f && entry_angle<1.e-5f && entry_speed<1.e-4f && entry_spin<1.e-4f;
}

int main(int argc,char **argv) {
    if (argc<2 || argc>3) return 2;
    FILE *file=fopen(argv[1],"rb");
    if (!file || fseek(file,0,SEEK_END)) return 2;
    long n=ftell(file);
    rewind(file);
    void *bytes=n>0 ? malloc((size_t)n):NULL;
    int ok=bytes && fread(bytes,1,(size_t)n,file)==(size_t)n;
    fclose(file);
    nmotion model;
    ok=ok && nmotion_open(&model,bytes,(size_t)n) && run(&model,argc==3 ? argv[2]:NULL);
    free(bytes);
    return ok ? 0:1;
}
