#!/bin/bash
set -euo pipefail
common=(-hide_banner -loglevel error -y -f rawvideo -pix_fmt rgb24 -s 128x72 -r 12 -i frames.rgb -vf scale=out_color_matrix=bt709:out_range=tv)
color=(-colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv -pix_fmt yuv420p)
ffmpeg "${common[@]}" -c:v libx264 -preset slow -crf 6 -bf 2 -g 12 "${color[@]}" h264-bframes.mp4
ffmpeg "${common[@]}" -c:v libx265 -x265-params "bframes=2:keyint=12:log-level=error" -crf 6 -tag:v hvc1 "${color[@]}" hevc-bframes.mov
ffmpeg "${common[@]}" -c:v libsvtav1 -crf 12 -preset 8 -g 12 "${color[@]}" av1.mp4 2>&1 | grep -v "^Svt" | head -5 || true
for f in h264-bframes.mp4 hevc-bframes.mov av1.mp4; do
  ls -l "$f"
  ffprobe -hide_banner -loglevel error -select_streams v -show_entries stream=codec_name,codec_tag_string,width,height,has_b_frames,color_space,color_range,nb_frames -of compact "$f"
done
