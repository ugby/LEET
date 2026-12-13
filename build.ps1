# Compila LEET en la carpeta dist\ usando el compilador de C# que viene con Windows (.NET Framework 4.x).
#   .\build.ps1                       -> dist\LEET\ (la app lista para usar, sin FFmpeg)
#   .\build.ps1 -FFmpeg C:\ruta\ffmpeg.exe -Installer
#                                     -> ademas copia FFmpeg y arma dist\Instalar LEET.exe
param([string]$FFmpeg, [switch]$Installer)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$net  = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319"
$csc  = "$net\csc.exe"
$out  = Join-Path $root 'dist\LEET'
New-Item -ItemType Directory -Force $out | Out-Null

# 1. Archivos de la app
Copy-Item "$root\app\*" $out -Force

# 2. Motor nativo (el bloque C# que esta dentro de LEET.ps1) -> LeetNative.dll
& "$root\src\build_native.ps1" -Ps1 "$out\LEET.ps1" -OutDll "$out\LeetNative.dll"

# 3. Lanzador LEET.exe
& $csc /nologo /target:winexe /optimize+ /win32icon:"$root\src\leet.ico" /out:"$out\LEET.exe" `
    /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "$root\src\LeetLauncher.cs"
if ($LASTEXITCODE) { throw "No compilo LEET.exe" }

# 4. FFmpeg (no esta en el repo: bajalo de https://www.gyan.dev/ffmpeg/builds/ o https://ffmpeg.org)
if ($FFmpeg) { Copy-Item $FFmpeg "$out\ffmpeg.exe" -Force }
if (-not (Test-Path "$out\ffmpeg.exe")) { Write-Warning "Falta ffmpeg.exe en $out (pasalo con -FFmpeg). Sin eso LEET no puede abrir videos." }

# 5. Instalador de un solo archivo
if ($Installer) {
    if (-not (Test-Path "$out\ffmpeg.exe")) { throw "Para el instalador hace falta -FFmpeg" }
    $tmp = Join-Path $root 'dist\_pkg'; New-Item -ItemType Directory -Force $tmp | Out-Null
    Add-Type -Path "$root\src\Payload.cs"
    $editor = 'LEET.exe','LEET.ps1','LeetNative.dll','leet.png','leet_wide.png','ffmpeg.exe','FFmpeg-LICENSE.txt','LEEME.txt' |
              ForEach-Object { Join-Path $out $_ } | Where-Object { Test-Path $_ }
    [LeetPkg]::Build([string[]]$editor, "$tmp\editor.pkg")
    [LeetPkg]::Build([string[]]@("$out\LEETPlayer.ps1"), "$tmp\player.pkg")
    & $csc /nologo /target:winexe /optimize+ /define:INSTALLER /main:Program /win32icon:"$root\src\leet.ico" `
        /out:"$root\dist\Instalar LEET.exe" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll `
        /resource:"$tmp\editor.pkg",editor.pkg /resource:"$tmp\player.pkg",player.pkg `
        "$root\src\LeetLauncher.cs" "$root\src\Payload.cs"
    if ($LASTEXITCODE) { throw "No compilo el instalador" }
    Remove-Item $tmp -Recurse -Force
}
"Listo: $out"
