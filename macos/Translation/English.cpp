// Optional, in-process English video recognizer. The model is immutable and
// reusable. Each capture owns its streaming state, including endpoint context.
#include <sherpa-onnx/c-api/c-api.h>
#include <algorithm>
#include <cstdint>
#include <string>
#include <vector>

using Recognizer = SherpaOnnxOnlineRecognizer;
struct Stream {
    const Recognizer *model;
    const SherpaOnnxOnlineStream *stream;
    std::vector<float> samples;
    std::string text;
};

extern "C" const Recognizer *vision_en_load(const char *root) {
    try {
        const std::string path(root);
        auto encoder = path + "/encoder.onnx", decoder = path + "/decoder.onnx";
        auto joiner = path + "/joiner.onnx", tokens = path + "/tokens.txt";
        SherpaOnnxOnlineRecognizerConfig c{};
        c.feat_config.sample_rate = 16000;
        c.feat_config.feature_dim = 80;
        auto &model = c.model_config;
        model.transducer.encoder = encoder.c_str();
        model.transducer.decoder = decoder.c_str();
        model.transducer.joiner = joiner.c_str();
        model.tokens = tokens.c_str();
        model.provider = "cpu";
        model.num_threads = 1;
        c.decoding_method = "modified_beam_search";
        c.max_active_paths = 4;
        c.enable_endpoint = 1;
        c.rule1_min_trailing_silence = 2.4f;
        c.rule2_min_trailing_silence = 0.65f;
        // Sentence boundaries are handled in text. Bound only very long
        // sessions with no silence at all, independently of subtitle timing.
        c.rule3_min_utterance_length = 90;
        return SherpaOnnxCreateOnlineRecognizer(&c);
    } catch (...) { return nullptr; }
}

extern "C" void vision_en_unload(const Recognizer *r) { SherpaOnnxDestroyOnlineRecognizer(r); }

extern "C" Stream *vision_en_open(const Recognizer *r) {
    try {
        auto s = new Stream{r, SherpaOnnxCreateOnlineStream(r), {}, {}};
        if (s->stream) return s;
        delete s;
    } catch (...) {}
    return nullptr;
}

extern "C" void vision_en_close(Stream *s) {
    SherpaOnnxDestroyOnlineStream(s->stream);
    delete s;
}

// Output stays owned by the stream until the next call on its serial queue.
extern "C" int32_t vision_en_process(Stream *s, const int16_t *input, int32_t count,
                                      const char **output) {
    if (!input || !s || !output || count <= 0 || count > 16000) return -1;
    try {
        s->samples.resize(count);
        std::transform(input, input + count, s->samples.begin(),
                       [](int16_t v) { return static_cast<float>(v) / 32768.0f; });
        SherpaOnnxOnlineStreamAcceptWaveform(s->stream, 16000, s->samples.data(), count);
        if (!SherpaOnnxIsOnlineStreamReady(s->model, s->stream)) return 0;
        while (SherpaOnnxIsOnlineStreamReady(s->model, s->stream))
            SherpaOnnxDecodeOnlineStream(s->model, s->stream);
        const auto *r = SherpaOnnxGetOnlineStreamResult(s->model, s->stream);
        if (!r) return -1;
        s->text = r->text ? r->text : "";
        SherpaOnnxDestroyOnlineRecognizerResult(r);
        *output = s->text.c_str();
        if (SherpaOnnxOnlineStreamIsEndpoint(s->model, s->stream)) {
            SherpaOnnxOnlineStreamReset(s->model, s->stream);
            return 2;
        }
        return 1;
    } catch (...) { return -1; }
}
