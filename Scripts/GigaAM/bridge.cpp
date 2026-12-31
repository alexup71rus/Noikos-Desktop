#include <sherpa-onnx/c-api/c-api.h>
#include <cstdlib>
#include <cstring>

#define PUBLIC extern "C" __attribute__((visibility("default")))

PUBLIC const SherpaOnnxOfflineRecognizer *noikos_gigaam_load(
    const char *model, const char *tokens, int threads) {
    try {
        SherpaOnnxOfflineRecognizerConfig config{};
        config.feat_config.sample_rate = 16000;
        config.feat_config.feature_dim = 64;
        config.model_config.nemo_ctc.model = model;
        config.model_config.tokens = tokens;
        config.model_config.num_threads = threads;
        config.model_config.provider = "cpu";
        config.decoding_method = "greedy_search";
        return SherpaOnnxCreateOfflineRecognizer(&config);
    } catch (...) {
        return nullptr;
    }
}

PUBLIC void noikos_gigaam_release(const SherpaOnnxOfflineRecognizer *model) {
    SherpaOnnxDestroyOfflineRecognizer(model);
}

PUBLIC char *noikos_gigaam_decode(const SherpaOnnxOfflineRecognizer *model,
                                   const float *samples, int count) {
    const SherpaOnnxOfflineStream *stream = nullptr;
    const SherpaOnnxOfflineRecognizerResult *result = nullptr;
    char *text = nullptr;
    try {
        stream = SherpaOnnxCreateOfflineStream(model);
        if (!stream) return nullptr;
        SherpaOnnxAcceptWaveformOffline(stream, 16000, samples, count);
        SherpaOnnxDecodeOfflineStream(model, stream);
        result = SherpaOnnxGetOfflineStreamResult(stream);
        if (result && result->text) text = strdup(result->text);
    } catch (...) {
        // Report inference failures to Swift without crossing the C boundary.
    }
    if (result) SherpaOnnxDestroyOfflineRecognizerResult(result);
    if (stream) SherpaOnnxDestroyOfflineStream(stream);
    return text;
}

PUBLIC const SherpaOnnxVoiceActivityDetector *noikos_gigaam_vad_load(const char *model) {
    try {
        SherpaOnnxVadModelConfig config{};
        config.silero_vad.model = model;
        config.silero_vad.threshold = 0.5f;
        config.silero_vad.min_silence_duration = 0.9f;
        config.silero_vad.min_speech_duration = 0.16f;
        config.silero_vad.window_size = 512;
        config.silero_vad.max_speech_duration = 25.0f;
        config.sample_rate = 16000;
        config.num_threads = 1;
        config.provider = "cpu";
        return SherpaOnnxCreateVoiceActivityDetector(&config, 32.0f);
    } catch (...) {
        return nullptr;
    }
}

PUBLIC void noikos_gigaam_vad_release(const SherpaOnnxVoiceActivityDetector *vad) {
    SherpaOnnxDestroyVoiceActivityDetector(vad);
}

PUBLIC void noikos_gigaam_vad_reset(const SherpaOnnxVoiceActivityDetector *vad) {
    SherpaOnnxVoiceActivityDetectorReset(vad);
}

PUBLIC int noikos_gigaam_vad_update(const SherpaOnnxVoiceActivityDetector *vad,
                                     const float *samples, int count) {
    try {
        SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, samples, count);
        if (!SherpaOnnxVoiceActivityDetectorEmpty(vad)) {
            SherpaOnnxVoiceActivityDetectorClear(vad);
            return 2;
        }
        return SherpaOnnxVoiceActivityDetectorDetected(vad);
    } catch (...) {
        return -1;
    }
}
