#!/bin/bash
# iOS arm64 only: LGPL libbluray + bundled libudfread, no Java or menu runtime.
set -euo pipefail
cd "$(dirname "$0")/.."
DISC_ROOT="$PWD"
DISC_VERSION=1.3.4
DISC_SHA=478ffd68a0f5dde8ef6ca989b7f035b5a0a22c599142e5cd3ff7b03bbebe5f2b
DISC_ARCHIVE="$DISC_ROOT/Vendor/DiscNative/sources/libbluray-$DISC_VERSION.tar.bz2"
[ "$(shasum -a 256 "$DISC_ARCHIVE" | awk '{print $1}')" = "$DISC_SHA" ] || { echo 'libbluray source SHA-256 mismatch' >&2; exit 1; }
DISC_SIGNATURE="$( { cat "$0"; printf '%s\n' "$DISC_SHA"; } | shasum -a 256 | cut -c1-16)"
DISC_CACHE="$DISC_ROOT/build/Disc/$DISC_SIGNATURE"
DISC_OUTPUT="$DISC_CACHE/DiscNative.xcframework"
DISC_LINK="$DISC_ROOT/Vendor/DiscNative/DiscNative.xcframework"
link_disc() {
  [ "$(readlink "$DISC_LINK" 2>/dev/null || true)" = "../../build/Disc/$DISC_SIGNATURE/DiscNative.xcframework" ] || {
    rm -rf "$DISC_LINK"
    ln -s "../../build/Disc/$DISC_SIGNATURE/DiscNative.xcframework" "$DISC_LINK"
  }
}
if [ -f "$DISC_OUTPUT/Info.plist" ]; then link_disc; echo "DiscNative is up to date: $DISC_OUTPUT"; exit 0; fi
mkdir -p "$DISC_CACHE"
mkdir "$DISC_ROOT/build/Disc/lock" 2>/dev/null || { echo 'Another DiscNative build is running' >&2; exit 1; }
trap 'rmdir "$DISC_ROOT/build/Disc/lock"' EXIT
DISC_WORK="$DISC_CACHE/work"
mkdir -p "$DISC_WORK"
tar -xjf "$DISC_ARCHIVE" -C "$DISC_WORK"
DISC_SOURCE="$DISC_WORK/libbluray-$DISC_VERSION"
# iOS has no optical devices or DiskArbitration framework. Keep image/directory
# paths intact and let libudfread read the image directly, without OS mounting.
cat > "$DISC_SOURCE/src/file/mount_darwin.c" <<'C'
#include "mount.h"
#include <string.h>
char *mount_get_mountpoint(const char *path) { return path ? strdup(path) : NULL; }
C
sed -i '' 's/-framework DiskArbitration//g' "$DISC_SOURCE/configure"
# 1.3.4's --disable-bdjava-jar disables JAR generation only, and otherwise
# retains the JVM loader. Replace that module with an explicit unavailable
# implementation and remove every JNI native implementation from this build.
python3 - "$DISC_SOURCE" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1])
for source in (p/'src/libbluray/bdj/native').glob('*.c'):
    source.write_text('/* iOS local edition: Java execution removed. */\n')
bdj=p/'src/libbluray/bdj/bdj.c'
bdj.write_text('''#include "bdj.h"
#include <stdlib.h>
void bdj_config_cleanup(BDJ_CONFIG *p) {
    free(p->persistent_root); free(p->cache_root); free(p->java_home);
    free(p->classpath[0]); free(p->classpath[1]);
    p->persistent_root = p->cache_root = p->java_home = NULL;
    p->classpath[0] = p->classpath[1] = NULL;
}
''')
bluray=p/'src/libbluray/bluray.c'
s=bluray.read_text().replace('#include "bdj/bdj.h"', '''#include "bdj/bdj.h"
#define bdj_open(path, bd, id, storage) ((BDJAVA *)0)
#define bdj_close(java) ((void)0)
#define bdj_process_event(java, ev, param) 0
#define bdj_jvm_available(storage) BDJ_CHECK_NO_JVM''')
bluray.write_text(s)
header=p/'src/libbluray/bluray.h'
header.write_text(header.read_text().replace('typedef struct bluray BLURAY;', '''typedef struct bluray BLURAY;
/* Local immutable navigation snapshot. Create after playlist selection;
 * queries perform no I/O and do not access the live BLURAY reader. */
typedef struct bd_yingxia_seek_index BD_YINGXIA_SEEK_INDEX;
BD_YINGXIA_SEEK_INDEX *bd_yingxia_seek_index_create(BLURAY *bd);
int64_t bd_yingxia_seek_index_query(const BD_YINGXIA_SEEK_INDEX *index,
                                  uint64_t ticks, uint64_t *actual_ticks);
void bd_yingxia_seek_index_free(BD_YINGXIA_SEEK_INDEX *index);'''))
PY
# Snapshot the selected navigation coordinates verbatim: deriving start_pkt
# from MPLS in_time loses connection-condition 5/6 and first-clip semantics.
# Keep the pinned library's CLPI search/rounding implementation on a deep copy.
cat >> "$DISC_SOURCE/src/libbluray/bluray.c" <<'DISC_SEEK_INDEX_C'

