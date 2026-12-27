# Builds "DCS Live Map.exe" with the C# compiler that comes with Windows. Build.cmd in the top folder does the same.
$csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
& $csc /nologo /target:winexe /optimize /warn:4 "/out:$PSScriptRoot\DCS Live Map.exe" `
    "/win32icon:$PSScriptRoot\..\icon.ico" "/resource:$PSScriptRoot\src\index.html,index.html" "/resource:$PSScriptRoot\src\design.html,design.html" `
    "/resource:$PSScriptRoot\dcs\LiveMap.lua,LiveMap.lua" `
    /r:System.dll /r:System.Core.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll `
    /r:System.IO.Compression.dll `
    "$PSScriptRoot\src\LiveMap.cs" "$PSScriptRoot\src\Qr.cs" "$PSScriptRoot\src\Zones.cs" "$PSScriptRoot\src\Airfields.cs"
if ($LASTEXITCODE -ne 0) { exit 1 }
'Built: DCS Live Map.exe'
