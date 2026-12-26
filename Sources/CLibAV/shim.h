#pragma once
#include <errno.h>
#include <math.h>
#include <string.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>
#include <libavutil/avutil.h>
#include <libavutil/display.h>
#include <libavutil/imgutils.h>
#include <libavutil/error.h>
#include <libavutil/dict.h>
#include <libavutil/hwcontext.h>

// Swift cannot import function-like C macros such as AVERROR(EAGAIN), AVERROR_EOF, or AV_NOPTS_VALUE.
static inline int lumina_av_err_eagain(void) {
    return AVERROR(EAGAIN);
}

static inline int lumina_av_err_eof(void) {
    return AVERROR_EOF;
}

static inline int lumina_av_err_exit(void) {
    return AVERROR_EXIT;
}

static inline int64_t lumina_av_nopts(void) {
    return AV_NOPTS_VALUE;
}

static inline int lumina_av_time_base(void) {
    return AV_TIME_BASE;
}

/// Returns clockwise rotation degrees (0, 90, 180, or 270) required to display the video frame upright.
static inline int lumina_av_rotation_degrees(const AVStream *st, const AVFrame *frame) {
    const uint8_t *rawMatrix = NULL;
    if (frame != NULL) {
        const AVFrameSideData *fsd = av_frame_get_side_data(frame, AV_FRAME_DATA_DISPLAYMATRIX);
        if (fsd != NULL && fsd->data != NULL && fsd->size >= (size_t)(9 * sizeof(int32_t))) {
            rawMatrix = fsd->data;
        }
    }
    if (rawMatrix == NULL && st != NULL && st->codecpar != NULL && st->codecpar->coded_side_data != NULL) {
        const AVPacketSideData *psd = av_packet_side_data_get(
            st->codecpar->coded_side_data,
            st->codecpar->nb_coded_side_data,
            AV_PKT_DATA_DISPLAYMATRIX
        );
        if (psd != NULL && psd->data != NULL && psd->size >= (size_t)(9 * sizeof(int32_t))) {
            rawMatrix = psd->data;
        }
    }
    if (rawMatrix == NULL) {
        return 0;
    }
    int32_t matrix[9];
    memcpy(matrix, rawMatrix, sizeof(matrix));
    double ccw = av_display_rotation_get(matrix);
    if (!isfinite(ccw)) {
        return 0;
    }
    int cw = (((int)llround(-ccw)) % 360 + 360) % 360;
    return ((cw + 45) / 90 * 90) % 360;
}

/// Returns 1 if the stream or decoded frame advertises Dolby Vision configuration/metadata side data.
static inline int lumina_av_has_dovi(const AVStream *st, const AVFrame *frame) {
    if (frame != NULL && av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA) != NULL) {
        return 1;
    }
    if (st != NULL && st->codecpar != NULL && st->codecpar->coded_side_data != NULL) {
        if (av_packet_side_data_get(
                st->codecpar->coded_side_data,
                st->codecpar->nb_coded_side_data,
                AV_PKT_DATA_DOVI_CONF
            ) != NULL) {
            return 1;
        }
    }
    return 0;
}

/// Prefers Apple Silicon VideoToolbox hardware pixel format when offered by libavcodec,
/// seamlessly falling back to the decoder's default software pixel format otherwise.
static inline enum AVPixelFormat lumina_av_get_vt_format(struct AVCodecContext *ctx, const enum AVPixelFormat *pix_fmts) {
    (void)ctx;
    for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
            return *p;
        }
    }
    return pix_fmts[0];
}
