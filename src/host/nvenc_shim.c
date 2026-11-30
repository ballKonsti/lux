/* Thin NVENC SDK shim.
 * Zig's translate-c turns every NVENC struct into `opaque` because the SDK uses
 * C bitfields, so the ABI-critical parts live here and Zig only sees a flat API.
 * Settings mirror reference/Sunshine/src/nvenc/nvenc_base.cpp.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

#include "nvEncodeAPI.h"

typedef void (*lux_nv_cb)(void *user, const void *data, int len, int key);

/* ---- CUDA driver API, loaded at runtime ---- */
static int (*p_cuInit)(unsigned);
static int (*p_cuDeviceGet)(int *, int);
static int (*p_cuCtxCreate)(void **, unsigned, int);
static int (*p_cuMemAlloc)(unsigned long long *, size_t);
static int (*p_cuMemFree)(unsigned long long);
static int (*p_cuMemcpyHtoD)(unsigned long long, const void *, size_t);
static int (*p_cuCtxDestroy)(void *);

static int cuda_load(char *err, int errlen)
{
    if (p_cuInit) return 0;
    void *h = dlopen("libcuda.so.1", RTLD_NOW | RTLD_GLOBAL);
    if (!h) h = dlopen("libcuda.so", RTLD_NOW | RTLD_GLOBAL);
    if (!h) { snprintf(err, errlen, "libcuda not loadable"); return -1; }
    p_cuInit = dlsym(h, "cuInit");
    p_cuDeviceGet = dlsym(h, "cuDeviceGet");
    p_cuCtxCreate = dlsym(h, "cuCtxCreate_v2");
    p_cuMemAlloc = dlsym(h, "cuMemAlloc_v2");
    p_cuMemFree = dlsym(h, "cuMemFree_v2");
    p_cuMemcpyHtoD = dlsym(h, "cuMemcpyHtoD_v2");
    p_cuCtxDestroy = dlsym(h, "cuCtxDestroy_v2");
    if (!p_cuInit || !p_cuCtxCreate || !p_cuMemAlloc || !p_cuMemcpyHtoD) {
        snprintf(err, errlen, "missing CUDA entry points");
        return -1;
    }
    return 0;
}

typedef struct lux_nv {
    int w, h, pitch, keyint, intra, slices;
    void *enc;
    void *cu_ctx;
    unsigned long long dev;
    NV_ENC_REGISTER_RESOURCE reg;
    int mode;              /* 1 = registered CUDA ptr, 2 = driver input buffer */
    int rgb;               /* 1 = ARGB input (skip CPU NV12 conversion) */
    NV_ENC_INPUT_PTR inbuf;
    NV_ENC_CREATE_BITSTREAM_BUFFER bs;
    NV_ENCODE_API_FUNCTION_LIST fl;
    uint64_t frames;
    uint64_t t_copy, t_call, t_lock;
} lux_nv;

