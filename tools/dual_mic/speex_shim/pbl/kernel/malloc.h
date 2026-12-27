// Stand-in for the firmware's allocator, so Speex builds on a computer as it does for the watch.
#pragma once
#include <stddef.h>
void *pbl_zalloc_check(size_t size);
void *pbl_realloc(void *ptr, size_t size);
void pbl_free(void *ptr);
