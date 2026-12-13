/* Use the incoming NHOF from a host or the CLI. Replay on a level Y=0 floor.
   Usage: ./recovery model.nmotion Input.nhof Frames.nhof */
#include "nmotion_recovery.h"
#include <stdio.h>
#include <stdlib.h>

static int draw(FILE *file,const nmotion_handoff *visible) {
    unsigned char packet[NMOTION_HANDOFF_MAX_BYTES];
    size_t length=nmotion_handoff_encode(visible,packet,sizeof packet);
    return length && fwrite(packet,1,length,file)==length;
}

static int play(const nmotion *m,const nmotion_handoff *incoming,FILE *file) {
    nmotion_recovery s;
    if (!nmotion_controller_recover(m,incoming,0,18,&s) || !draw(file,&s.visible)) return 0;
    printf("Get-up range %u, row %u. Normal control after %.6f seconds.\n",
           s.range,s.match,(s.end-s.match+1)/60.0);
    /* Supply the current 27-D steering request here. This example holds the
       training mean. The host owns continued world travel and foot flags. */
    float query[27];
    for (int k=0;k<27;k++) query[k]=nmotion_f32(m->center+4*k);
    while (s.normal_ticks<30) {
        int result=nmotion_recovery_tick(m,&s,query,.9f,10,2.5f,0);
        if (!result || !draw(file,&s.visible)) return 0;
    }
    return s.actor.initialized && s.row==s.end;
}

int main(int argc,char **argv) {
    if (argc!=4) return 2;
    FILE *file=fopen(argv[1],"rb");
    if (!file || fseek(file,0,SEEK_END)) return 2;
    long len=ftell(file);
    if (len<32 || len>256L*1024*1024) return 2;
    rewind(file);
    unsigned char *data=(unsigned char *)malloc((size_t)len);
    int ok=data && fread(data,1,(size_t)len,file)==(size_t)len;
    fclose(file);
    nmotion m;
    ok=ok && nmotion_open(&m,data,(size_t)len);
    if (ok && !m.recovery.frames) { fprintf(stderr,"%s\n",nmotion_recovery_status(&m)); ok=0; }
    if (ok && (file=fopen(argv[2],"rb"))!=NULL) {
        unsigned char bytes[NMOTION_HANDOFF_MAX_BYTES+1];
        size_t n=fread(bytes,1,sizeof bytes,file);
        nmotion_handoff input;
        ok=!ferror(file) && nmotion_handoff_decode(&input,bytes,n);
        fclose(file);
        if (ok && (file=fopen(argv[3],"wbx"))!=NULL) {
            ok=play(&m,&input,file);
            if (fclose(file)) ok=0;
        } else ok=0;
    } else ok=0;
    free(data);
    return ok ? 0:1;
}
