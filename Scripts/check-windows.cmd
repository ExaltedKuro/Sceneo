@echo off
setlocal
cd /d "%~dp0.."
node Scripts/check.mjs || exit /b 1
if not defined VSCMD_VER (
  for /f "usebackq tokens=*" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do call "%%i\VC\Auxiliary\Build\vcvars64.bat"
)
if not exist .build\signal mkdir .build\signal
cl /nologo /W4 /WX /O2 /std:c11 /I Signal\include /Fo.build\signal\ /Fe.build\signal\score.exe Signal\SceneoSignal.c SignalTests\score.c || exit /b 1
.build\signal\score.exe || exit /b 1
