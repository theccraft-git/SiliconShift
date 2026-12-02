/* A UDIF disk image (the "koly" trailer Apple's cryptex .dmg files use). Reads are
   of the decompressed disk, so the APFS container inside can be opened the same
   way as a raw image. Included from apfs.c; it sees ApfsContainer. */

#include <bzlib.h>
#include <CoreFoundation/CoreFoundation.h>

enum {
    UDIF_ZERO = 0x00000000,
    UDIF_RAW = 0x00000001,
    UDIF_IGNORE = 0x00000002,
    UDIF_ADC = 0x80000004,
    UDIF_ZLIB = 0x80000005,
    UDIF_BZIP2 = 0x80000006,
    UDIF_LZFSE = 0x80000007,
    UDIF_LZMA = 0x80000008,
    UDIF_COMMENT = 0x7ffffffe,
    UDIF_END = 0xffffffff,
};

typedef struct UdifChunk {
    uint64_t sector, count, offset, length;
    uint32_t type;
} UdifChunk;

typedef struct Udif {
    UdifChunk *chunks;
    size_t nchunks;
    uint64_t size;
    uint8_t *packed;
    size_t packed_cap;
    struct {
        long index;
        uint8_t *data;
        size_t cap;
        uint64_t used;
    } cache[4];
    uint64_t tick;
    char *err;
} Udif;

static uint32_t udif_be32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static uint64_t udif_be64(const uint8_t *p) { return (uint64_t)udif_be32(p) << 32 | udif_be32(p + 4); }

static int udif_chunk_cmp(const void *a, const void *b) {
    const UdifChunk *x = a, *y = b;
    return x->sector < y->sector ? -1 : x->sector > y->sector;
}

static void udif_free(Udif *u) {
    if (!u) return;
    for (int i = 0; i < 4; i++) free(u->cache[i].data);
    free(u->packed);
    free(u->chunks);
    free(u->err);
    free(u);
}

static int udif_add_blkx(Udif *u, const uint8_t *b, size_t len) {
    if (len < 204 || memcmp(b, "mish", 4)) return -1;
    uint64_t first = udif_be64(b + 8), data_off = udif_be64(b + 24);
    uint32_t n = udif_be32(b + 200);
    if (204 + (uint64_t)n * 40 > len) return -1;
    UdifChunk *c = realloc(u->chunks, (u->nchunks + n) * sizeof *c);
    if (!c) return -1;
    u->chunks = c;
    for (uint32_t i = 0; i < n; i++) {
        const uint8_t *e = b + 204 + 40 * i;
        uint32_t type = udif_be32(e);
        if (type == UDIF_COMMENT || type == UDIF_END) continue;
        UdifChunk *ch = &u->chunks[u->nchunks++];
        ch->type = type;
        ch->sector = first + udif_be64(e + 8);
        ch->count = udif_be64(e + 16);
        ch->offset = data_off + udif_be64(e + 24);
        ch->length = udif_be64(e + 32);
        uint64_t end = (ch->sector + ch->count) * 512;
        if (end > u->size) u->size = end;
    }
    return 0;
}

static int udif_read_plist(Udif *u, int fd, uint64_t off, uint64_t len) {
    if (!len || len > (256u << 20)) return -1;
    uint8_t *xml = malloc(len);
    if (!xml || pread(fd, xml, len, (off_t)off) != (ssize_t)len) { free(xml); return -1; }
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, xml, (CFIndex)len, kCFAllocatorNull);
    CFPropertyListRef plist = data ? CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL) : NULL;
    if (data) CFRelease(data);
    int rc = -1;
    if (plist && CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
        CFDictionaryRef rf = CFDictionaryGetValue(plist, CFSTR("resource-fork"));
        CFArrayRef blkx = rf && CFGetTypeID(rf) == CFDictionaryGetTypeID() ? CFDictionaryGetValue(rf, CFSTR("blkx")) : NULL;
        if (blkx && CFGetTypeID(blkx) == CFArrayGetTypeID()) {
            rc = 0;
            for (CFIndex i = 0; i < CFArrayGetCount(blkx); i++) {
                CFDictionaryRef e = CFArrayGetValueAtIndex(blkx, i);
                if (CFGetTypeID(e) != CFDictionaryGetTypeID()) continue;
                CFDataRef bytes = CFDictionaryGetValue(e, CFSTR("Data"));
                if (!bytes || CFGetTypeID(bytes) != CFDataGetTypeID()) continue;
                if (udif_add_blkx(u, CFDataGetBytePtr(bytes), (size_t)CFDataGetLength(bytes))) { rc = -1; break; }
            }
        }
    }
    if (plist) CFRelease(plist);
    free(xml);
    return rc;
}