#include "bdnav/clpi_data.h"
struct bd_yingxia_seek_index {
    NAV_TITLE title;
    MPLS_PL playlist;
    MPLS_CLIP *angles;
    uint32_t *stc_end;
};

static int _yx_index_clip_valid(const NAV_CLIP *clip, uint8_t stc_id, uint32_t *stc_end)
{
    const CLPI_CL *cl = clip->cl;
    const CLPI_STC_SEQ *stc = NULL;
    unsigned i, j;
    uint32_t previous_stc = 0;
    int have_stc = 0;
    if (!cl || !cl->sequence.atc_seq || !cl->cpi.num_stream_pid || !cl->cpi.entry)
        return 0;
    *stc_end = cl->clip.num_source_packets;
    for (i = 0; i < cl->sequence.num_atc_seq; ++i) {
        const CLPI_ATC_SEQ *atc = &cl->sequence.atc_seq[i];
        if (!atc->stc_seq) return 0;
        /* clpi_find_stc_spn chooses the first ATC whose upper id bound
         * exceeds stc_id; reject a gap that would index before its array. */
        if (!stc && stc_id < (unsigned)atc->offset_stc_id + atc->num_stc_seq && stc_id < atc->offset_stc_id)
            return 0;
        for (j = 0; j < atc->num_stc_seq; ++j) {
            const CLPI_STC_SEQ *candidate = &atc->stc_seq[j];
            if ((have_stc && candidate->spn_stc_start <= previous_stc) ||
                candidate->spn_stc_start >= cl->clip.num_source_packets) return 0;
            previous_stc = candidate->spn_stc_start; have_stc = 1;
            if (stc && candidate->spn_stc_start > stc->spn_stc_start && candidate->spn_stc_start < *stc_end)
                *stc_end = candidate->spn_stc_start;
            if ((unsigned)atc->offset_stc_id + j == stc_id) {
                if (stc) return 0; /* ambiguous sequence id */
                stc = candidate;
            }
        }
    }
    if (!stc || stc->spn_stc_start != clip->stc_spn ||
        stc->spn_stc_start >= *stc_end || clip->out_time <= clip->in_time ||
        clip->in_time < stc->presentation_start_time || clip->out_time > stc->presentation_end_time)
        return 0;
    const CLPI_EP_MAP_ENTRY *entry = &cl->cpi.entry[0];
    if (entry->num_ep_coarse < 1 || entry->num_ep_fine < 1 || !entry->coarse || !entry->fine)
        return 0;
    uint64_t previous_spn = 0;
    uint32_t previous_pts = 0;
    int have_point = 0, have_selected_point = 0;
    for (i = 0; i < (unsigned)entry->num_ep_coarse; ++i) {
        int ref = entry->coarse[i].ref_ep_fine_id;
        if (ref < 0 || ref >= entry->num_ep_fine ||
            entry->coarse[i].pts_ep < 0 || entry->coarse[i].pts_ep > 0x3fff ||
            (i == 0 ? ref != 0 : ref <= entry->coarse[i - 1].ref_ep_fine_id)) return 0;
        int end = i + 1 < (unsigned)entry->num_ep_coarse ? entry->coarse[i + 1].ref_ep_fine_id : entry->num_ep_fine;
        if (end <= ref || end > entry->num_ep_fine) return 0;
        for (j = (unsigned)ref; j < (unsigned)end; ++j) {
            if (entry->fine[j].pts_ep < 0 || entry->fine[j].pts_ep > 0x7ff ||
                entry->fine[j].spn_ep < 0 || entry->fine[j].spn_ep > 0x1ffff) return 0;
            uint64_t spn = (uint64_t)(entry->coarse[i].spn_ep & ~0x1ffffU) + entry->fine[j].spn_ep;
            uint32_t pts = ((uint32_t)(entry->coarse[i].pts_ep & ~1) << 18) + ((uint32_t)entry->fine[j].pts_ep << 8);
            if ((have_point && spn <= previous_spn) || spn > cl->clip.num_source_packets) return 0;
            previous_spn = spn; have_point = 1;
            if (spn >= stc->spn_stc_start && spn < *stc_end) {
                /* Native before-search requires a preceding point. A PTS
                 * wrap within one STC is not representable by this API. */
                if ((!have_selected_point && pts > clip->in_time) ||
                    (have_selected_point && pts < previous_pts)) return 0;
                previous_pts = pts; have_selected_point = 1;
            }
        }
    }
    return have_selected_point;
}