lux_nv *lux_nv_create(int w, int h, int fps, int kbps, int keyint, int intra, int slices,
                      int rgb, char *err, int errlen)
{
    if (cuda_load(err, errlen) != 0) return NULL;

    void *lib = dlopen("libnvidia-encode.so.1", RTLD_NOW);
    if (!lib) { snprintf(err, errlen, "libnvidia-encode.so.1 not loadable"); return NULL; }
    NVENCSTATUS (*create_instance)(NV_ENCODE_API_FUNCTION_LIST *) =
        (NVENCSTATUS (*)(NV_ENCODE_API_FUNCTION_LIST *))dlsym(lib, "NvEncodeAPICreateInstance");
    if (!create_instance) { snprintf(err, errlen, "NvEncodeAPICreateInstance missing"); return NULL; }

    lux_nv *e = calloc(1, sizeof(*e));
    if (!e) return NULL;
    e->w = w; e->h = h; e->pitch = w; /* NV12: Y pitch in bytes, UV follows at pitch*h */
    e->keyint = keyint; e->intra = intra; e->slices = slices;
    {
        const char *ms = getenv("LUX_NV_MODE");
        e->mode = ms ? atoi(ms) : 1;
        e->rgb = rgb;
        if (e->rgb) e->pitch = w * 4; /* ARGB/ABGR input instead of NV12 */
    }

    e->fl.version = NV_ENCODE_API_FUNCTION_LIST_VER;
    if (create_instance(&e->fl) != NV_ENC_SUCCESS) {
        snprintf(err, errlen, "NvEncodeAPICreateInstance failed");
        free(e);
        return NULL;
    }

    if (p_cuInit(0) != 0) { snprintf(err, errlen, "cuInit failed"); free(e); return NULL; }
    int dev = 0;
    if (p_cuDeviceGet(&dev, 0) != 0) { snprintf(err, errlen, "cuDeviceGet failed"); free(e); return NULL; }
    if (p_cuCtxCreate(&e->cu_ctx, 0, dev) != 0) { snprintf(err, errlen, "cuCtxCreate failed"); free(e); return NULL; }

    NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS se;
    memset(&se, 0, sizeof(se));
    se.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
    se.deviceType = NV_ENC_DEVICE_TYPE_CUDA;
    se.device = e->cu_ctx;
    se.apiVersion = NVENCAPI_VERSION;
    NVENCSTATUS st = e->fl.nvEncOpenEncodeSessionEx(&se, &e->enc);
    if (st != NV_ENC_SUCCESS) {
        snprintf(err, errlen, "nvEncOpenEncodeSessionEx failed (%d)", (int)st);
        free(e);
        return NULL;
    }

    int minimal = getenv("LUX_NV_MINIMAL") != NULL;
    int h264 = getenv("LUX_NV_H264") != NULL;

    /* NVENC requires the driver-provided preset configuration as the base;
     * hand-built NV_ENC_CONFIG structs are rejected at encode time. */
    NV_ENC_PRESET_CONFIG preset_cfg;
    memset(&preset_cfg, 0, sizeof(preset_cfg));
    preset_cfg.version = NV_ENC_PRESET_CONFIG_VER;
    preset_cfg.presetCfg.version = NV_ENC_CONFIG_VER;
    st = e->fl.nvEncGetEncodePresetConfigEx(e->enc,
                                            h264 ? NV_ENC_CODEC_H264_GUID : NV_ENC_CODEC_HEVC_GUID,
                                            NV_ENC_PRESET_P1_GUID,
                                            minimal ? NV_ENC_TUNING_INFO_HIGH_QUALITY : NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY,
                                            &preset_cfg);
    if (st != NV_ENC_SUCCESS) {
        snprintf(err, errlen, "nvEncGetEncodePresetConfigEx failed (%d)", (int)st);
        return NULL;
    }
    NV_ENC_CONFIG cfg = preset_cfg.presetCfg;

    cfg.gopLength = NVENC_INFINITE_GOPLENGTH;
    cfg.frameIntervalP = 1;
    cfg.rcParams.rateControlMode = NV_ENC_PARAMS_RC_CBR;
    cfg.rcParams.averageBitRate = (uint32_t)kbps * 1000;
    cfg.rcParams.maxBitRate = (uint32_t)kbps * 1000;
    cfg.rcParams.vbvBufferSize = (uint32_t)((uint64_t)kbps * 1000 / (uint64_t)fps);
    cfg.rcParams.vbvInitialDelay = cfg.rcParams.vbvBufferSize;
    cfg.rcParams.multiPass = NV_ENC_MULTI_PASS_DISABLED;
    cfg.rcParams.enableLookahead = 0;
    cfg.rcParams.enableAQ = 0;
    if (!minimal) {
        cfg.rcParams.lowDelayKeyFrameScale = 1;
        cfg.rcParams.zeroReorderDelay = 1;
    }

    if (h264) {
        cfg.encodeCodecConfig.h264Config.idrPeriod = NVENC_INFINITE_GOPLENGTH;
        cfg.encodeCodecConfig.h264Config.maxNumRefFrames = 4;
        cfg.encodeCodecConfig.h264Config.sliceMode = 3;
        cfg.encodeCodecConfig.h264Config.sliceModeData = slices;
    } else {
        cfg.encodeCodecConfig.hevcConfig.chromaFormatIDC = 1;
        cfg.encodeCodecConfig.hevcConfig.tier = NV_ENC_TIER_HEVC_MAIN;
        cfg.encodeCodecConfig.hevcConfig.idrPeriod = NVENC_INFINITE_GOPLENGTH;
        cfg.encodeCodecConfig.hevcConfig.maxNumRefFramesInDPB = 4;
        if (!minimal) {
            cfg.encodeCodecConfig.hevcConfig.sliceMode = 3;
            cfg.encodeCodecConfig.hevcConfig.sliceModeData = slices;
            cfg.encodeCodecConfig.hevcConfig.numRefL0 = 1;
            cfg.encodeCodecConfig.hevcConfig.enableIntraRefresh = intra ? 1 : 0;
            cfg.encodeCodecConfig.hevcConfig.intraRefreshPeriod = keyint;
            cfg.encodeCodecConfig.hevcConfig.intraRefreshCnt = keyint > 0 ? keyint - 1 : 0;
        }
    }

    NV_ENC_INITIALIZE_PARAMS ip;
    memset(&ip, 0, sizeof(ip));
    ip.version = NV_ENC_INITIALIZE_PARAMS_VER;
    ip.encodeGUID = h264 ? NV_ENC_CODEC_H264_GUID : NV_ENC_CODEC_HEVC_GUID;
    ip.presetGUID = NV_ENC_PRESET_P1_GUID;
    ip.tuningInfo = minimal ? NV_ENC_TUNING_INFO_HIGH_QUALITY : NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
    ip.encodeWidth = w;
    ip.encodeHeight = h;
    ip.darWidth = w;
    ip.darHeight = h;
    ip.frameRateNum = fps;
    ip.frameRateDen = 1;
    ip.enablePTD = 1;
    ip.enableSubFrameWrite = 0;
    ip.encodeConfig = &cfg;
    ip.maxEncodeWidth = w;
    ip.maxEncodeHeight = h;

    st = e->fl.nvEncInitializeEncoder(e->enc, &ip);
    if (st != NV_ENC_SUCCESS) {
        snprintf(err, errlen, "nvEncInitializeEncoder failed (%d)", (int)st);
        return NULL;
    }

    if (p_cuMemAlloc(&e->dev, (size_t)e->pitch * (size_t)h * (e->rgb ? 1 : 3) / 2) != 0) {
        snprintf(err, errlen, "cuMemAlloc failed");
        return NULL;
    }

    if (e->mode == 2) {
        NV_ENC_CREATE_INPUT_BUFFER cib;
        memset(&cib, 0, sizeof(cib));
        cib.version = NV_ENC_CREATE_INPUT_BUFFER_VER;
        cib.width = w;
        cib.height = h;
        cib.bufferFmt = NV_ENC_BUFFER_FORMAT_NV12;
        st = e->fl.nvEncCreateInputBuffer(e->enc, &cib);
        if (st != NV_ENC_SUCCESS) {
            snprintf(err, errlen, "nvEncCreateInputBuffer failed (%d)", (int)st);
            return NULL;
        }
        e->inbuf = cib.inputBuffer;
        fprintf(stderr, "[nvenc] mode 2: driver input buffer %p\n", (void *)e->inbuf);
        goto input_ready;
    }

    memset(&e->reg, 0, sizeof(e->reg));
    e->reg.version = NV_ENC_REGISTER_RESOURCE_VER;
    e->reg.resourceType = NV_ENC_INPUT_RESOURCE_TYPE_CUDADEVICEPTR;
    e->reg.width = w;
    e->reg.height = h;
    e->reg.pitch = e->pitch;
    e->reg.resourceToRegister = (void *)(uintptr_t)e->dev;
    e->reg.bufferFormat = e->rgb ? NV_ENC_BUFFER_FORMAT_ABGR : NV_ENC_BUFFER_FORMAT_NV12;
    e->reg.bufferUsage = NV_ENC_INPUT_IMAGE;
    st = e->fl.nvEncRegisterResource(e->enc, &e->reg);
    if (st != NV_ENC_SUCCESS) {
        snprintf(err, errlen, "nvEncRegisterResource failed (%d)", (int)st);
        return NULL;
    }

input_ready:
    memset(&e->bs, 0, sizeof(e->bs));
    e->bs.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
    e->bs.size = (uint32_t)((uint64_t)w * (uint64_t)h / 2 + (1 << 20));
    st = e->fl.nvEncCreateBitstreamBuffer(e->enc, &e->bs);
    if (st != NV_ENC_SUCCESS) {
        snprintf(err, errlen, "nvEncCreateBitstreamBuffer failed (%d)", (int)st);
        return NULL;
    }

    /* capability probe (diagnostics only) */
    if (getenv("LUX_NV_DEBUG")) {
        NV_ENC_CAPS_PARAM cp;
        memset(&cp, 0, sizeof(cp));
        cp.version = NV_ENC_CAPS_PARAM_VER;
        cp.capsToQuery = NV_ENC_CAPS_WIDTH_MAX;
        int v = 0;
        e->fl.nvEncGetEncodeCaps(e->enc, h264 ? NV_ENC_CODEC_H264_GUID : NV_ENC_CODEC_HEVC_GUID, &cp, &v);
        fprintf(stderr, "[nvenc] caps: %s width_max=%d api=%d.%d\n", h264 ? "h264" : "hevc", v,
                (NVENCAPI_VERSION) & 0xff, (NVENCAPI_VERSION >> 24) & 0xff);
    }
    return e;
}