/* 0 and c->udif NULL when the file is not UDIF. -1 when it is UDIF and damaged. */
static int udif_load(ApfsContainer *c, uint64_t file_size, char *err, size_t errlen) {
    if (file_size < 512) return 0;
    uint8_t koly[512];
    if (pread(c->fd, koly, 512, (off_t)(file_size - 512)) != 512 || memcmp(koly, "koly", 4)) return 0;
    Udif *u = calloc(1, sizeof *u);
    if (!u) { set_err(err, errlen, "out of memory"); return -1; }
    for (int i = 0; i < 4; i++) u->cache[i].index = -1;
    uint64_t fork = udif_be64(koly + 24);
    uint64_t xml_off = udif_be64(koly + 216), xml_len = udif_be64(koly + 224);
    if (xml_off + xml_len > file_size || udif_read_plist(u, c->fd, xml_off, xml_len) || !u->nchunks) {
        udif_free(u);
        set_err(err, errlen, "the disk image's UDIF table cannot be read");
        return -1;
    }
    for (size_t i = 0; i < u->nchunks; i++) u->chunks[i].offset += fork;
    qsort(u->chunks, u->nchunks, sizeof *u->chunks, udif_chunk_cmp);
    uint64_t sectors = udif_be64(koly + 492) * 512;
    if (sectors > u->size) u->size = sectors;
    c->udif = u;
    return 0;
}

static int udif_adc(const uint8_t *in, size_t inlen, uint8_t *out, size_t outlen) {
    size_t i = 0, o = 0;
    while (i < inlen && o < outlen) {
        uint8_t b = in[i++];
        if (b & 0x80) {
            size_t n = (b & 0x7f) + 1;
            if (i + n > inlen || o + n > outlen) return -1;
            memcpy(out + o, in + i, n);
            i += n, o += n;
        } else {
            size_t n, dist;
            if (b & 0x40) {
                if (i + 2 > inlen) return -1;
                n = (b & 0x3f) + 4, dist = ((size_t)in[i] << 8 | in[i + 1]) + 1, i += 2;
            } else {
                if (i + 1 > inlen) return -1;
                n = ((b >> 2) & 0x0f) + 3, dist = ((size_t)(b & 3) << 8 | in[i]) + 1, i += 1;
            }
            if (dist > o || o + n > outlen) return -1;
            for (size_t k = 0; k < n; k++, o++) out[o] = out[o - dist];
        }
    }
    return o == outlen ? 0 : -1;
}

static int udif_inflate(const uint8_t *in, size_t inlen, uint8_t *out, size_t outlen) {
    z_stream z = {0};
    if (inflateInit2(&z, 15) != Z_OK) return -1;
    z.next_in = (Bytef *)in, z.avail_in = (uInt)inlen;
    z.next_out = out, z.avail_out = (uInt)outlen;
    int r = inflate(&z, Z_FINISH);
    size_t got = outlen - z.avail_out;
    inflateEnd(&z);
    return (r == Z_STREAM_END || r == Z_OK || r == Z_BUF_ERROR) && got == outlen ? 0 : -1;
}

