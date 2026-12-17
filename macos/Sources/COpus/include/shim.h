#ifndef DORMCAST_COPUS_SHIM_H
#define DORMCAST_COPUS_SHIM_H

#include "opus/opus.h"

int dormcast_opus_encoder_ctl_int(OpusEncoder *st, int request, opus_int32 value);
int dormcast_opus_encoder_ctl_get_int(OpusEncoder *st, int request, opus_int32 *value);
int dormcast_opus_decoder_ctl_int(OpusDecoder *st, int request, opus_int32 value);
int dormcast_opus_decoder_ctl_get_int(OpusDecoder *st, int request, opus_int32 *value);

#endif
