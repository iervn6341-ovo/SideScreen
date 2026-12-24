#include "ShadowProcessing.h"
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdlib.h>

// Original implementation of bilateral spatial/range weighting (Tomasi &
// Manduchi, ICCV 1998), plus a conservative weak-step deblock heuristic.
// No codec-grid assumption: captured/scaled video need not align to 8/16px.
typedef struct {
    const uint8_t *src, *guide;
    uint8_t *dst;
    size_t ss, ds, gs;
    int w, h, ch;
    float *tmp;
    const float *range, *tone;
    float strength;
} Context;
static inline int clampi(int x, int lo, int hi) { return x < lo ? lo : x > hi ? hi : x; }
static inline float sample(Context *c, int x, int y, int k) {
    return c->src[clampi(y,0,c->h-1)*c->ss + clampi(x,0,c->w-1)*c->ch+k];
}
static inline int guide(Context *c, int x, int y) {
    int scale = c->ch == 2 ? 2 : 1;
    int row=clampi(y,0,c->h-1)*scale, col=clampi(x,0,c->w-1)*scale;
    int value=c->guide[row*c->gs+col];
    if(scale==2) {
        // Chroma is shared: protect it if ANY pixel in the 2x2 group is bright.
        for(int dy=0;dy<2;dy++) for(int dx=0;dx<2;dx++) {
            int next=c->guide[(row+dy)*c->gs+col+dx];
            if(next>value) value=next;
        }
    }
    return value;
}
static inline float shadow(int y) {
    if (y <= 16 || y >= 96) return 0;
    float t = fminf(1, (96-y)/64.f);
    return t*t*(3-2*t);
}
// Only weak jumps between flat neighborhoods qualify. Do not remove ramps,
// isolated lines, text, high-contrast edges, or use a fixed block grid.
static inline float stepCorrection(Context *c,int x,int y,int k,int dx,int dy) {
    float p2=sample(c,x-2*dx,y-2*dy,k), p1=sample(c,x-dx,y-dy,k);
    float p=sample(c,x,y,k), q=sample(c,x+dx,y+dy,k);
    float q1=sample(c,x+2*dx,y+2*dy,k), q2=sample(c,x+3*dx,y+3*dy,k);
    float jump=q-p;
    if (fabsf(jump)<2 || fabsf(jump)>6 || fabsf(p-p1)>1 ||
        fabsf(p1-p2)>1 || fabsf(q-q1)>1 || fabsf(q1-q2)>1 ||
        abs(guide(c,x,y)-guide(c,x+dx,y+dy))>6) return 0;
    return jump*0.25f;
}
static void deblock(void *raw, size_t tile) {
    Context *c=raw;
    int start=(int)tile*c->h/4, end=(int)(tile+1)*c->h/4;
    for(int y=start;y<end;y++) for(int x=0;x<c->w;x++) {
        float mask=shadow(guide(c,x,y))*c->strength;
        for(int k=0;k<c->ch;k++) {
            float value=sample(c,x,y,k), delta=0;
            if(mask>0 && x>=3 && x<c->w-3 && y>=3 && y<c->h-3) {
                delta=stepCorrection(c,x,y,k,1,0)+stepCorrection(c,x,y,k,-1,0)
                     +stepCorrection(c,x,y,k,0,1)+stepCorrection(c,x,y,k,0,-1);
            }
            c->tmp[(y*c->w+x)*c->ch+k]=value+fmaxf(-1.5f,fminf(1.5f,delta))*mask;
        }
    }
}
static void bilateralAndLift(void *raw,size_t tile) {
    Context *c=raw;
    int start=(int)tile*c->h/4, end=(int)(tile+1)*c->h/4;
    for(int y=start;y<end;y++) for(int x=0;x<c->w;x++) {
        int gy=guide(c,x,y);
        float mask=shadow(gy)*c->strength;
        for(int k=0;k<c->ch;k++) {
            float original=sample(c,x,y,k), center=c->tmp[(y*c->w+x)*c->ch+k];
            float value=original;
            if(mask>0) {
                float sum=center*4, weights=4;
                for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
                    if(!dx && !dy) continue;
                    int nx=clampi(x+dx,0,c->w-1), ny=clampi(y+dy,0,c->h-1);
                    float n=c->tmp[(ny*c->w+nx)*c->ch+k];
                    int diff=clampi((int)(fabsf(n-center)+0.5f),0,255);
                    float weight=c->range[diff]*(dx && dy ? 1.f:2.f);
                    if(c->ch==2) weight*=c->range[abs(guide(c,nx,ny)-gy)];
                    sum+=n*weight; weights+=weight;
                }
                // Blend, rather than replace detail. Bound the total change,
                // including deblocking, to two input code values.
                value=original+mask*fmaxf(-2,fminf(2,sum/weights-original));
            }
            if(c->ch==1) {
                float position=fmaxf(0,fminf(4095,value*16));
                int i=(int)position;
                value=c->tone[i]+(c->tone[i<4095?i+1:i]-c->tone[i])*(position-i);
            }
            c->dst[y*c->ds+x*c->ch+k]=(uint8_t)clampi((int)lrintf(value),0,255);
        }
    }
}
void SSRestoreShadows(const uint8_t *src,size_t ss,uint8_t *dst,size_t ds,
    int w,int h,int ch,const uint8_t *guide,size_t gs,float *scratch,
    const float *range,const float *tone,float strength) {
    Context c={src,guide,dst,ss,ds,gs,w,h,ch,scratch,range,tone,strength};
    // Four bounded row tiles; synchronous join, no frame queue or history.
    dispatch_queue_t q=dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0);
    dispatch_apply_f(4,q,&c,deblock);
    dispatch_apply_f(4,q,&c,bilateralAndLift);
}
