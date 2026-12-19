#include "brighton_host_video.h"

#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define COBJMACROS
#include <windows.h>
#include <mfapi.h>
#include <mftransform.h>
#include <mferror.h>
#include <wmcodecdsp.h>
#include <codecapi.h>

struct brighton_h264_encoder {
    IMFTransform *mft;
    ICodecAPI *codec;
    MFT_OUTPUT_STREAM_INFO stream_info;
    uint8_t *output;
    uint8_t *input;
    int width, height, stride;
    int frames_per_second;
    int com_initialized;
    int mf_started;
    int frame;
    int64_t last_time;
};

static void close_encoder(brighton_h264_encoder *encoder) {
    if (!encoder) return;
    if (encoder->codec) ICodecAPI_Release(encoder->codec);
    if (encoder->mft) IMFTransform_Release(encoder->mft);
    free(encoder->output);
    free(encoder->input);
    if (encoder->mf_started) MFShutdown();
    if (encoder->com_initialized) CoUninitialize();
    free(encoder);
}

brighton_h264_encoder *brighton_h264_create(int width, int height, int frames_per_second, int bit_rate) {
    if (width < 16 || height < 16 || (width & 1) || (height & 1) || frames_per_second < 1 || frames_per_second > 120 ||
        bit_rate < 10000) return NULL;
    brighton_h264_encoder *encoder = calloc(1, sizeof(*encoder));
    if (!encoder) return NULL;
    encoder->width = width;
    encoder->height = height;
    encoder->stride = width;
    encoder->frames_per_second = frames_per_second;
    if (FAILED(CoInitializeEx(NULL, COINIT_MULTITHREADED))) goto fail;
    encoder->com_initialized = 1;
    if (FAILED(MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET))) goto fail;
    encoder->mf_started = 1;
    if (FAILED(CoCreateInstance(&CLSID_CMSH264EncoderMFT, NULL, CLSCTX_INPROC_SERVER, &IID_IMFTransform,
                                (void **)&encoder->mft))) goto fail;
    if (SUCCEEDED(IMFTransform_QueryInterface(encoder->mft, &IID_ICodecAPI, (void **)&encoder->codec))) {
        VARIANT value;
        VariantInit(&value);
        value.vt = VT_BOOL;
        value.boolVal = VARIANT_TRUE;
        ICodecAPI_SetValue(encoder->codec, &CODECAPI_AVLowLatencyMode, &value);
        VariantInit(&value);
        value.vt = VT_UI4;
        value.ulVal = (ULONG)frames_per_second;
        ICodecAPI_SetValue(encoder->codec, &CODECAPI_AVEncMPVGOPSize, &value);
        value.vt = VT_UI4;
        value.ulVal = 0;
        ICodecAPI_SetValue(encoder->codec, &CODECAPI_AVEncMPVDefaultBPictureCount, &value);
    }
    for (int output = 1; output >= 0; --output) {
        IMFMediaType *type = NULL;
        if (FAILED(MFCreateMediaType(&type))) goto fail;
        HRESULT result = IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
        if (SUCCEEDED(result)) result = IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, output ? &MFVideoFormat_H264 : &MFVideoFormat_NV12);
        if (SUCCEEDED(result)) result = IMFMediaType_SetUINT64(type, &MF_MT_FRAME_SIZE, ((uint64_t)width << 32) | (uint32_t)height);
        if (SUCCEEDED(result)) result = IMFMediaType_SetUINT64(type, &MF_MT_FRAME_RATE, ((uint64_t)frames_per_second << 32) | 1);
        if (SUCCEEDED(result)) result = IMFMediaType_SetUINT64(type, &MF_MT_PIXEL_ASPECT_RATIO, (1ULL << 32) | 1);
        if (SUCCEEDED(result)) result = IMFMediaType_SetUINT32(type, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        if (output && SUCCEEDED(result)) {
            if (SUCCEEDED(result)) result = IMFMediaType_SetUINT32(type, &MF_MT_AVG_BITRATE, (UINT32)bit_rate);
            if (SUCCEEDED(result)) result = IMFMediaType_SetUINT32(type, &MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base);
            if (SUCCEEDED(result)) result = IMFTransform_SetOutputType(encoder->mft, 0, type, 0);
        } else if (SUCCEEDED(result)) {
            result = IMFTransform_SetInputType(encoder->mft, 0, type, 0);
        }
        IMFMediaType_Release(type);
        if (FAILED(result)) goto fail;
    }
    if (FAILED(IMFTransform_ProcessMessage(encoder->mft, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)) ||
        FAILED(IMFTransform_ProcessMessage(encoder->mft, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0))) goto fail;
    if (FAILED(IMFTransform_GetOutputStreamInfo(encoder->mft, 0, &encoder->stream_info))) goto fail;
    if (encoder->stream_info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) {
        /* We still provide a sample; providers accept their own buffer if required. */
    }
    size_t outputSize = encoder->stream_info.cbSize ? encoder->stream_info.cbSize : (size_t)width * height * 3 / 2;
    if (outputSize < 64 * 1024) outputSize = 64 * 1024;
    encoder->output = malloc(outputSize + 64);
    encoder->input = malloc((size_t)width * height * 3 / 2 + 64);
    if (!encoder->output || !encoder->input) goto fail;
    return encoder;
