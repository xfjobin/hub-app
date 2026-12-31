#!/bin/bash
# A test video for Film for Claude: three views of a panel, with shaky blurred moves between them, and three things said
# by the Mac's own voices: French (Québec), English, then French with English words. Also the same without a voice.
set -euo pipefail
out=$1; mkdir -p "$out"; here=$(cd "$(dirname "$0")" && pwd)
FR=$(say -v '?' | grep fr_CA | head -1 | sed -E 's/ +fr_CA.*//'); FR=${FR:-Thomas}
EN=$(say -v '?' | grep en_US | grep -E '^(Samantha|Alex)' | head -1 | sed -E 's/ +en_US.*//'); EN=${EN:-Samantha}
echo "voices: $FR / $EN"
say -v "$FR" -o "$out/a.aiff" "Ça, c'est le panneau électrique du garage."
say -v "$EN" -o "$out/b.aiff" "This breaker here is loose, look at the screw."
say -v "$FR" -o "$out/c.aiff" "Je pense qu'il faut changer le breaker de quinze ampères pour un vingt."
# each view: 5 s, the last 0.8 s blurred like a fast move
for i in 1 2 3; do
  ffmpeg -v error -y -loop 1 -t 5 -i "$here/fixtures/film/$i.jpg" -r 30 \
    -vf "scale=1080:1920,crop=1060:1900:'10+6*sin(t*3)':'10+5*cos(t*2)',scale=1080:1920,boxblur=30:2:enable='gte(t,4.2)'" \
    -c:v libx264 -pix_fmt yuv420p "$out/v$i.mp4"
done
printf "file 'v1.mp4'\nfile 'v2.mp4'\nfile 'v3.mp4'\n" > "$out/list.txt"
ffmpeg -v error -y -f concat -i "$out/list.txt" -c copy "$out/v.mp4"
ffmpeg -v error -y -i "$out/v.mp4" -i "$out/a.aiff" -i "$out/b.aiff" -i "$out/c.aiff" -f lavfi -t 15 -i "anoisesrc=c=pink:a=0.01" \
  -filter_complex "[1]adelay=700:all=1[a];[2]adelay=5400:all=1[b];[3]adelay=10300:all=1[c];[a][b][c][4]amix=inputs=4:normalize=0:duration=longest[s]" \
  -map 0:v -map "[s]" -t 15.5 -c:v copy -c:a aac -ar 44100 "$out/talk.mov"
ffmpeg -v error -y -i "$out/v.mp4" -f lavfi -t 15 -i "anoisesrc=c=pink:a=0.01" -map 0:v -map 1:a -c:v copy -c:a aac "$out/silent.mov"
# On a loud site: the same voice under a lot of noise, and noise with bangs and nobody talking.
ffmpeg -v error -y -i "$out/talk.mov" -f lavfi -t 15.5 -i "anoisesrc=c=brown:a=0.35" -f lavfi -t 15.5 -i "anoisesrc=c=pink:a=0.05" \
  -filter_complex "[0:a][1][2]amix=inputs=3:normalize=0:duration=first[s]" -map 0:v -map "[s]" -c:v copy -c:a aac "$out/noisy.mov"
ffmpeg -v error -y -i "$out/v.mp4" -f lavfi -t 15 -i "aevalsrc='0.5*(random(0)-0.5)*lt(mod(t,2.1),0.25)+0.03*(random(1)-0.5)'" \
  -map 0:v -map 1:a -c:v copy -c:a aac "$out/bangs.mov"
