param([string]$Ps1, [string]$OutDll)
# Saca el bloque $nativeSrc de LEET.ps1 y lo compila a LeetNative.dll (para que la app no compile al abrir)
$src = [IO.File]::ReadAllText($Ps1)
$a = $src.IndexOf("`$nativeSrc = @'") + "`$nativeSrc = @'".Length
$b = $src.IndexOf("`n'@", $a)
$cs = $src.Substring($a, $b - $a).Trim()
$tmp = Join-Path ([IO.Path]::GetDirectoryName($OutDll)) 'LeetNative.cs'
[IO.File]::WriteAllText($tmp, $cs)
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:library /optimize+ /out:"$OutDll" /reference:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\PresentationCore.dll" /reference:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\PresentationFramework.dll" /reference:"$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\WPF\WindowsBase.dll" /reference:System.Xaml.dll "$tmp"
$code = $LASTEXITCODE
Remove-Item $tmp
"csc exit: $code"

