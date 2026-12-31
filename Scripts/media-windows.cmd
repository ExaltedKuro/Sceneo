@echo off
setlocal
cd /d "%~dp0.."
if "%~1"=="" (
  echo Pass the path to ffmpeg.exe with h264_mf support.
  exit /b 2
)
set "FF=%~1"
if not defined VSCMD_VER (
  for /f "usebackq tokens=*" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do call "%%i\VC\Auxiliary\Build\vcvars64.bat"
)
if not exist .build\media mkdir .build\media
cl /nologo /W4 /WX /O2 /std:c11 /I Signal\include /Fo.build\media\ /Fe.build\media\media.exe Signal\SceneoSignal.c SignalTests\media.c || exit /b 1
call :video short "testsrc2=s=320x180:r=24:d=6" 6 0 || exit /b 1
call :video blank "color=black:s=320x180:r=24:d=25" 25 -1 || exit /b 1
call :video ending "color=black:s=320x180:r=24:d=40[a];testsrc2=s=320x180:r=24:d=20[b];[a][b]concat=n=2:v=1:a=0" 60 40 || exit /b 1
call :video portrait "testsrc2=s=180x320:r=24:d=12" 12 0 || exit /b 1
exit /b 0
:video
echo Testing %1
set "BASE=.build\media\%1"
"%FF%" -nostdin -loglevel error -y -f lavfi -i "%~2" -an -c:v h264_mf -pix_fmt nv12 -b:v 500k -movflags +faststart "%BASE%.mp4" || exit /b 1
"%FF%" -nostdin -loglevel error -y -i "%BASE%.mp4" -vf "fps=10,scale=32:18" -pix_fmt gray -f rawvideo "%BASE%.gray" || exit /b 1
.build\media\media.exe "%BASE%.gray" %3 %4 || exit /b 1
exit /b 0
