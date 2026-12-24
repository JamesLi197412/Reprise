#!/usr/bin/env bash
set -euo pipefail

# Generates the local media reference fixtures specified on Pages 4 & 15 of the Reprise design spec.
# All media is synthesized locally with FFmpeg so tests are 100% deterministic and self-contained.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/Fixtures}"
mkdir -p "$OUT_DIR"

echo "Generating Reprise test fixtures in: $OUT_DIR"

# 1. MP4: H.264 + AAC stereo, 1080p + separate UTF-8 SRT + delayed 1.5s SRT
ffmpeg -y -v error \
  -f lavfi -i "testsrc2=size=1920x1080:rate=24:duration=12" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=12,aformat=channel_layouts=stereo,volume=-18dB" \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p \
  -c:a aac -b:a 128k \
  -movflags +faststart \
  "$OUT_DIR/01_mp4_h264_aac_1080p.mp4"

cat > "$OUT_DIR/01_mp4_utf8.srt" << 'EOF'
1
00:00:01,000 --> 00:00:03,400
We left before sunrise.

2
00:00:04,200 --> 00:00:07,800
We still have time.

3
00:00:08,500 --> 00:00:11,200
Can we make it back?
EOF

cat > "$OUT_DIR/01_mp4_delayed_1500ms.srt" << 'EOF'
1
00:00:02,500 --> 00:00:04,900
Delayed line one.

2
00:00:05,700 --> 00:00:09,300
Delayed line two.
EOF

# 2. MOV: HEVC + AAC stereo, variable frame rate (VFR)
ffmpeg -y -v error \
  -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=8,setpts='if(lt(T,4),PTS,PTS*1.25)'" \
  -f lavfi -i "sine=frequency=520:sample_rate=48000:duration=8,aformat=channel_layouts=stereo,volume=-18dB" \
  -fps_mode vfr \
  -c:v libx265 -preset ultrafast -tag:v hvc1 -pix_fmt yuv420p \
  -c:a aac -b:a 128k \
  "$OUT_DIR/02_mov_hevc_aac_vfr.mov"

# 3. MKV: H.264 + English AAC stereo + German AC-3 5.1 + embedded ASS & SRT
cat > "$OUT_DIR/tmp_sub.ass" << 'EOF'
[Script Info]
Title: Reprise Embedded ASS
ScriptType: v4.00+
PlayResX: 1280
PlayResY: 720

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Helvetica,44,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,1,2,20,20,40,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:03.60,Default,,0,0,0,,Look at the ridge.
Dialogue: 0,0:00:04.20,0:00:07.80,Default,,0,0,0,,We still have time.
EOF

ffmpeg -y -v error \
  -f lavfi -i "testsrc2=size=1280x720:rate=24:duration=10" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=10,aformat=channel_layouts=stereo,volume=-18dB" \
  -f lavfi -i "sine=frequency=330:sample_rate=48000:duration=10,aformat=channel_layouts=5.1,volume=-18dB" \
  -i "$OUT_DIR/tmp_sub.ass" \
  -i "$OUT_DIR/01_mp4_utf8.srt" \
  -map 0:v -map 1:a -map 2:a -map 3:s -map 4:s \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p \
  -c:a:0 aac -b:a:0 128k \
  -c:a:1 ac3 -b:a:1 384k \
  -c:s:0 ass -c:s:1 srt \
  -metadata:s:a:0 language=eng -metadata:s:a:0 title="English Main" \
  -metadata:s:a:1 language=deu -metadata:s:a:1 title="Deutsch 5.1" \
  -metadata:s:s:0 language=eng -metadata:s:s:0 title="English ASS" \
  -metadata:s:s:1 language=deu -metadata:s:s:1 title="Deutsch SRT" \
  -disposition:a:0 default -disposition:a:1 0 \
  -disposition:s:0 default -disposition:s:1 0 \
  "$OUT_DIR/03_mkv_dual_audio_ass_srt.mkv"

# 4. MKV: HEVC Main 10 (10-bit SDR) + E-AC-3 5.1
ffmpeg -y -v error \
  -f lavfi -i "testsrc2=size=1280x720:rate=24:duration=6" \
  -f lavfi -i "sine=frequency=600:sample_rate=48000:duration=6,aformat=channel_layouts=5.1,volume=-18dB" \
  -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -profile:v main10 \
  -c:a eac3 -b:a 384k \
  -metadata:s:a:0 language=eng -metadata:s:a:0 title="English E-AC-3 5.1" \
  "$OUT_DIR/04_mkv_hevc10_eac3.mkv"

# 5. WebM: VP9 + Opus, no subtitles, with voiced speech-like formant bursts for WebRTC VAD verification:
#    Silence [0.0..1.5s], Voiced burst 1 [1.5..3.5s], Silence [3.5..5.0s], Voiced burst 2 [5.0..7.5s], Silence [7.5..9.0s]
ffmpeg -y -v error \
  -f lavfi -i "testsrc2=size=640x360:rate=24:duration=9" \
  -f lavfi -i "aevalsrc='(between(t,1.5,3.5)+between(t,5.0,7.5))*(0.28*sin(2*PI*180*t)+0.22*sin(2*PI*540*t)+0.16*sin(2*PI*1180*t)+0.10*sin(2*PI*2450*t))*(0.65+0.35*sin(2*PI*4.5*t))':s=48000:d=9:c=stereo" \
  -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 400k \
  -c:a libopus -b:a 96k \
  -metadata:s:a:0 language=eng \
  "$OUT_DIR/05_webm_vp9_opus_speech.webm"

# 6. Deliberately damaged MKV file for failure & recovery verification
printf '\x1a\x45\xdf\xa3\x00\x00\x00\x00CORRUPTED_REPRISE_FIXTURE_HEADER' > "$OUT_DIR/06_damaged.mkv"

# 7. Synchronized flash/click A/V alignment check clip (white flash + 1 kHz click every 1.0 s)
ffmpeg -y -v error \
  -f lavfi -i "color=c=black:s=640x360:r=60:d=5,geq=lum='if(lt(mod(T,1),0.034),255,0)':cb=128:cr=128" \
  -f lavfi -i "aevalsrc='if(lt(mod(t,1),0.025),0.5*sin(2*PI*1000*t),0)':s=48000:d=5:c=stereo" \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p \
  -c:a aac -b:a 128k \
  "$OUT_DIR/07_flash_click_sync.mp4"

echo "Generated fixtures:"
ls -lh "$OUT_DIR"
