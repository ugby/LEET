<p align="center"><img src="app/leet_wide.png" alt="LEET" height="64"></p>

# LEET — recortador y editor de clips para Windows

LEET es un editor de videos liviano para Windows 10/11, pensado para recortar y armar clips rápido
(grabaciones de juegos, por ejemplo). Incluye **LEET Player**, un reproductor fluido hasta 4K / 120 FPS.

## Qué hace

- **Recortar sin perder calidad**: copia video y audio sin recodificar (o corte exacto al fotograma, opcional).
- **Recortar sin audio** o **solo audio con pantalla negra**.
- **Poner audio**: reemplaza o mezcla el sonido con otra pista, que se puede mover, recortar y cambiar de volumen.
- **Velocidad**: cámara lenta (0,25×, 0,5×) o más rápido (1,5×, 2×) en un tramo, sin cambiar el tono.
- **Cortar y armar**: dos pistas para juntar varios cortes de uno o más clips y exportarlos como un solo video.
- **Voz**: grabás con el micrófono mientras se reproduce el video.
- **Dibujo y texto** encima del video.
- **Convertir a MP3** videos, audios o links (con [yt-dlp](https://github.com/yt-dlp/yt-dlp), que LEET baja la primera vez con tu permiso).

Atajos: `Espacio` play/pausa · `I` / `O` marcar A / B · `C` cortar clip · `R` grabar voz · `D` dibujo · flechas = 1 s (`Shift` = 5 s).

Más detalles en [app/LEEME.txt](app/LEEME.txt).

## Instalar

Bajá **`Instalar LEET.exe`** desde la sección [Releases](../../releases) y abrilo. Se instala solo para tu usuario (no pide administrador).
Como la app no está firmada, Windows puede mostrar "Windows protegió tu PC": tocá *Más información* > *Ejecutar de todas formas*.

## Cómo está hecho

| Archivo | Qué es |
|---|---|
| `app/LEET.ps1` | El editor: interfaz WPF en PowerShell, con el motor de reproducción en C# embebido (`$nativeSrc`). |
| `app/LEETPlayer.ps1` | LEET Player, el reproductor. |
| `src/LeetLauncher.cs` | `LEET.exe` (lanzador, instalación, "Abrir con") y, con `/define:INSTALLER`, `Instalar LEET.exe`. |
| `src/Payload.cs` | Formato del paquete comprimido que lleva el instalador (LZMS + CRC32). |
| `src/build_native.ps1` | Compila el motor C# de `LEET.ps1` a `LeetNative.dll` para que la app abra más rápido. |
| `build.ps1` | Compila todo en `dist/`. |

Para leer y procesar los videos usa [FFmpeg](https://ffmpeg.org).

## Compilar

No hace falta Visual Studio: usa el compilador de C# que ya trae Windows (.NET Framework 4.x).

```powershell
# 1. Bajá un ffmpeg.exe (por ejemplo de https://www.gyan.dev/ffmpeg/builds/)
# 2. Compilá la app y el instalador:
powershell -ExecutionPolicy Bypass -File .\build.ps1 -FFmpeg C:\ruta\a\ffmpeg.exe -Installer
```

Queda la app en `dist\LEET\` y el instalador en `dist\Instalar LEET.exe`.

## Licencia

El código de LEET está bajo la [licencia MIT](LICENSE).
FFmpeg **no** está incluido en este repositorio: es un programa aparte, bajo licencia GPL v3
(ver [app/FFmpeg-LICENSE.txt](app/FFmpeg-LICENSE.txt)), que el instalador incluye sin modificar.
