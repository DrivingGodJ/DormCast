#include "include/shim.h"

int dormcast_opus_encoder_ctl_int(OpusEncoder *st, int request, opus_int32 value) {
    return opus_encoder_ctl(st, request, value);
}

int dormcast_opus_encoder_ctl_get_int(OpusEncoder *st, int request, opus_int32 *value) {
    return opus_encoder_ctl(st, request, value);
}

int dormcast_opus_decoder_ctl_int(OpusDecoder *st, int request, opus_int32 value) {
    return opus_decoder_ctl(st, request, value);
}

int dormcast_opus_decoder_ctl_get_int(OpusDecoder *st, int request, opus_int32 *value) {
    return opus_decoder_ctl(st, request, value);
}
