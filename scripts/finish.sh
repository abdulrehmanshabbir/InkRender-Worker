#!/usr/bin/env bash
# Join and save: check every AV1 chunk, join them without re-encoding, add the original narration,
# verify the film, then save it: straight into the user's Drive folder (resumable; Inkrender opens the upload), or
# onto the Inkrender server when Drive is switched off for this render.
source "$(dirname "$0")/lib.sh"
load_key
progress '{"stage":"joining"}'
open_package
PKG=$PWD

echo "::group::Unpack the verified chunks"
mkdir -p out/chunks
for f in "$GITHUB_WORKSPACE"/chunks/chunk-*.enc; do
  decrypt "$f" "$RUNNER_TEMP/c.tar"
  rm -f "$f"
  tar -C out/chunks -xf "$RUNNER_TEMP/c.tar"
  rm -f "$RUNNER_TEMP/c.tar"
done
ls -l out/chunks
echo "::endgroup::"

echo "::group::Install ffmpeg"
need_ffmpeg
echo "::endgroup::"

# Join the AV1 chunks without re-encoding and add the original narration (Opus, copied as it is).
# Every chunk is checked first: present, unchanged since its runner verified it, exact frame count.
OUTPUT=$(jq -r .output manifest.json)
FILM="$PKG/out/$OUTPUT"
: > "$RUNNER_TEMP/chunks.txt"
for cid in $(jq -r '.chunks[].id' manifest.json); do
  f="out/chunks/$cid.mp4"; ok="out/chunks/$cid.ok.json"
  [ -f "$f" ] && [ -f "$ok" ] || { echo "::error::chunk $cid is missing"; exit 1; }
  [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$(jq -r .sha256 "$ok")" ] || { echo "::error::chunk $cid changed after it was verified"; exit 1; }
  want=$(jq -r --arg c "$cid" '.chunks[] | select(.id == $c) | .to - .from + 1' manifest.json)
  got=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=codec_name,nb_read_packets -of csv=p=0 "$f")
  [ "$got" = "av1,$want" ] || { echo "::error::chunk $cid is $got, expected av1,$want"; exit 1; }
  echo "file '$PKG/$f'" >> "$RUNNER_TEMP/chunks.txt"
done
# The soundtrack: the package's own (Opus, copied as it is), or for cloud-audio packages the chunks' sound slices,
# stitched sample for sample (PCM), checked against the film's length, mastered (two-pass EBU R128 loudnorm) and
# encoded to Opus once.
AUDIO="$(jq -r .audio manifest.json)"
if [ "$(jq -r '.audioMode // "file"' manifest.json)" = cloud ]; then
  echo "::group::Stitch and master the soundtrack"
  : > "$RUNNER_TEMP/sound.txt"
  for cid in $(jq -r '.chunks[].id' manifest.json); do
    w="out/chunks/$cid.wav"; ok="out/chunks/$cid.ok.json"
    [ -f "$w" ] || { echo "::error::chunk $cid has no sound"; exit 1; }
    [ "$(sha256sum "$w" | cut -d' ' -f1)" = "$(jq -r .audio.sha256 "$ok")" ] || { echo "::error::the sound of chunk $cid changed after it was verified"; exit 1; }
    echo "file '$PKG/$w'" >> "$RUNNER_TEMP/sound.txt"
  done
  ffmpeg -hide_banner -v error -y -f concat -safe 0 -i "$RUNNER_TEMP/sound.txt" -c:a pcm_s16le -ar 48000 "$RUNNER_TEMP/mix.wav"
  SECS=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$RUNNER_TEMP/mix.wav")
  WANT=$(jq -r '.durationInFrames / .fps' manifest.json)
  awk -v a="$SECS" -v b="$WANT" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d < 0.2) }' || { echo "::error::the soundtrack is $SECS s, the film $WANT s"; exit 1; }
  LUFS=$(jq -r '.loudness.lufs // -14' manifest.json); TP=$(jq -r '.loudness.truePeak // -1.5' manifest.json); KBPS=$(jq -r '.loudness.kbps // 160' manifest.json)
  M=$(ffmpeg -hide_banner -i "$RUNNER_TEMP/mix.wav" -af "loudnorm=I=$LUFS:TP=$TP:LRA=11:print_format=json" -f null - 2>&1 | sed -n '/^{/,/^}/p')
  g() { jq -r ".$1" <<< "$M"; }
  ffmpeg -hide_banner -v error -y -i "$RUNNER_TEMP/mix.wav" \
    -af "loudnorm=I=$LUFS:TP=$TP:LRA=11:measured_I=$(g input_i):measured_TP=$(g input_tp):measured_LRA=$(g input_lra):measured_thresh=$(g input_thresh):offset=$(g target_offset):linear=true" \
    -ar 48000 -c:a libopus -b:a "${KBPS}k" -vbr on -application audio "$RUNNER_TEMP/mix.opus"
  echo "soundtrack: $SECS s, $(g input_i) LUFS → $LUFS LUFS"
  AUDIO="$RUNNER_TEMP/mix.opus"
  echo "::endgroup::"
