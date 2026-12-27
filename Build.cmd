@echo off
rem Builds "DCS Live Map.exe" with the C# compiler that comes with Windows. No other tools needed.
setlocal
set "HERE=%~dp0"
set "SRC=%HERE%app\source"
set "CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%CSC%" (
  echo The Windows C# compiler was not found at:
  echo   %CSC%
  goto end
)
if not exist "%HERE%build" mkdir "%HERE%build"
rem A picture of the C-130J CNI-MU for the CNI page is built in only if you have put one here. Without it the page draws the unit.
set "PIC="
if exist "%SRC%\src\cni.webp" set PIC="/resource:%SRC%\src\cni.webp,cni.webp"
"%CSC%" /nologo /target:winexe /optimize /warn:4 "/out:%HERE%build\DCS Live Map.exe" "/win32icon:%HERE%app\icon.ico" ^
  "/resource:%SRC%\src\index.html,index.html" "/resource:%SRC%\src\design.html,design.html" "/resource:%SRC%\dcs\LiveMap.lua,LiveMap.lua" %PIC% ^
  /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.IO.Compression.dll ^
  "%SRC%\src\LiveMap.cs" "%SRC%\src\Qr.cs" "%SRC%\src\Zones.cs" "%SRC%\src\Airfields.cs"
if errorlevel 1 (
  echo.
  echo The build failed. The messages above say why.
) else (
  echo.
  echo Built: build\DCS Live Map.exe
)
:end
if not "%~1"=="quiet" pause
