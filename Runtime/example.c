#include "nmotion_runtime.h"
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
    free(data); return ok ? 0:1;
}
