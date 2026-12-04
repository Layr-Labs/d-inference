#!/usr/bin/env python3
"""Regenerates the per-file wrappers that compile the pinned decoder sources.

Each upstream compilation unit gets one wrapper in the target that builds it:
a file that only `#include`s the upstream file from `vendor/`. The submodules
stay pristine, SwiftPM never sees overlapping target paths, and dav1d's
bit-depth templates compile twice (8 and 16 bits) as their own build does.

The lists below are the units each upstream build compiles for macOS arm64 with
the options README.md names (dav1d: meson; libavif, libde265, libheif: CMake;
openh264: meson, decoder only). Rerun after bumping a submodule and compare the
lists with that build's compile_commands.json:

    python3 libs/darkbloom-media-decoder/scripts/generate-wrappers.py
"""
from __future__ import annotations

import pathlib
import shutil

ROOT = pathlib.Path(__file__).resolve().parent.parent

DAV1D_SOURCES = [
    "cdf.c", "cpu.c", "ctx.c", "data.c", "decode.c", "dequant_tables.c", "getbits.c", "intra_edge.c",
    "itx_1d.c", "lf_mask.c", "lib.c", "log.c", "mem.c", "msac.c", "obu.c", "pal.c", "picture.c", "qm.c",
    "ref.c", "refmvs.c", "scan.c", "tables.c", "thread_task.c", "warpmv.c", "wedge.c", "arm/cpu.c",
]
DAV1D_TEMPLATES = [
    "cdef_apply_tmpl.c", "cdef_tmpl.c", "fg_apply_tmpl.c", "filmgrain_tmpl.c", "ipred_prepare_tmpl.c",
    "ipred_tmpl.c", "itx_tmpl.c", "lf_apply_tmpl.c", "loopfilter_tmpl.c", "looprestoration_tmpl.c",
    "lr_apply_tmpl.c", "mc_tmpl.c", "recon_tmpl.c",
]
DAV1D_ASSEMBLY = [
    "itx.S", "lf_mask.S", "looprestoration_common.S", "msac.S", "refmvs.S",
    "cdef.S", "filmgrain.S", "ipred.S", "loopfilter.S", "looprestoration.S", "mc.S", "mc_dotprod.S",
    "cdef16.S", "filmgrain16.S", "ipred16.S", "itx16.S", "loopfilter16.S", "looprestoration16.S", "mc16.S",
    "mc16_sve.S",
]
LIBAVIF_SOURCES = [
    f"src/{name}"
    for name in [
        "alpha.c", "avif.c", "codec_dav1d.c", "colr.c", "colrconvert.c", "diag.c", "exif.c", "gainmap.c", "io.c",
        "mem.c", "obu.c", "properties.c", "rawdata.c", "read.c", "reformat.c", "reformat_libsharpyuv.c",
        "reformat_libyuv.c", "sampletransform.c", "scale.c", "stream.c", "utils.c", "write.c",
    ]
] + [
    # The libyuv subset libavif's own build compiles when the system has no libyuv.
    f"third_party/libyuv/source/{name}"
    for name in ["planar_functions.c", "row_common.c", "scale.c", "scale_any.c", "scale_common.c"]
]
LIBDE265_SOURCES = [
    "alloc_pool.cc", "bitstream.cc", "cabac.cc", "contextmodel.cc", "de265.cc", "deblock.cc", "decctx.cc",
    "dpb.cc", "fallback-dct.cc", "fallback-deblk.cc", "fallback-intrapred.cc", "fallback-motion.cc",
    "fallback.cc", "image-io.cc", "image.cc", "intrapred.cc", "md5.cc", "motion.cc", "nal-parser.cc", "nal.cc",
    "pps.cc", "quality.cc", "refpic.cc", "sao.cc", "scan.cc", "sei.cc", "slice.cc", "sps.cc", "threads.cc",
    "transform.cc", "util.cc", "visualize.cc", "vps.cc", "vui.cc",
]
LIBHEIF_SOURCES = [
    "api/libheif/heif.cc", "api/libheif/heif_aux_images.cc", "api/libheif/heif_brands.cc",
    "api/libheif/heif_color.cc", "api/libheif/heif_components.cc", "api/libheif/heif_context.cc",
    "api/libheif/heif_decoding.cc", "api/libheif/heif_encoding.cc", "api/libheif/heif_entity_groups.cc",
    "api/libheif/heif_image.cc", "api/libheif/heif_image_handle.cc", "api/libheif/heif_items.cc",
    "api/libheif/heif_library.cc", "api/libheif/heif_metadata.cc", "api/libheif/heif_omaf.cc",
    "api/libheif/heif_plugin.cc", "api/libheif/heif_properties.cc", "api/libheif/heif_regions.cc",
    "api/libheif/heif_security.cc", "api/libheif/heif_sequences.cc", "api/libheif/heif_tai_timestamps.cc",
    "api/libheif/heif_text.cc", "api/libheif/heif_tiling.cc", "api/libheif/heif_uncompressed.cc",
    "bitstream.cc", "box.cc", "brands.cc", "codecs/avc_boxes.cc", "codecs/avc_dec.cc", "codecs/avc_enc.cc",
    "codecs/avif_boxes.cc", "codecs/avif_dec.cc", "codecs/avif_enc.cc", "codecs/decoder.cc",
    "codecs/encoder.cc", "codecs/hevc_boxes.cc", "codecs/hevc_dec.cc", "codecs/hevc_enc.cc",
    "codecs/jpeg2000_boxes.cc", "codecs/jpeg2000_dec.cc", "codecs/jpeg2000_enc.cc", "codecs/jpeg_boxes.cc",
    "codecs/jpeg_dec.cc", "codecs/jpeg_enc.cc", "codecs/vvc_boxes.cc", "codecs/vvc_dec.cc",
    "codecs/vvc_enc.cc", "color-conversion/alpha.cc", "color-conversion/bayer_bilinear.cc",
    "color-conversion/chroma_sampling.cc", "color-conversion/colorconversion.cc", "color-conversion/hdr_sdr.cc",
    "color-conversion/monochrome.cc", "color-conversion/rgb2rgb.cc", "color-conversion/rgb2yuv.cc",
    "color-conversion/rgb2yuv_sharp.cc", "color-conversion/yuv2rgb.cc", "common_utils.cc", "compression.cc",
    "compression_brotli.cc", "compression_zlib.cc", "context.cc", "error.cc", "file.cc", "file_layout.cc",
    "id_creator.cc", "image-items/avc.cc", "image-items/avif.cc", "image-items/grid.cc", "image-items/hevc.cc",
    "image-items/iden.cc", "image-items/image_item.cc", "image-items/jpeg.cc", "image-items/jpeg2000.cc",
    "image-items/mask_image.cc", "image-items/overlay.cc", "image-items/tiled.cc", "image-items/vvc.cc",
    "image/image_description.cc", "image/pixelimage.cc", "init.cc", "logging.cc", "mini.cc", "nclx.cc",
    "omaf_boxes.cc", "plugin_registry.cc", "plugins/decoder_libde265.cc", "plugins/encoder_mask.cc",
    "plugins/nalu_utils.cc", "region.cc", "security_limits.cc", "sequences/chunk.cc", "sequences/seq_boxes.cc",
    "sequences/track.cc", "sequences/track_metadata.cc", "sequences/track_visual.cc", "text.cc",
]
OPENH264_SOURCES = [
    "codec/common/arm64/copy_mb_aarch64_neon.S", "codec/common/arm64/deblocking_aarch64_neon.S",
    "codec/common/arm64/expand_picture_aarch64_neon.S", "codec/common/arm64/intra_pred_common_aarch64_neon.S",
    "codec/common/arm64/mc_aarch64_neon.S", "codec/common/src/WelsTaskThread.cpp",
    "codec/common/src/WelsThread.cpp", "codec/common/src/WelsThreadLib.cpp", "codec/common/src/WelsThreadPool.cpp",
    "codec/common/src/common_tables.cpp", "codec/common/src/copy_mb.cpp", "codec/common/src/cpu.cpp",
    "codec/common/src/crt_util_safe_x.cpp", "codec/common/src/deblocking_common.cpp",
    "codec/common/src/expand_pic.cpp", "codec/common/src/intra_pred_common.cpp", "codec/common/src/mc.cpp",
    "codec/common/src/memory_align.cpp", "codec/common/src/sad_common.cpp", "codec/common/src/utils.cpp",
    "codec/common/src/welsCodecTrace.cpp", "codec/decoder/core/arm64/block_add_aarch64_neon.S",
    "codec/decoder/core/arm64/intra_pred_aarch64_neon.S", "codec/decoder/core/src/au_parser.cpp",
    "codec/decoder/core/src/bit_stream.cpp", "codec/decoder/core/src/cabac_decoder.cpp",
    "codec/decoder/core/src/deblocking.cpp", "codec/decoder/core/src/decode_mb_aux.cpp",
    "codec/decoder/core/src/decode_slice.cpp", "codec/decoder/core/src/decoder.cpp",
    "codec/decoder/core/src/decoder_core.cpp", "codec/decoder/core/src/decoder_data_tables.cpp",
    "codec/decoder/core/src/error_concealment.cpp", "codec/decoder/core/src/fmo.cpp",
    "codec/decoder/core/src/get_intra_predictor.cpp", "codec/decoder/core/src/manage_dec_ref.cpp",
    "codec/decoder/core/src/memmgr_nal_unit.cpp", "codec/decoder/core/src/mv_pred.cpp",
    "codec/decoder/core/src/parse_mb_syn_cabac.cpp", "codec/decoder/core/src/parse_mb_syn_cavlc.cpp",
    "codec/decoder/core/src/pic_queue.cpp", "codec/decoder/core/src/rec_mb.cpp",
    "codec/decoder/core/src/wels_decoder_thread.cpp", "codec/decoder/plus/src/welsDecoderExt.cpp",
]