static int udif_decode(Udif *u, int fd, const UdifChunk *ch, uint8_t *out, size_t outlen) {
    if (ch->type == UDIF_ZERO || ch->type == UDIF_IGNORE) { memset(out, 0, outlen); return 0; }
    if (ch->type == UDIF_RAW) {
        size_t n = ch->length < outlen ? (size_t)ch->length : outlen;
        if (pread(fd, out, n, (off_t)ch->offset) != (ssize_t)n) return -1;
        if (n < outlen) memset(out + n, 0, outlen - n);
        return 0;
    }
    if (ch->length > (512u << 20)) return -1;
    if (u->packed_cap < ch->length) {
        free(u->packed);
        u->packed_cap = (size_t)ch->length;
        u->packed = malloc(u->packed_cap);
        if (!u->packed) { u->packed_cap = 0; return -1; }
    }
    if (pread(fd, u->packed, (size_t)ch->length, (off_t)ch->offset) != (ssize_t)ch->length) return -1;
    switch (ch->type) {
    case UDIF_ZLIB: return udif_inflate(u->packed, (size_t)ch->length, out, outlen);
    case UDIF_ADC: return udif_adc(u->packed, (size_t)ch->length, out, outlen);
    case UDIF_BZIP2: {
        unsigned int got = (unsigned int)outlen;
        return BZ2_bzBuffToBuffDecompress((char *)out, &got, (char *)u->packed, (unsigned int)ch->length, 0, 0) == BZ_OK &&
                       got == outlen
                   ? 0
                   : -1;
    }
    case UDIF_LZFSE:
        return compression_decode_buffer(out, outlen, u->packed, (size_t)ch->length, NULL, COMPRESSION_LZFSE) == outlen ? 0 : -1;
    case UDIF_LZMA:
        return compression_decode_buffer(out, outlen, u->packed, (size_t)ch->length, NULL, COMPRESSION_LZMA) == outlen ? 0 : -1;
    default:
        free(u->err);
        u->err = malloc(64);
        if (u->err) snprintf(u->err, 64, "unsupported UDIF chunk type 0x%x", ch->type);
        return -1;
    }
}

static const uint8_t *udif_chunk(Udif *u, int fd, long index) {
    for (int i = 0; i < 4; i++)
        if (u->cache[i].index == index) { u->cache[i].used = ++u->tick; return u->cache[i].data; }
    int slot = 0;
    for (int i = 1; i < 4; i++)
        if (u->cache[i].used < u->cache[slot].used) slot = i;
    const UdifChunk *ch = &u->chunks[index];
    size_t need = (size_t)ch->count * 512;
    if (u->cache[slot].cap < need) {
        free(u->cache[slot].data);
        u->cache[slot].data = malloc(need);
        u->cache[slot].cap = u->cache[slot].data ? need : 0;
        if (!u->cache[slot].data) return NULL;
    }
    u->cache[slot].index = -1;
    if (udif_decode(u, fd, ch, u->cache[slot].data, need)) return NULL;
    u->cache[slot].index = index;
    u->cache[slot].used = ++u->tick;
    return u->cache[slot].data;
}

static int udif_pread(Udif *u, int fd, void *buf, size_t len, uint64_t off) {
    uint8_t *out = buf;
    while (len) {
        if (off >= u->size) { memset(out, 0, len); return 0; }
        uint64_t sector = off / 512;
        size_t lo = 0, hi = u->nchunks;
        while (lo < hi) {
            size_t mid = (lo + hi) / 2;
            if (u->chunks[mid].sector <= sector) lo = mid + 1;
            else hi = mid;
        }
        if (!lo) return -1;
        long idx = (long)lo - 1;
        const UdifChunk *ch = &u->chunks[idx];
        uint64_t start = ch->sector * 512, end = (ch->sector + ch->count) * 512;
        if (off >= end) {
            uint64_t next = (size_t)lo < u->nchunks ? u->chunks[lo].sector * 512 : u->size;
            if (next <= off) return -1;
            size_t n = (size_t)(next - off < len ? next - off : len);
            memset(out, 0, n);
            out += n, off += n, len -= n;
            continue;
        }
        size_t n = (size_t)(end - off < len ? end - off : len);
        if (ch->type == UDIF_RAW) {
            uint64_t at = ch->offset + (off - start);
            uint64_t avail = off - start < ch->length ? ch->length - (off - start) : 0;
            size_t r = (size_t)(avail < n ? avail : n);
            if (r && pread(fd, out, r, (off_t)at) != (ssize_t)r) return -1;
            if (r < n) memset(out + r, 0, n - r);
        } else if (ch->type == UDIF_ZERO || ch->type == UDIF_IGNORE) {
            memset(out, 0, n);
        } else {
            const uint8_t *data = udif_chunk(u, fd, idx);
            if (!data) return -1;
            memcpy(out, data + (off - start), n);
        }
        out += n, off += n, len -= n;
    }
    return 0;
}

/* A byte range of the image the container was opened on: the file itself, or the
   decompressed UDIF disk when the file is one. */
static int image_pread(ApfsContainer *c, void *buf, size_t n, uint64_t off) {
    if (c->udif) return udif_pread(c->udif, c->fd, buf, n, off);
    return pread(c->fd, buf, n, (off_t)off) == (ssize_t)n ? 0 : -1;
}