static void emit(lux_nv *e, lux_nv_cb cb, void *user)
{
    NV_ENC_LOCK_BITSTREAM lock;
    memset(&lock, 0, sizeof(lock));
    lock.version = NV_ENC_LOCK_BITSTREAM_VER;
    lock.outputBitstream = e->bs.bitstreamBuffer;
    lock.doNotWait = 0;
    if (e->fl.nvEncLockBitstream(e->enc, &lock) != NV_ENC_SUCCESS) return;
    if (lock.bitstreamSizeInBytes > 0 && cb) {
        int key = (lock.pictureType == NV_ENC_PIC_TYPE_IDR || lock.pictureType == NV_ENC_PIC_TYPE_I);
        cb(user, lock.bitstreamBufferPtr, (int)lock.bitstreamSizeInBytes, key);
    }
    e->fl.nvEncUnlockBitstream(e->enc, e->bs.bitstreamBuffer);
}

int lux_nv_encode(lux_nv *e, const unsigned char *data, int stride, int force_idr,
                  lux_nv_cb cb, void *user)
{
    if (!e) return -1;
    struct timespec ts0, ts1, ts2, ts3;
    clock_gettime(CLOCK_MONOTONIC, &ts0);
    NV_ENC_MAP_INPUT_RESOURCE map;
    memset(&map, 0, sizeof(map));
    NV_ENC_INPUT_PTR input = NULL;
    uint32_t in_pitch = e->pitch;

    if (e->mode == 2) {
        NV_ENC_LOCK_INPUT_BUFFER lib;
        memset(&lib, 0, sizeof(lib));
        lib.version = NV_ENC_LOCK_INPUT_BUFFER_VER;
        lib.inputBuffer = e->inbuf;
        if (e->fl.nvEncLockInputBuffer(e->enc, &lib) != NV_ENC_SUCCESS) return -5;
        memcpy(lib.bufferDataPtr, data, (size_t)lib.pitch * (size_t)e->h * 3 / 2);
        e->fl.nvEncUnlockInputBuffer(e->enc, e->inbuf);
        input = e->inbuf;
        in_pitch = lib.pitch;
    } else {
        /* whole NV12 frame is contiguous: Y (pitch*h) then UV (pitch*h/2) */
        size_t bytes = (size_t)e->pitch * (size_t)e->h * (e->rgb ? 1 : 3) / 2;
        if (p_cuMemcpyHtoD(e->dev, data, bytes) != 0) return -2;
        map.version = NV_ENC_MAP_INPUT_RESOURCE_VER;
        map.registeredResource = e->reg.registeredResource;
        if (e->fl.nvEncMapInputResource(e->enc, &map) != NV_ENC_SUCCESS) return -3;
        input = map.mappedResource;
    }

    NV_ENC_PIC_PARAMS pic;
    memset(&pic, 0, sizeof(pic));
    pic.version = NV_ENC_PIC_PARAMS_VER;
    pic.inputWidth = e->w;
    pic.inputHeight = e->h;
    pic.inputPitch = in_pitch;
    pic.inputBuffer = input;
    pic.bufferFmt = e->rgb ? NV_ENC_BUFFER_FORMAT_ABGR : NV_ENC_BUFFER_FORMAT_NV12;
    pic.pictureStruct = NV_ENC_PIC_STRUCT_FRAME;
    pic.frameIdx = (uint32_t)e->frames;
    pic.inputTimeStamp = e->frames;
    /* A client joining mid-stream needs a real IDR (SPS/PPS + intra frame);
     * intra refresh alone is not enough to bootstrap a decoder. */
    if (force_idr) {
        pic.encodePicFlags = NV_ENC_PIC_FLAG_FORCEIDR;
        pic.pictureType = NV_ENC_PIC_TYPE_IDR;
    }

    /* the driver requires the output bitstream to be named explicitly */
    pic.outputBitstream = e->bs.bitstreamBuffer;
    clock_gettime(CLOCK_MONOTONIC, &ts1);
    NVENCSTATUS st = e->fl.nvEncEncodePicture(e->enc, &pic);
    clock_gettime(CLOCK_MONOTONIC, &ts2);
    if (e->mode != 2) e->fl.nvEncUnmapInputResource(e->enc, map.mappedResource);
    if (st != NV_ENC_SUCCESS) {
        fprintf(stderr, "[nvenc] nvEncEncodePicture status=%d\n", (int)st);
        if (!getenv("LUX_NV_DEBUG")) return -4;
        fprintf(stderr, "  pic: w=%u h=%u pitch=%u flags=%x frameIdx=%u ts=%llu fmt=%d struct=%d type=%d buf=%p mapped=%p\n",
                pic.inputWidth, pic.inputHeight, pic.inputPitch, pic.encodePicFlags,
                pic.frameIdx, (unsigned long long)pic.inputTimeStamp, (int)pic.bufferFmt,
                (int)pic.pictureStruct, (int)pic.pictureType, pic.inputBuffer, map.mappedResource);
        fprintf(stderr, "  reg: type=%d w=%u h=%u pitch=%u fmt=%d bu=%d ptr=%p -> %p\n",
                (int)e->reg.resourceType, e->reg.width, e->reg.height, e->reg.pitch,
                (int)e->reg.bufferFormat, (int)e->reg.bufferUsage, e->reg.resourceToRegister, e->reg.registeredResource);
        fprintf(stderr, "  mappedBufferFmt=%d dev=%llx\n", (int)map.mappedBufferFmt, (unsigned long long)e->dev);
        return -4;
    }
    e->frames++;
    emit(e, cb, user);
    clock_gettime(CLOCK_MONOTONIC, &ts3);
#define US(a, b) (((b).tv_sec - (a).tv_sec) * 1000000LL + ((b).tv_nsec - (a).tv_nsec) / 1000)
    e->t_copy += US(ts0, ts1);
    e->t_call += US(ts1, ts2);
    e->t_lock += US(ts2, ts3);
    if (getenv("LUX_NV_DEBUG") && e->frames % 60 == 0) {
        fprintf(stderr, "[nvenc] avg us: upload=%lld encode=%lld lock=%lld (frame %llu)\n",
                (long long)(e->t_copy / (long long)e->frames),
                (long long)(e->t_call / (long long)e->frames),
                (long long)(e->t_lock / (long long)e->frames),
                (unsigned long long)e->frames);
    }
#undef US
    return 0;
}

void lux_nv_flush(lux_nv *e, lux_nv_cb cb, void *user)
{
    if (!e) return;
    NV_ENC_PIC_PARAMS pic;
    memset(&pic, 0, sizeof(pic));
    pic.version = NV_ENC_PIC_PARAMS_VER;
    pic.encodePicFlags = NV_ENC_PIC_FLAG_EOS;
    if (e->fl.nvEncEncodePicture(e->enc, &pic) == NV_ENC_SUCCESS) emit(e, cb, user);
}

void lux_nv_destroy(lux_nv *e)
{
    if (!e) return;
    if (e->enc) e->fl.nvEncDestroyEncoder(e->enc);
    if (e->dev && p_cuMemFree) p_cuMemFree(e->dev);
    if (e->cu_ctx && p_cuCtxDestroy) p_cuCtxDestroy(e->cu_ctx);
    free(e);
}
