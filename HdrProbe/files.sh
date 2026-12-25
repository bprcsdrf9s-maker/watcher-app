# Makes the test files in $1.
set -e
mkdir -p $1/w && cd $1/w
git clone -q --depth 1 --filter=blob:none --sparse https://github.com/quietvoid/dovi_tool src; (cd src && git sparse-checkout set assets/tests); A=$PWD/src/assets/tests
HDR="colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:hdr10=1:repeat-headers=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400:aud=1:keyint=24:bframes=2:log-level=error"
ffmpeg -v error -y -f lavfi -i "sine=f=330:d=24" -ac 6 -c:a ac3 a.ac3
make() {  # name, frame size, seconds
  ffmpeg -v error -y -f lavfi -i "testsrc2=s=1280x720:r=24:d=$3,scale=$2,lutyuv=y=val*0.62+24:u=val:v=val,format=yuv420p10le" -c:v libx265 -preset ultrafast -crf 30 -x265-params "$HDR" -f hevc bl.hevc
  ffmpeg -v error -y -f lavfi -i "color=gray:s=1920x1080:r=24:d=$3,format=yuv420p10le" -c:v libx265 -preset ultrafast -crf 36 -x265-params "$HDR" -f hevc el.hevc
  for m in mel fel; do dovi_tool inject-rpu -i el.hevc --rpu-in $A/${m}_orig.bin -o e.hevc >/dev/null; dovi_tool mux --bl bl.hevc --el e.hevc -o p7$m.hevc >/dev/null; done
  dovi_tool inject-rpu -i bl.hevc --rpu-in $A/fel_to_81.bin -o p8.hevc >/dev/null; mv bl.hevc hdr10.hevc
  for f in hdr10 p7mel p7fel p8; do mkvmerge -q -o ../$1$f.mkv --default-duration 0:24fps $f.hevc a.ac3; done
}
make "" 1920:1080 24
make k4- 3840:2160 3
ffmpeg -v error -y -f lavfi -i "testsrc2=s=1280x720:r=24:d=24,scale=1920:1080,lutyuv=y=val*0.62+24:u=val:v=val,format=yuv420p10le" -c:v libx265 -preset ultrafast -crf 30 -x265-params "colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:repeat-headers=1:log-level=error" -f hevc hlg.hevc
mkvmerge -q -o ../hlg.mkv --default-duration 0:24fps hlg.hevc a.ac3
V="-f lavfi -i testsrc2=s=1280x720:r=24:d=24"; S="-f lavfi -i sine=f=300:d=24"
ffmpeg -v error -y $V $S -map 0 -map 1 -map 1 -map 1 -map 1 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a:0 ac3 -ac:a:0 2 -c:a:1 truehd -strict -2 -ac:a:1 6 -c:a:2 aac -ac:a:2 2 -c:a:3 eac3 -ac:a:3 6 \
 -metadata:s:a:0 language=eng -metadata:s:a:0 title=Compatibility -metadata:s:a:1 language=eng -metadata:s:a:2 language=eng -metadata:s:a:2 title="Director Commentary" -metadata:s:a:3 language=rus \
 -disposition:a:0 default -disposition:a:1 0 -disposition:a:2 0 -disposition:a:3 0 ../sound.mkv
ffmpeg -v error -y $V $S -map 0 -map 1 -map 1 -map 1 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a:0 aac -ac:a:0 2 -c:a:1 aac -ac:a:1 2 -c:a:2 ac3 -ac:a:2 6 \
 -metadata:s:a:0 language=ita -metadata:s:a:1 language=eng -metadata:s:a:2 language=eng -disposition:a:0 default -disposition:a:1 0 -disposition:a:2 0 ../sound.mp4
cd ..; rm -rf w; ls -la
