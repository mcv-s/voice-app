#include "TrelisRuntime.h"
#include "llama.h"
#include "mtmd.h"
#include "mtmd-helper.h"
#include <algorithm>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>

struct IScribrTrelis {
    llama_model * model = nullptr;
    llama_context * context = nullptr;
    mtmd_context * audio = nullptr;

    ~IScribrTrelis() {
        if (audio) mtmd_free(audio);
        if (context) llama_free(context);
        if (model) llama_model_free(model);
    }
};

IScribrTrelis * IScribrTrelisOpen(const char * path, const char * projector, int threads, bool metal) {
    try {
        static std::once_flag initialized;
        std::call_once(initialized, [] { llama_backend_init(); });
        auto session = std::make_unique<IScribrTrelis>();
        auto model = llama_model_default_params();
        model.n_gpu_layers = metal ? 99 : 0;
        session->model = llama_model_load_from_file(path, model);
        if (!session->model) return nullptr;
        auto params = llama_context_default_params();
        params.n_ctx = 2048;
        params.n_batch = 512;
        params.n_threads = params.n_threads_batch = std::max(1, threads);
        session->context = llama_init_from_model(session->model, params);
        if (!session->context) return nullptr;
        auto audio = mtmd_context_params_default();
        audio.use_gpu = metal;
        audio.n_threads = params.n_threads;
        audio.warmup = false;
        session->audio = mtmd_init_from_file(projector, session->model, audio);
        if (!session->audio || !mtmd_support_audio(session->audio) || mtmd_get_audio_sample_rate(session->audio) != 16000)
            return nullptr;
        return session.release();
    } catch (...) { return nullptr; }
}

void IScribrTrelisClose(IScribrTrelis * session) { delete session; }

int IScribrTrelisDecode(IScribrTrelis * s, const float * samples, size_t count,
                       char * output, size_t capacity, bool (*cancelled)(void)) {
    if (!s || !samples || !output || !count || count > 30 * 16000) return -1;
    try {
        // Trelis GGUF uses a fresh ChatML conversation per utterance. mtmd wraps the audio marker.
        llama_memory_clear(llama_get_memory(s->context), true);
        const std::string prompt = std::string("<|im_start|>system\nmode=clean<|im_end|>\n<|im_start|>user\n")
            + mtmd_default_marker() + "<|im_end|>\n<|im_start|>assistant\n";
        mtmd_input_text input{prompt.c_str(), prompt.size(), true, true};
        std::unique_ptr<mtmd_bitmap, decltype(&mtmd_bitmap_free)> audio(
            mtmd_bitmap_init_from_audio(count, samples), mtmd_bitmap_free);
        std::unique_ptr<mtmd_input_chunks, decltype(&mtmd_input_chunks_free)> chunks(
            mtmd_input_chunks_init(), mtmd_input_chunks_free);
        const mtmd_bitmap * data = audio.get();
        if (!audio || !chunks || mtmd_tokenize(s->audio, chunks.get(), &input, &data, 1) != 0) return -1;
        if (cancelled && cancelled()) return -1;
        llama_pos pos = 0;
        if (mtmd_helper_eval_chunks(s->audio, s->context, chunks.get(), 0, 0, 512, true, &pos) != 0) return -1;
        const auto * vocab = llama_model_get_vocab(s->model);
        std::string result;
        for (int i = 0; i < 512 && pos < 2048; ++i) {
            if (cancelled && cancelled()) return -1;
            const float * logits = llama_get_logits_ith(s->context, -1);
            if (!logits) return -1;
            llama_token id = int(std::max_element(logits, logits + llama_vocab_n_tokens(vocab)) - logits);
            if (llama_vocab_is_eog(vocab, id)) {
                const auto marker = result.find("<asr_text>");
                if (marker != std::string::npos) result.erase(0, marker + std::strlen("<asr_text>"));
                if (result.size() > capacity) return -1;
                std::memcpy(output, result.data(), result.size());
                return int(result.size());
            }
            char piece[1024];
            int n = llama_token_to_piece(vocab, id, piece, sizeof(piece), 0, true);
            if (n < 0) return -1;
            result.append(piece, n);
            llama_batch batch = llama_batch_get_one(&id, 1);
            llama_pos position = pos++;
            batch.pos = &position;
            if (llama_decode(s->context, batch) != 0) return -1;
        }
        return -1; // Reject incomplete output instead of committing a truncated segment.
    } catch (...) { return -1; }
}
