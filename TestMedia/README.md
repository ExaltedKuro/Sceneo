# Simulator test video

The playback fixture is a generated 12-second H.264 pattern with two low-amplitude mono AAC diagnostic tones. The English and Spanish tags test track selection. There is no speech, music or personal footage. Run `node Scripts/check-playback.mjs "path-to-ffmpeg.exe"` from the repository root to verify decoding, frame count and tone frequencies. The simulator checks decoded samples and player state. Speaker output and real accessory changes require device testing.

To regenerate playback.mp4 in this directory on Windows, use the following command.

```powershell
ffmpeg -nostdin -v error -f lavfi -i "testsrc2=size=160x96:rate=15:duration=12" -f lavfi -i "sine=frequency=330:sample_rate=48000:duration=12,volume=0.08" -f lavfi -i "sine=frequency=660:sample_rate=48000:duration=12,volume=0.08" -map 0:v -map 1:a -map 2:a -map_metadata -1 -c:v h264_mf -pix_fmt nv12 -b:v 120k -c:a aac -b:a 48k -metadata:s:a:0 language=eng -metadata:s:a:1 language=spa -disposition:a:0 default -disposition:a:1 0 -movflags +faststart playback.mp4
```

The silent six-second H.264 clip shows a white rectangle on a black background. It contains no personal footage. The CI script copies it into the unsigned simulator build only. The app checks import, muted preview advancement, progress isolation and cleanup. The mute test checks the player setting. This fixture has no audio track.

To regenerate on Windows with an FFmpeg build that includes Media Foundation, run the following command from this directory.

```powershell
ffmpeg -f lavfi -i 'color=black:s=160x96:r=12:d=6,drawbox=x=0:y=0:w=80:h=96:color=white:t=fill' -an -map_metadata -1 -c:v h264_mf -pix_fmt nv12 -b:v 60k -movflags +faststart contrast.mp4
```
