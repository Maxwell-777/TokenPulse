#include <stdint.h>
#include <stddef.h>
int64_t scanUsage(const char *path, int64_t offset, int zipped, void *context, void (*emit)(void *,const void *,size_t));
