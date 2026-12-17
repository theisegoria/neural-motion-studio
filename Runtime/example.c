#include "nmotion_controller.h"
#include "nmotion_clock.h"
#include <stdio.h>
#include <stdlib.h>
/* Optional companions: controller.nmotion Guide.nmguide Steps.nmclock */
int main(int argc,char **argv) {
    if (argc<2 || argc>4) return 2;
    FILE *f=fopen(argv[1],"rb");
    if (!f || fseek(f,0,SEEK_END)) return 2;
    long n=ftell(f); rewind(f);
    if (n<=0) return 2;
    void *data=malloc((size_t)n);
    if (!data || fread(data,1,(size_t)n,f)!=(size_t)n) return 2;
    fclose(f);
    nmotion m;
    if (!nmotion_open(&m,data,(size_t)n)) { free(data); return 1; }
    nmotion_stance_guide guide;
    nmotion_clock clock;
    void *timing=NULL;
    size_t length=0;
    if (argc>=3) {
        unsigned char bytes[NMOTION_STANCE_BYTES];
        FILE *g=fopen(argv[2],"rb");
        if (!g) { free(data); return 2; }
        int read=fread(bytes,1,sizeof bytes,g)==sizeof bytes && fgetc(g)==EOF && !ferror(g);
        fclose(g);
        if (!read || !nmotion_stance_open(&guide,&m,bytes,sizeof bytes)) { free(data); return 1; }
        if (argc==4) {
            FILE *schedule=fopen(argv[3],"rb");
            if (!schedule) { free(data); return 2; }
            long size=fseek(schedule,0,SEEK_END)==0 ? ftell(schedule) : -1;
            rewind(schedule);
            if (size>=48 && size<=48+32*72000) {
                length=(size_t)size;
                timing=malloc(length);
            }
            int valid=timing && fread(timing,1,length,schedule)==length &&
                nmotion_clock_open(&clock,&m,timing,length) &&
                nmotion_clock_matches(&clock,bytes,sizeof bytes);
            fclose(schedule);
            if (!valid) { free(timing); free(data); return 1; }
        }
    }
    float query[27]={0}, pose[7*NMOTION_MAX_JOINTS];
    int ok=m.learned ? nmotion_predict(&m,query,1,pose) : nmotion_nearest(&m,query,1,pose,NULL)>=0;
    if (ok) printf("%u joints, hip height %.4f m\n",m.joints,pose[1]);
    nmotion_controller actor;
    nmotion_reset(&actor);
    unsigned guided=0;
    unsigned requests=timing ? m.frames : 120;
    unsigned segment=0;
    for (unsigned frame=0;ok && frame<requests;frame++) {
        /* A game supplies the current body, desired path and gait clock.
           Here the fallback body/path are the raw training means. */
        for (unsigned i=0;i<27;i++) query[i]=nmotion_f32(m.center+4*i);
        if (argc>=3) {
            int status;
            if (timing) {
                /* A clip cut changes the actor. Its two stance ages can
                   still be nonzero on the first retained frame. */
                if (frame==clock.ends[segment]) {
                    nmotion_reset(&actor);
                    ++segment;
                }
                nmotion_support_time step;
                if (!nmotion_clock_at(&clock,timing,length,frame,&step)) { ok=0; break; }
                status=nmotion_clock_guide(&guide,query,&step);
            } else {
                unsigned mask=1u<<((frame/24)%2);
                status=nmotion_stance_query(&guide,query,mask,frame%24,24);
            }
            if (!status) { ok=0; break; }
            if (status==1) guided++;
        }
        ok=nmotion_tick(&m,&actor,query,0.9f,10,2.5f);
        if (ok) for (unsigned i=0;i<m.joints;i++) {
            const float *q=actor.pose+7*i+3;
            float norm=q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3];
            if (fabsf(norm-1)>1.e-5f) ok=0;
        }
    }
    if (argc>=3 && ok) printf("Guided %u of %u requests.\n",guided,requests);
    free(timing); free(data); return ok ? 0:1;
}
