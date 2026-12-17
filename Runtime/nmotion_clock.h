/* Neural Motion Studio. Apache-2.0.
   NMSC v1. Optional seekable foot-contact timing for an NMOT selection.
   Use immutable bytes. Open once, then pass those same bytes to each lookup.
   No playback cursor, mutable global storage or allocation is required. */
#ifndef NMOTION_CLOCK_H
#define NMOTION_CLOCK_H
#include "nmotion_stance.h"

typedef struct nmotion_clock {
    uint32_t frames, left_count, right_count, segments, ends[64];
    uint64_t metadata_hash, contact_hash;
} nmotion_clock;

typedef struct nmotion_foot_time {
    /* During contact: age and ticks include the original source timing.
       Before the next touchdown: age is zero, until is positive.
       No more touchdowns in this segment: all three fields are zero. */
    uint32_t age, ticks, until;
} nmotion_foot_time;

typedef struct nmotion_support_time {
    uint32_t mask;
    nmotion_foot_time left, right;
} nmotion_support_time;

static inline int nmotion_clock_open(nmotion_clock *out,const nmotion *model,
                                      const void *data,size_t length) {
    const unsigned char *p=(const unsigned char *)data;
    if (!out || !p || !model || !model->parents || !model->scale ||
        !model->segments || model->segments>64 || (!model->learned && !model->records) ||
        length<48 || memcmp(p,"NMSC",4) || nmotion_u32(p+4)!=1 ||
        nmotion_u32(p+8)!=model->joints || nmotion_u32(p+12)!=model->frames) return 0;
    nmotion_clock c;
    memset(&c,0,sizeof c);
    c.frames=model->frames;
    c.left_count=nmotion_u32(p+16);
    c.right_count=nmotion_u32(p+20);
    if (c.left_count>c.frames || c.right_count>c.frames ||
        length!=48u+16u*(c.left_count+c.right_count)) return 0;
    uint64_t hash;
    memcpy(&c.metadata_hash,p+24,8);
    memcpy(&c.contact_hash,p+32,8);
    memcpy(&hash,p+length-8,8);
    if (nmotion_stance_hash(p,length-8)!=hash ||
        nmotion_stance_hash(model->parents,(size_t)(model->scale+108-model->parents))!=c.metadata_hash) return 0;
    c.segments=model->segments;
    for (unsigned i=0;i<c.segments;i++)
        c.ends[i]=model->ends ? nmotion_u32(model->ends+4*i) : c.frames;
    /* Each record covers a maximal contact interval within one segment.
       Only an interval meeting a cut can carry additional source timing. */
    const unsigned char *records=p+40;
    for (unsigned side=0;side<2;side++) {
        uint32_t previous=0, segment=0;
        uint32_t count=side ? c.right_count : c.left_count;
        for (uint32_t i=0;i<count;i++,records+=16) {
            uint32_t a=nmotion_u32(records), b=nmotion_u32(records+4);
            uint32_t age=nmotion_u32(records+8), ticks=nmotion_u32(records+12);
            if (a<previous || b<=a || b>c.frames || ticks>72000 ||
                age>=ticks || b-a>ticks-age) return 0;
            while (segment<c.segments && a>=c.ends[segment]) segment++;
            if (segment==c.segments || b>c.ends[segment]) return 0;
            uint32_t first=segment ? c.ends[segment-1] : 0;
            if (a!=first && (age || a==previous)) return 0;
            if (b!=c.ends[segment] && ticks-age!=b-a) return 0;
            previous=b;
        }
    }
    /* Check every row against the exported mask. Database NMOT files also
       store the mask directly. Learned files require the guide for that check. */
    uint64_t masks=UINT64_C(14695981039346656037);
    uint32_t cursor[2]={0,c.left_count}, limits[2]={c.left_count,c.left_count+c.right_count};
    for (uint32_t f=0;f<c.frames;f++) {
        unsigned mask=0;
        for (unsigned side=0;side<2;side++) {
            if (cursor[side]>=limits[side]) continue;
            const unsigned char *r=p+40+16*cursor[side];
            if (f>=nmotion_u32(r)) mask|=1u<<side;
            if (f+1==nmotion_u32(r+4)) ++cursor[side];
        }
        if (!model->learned) {
            const unsigned char *row=model->records+f*4*(29+7*model->joints)+108;
            if (nmotion_f32(row)!=(float)(mask&1) || nmotion_f32(row+4)!=(float)(mask>>1)) return 0;
        }
        masks=(masks^mask)*UINT64_C(1099511628211);
    }
    if (masks!=c.contact_hash) return 0;
    *out=c;
    return 1;
}

/* Use after nmotion_stance_open. A learned controller contains no contact
   labels, so verify that both companions came from the same marked selection. */
static inline int nmotion_clock_matches(const nmotion_clock *clock,const void *guide,size_t length) {
    const unsigned char *p=(const unsigned char *)guide;
    uint64_t metadata, contacts, checksum;
    if (!clock || !p || length!=NMOTION_STANCE_BYTES || memcmp(p,"NMSG",4) ||
        nmotion_u32(p+4)!=1 || nmotion_u32(p+12)!=clock->frames) return 0;
    memcpy(&metadata,p+24,8); memcpy(&contacts,p+32,8); memcpy(&checksum,p+length-8,8);
    return metadata==clock->metadata_hash && contacts==clock->contact_hash &&
           checksum==nmotion_stance_hash(p,length-8);
}

/* Binary search both tracks. Never forecast across a source or tag cut. */
static inline int nmotion_clock_at(const nmotion_clock *clock,const void *data,size_t length,
                                   uint32_t frame,nmotion_support_time *out) {
    const unsigned char *p=(const unsigned char *)data;
    if (!clock || !p || !out || frame>=clock->frames || clock->frames>72000 ||
        clock->segments<1 || clock->segments>64 || clock->left_count>clock->frames ||
        clock->right_count>clock->frames || length!=48u+16u*(clock->left_count+clock->right_count)) return 0;
    uint32_t segment=0;
    while (segment<clock->segments && frame>=clock->ends[segment]) segment++;
    if (segment==clock->segments) return 0;
    nmotion_support_time result;
    memset(&result,0,sizeof result);
    for (unsigned side=0;side<2;side++) {
        uint32_t lo=side ? clock->left_count : 0;
        const uint32_t stop=lo+(side ? clock->right_count : clock->left_count);
        uint32_t hi=stop;
        while (lo<hi) {
            uint32_t mid=lo+(hi-lo)/2;
            if (nmotion_u32(p+44+16*mid)<=frame) lo=mid+1;
            else hi=mid;
        }
        if (lo==stop) continue;
        const unsigned char *r=p+40+16*lo;
        uint32_t first=nmotion_u32(r);
        if (first>=clock->ends[segment]) continue;
        nmotion_foot_time *foot=side ? &result.right : &result.left;
        foot->ticks=nmotion_u32(r+12);
        if (frame<first) foot->until=first-frame;
        else {
            result.mask|=1u<<side;
            foot->age=nmotion_u32(r+8)+(frame-first);
        }
    }
    *out=result;
    return 1;
}

static inline int nmotion_clock_guide(const nmotion_stance_guide *guide,float query[27],
                                      const nmotion_support_time *time) {
    if (!time || time->mask>3) return 0;
    nmotion_foot_time foot=time->mask==2 ? time->right : time->left;
    /* A long stationary hold has no fitted guide. Keep the incoming body. */
    unsigned active=foot.ticks>3600 ? 0 : time->mask;
    return nmotion_stance_query(guide,query,active,foot.age,foot.ticks);
}
#endif
