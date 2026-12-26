#pragma once
#include <stddef.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct IScribrTrelis IScribrTrelis;
IScribrTrelis * IScribrTrelisOpen(const char * model, const char * projector, int threads, bool metal);
void IScribrTrelisClose(IScribrTrelis * session);
int IScribrTrelisDecode(IScribrTrelis * session, const float * samples, size_t count,
                       char * output, size_t capacity, bool (*cancelled)(void));
#ifdef __cplusplus
}
#endif
