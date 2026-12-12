#include "ArrifyDSP.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define CHANNELS 8
#define BANDS 5
#define PRESETS 5
typedef struct { double b0,b1,b2,a1,a2; } Coefficient;
struct ArrifyDSP {
    _Atomic(unsigned) requestedPreset;
    _Atomic(float) requestedGain;
    Coefficient presets[PRESETS][BANDS];
    double z1[CHANNELS][BANDS],z2[CHANNELS][BANDS];
    float gain[CHANNELS],targetGain,step;
    unsigned preset,channels;
};
static const double frequencies[BANDS]={60,250,1000,4000,12000};
static const double gains[PRESETS][BANDS]={
    {0,0,0,0,0}, {6,4,0,0,0}, {-3,0,4,3,-2}, {0,0,0,4,6}, {4,2,0,-1,-2}
};
static const float preamps[PRESETS]={1.0f,0.4466836f,0.5623413f,0.4466836f,0.5623413f};
ArrifyDSP *ArrifyDSPCreate(void) {
    ArrifyDSP *s=calloc(1,sizeof(*s)); if(!s)return NULL;
    atomic_init(&s->requestedPreset,0);atomic_init(&s->requestedGain,1.0f);
    if(!atomic_is_lock_free(&s->requestedPreset)||!atomic_is_lock_free(&s->requestedGain)){free(s);return NULL;}
    s->targetGain=1.0f;for(unsigned c=0;c<CHANNELS;c++)s->gain[c]=1.0f;
    return s;
}
void ArrifyDSPDestroy(ArrifyDSP *s){free(s);}
void ArrifyDSPReset(ArrifyDSP *s) {
    if(!s)return;memset(s->z1,0,sizeof(s->z1));memset(s->z2,0,sizeof(s->z2));
}
void ArrifyDSPPrepare(ArrifyDSP *s,double rate,unsigned channels) {
    if(!s)return;s->channels=0;
    if(!isfinite(rate)||rate<8000||rate>384000||channels<1||channels>CHANNELS)return;
    s->channels=channels;s->step=(float)(1.0/(rate*0.02));
    for(unsigned p=0;p<PRESETS;p++)for(unsigned b=0;b<BANDS;b++){
        double a=pow(10.0,gains[p][b]/40.0),f=fmin(frequencies[b],rate*0.45);
        double w=6.2831853071795864769*f/rate,alpha=sin(w)/(2.0*0.7071067811865476),den=1.0+alpha/a;
        s->presets[p][b]=(Coefficient){(1.0+alpha*a)/den,-2.0*cos(w)/den,(1.0-alpha*a)/den,-2.0*cos(w)/den,(1.0-alpha/a)/den};
    }
    ArrifyDSPReset(s);
}
void ArrifyDSPConfigure(ArrifyDSP *s,unsigned preset,float db) {
    if(!s)return;if(preset>=PRESETS)preset=0;
    if(!isfinite(db))db=0;db=fmaxf(-60.0f,fminf(12.0f,db));
    atomic_store_explicit(&s->requestedGain,powf(10.0f,db/20.0f),memory_order_relaxed);
    atomic_store_explicit(&s->requestedPreset,preset,memory_order_release);
}
void ArrifyDSPBeginBlock(ArrifyDSP *s) {
    if(!s)return;
    unsigned p=atomic_load_explicit(&s->requestedPreset,memory_order_acquire);
    if(p>=PRESETS)p=0;
    if(p!=s->preset){s->preset=p;ArrifyDSPReset(s);}
    s->targetGain=atomic_load_explicit(&s->requestedGain,memory_order_relaxed)*preamps[p];
}
void ArrifyDSPProcess(ArrifyDSP *s,float *samples,size_t frames,unsigned channels,unsigned offset) {
    if(!s||!samples||frames>1048576||channels<1||channels>CHANNELS||offset>=s->channels||channels>s->channels-offset)return;
    for(size_t f=0;f<frames;f++)for(unsigned c=0;c<channels;c++){
        unsigned ch=c+offset;size_t i=f*channels+c;double x=samples[i];
        if(!isfinite(x)){x=0;for(unsigned b=0;b<BANDS;b++)s->z1[ch][b]=s->z2[ch][b]=0;}
        if(s->preset)for(unsigned b=0;b<BANDS;b++){
            Coefficient k=s->presets[s->preset][b];double y=k.b0*x+s->z1[ch][b];
            s->z1[ch][b]=k.b1*x-k.a1*y+s->z2[ch][b];s->z2[ch][b]=k.b2*x-k.a2*y;x=y;
        }
        s->gain[ch]+=(s->targetGain-s->gain[ch])*s->step;x*=s->gain[ch];
        samples[i]=(float)(isfinite(x)?fmax(-1.0,fmin(1.0,x)):0.0);
    }
}