HEADER = "// Generated by scripts/generate-wrappers.py; do not edit.\n"


def wrapper_name(path: str) -> str:
    return path.replace("/", "_")


def write_target(target: str, vendor: str, files: list[str], prefix: str = "") -> None:
    directory = ROOT / "Sources" / target / "upstream"
    if directory.exists():
        shutil.rmtree(directory)
    directory.mkdir(parents=True)
    for file in files:
        (directory / wrapper_name(file)).write_text(f'{HEADER}#include "../../../vendor/{vendor}/{prefix}{file}"\n')


def main() -> None:
    write_target("CDav1d", "dav1d", DAV1D_SOURCES, prefix="src/")
    dav1d = ROOT / "Sources" / "CDav1d" / "upstream"
    for file in DAV1D_ASSEMBLY:
        stem, _, _ = file.rpartition(".")
        (dav1d / f"arm64_{stem}.S").write_text(f'{HEADER}#include "../../../vendor/dav1d/src/arm/64/{file}"\n')
    for depth in (8, 16):
        for file in DAV1D_TEMPLATES:
            stem, _, _ = file.rpartition(".")
            (dav1d / f"{stem}_{depth}bpc.c").write_text(
                f'{HEADER}#define BITDEPTH {depth}\n#include "../../../vendor/dav1d/src/{file}"\n')
    write_target("CAvif", "libavif", LIBAVIF_SOURCES)
    write_target("CDe265", "libde265", LIBDE265_SOURCES, prefix="libde265/")
    write_target("CHeif", "libheif", LIBHEIF_SOURCES, prefix="libheif/")
    write_target("COpenH264", "openh264", OPENH264_SOURCES)


if __name__ == "__main__":
    main()