void bd_yingxia_seek_index_free(BD_YINGXIA_SEEK_INDEX *index)
{
    if (!index) return;
    if (index->title.clip_list.clip) {
        unsigned i;
        for (i = 0; i < index->title.clip_list.count; ++i)
            clpi_unref(&index->title.clip_list.clip[i].cl);
    }
    free(index->title.clip_list.clip);
    free(index->playlist.play_item);
    free(index->angles);
    free(index->stc_end);
    free(index);
}

BD_YINGXIA_SEEK_INDEX *bd_yingxia_seek_index_create(BLURAY *bd)
{
    BD_YINGXIA_SEEK_INDEX *index = NULL;
    unsigned i, count;
    uint64_t packets = 0, duration = 0;
    if (!bd) return NULL;
    bd_mutex_lock(&bd->mutex);
    const NAV_TITLE *source = bd->title;
    if (!source || !source->pl || !source->clip_list.clip || !source->pl->play_item ||
        !(count = source->clip_list.count) || count != source->pl->list_count) goto done;
    index = calloc(1, sizeof(*index));
    if (!index) goto done;
    index->title.clip_list.count = count;
    index->title.clip_list.clip = calloc(count, sizeof(NAV_CLIP));
    index->playlist.play_item = calloc(count, sizeof(MPLS_PI));
    index->angles = calloc(count, sizeof(MPLS_CLIP));
    index->stc_end = calloc(count, sizeof(uint32_t));
    if (!index->title.clip_list.clip || !index->playlist.play_item || !index->angles || !index->stc_end) goto fail;
    index->title.pl = &index->playlist;
    index->playlist.list_count = count;
    index->title.duration = source->duration;
    index->title.packets = source->packets;
    for (i = 0; i < count; ++i) {
        const NAV_CLIP *src = &source->clip_list.clip[i];
        const MPLS_PI *pi = &source->pl->play_item[i];
        NAV_CLIP *dest = &index->title.clip_list.clip[i];
        if (!pi->clip || src->angle >= pi->angle_count || src->end_pkt <= src->start_pkt ||
            src->in_time != pi->in_time || src->out_time != pi->out_time ||
            src->out_time <= src->in_time || src->title_pkt != packets || src->title_time != duration)
            goto fail;
        *dest = *src;
        dest->cl = NULL; dest->title = &index->title; dest->angle = 0; dest->ref = i;
        index->angles[i] = pi->clip[src->angle];
        index->playlist.play_item[i].in_time = pi->in_time;
        index->playlist.play_item[i].out_time = pi->out_time;
        index->playlist.play_item[i].angle_count = 1;
        index->playlist.play_item[i].clip = &index->angles[i];
        if (_yx_index_clip_valid(src, index->angles[i].stc_id, &index->stc_end[i])) {
            dest->cl = clpi_copy(src->cl);
            if (!dest->cl) goto fail;
        }
        packets += src->end_pkt - src->start_pkt;
        duration += src->out_time - src->in_time;
    }
    if (packets != source->packets || duration != source->duration) goto fail;
    goto done;
fail:
    bd_yingxia_seek_index_free(index); index = NULL;
done:
    bd_mutex_unlock(&bd->mutex);
    return index;
}

