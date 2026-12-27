#ifndef CHINWAGGLE_OPUS_ENCODING_H
#define CHINWAGGLE_OPUS_ENCODING_H

#include <opus.h>

/// Swift cannot call `opus_encoder_ctl`, because the number of its arguments is not fixed.
int chinwaggle_opus_set_bitrate(OpusEncoder *encoder, opus_int32 bits_per_second);

#endif
