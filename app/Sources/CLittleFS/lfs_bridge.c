/*
 * Minimal wrapper that builds the p67 factory NV partition with littlefs.
 *
 * The firmware mounts /misc with a 8 KiB block size, 16 blocks and a 96 byte
 * name limit; anything else is rejected at mount time. This mirrors what
 * `initialize_factory.py` does with the Python littlefs bindings, but runs
 * in-process so the app does not depend on Python.
 */
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

#include "lfs.h"
#include "lfs_bridge.h"

typedef struct {
    uint8_t *buffer;
    lfs_size_t size;
} vela_block_device;

static int bd_read(const struct lfs_config *cfg, lfs_block_t block,
                   lfs_off_t off, void *buffer, lfs_size_t size)
{
    vela_block_device *bd = (vela_block_device *)cfg->context;
    lfs_size_t base = block * cfg->block_size + off;
    if (base + size > bd->size) return LFS_ERR_IO;
    memcpy(buffer, bd->buffer + base, size);
    return 0;
}

static int bd_prog(const struct lfs_config *cfg, lfs_block_t block,
                   lfs_off_t off, const void *buffer, lfs_size_t size)
{
    vela_block_device *bd = (vela_block_device *)cfg->context;
    lfs_size_t base = block * cfg->block_size + off;
    if (base + size > bd->size) return LFS_ERR_IO;
    memcpy(bd->buffer + base, buffer, size);
    return 0;
}

static int bd_erase(const struct lfs_config *cfg, lfs_block_t block)
{
    vela_block_device *bd = (vela_block_device *)cfg->context;
    lfs_size_t base = block * cfg->block_size;
    if (base + cfg->block_size > bd->size) return LFS_ERR_IO;
    memset(bd->buffer + base, 0xFF, cfg->block_size);
    return 0;
}

static int bd_sync(const struct lfs_config *cfg)
{
    (void)cfg;
    return 0;
}

int vela_build_nv(const char *content, size_t length,
                  uint8_t *nv, size_t nv_size)
{
    if (!content || !nv || nv_size < VELA_NV_SIZE) return -1;

    vela_block_device bd = { .buffer = nv, .size = (lfs_size_t)nv_size };

    struct lfs_config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.context = &bd;
    cfg.read = bd_read;
    cfg.prog = bd_prog;
    cfg.erase = bd_erase;
    cfg.sync = bd_sync;
    cfg.read_size = 512;
    cfg.prog_size = 512;
    cfg.block_size = 8192;
    cfg.block_count = (lfs_size_t)(nv_size / 8192);
    cfg.cache_size = 512;
    cfg.lookahead_size = 8;
    cfg.block_cycles = 16;

    memset(nv, 0xFF, nv_size);

    lfs_t lfs;
    int err = lfs_format(&lfs, &cfg);
    if (err) return err;

    memset(&lfs, 0, sizeof(lfs));
    err = lfs_mount(&lfs, &cfg);
    if (err) return err;

    const char *names[] = { "factory.prop", "factory.prop.bkup" };
    for (unsigned i = 0; i < sizeof(names) / sizeof(names[0]); ++i) {
        lfs_file_t file;
        err = lfs_file_open(&lfs, &file, names[i], LFS_O_WRONLY | LFS_O_CREAT | LFS_O_TRUNC);
        if (err) { lfs_unmount(&lfs); return err; }
        err = (int)lfs_file_write(&lfs, &file, content, (lfs_size_t)length);
        int close_err = lfs_file_close(&lfs, &file);
        if (err < 0) { lfs_unmount(&lfs); return err; }
        if (close_err) { lfs_unmount(&lfs); return close_err; }
    }

    err = lfs_unmount(&lfs);
    return err;
}

int vela_nv_size(void) { return (int)VELA_NV_SIZE; }
int vela_nor_size(void) { return (int)VELA_NOR_SIZE; }
int vela_nv_offset(void) { return (int)VELA_NV_OFFSET; }