int64_t bd_yingxia_seek_index_query(const BD_YINGXIA_SEEK_INDEX *index,
                                  uint64_t ticks, uint64_t *actual_ticks)
{
    unsigned i;
    uint32_t clip_pkt, out_pkt, actual_pkt, ignored, actual_time;
    const NAV_CLIP *chosen = NULL, *clip;
    if (!index || !actual_ticks || ticks >> 33 || ticks / 2 >= index->title.duration) return -1;
    const uint32_t tick = (uint32_t)(ticks / 2);
    for (i = 0; i < index->title.clip_list.count; ++i) {
        clip = &index->title.clip_list.clip[i];
        if (tick >= clip->title_time && tick - clip->title_time < clip->out_time - clip->in_time) {
            chosen = clip; break;
        }
    }
    if (!chosen || !chosen->cl) return -1;
    clip = nav_time_search(&index->title, tick, &clip_pkt, &out_pkt);
    if (clip != chosen || clip_pkt < chosen->start_pkt || clip_pkt >= chosen->end_pkt ||
        clip_pkt < chosen->stc_spn || clip_pkt >= index->stc_end[i] || out_pkt >= index->title.packets) return -1;
    clip = nav_packet_search(&index->title, out_pkt, &actual_pkt, &ignored, &actual_time);
    if (clip != chosen || actual_pkt != clip_pkt) return -1;
    *actual_ticks = ((uint64_t)actual_time + chosen->title_time) * 2;
    return (int64_t)out_pkt * 192;
}
DISC_SEEK_INDEX_C
DISC_BUILD="$DISC_WORK/ios-arm64"
DISC_PREFIX="$DISC_WORK/install"
mkdir -p "$DISC_BUILD"
DISC_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
DISC_CC="$(xcrun --sdk iphoneos --find clang)"
(
 cd "$DISC_BUILD"
 CC="$DISC_CC" AR="$(xcrun --sdk iphoneos --find ar)" RANLIB="$(xcrun --sdk iphoneos --find ranlib)" \
 CFLAGS="-O2 -target arm64-apple-ios16.2 -isysroot $DISC_SDK -fPIC -fvisibility=hidden" \
 LDFLAGS="-target arm64-apple-ios16.2 -isysroot $DISC_SDK" \
 "$DISC_SOURCE/configure" --host=aarch64-apple-darwin --prefix="$DISC_PREFIX" \
 --disable-shared --enable-static --without-external-libudfread \
 --without-libxml2 --without-freetype --without-fontconfig --disable-bdjava-jar \
 --disable-examples --disable-doxygen-doc > configure.log 2>&1 || { tail -50 configure.log; exit 1; }
 make -j "${JOBS:-$(sysctl -n hw.ncpu)}" > make.log 2>&1 || { tail -60 make.log; exit 1; }
 make install > install.log 2>&1
)
# Check the actual UDF implementation and Java exclusion before packaging.
nm -g "$DISC_PREFIX/lib/libbluray.a" > "$DISC_CACHE/symbols.txt"
rg -q ' T _udfread_open_input' "$DISC_CACHE/symbols.txt"
rg -q ' T _bd_yingxia_seek_index_create' "$DISC_CACHE/symbols.txt"
rg -q ' T _bd_yingxia_seek_index_query' "$DISC_CACHE/symbols.txt"
if rg -q ' T _(JNI_|Java_|bdj_open|bdj_start)' "$DISC_CACHE/symbols.txt"; then echo 'Unexpected Java execution symbols' >&2; exit 1; fi
[ "$(lipo -archs "$DISC_PREFIX/lib/libbluray.a")" = arm64 ]
xcodebuild -create-xcframework -library "$DISC_PREFIX/lib/libbluray.a" -headers "$DISC_PREFIX/include" -output "$DISC_CACHE/DiscNative.partial.xcframework" > "$DISC_CACHE/xcframework.log" 2>&1
mv "$DISC_CACHE/DiscNative.partial.xcframework" "$DISC_OUTPUT"
link_disc
python3 - "$DISC_OUTPUT" "$DISC_SHA" <<'PY'
import hashlib,json,pathlib,sys
p=pathlib.Path(sys.argv[1]); lib=next(p.rglob('libbluray.a'))
(p.parent/'manifest.json').write_text(json.dumps({'library':'libbluray','version':'1.3.4','sourceSha256':sys.argv[2],'librarySha256':hashlib.sha256(lib.read_bytes()).hexdigest(),'platform':'iOS','architecture':'arm64','minimumOS':'16.2','libudfread':'bundled','java':False,'encryptedDiscs':False,'menus':False},indent=2)+'\n')
PY
echo "DiscNative iOS arm64 built: $DISC_OUTPUT"
