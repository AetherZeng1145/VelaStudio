#ifndef VELA_LFS_BRIDGE_H
#define VELA_LFS_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

/* p67 NOR layout: 16 MiB device, 128 KiB NV partition at 0xFE0000. */
#define VELA_NOR_SIZE 0x1000000
#define VELA_NV_OFFSET 0xFE0000
#define VELA_NV_SIZE 0x20000

#ifdef __cplusplus
extern "C" {
#endif

/* Formats a fresh littlefs image in `nv` and writes `content` as
 * factory.prop plus a backup copy. Returns 0 on success. */
int vela_build_nv(const char *content, size_t length, uint8_t *nv, size_t nv_size);

int vela_nv_size(void);
int vela_nor_size(void);
int vela_nv_offset(void);

#ifdef __cplusplus
}
#endif

#endif /* VELA_LFS_BRIDGE_H */
