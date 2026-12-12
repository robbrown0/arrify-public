#ifndef ARRIFY_DSP_H
#define ARRIFY_DSP_H
#include <stdint.h>
#include <stddef.h>
typedef struct ArrifyDSP ArrifyDSP;
ArrifyDSP *ArrifyDSPCreate(void);
void ArrifyDSPDestroy(ArrifyDSP *state);
void ArrifyDSPPrepare(ArrifyDSP *state, double sampleRate, unsigned channels);
void ArrifyDSPReset(ArrifyDSP *state);
void ArrifyDSPConfigure(ArrifyDSP *state, unsigned preset, float gainDB);
void ArrifyDSPBeginBlock(ArrifyDSP *state);
void ArrifyDSPProcess(ArrifyDSP *state, float *samples, size_t frames, unsigned channels, unsigned channelOffset);
#endif
