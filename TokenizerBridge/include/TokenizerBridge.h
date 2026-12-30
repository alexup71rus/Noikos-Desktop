#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct llama_vocab;

// Same size/overflow convention as llama_tokenize. A positive-length prompt
// yielding zero tokens or a malformed vocabulary is a tokenization failure.
int32_t noikos_tokenize_prompt(const struct llama_vocab *vocab, const char *text, int32_t length,
                           int32_t *tokens, int32_t capacity);

#ifdef __cplusplus
}
#endif
