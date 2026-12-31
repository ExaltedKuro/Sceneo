# Simulator test video

The silent six-second H.264 clip shows a white rectangle on a black background. It contains no personal footage. The CI script copies it into the unsigned simulator build only. The app checks import, muted preview advancement, progress isolation and cleanup. The mute test checks the player setting. This fixture has no audio track.

To regenerate on Windows with an FFmpeg build that includes Media Foundation, run the following command from this directory.

```powershell
ffmpeg -f lavfi -i 'color=black:s=160x96:r=12:d=6,drawbox=x=0:y=0:w=80:h=96:color=white:t=fill' -an -map_metadata -1 -c:v h264_mf -pix_fmt nv12 -b:v 60k -movflags +faststart contrast.mp4
```