fail:
    close_encoder(encoder);
    return NULL;
}

void brighton_h264_destroy(brighton_h264_encoder *encoder) {
    if (!encoder) return;
    if (encoder->mft) IMFTransform_ProcessMessage(encoder->mft, MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
    close_encoder(encoder);
}

static void set_force_key(ICodecAPI *codec) {
    if (!codec) return;
    VARIANT value;
    VariantInit(&value);
    value.vt = VT_UI4;
    value.ulVal = 1;
    ICodecAPI_SetValue(codec, &CODECAPI_AVEncVideoForceKeyFrame, &value);
}

static void convert_bgra_to_nv12(const uint8_t *source, int source_stride, int width, int height, uint8_t *destination) {
    uint8_t *luma = destination;
    uint8_t *chroma = destination + (size_t)width * height;
    for (int y = 0; y < height; y += 2) {
        const uint8_t *row0 = source + (size_t)y * source_stride;
        const uint8_t *row1 = source + (size_t)(y + 1 < height ? y + 1 : y) * source_stride;
        uint8_t *outY0 = luma + (size_t)y * width;
        uint8_t *outY1 = luma + (size_t)(y + 1 < height ? y + 1 : y) * width;
        uint8_t *outUV = chroma + (size_t)(y / 2) * width;
        for (int x = 0; x < width; x += 2) {
            int x1 = x + 1 < width ? x + 1 : x;
            const uint8_t *p00 = row0 + x * 4, *p01 = row0 + x1 * 4;
            const uint8_t *p10 = row1 + x * 4, *p11 = row1 + x1 * 4;
            int b00 = p00[0], g00 = p00[1], r00 = p00[2];
            int b01 = p01[0], g01 = p01[1], r01 = p01[2];
            int b10 = p10[0], g10 = p10[1], r10 = p10[2];
            int b11 = p11[0], g11 = p11[1], r11 = p11[2];
            int y00 = (47 * r00 + 157 * g00 + 16 * b00 + 128) >> 8;
            int y01 = (47 * r01 + 157 * g01 + 16 * b01 + 128) >> 8;
            int y10 = (47 * r10 + 157 * g10 + 16 * b10 + 128) >> 8;
            int y11 = (47 * r11 + 157 * g11 + 16 * b11 + 128) >> 8;
            outY0[x] = (uint8_t)(16 + ((y00 * 219 + 127) / 255));
            outY0[x1] = (uint8_t)(16 + ((y01 * 219 + 127) / 255));
            outY1[x] = (uint8_t)(16 + ((y10 * 219 + 127) / 255));
            outY1[x1] = (uint8_t)(16 + ((y11 * 219 + 127) / 255));
            int r = (r00 + r01 + r10 + r11 + 2) >> 2;
            int g = (g00 + g01 + g10 + g11 + 2) >> 2;
            int b = (b00 + b01 + b10 + b11 + 2) >> 2;
            int u = ((-29 * r - 150 * g + 179 * b + 128) >> 8) + 128;
            int v = ((179 * r - 168 * g - 11 * b + 128) >> 8) + 128;
            if (u < 0) u = 0; if (u > 255) u = 255;
            if (v < 0) v = 0; if (v > 255) v = 255;
            outUV[x] = (uint8_t)u;
            outUV[x1] = (uint8_t)v;
        }
    }
}

int brighton_h264_encode(brighton_h264_encoder *encoder, const uint8_t *plane0, const uint8_t *plane1,
    int stride0, int stride1, int format, int width, int height, int64_t timestamp_us, int force_key,
    const uint8_t **packet, size_t *packet_size, int *keyframe) {
    if (!encoder || !packet || !packet_size || !keyframe || width != encoder->width || height != encoder->height ||
        !plane0) return -1;
    *packet = NULL;
    *packet_size = 0;
    *keyframe = 0;
    size_t frameBytes = (size_t)width * height * 3 / 2;
    if (format == BRIGHTON_VIDEO_NV12) {
        if (!plane1 || stride0 < width || stride1 < width) return -2;
        for (int y = 0; y < height; ++y) memcpy(encoder->input + (size_t)y * width, plane0 + (size_t)y * stride0, width);
        for (int y = 0; y < height / 2; ++y)
            memcpy(encoder->input + (size_t)width * height + (size_t)y * width, plane1 + (size_t)y * stride1, width);
    } else if (format == BRIGHTON_VIDEO_BGRA) {
        if (stride0 < width * 4) return -2;
        convert_bgra_to_nv12(plane0, stride0, width, height, encoder->input);
    } else return -2;
    if (force_key) set_force_key(encoder->codec);
    int64_t time100ns = timestamp_us * 10;
    if (time100ns < encoder->last_time) time100ns = encoder->last_time;
    encoder->last_time = time100ns;
    IMFSample *input_sample = NULL;
    IMFMediaBuffer *input_buffer = NULL;
    HRESULT result = MFCreateMemoryBuffer((DWORD)frameBytes, &input_buffer);
    if (SUCCEEDED(result)) {
        BYTE *locked = NULL;
        DWORD maxLength = 0;
        result = IMFMediaBuffer_Lock(input_buffer, &locked, &maxLength, NULL);
        if (SUCCEEDED(result)) {
            memcpy(locked, encoder->input, frameBytes);
            IMFMediaBuffer_Unlock(input_buffer);
            result = IMFMediaBuffer_SetCurrentLength(input_buffer, (DWORD)frameBytes);
        }
    }
    if (SUCCEEDED(result)) result = MFCreateSample(&input_sample);
    if (SUCCEEDED(result)) result = IMFSample_AddBuffer(input_sample, input_buffer);
    if (SUCCEEDED(result)) result = IMFSample_SetSampleTime(input_sample, time100ns);
    if (SUCCEEDED(result)) result = IMFSample_SetSampleDuration(input_sample, 10000000 / encoder->frames_per_second);
    if (SUCCEEDED(result)) result = IMFTransform_ProcessInput(encoder->mft, 0, input_sample, 0);
    if (input_sample) IMFSample_Release(input_sample);
    if (input_buffer) IMFMediaBuffer_Release(input_buffer);
    if (result == MF_E_NOTACCEPTING) {
        /* A previous output was not drained; retry once after draining below. */
        return -3;
    }
    if (FAILED(result)) return -4;
    MFT_OUTPUT_DATA_BUFFER output;
    memset(&output, 0, sizeof(output));
    IMFMediaBuffer *output_buffer = NULL;
    result = MFCreateSample(&output.pSample);
    if (SUCCEEDED(result)) result = MFCreateMemoryBuffer(encoder->stream_info.cbSize ? encoder->stream_info.cbSize : 1024 * 1024, &output_buffer);
    if (SUCCEEDED(result)) result = IMFSample_AddBuffer(output.pSample, output_buffer);
    if (FAILED(result)) {
        if (output_buffer) IMFMediaBuffer_Release(output_buffer);
        return -5;
    }
    DWORD status = 0;
    result = IMFTransform_ProcessOutput(encoder->mft, 0, 1, &output, &status);
    if (SUCCEEDED(result)) {
        IMFMediaBuffer *buffer = NULL;
        result = IMFSample_GetBufferByIndex(output.pSample, 0, &buffer);
        if (SUCCEEDED(result)) {
            BYTE *data = NULL;
            DWORD length = 0;
            result = IMFMediaBuffer_Lock(buffer, &data, NULL, &length);
            if (SUCCEEDED(result)) {
                if (length + 64 > (encoder->stream_info.cbSize ? encoder->stream_info.cbSize : 1024 * 1024)) {
                    size_t capacity = (encoder->stream_info.cbSize ? encoder->stream_info.cbSize : 1024 * 1024) + length + 64;
                    uint8_t *grown = realloc(encoder->output, capacity);
                    if (grown) encoder->output = grown;
                }
                if (encoder->output) {
                    memcpy(encoder->output, data, length);
                    *packet = encoder->output;
                    *packet_size = length;
                    for (DWORD i = 0; i + 4 < length; ++i) {
                        if (encoder->output[i] == 0 && encoder->output[i + 1] == 0 && encoder->output[i + 2] == 1) {
                            if ((encoder->output[i + 3] & 0x1f) == 5) { *keyframe = 1; break; }
                            if ((encoder->output[i + 3] & 0x1f) == 7) { *keyframe = 1; }
                            i += 2;
                        }
                    }
                }
                IMFMediaBuffer_Unlock(buffer);
            }
            IMFMediaBuffer_Release(buffer);
        }
    }
    if (output.pEvents) IMFCollection_Release(output.pEvents);
    if (output.pSample) IMFSample_Release(output.pSample);
    if (output_buffer) IMFMediaBuffer_Release(output_buffer);
    encoder->frame++;
    if (FAILED(result)) return result == MF_E_TRANSFORM_NEED_MORE_INPUT ? 0 : -6;
    return 0;
}
#else
struct brighton_h264_encoder { int unused; };
brighton_h264_encoder *brighton_h264_create(int width, int height, int frames_per_second, int bit_rate) {
    (void)width; (void)height; (void)frames_per_second; (void)bit_rate; return NULL;
}
int brighton_h264_encode(brighton_h264_encoder *encoder, const uint8_t *plane0, const uint8_t *plane1,
    int stride0, int stride1, int format, int width, int height, int64_t timestamp_us, int force_key,
    const uint8_t **packet, size_t *packet_size, int *keyframe) {
    (void)encoder; (void)plane0; (void)plane1; (void)stride0; (void)stride1; (void)format; (void)width; (void)height;
    (void)timestamp_us; (void)force_key; (void)packet; (void)packet_size; (void)keyframe; return -1;
}
void brighton_h264_destroy(brighton_h264_encoder *encoder) { (void)encoder; }
#endif
