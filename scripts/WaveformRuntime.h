// Bounded, synchronous adapter for [1, samples] float -> [1, frames] int64
// exports. Uses the same OrtGetApiBase symbol as the linked speech framework.
#pragma once
#include "onnxruntime_c_api.h"
#include <stdio.h>

typedef struct {
    const OrtApi *api;
    OrtEnv *env;
    OrtSession *session;
    OrtMemoryInfo *memory;
} WaveformSession;

static inline void WaveformClose(WaveformSession *s) {
    if (!s) return;
    if (s->session) s->api->ReleaseSession(s->session);
    if (s->memory) s->api->ReleaseMemoryInfo(s->memory);
    if (s->env) s->api->ReleaseEnv(s->env);
    free(s);
}

static inline bool WaveformOK(const OrtApi *api, OrtStatus *status) {
    if (!status) return true;
    fprintf(stderr, "Speech runtime: %s\n", api->GetErrorMessage(status));
    api->ReleaseStatus(status);
    return false;
}

static inline WaveformSession *WaveformOpen(const char *path, int threads) {
    const OrtApi *a = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!a) return NULL;
    WaveformSession *s = (WaveformSession *)calloc(1, sizeof(WaveformSession));
    if (!s) return NULL;
    s->api = a;
    OrtSessionOptions *opts = NULL;
    bool ok = WaveformOK(a, a->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "Speech", &s->env))
        && WaveformOK(a, a->CreateSessionOptions(&opts))
        && WaveformOK(a, a->SetIntraOpNumThreads(opts, threads > 0 ? threads : 1))
        && WaveformOK(a, a->SetInterOpNumThreads(opts, 1))
        && WaveformOK(a, a->AddSessionConfigEntry(opts, "session.intra_op.allow_spinning", "0"))
        && WaveformOK(a, a->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &s->memory))
        && WaveformOK(a, a->CreateSession(s->env, path, opts, &s->session));
    if (opts) a->ReleaseSessionOptions(opts);
    if (!ok) { WaveformClose(s); return NULL; }
    return s;
}

static inline int WaveformDecode(WaveformSession *s, const float *samples, size_t n, int64_t *ids, size_t capacity) {
    if (!s || !samples || !n || n > 480000 || !ids) return -1;
    const OrtApi *a = s->api;
    const int64_t dims[] = {1, (int64_t)n};
    const char *inputs[] = {"waveforms"}, *outputs[] = {"token_ids"};
    OrtValue *x = NULL, *y = NULL;
    OrtTensorTypeAndShapeInfo *shape = NULL;
    ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    size_t count = 0;
    void *data = NULL;
    bool ok = WaveformOK(a, a->CreateTensorWithDataAsOrtValue(s->memory, (void *)samples,
                n * sizeof(float), dims, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &x))
        && WaveformOK(a, a->Run(s->session, NULL, inputs, (const OrtValue *const *)&x, 1, outputs, 1, &y))
        && y && WaveformOK(a, a->GetTensorTypeAndShape(y, &shape))
        && WaveformOK(a, a->GetTensorElementType(shape, &type))
        && type == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64
        && WaveformOK(a, a->GetTensorShapeElementCount(shape, &count))
        && count <= capacity && WaveformOK(a, a->GetTensorMutableData(y, &data)) && data;
    if (ok) memcpy(ids, data, count * sizeof(int64_t));
    if (shape) a->ReleaseTensorTypeAndShapeInfo(shape);
    if (y) a->ReleaseValue(y);
    if (x) a->ReleaseValue(x);
    return ok ? (int)count : -1;
}
