#include "nmotion_controller.h"
#include <stdio.h>
#include <stdlib.h>
/* Pass any file exported by the CLI. A zero standardized query represents the mean pose. */
int main(int argc,char **argv) {
    if (argc!=2) return 2;
    FILE *f=fopen(argv[1],"rb");
    if (!f || fseek(f,0,SEEK_END)) return 2;
    long n=ftell(f); rewind(f);
    if (n<=0) return 2;
    void *data=malloc((size_t)n);
    if (!data || fread(data,1,(size_t)n,f)!=(size_t)n) return 2;
    fclose(f);
    nmotion m;
    if (!nmotion_open(&m,data,(size_t)n)) { free(data); return 1; }
    float query[27]={0}, pose[7*NMOTION_MAX_JOINTS];
    int ok=m.learned ? nmotion_predict(&m,query,1,pose) : nmotion_nearest(&m,query,1,pose,NULL)>=0;
    if (ok) printf("%u joints, hip height %.4f m\n",m.joints,pose[1]);
    nmotion_controller actor;
    nmotion_reset(&actor);
    for (unsigned i=0;i<27;i++) query[i]=nmotion_f32(m.center+4*i);
    for (unsigned frame=0;ok && frame<120;frame++) {
        ok=nmotion_tick(&m,&actor,query,0.9f,10,2.5f);
        if (ok) for (unsigned i=0;i<m.joints;i++) {
            const float *q=actor.pose+7*i+3;
            float norm=q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3];
            if (fabsf(norm-1)>1.e-5f) ok=0;
        }
    }
    free(data); return ok ? 0:1;
}
