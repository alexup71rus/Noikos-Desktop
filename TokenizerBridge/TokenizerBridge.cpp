#include "TokenizerBridge.h"
#include <llama/llama.h>

int32_t noikos_tokenize_prompt(const llama_vocab *vocab, const char *text, int32_t length,
                           int32_t *tokens, int32_t capacity) {
    // An incomplete byte fallback table can throw std::out_of_range across
    // llama.cpp's C API. Swift cannot catch C++ exceptions.
    try {
        return llama_tokenize(vocab, text, length, tokens, capacity, false, true);
    } catch (...) {
        return 0;
    }
}