fi
ffmpeg -hide_banner -v error -y -f concat -safe 0 -i "$RUNNER_TEMP/chunks.txt" -i "$AUDIO" \
  -map 0:v -map 1:a -c copy -movflags +faststart "$FILM"
FRAMES=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of csv=p=0 "$FILM")
[ "$FRAMES" = "$(jq -r .durationInFrames manifest.json)" ] || { echo "::error::the film has $FRAMES frames, expected $(jq -r .durationInFrames manifest.json)"; exit 1; }
ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$FILM" | grep . > /dev/null || { echo "::error::the film has no narration"; exit 1; }
ffprobe -v error -show_entries stream=codec_name,pix_fmt,width,height:format=duration,size,bit_rate -of compact "$FILM"
SIZE=$(stat -c %s "$FILM")
MD5=$(md5sum "$FILM" | cut -d' ' -f1)
echo "film: $SIZE bytes, md5 $MD5"

progress '{"stage":"saving"}'
TARGET=$(api POST /video-upload -H 'Content-Type: application/json' -d "{\"bytes\":$SIZE}")
MODE=$(jq -r .mode <<< "$TARGET")

if [ "$MODE" = server ]; then
  # Leave the film in the job's draft release (parts under GitHub's 2 GB limit); Inkrender then
  # downloads it directly from GitHub, at full speed, and checks size + md5 before keeping it.
  RELEASE=$(jq -r '.release // empty' <<< "$KEYJSON")
  [ -n "$RELEASE" ] || { echo "::error::Inkrender gave no release for the film"; exit 1; }
  mkdir -p "$RUNNER_TEMP/film"
  if [ "$SIZE" -le $((1900 * 1024 * 1024)) ]; then
    cp "$FILM" "$RUNNER_TEMP/film/$(safe_name "$OUTPUT")"   # one file: downloadable straight from GitHub
  else
    split -b 1900m -d -a 3 "$FILM" "$RUNNER_TEMP/film/film.part"
  fi
  PARTS=()
  for f in "$RUNNER_TEMP"/film/*; do
    name=$(basename "$f")
    echo "sending $name ($(stat -c %s "$f") bytes) to GitHub"
    gh_upload_asset "$RELEASE" "$f" "$name"
    PARTS+=("$name")
    rm -f "$f"
  done
  PJSON=$(printf '%s\n' "${PARTS[@]}" | jq -R . | jq -sc .)
  api POST /video-done -H 'Content-Type: application/json' \
    -d "{\"md5\":\"$MD5\",\"bytes\":$SIZE,\"parts\":$PJSON}" >/dev/null
  echo "film handed to Inkrender via GitHub"
  exit 0
fi

URL=$(jq -r .url <<< "$TARGET")
[ -n "$URL" ] && [ "$URL" != null ] || { echo "::error::Inkrender could not open the Drive upload"; exit 1; }
echo "::add-mask::$URL"

# Resumable upload: send what Drive hasn't got yet, ask where it got to after any failure.
sent=0
for attempt in 1 2 3 4 5 6 7 8; do
  if [ "$sent" -eq 0 ]; then
    code=$(curl -sS -o "$RUNNER_TEMP/drive.json" -w '%{http_code}' -X PUT -H "Content-Length: $SIZE" \
      --upload-file "$FILM" "$URL" || echo 000)
  else
    code=$(tail -c +"$((sent + 1))" "$FILM" | curl -sS -o "$RUNNER_TEMP/drive.json" -w '%{http_code}' -X PUT \
      -H "Content-Length: $((SIZE - sent))" -H "Content-Range: bytes $sent-$((SIZE - 1))/$SIZE" \
      --data-binary @- "$URL" || echo 000)
  fi
  if [ "$code" = 200 ] || [ "$code" = 201 ]; then break; fi
  echo "upload attempt $attempt stopped (HTTP $code); resuming"
  sleep $((attempt * 5))
  range=$(curl -sS -o /dev/null -D - -X PUT -H "Content-Length: 0" -H "Content-Range: bytes */$SIZE" "$URL" \
    | tr -d '\r' | sed -nE 's/^[Rr]ange: bytes=0-([0-9]+)$/\1/p' || true)
  sent=$(( ${range:--1} + 1 ))
done
[ "$code" = 200 ] || [ "$code" = 201 ] || { echo "::error::uploading the film to Drive failed"; exit 1; }
FILE_ID=$(jq -r .id "$RUNNER_TEMP/drive.json")
api POST /video-done -H 'Content-Type: application/json' \
  -d "{\"fileId\":\"$FILE_ID\",\"md5\":\"$MD5\",\"bytes\":$SIZE}" >/dev/null
echo "saved to Drive"
