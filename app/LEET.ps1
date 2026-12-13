param([string]$InitialFile)

# Recortador de clips: recorta sin perder calidad, quita el audio o deja solo el audio con pantalla negra.
# Requiere FFmpeg (winget install Gyan.FFmpeg).

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

trap {
    [Windows.MessageBox]::Show("LEET no pudo arrancar:`n`n$($_.Exception.Message)", 'LEET', 'OK', 'Error') | Out-Null
    exit 1
}

$inv = [Globalization.CultureInfo]::InvariantCulture

# Código nativo: ícono en la barra de tareas, barra de título oscura, micrófono (MCI) y forma de onda.
# Va precompilado en LeetNative.dll para que la app abra rápido; si falta, se compila desde este texto.
$nativeSrc = @'
using System;
using System.IO;
using System.Text;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using System.Text.RegularExpressions;

namespace LeetNative {
    public static class Shell {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        public static extern int SetCurrentProcessExplicitAppUserModelID(string id);
    }

    public static class Dwm {
        [DllImport("dwmapi.dll")]
        public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    }

    // Arranca un programa de consola sin ventana y va guardando lo que escribe en un archivo de texto
    // (para leer el progreso de yt-dlp mientras trabaja).
    public static class ProcTee {
        public static Process Start(string exe, string args, string logPath) {
            var psi = new ProcessStartInfo(exe, args);
            psi.UseShellExecute = false; psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = Encoding.UTF8; psi.StandardErrorEncoding = Encoding.UTF8;
            var w = new StreamWriter(new FileStream(logPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite), new UTF8Encoding(false));
            w.AutoFlush = true;
            var gate = new object();
            var p = new Process(); p.StartInfo = psi; p.EnableRaisingEvents = true;
            DataReceivedEventHandler h = delegate (object s, DataReceivedEventArgs e) { if (e.Data != null) lock (gate) { try { w.WriteLine(e.Data); } catch { } } };
            p.OutputDataReceived += h; p.ErrorDataReceived += h;
            p.Exited += delegate { System.Threading.Thread.Sleep(200); lock (gate) { try { w.Dispose(); } catch { } } };
            p.Start();
            p.BeginOutputReadLine(); p.BeginErrorReadLine();
            try { p.PriorityClass = ProcessPriorityClass.BelowNormal; } catch { }
            return p;
        }
    }

    public static class Mci {
        [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
        static extern int mciSendString(string command, StringBuilder ret, int retLen, IntPtr callback);
        [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
        static extern bool mciGetErrorString(int err, StringBuilder text, int len);

        // devuelve "" si salió bien, o el texto del error
        public static string Send(string command) {
            int r = mciSendString(command, null, 0, IntPtr.Zero);
            if (r == 0) return "";
            var sb = new StringBuilder(256);
            mciGetErrorString(r, sb, sb.Capacity);
            return sb.Length > 0 ? sb.ToString() : ("error MCI " + r);
        }
    }

    public static class Wave {
        static bool Parse(byte[] b, out int ch, out int rate, out int bits, out int dataOff, out int dataLen) {
            ch = 1; rate = 48000; bits = 16; dataOff = -1; dataLen = 0;
            if (b.Length < 12 || Encoding.ASCII.GetString(b, 0, 4) != "RIFF") return false;
            int pos = 12;
            while (pos + 8 <= b.Length) {
                string id = Encoding.ASCII.GetString(b, pos, 4);
                int len = BitConverter.ToInt32(b, pos + 4);
                if (id == "fmt ") {
                    ch = BitConverter.ToInt16(b, pos + 10);
                    rate = BitConverter.ToInt32(b, pos + 12);
                    bits = BitConverter.ToInt16(b, pos + 22);
                } else if (id == "data") {
                    dataOff = pos + 8;
                    dataLen = Math.Min(len, b.Length - dataOff);
                    return true;
                }
                if (len < 0) return false;
                pos += 8 + len + (len & 1);
            }
            return false;
        }

        public static double Length(string path) {
            int ch, rate, bits, off, len;
            var b = File.ReadAllBytes(path);
            if (!Parse(b, out ch, out rate, out bits, out off, out len) || rate <= 0) return 0;
            return (double)len / (rate * ch * Math.Max(1, bits / 8));
        }

        // pico por cada 1/perSecond de segundo, normalizado a 0..1
        public static float[] Peaks(string path, int perSecond) {
            int ch, rate, bits, off, len;
            var b = File.ReadAllBytes(path);
            if (!Parse(b, out ch, out rate, out bits, out off, out len) || bits != 16) return new float[0];
            int frame = 2 * ch;
            long frames = len / frame;
            int spb = Math.Max(1, rate / perSecond);
            int n = (int)((frames + spb - 1) / spb);
            var r = new float[n];
            for (long f = 0; f < frames; f++) {
                int v = Math.Abs((int)BitConverter.ToInt16(b, off + (int)(f * frame)));
                int i = (int)(f / spb);
                if (v > r[i]) r[i] = v;
            }
            float mx = 1;
            foreach (var x in r) if (x > mx) mx = x;
            for (int i = 0; i < n; i++) r[i] /= mx;
            return r;
        }

        // geometría de la forma de onda (barras verticales) para el tramo [tIn, tOut] del audio
        public static string WavePath(float[] peaks, double tIn, double tOut, int n, double step, double x0, double h, double scale) {
            if (peaks == null || n <= 0) return "";
            var inv = CultureInfo.InvariantCulture;
            var sb = new StringBuilder(n * 26);
            double span = tOut - tIn, half = h / 2;
            for (int i = 0; i < n; i++) {
                int a = (int)((tIn + span * i / n) * 100), b = (int)((tIn + span * (i + 1) / n) * 100);
                float m = 0;
                for (int k = Math.Max(0, a); k <= b && k < peaks.Length; k++) if (peaks[k] > m) m = peaks[k];
                double amp = Math.Max(0.8, m * scale * (half - 7));
                double x = x0 + i * step + 1.5;
                sb.AppendFormat(inv, "M{0:0.#},{1:0.#}L{0:0.#},{2:0.#}", x, half - amp, half + amp);
            }
            return sb.ToString();
        }
    }

    // ===================================================================================================
    // ClipPlayer: reproductor propio. Imita lo que la app usaba del MediaElement de Windows (Source,
    // Position, Play, Pause, Stop, IsMuted, eventos MediaOpened / MediaFailed / MediaEnded), pero:
    //   - la IMAGEN la decodifica FFmpeg y se dibuja en un WriteableBitmap (fluido hasta 1080p 120 FPS);
    //   - el SONIDO lo decodifica FFmpeg y sale por waveOut; lo reproducido es el reloj (sincronía);
    //   - abre cualquier formato que FFmpeg entienda (mp4, mkv, mov, HEVC, AV1, VP9…).
    // ===================================================================================================
    public sealed class ClipPlayer {
        sealed class Frame { public double T; public byte[] Px; }
        sealed class Info { public double Duration, Fps; public int W, H; public bool HasAudio; }

        public string FfmpegPath { get; set; }
        public double Opacity { get; set; }
        public bool HasVideo { get; private set; }
        public bool HasAudio { get; private set; }
        public int NaturalVideoWidth { get; private set; }
        public int NaturalVideoHeight { get; private set; }
        public Duration NaturalDuration { get { return dur > 0 ? new Duration(TimeSpan.FromSeconds(dur)) : Duration.Automatic; } }
        public WriteableBitmap Bitmap { get; private set; }
        public bool IsMuted { get; set; }
        double volume = 1;
        public double Volume { get { return volume; } set { volume = Math.Max(0, Math.Min(1, value)); } }
        public bool IsPlaying { get { return playing; } }
        // calidad de la imagen: lado mayor máximo en píxeles y cuadros por segundo máximos
        // (el editor usa 960 / 60 para ir liviano; el reproductor usa 1920 / 120 para calidad completa)
        int maxSize = 960; double maxFps = 60;
        public int MaxSize { get { return maxSize; } set { maxSize = Math.Max(320, value); } }
        public double MaxFps { get { return maxFps; } set { maxFps = Math.Max(15, Math.Min(240, value)); } }
        public double DurationSeconds { get { return dur; } }
        public int FramesShown { get; private set; }
        public event EventHandler MediaOpened, MediaFailed, MediaEnded;
        // velocidad de reproducción (cámara lenta / rápida): el sonido va con atempo (sin cambiar el tono) y el reloj
        // avanza rate segundos de video por segundo real. Para cámara lenta se decodifican más cuadros por segundo y,
        // si hay una copia liviana con menos cuadros, se lee el original (SlowSource) para que se vea fluido.
        double rate = 1, srcFps = 60;
        public string SlowSource { get; set; }
        public double SlowSourceFps { get; set; }
        public double SpeedRatio { get { return rate; } set { SetRate(value); } }
        void SetRate(double r) {
            r = Math.Max(0.25, Math.Min(4.0, r));
            if (Math.Abs(r - rate) < 0.001) return;
            if (playing) { basePos = Clock(); StopAudio(); sw.Restart(); }
            rate = r;
            if (!opened) return;
            if (playing) StartAudio(basePos);
            if (HasVideo) StartVideoAt(basePos);
            Wake();
        }

        readonly Dispatcher ui;
        Uri source;
        string path;
        double dur;
        int openGen;
        bool opened, playing;
        double basePos;
        readonly Stopwatch sw = new Stopwatch();
        AudioOut audio;

        public ClipPlayer() { ui = Dispatcher.CurrentDispatcher; }

        public Uri Source { get { return source; } set { source = value; Open(value); } }

        public TimeSpan Position {
            get { return TimeSpan.FromSeconds(Clock()); }
            set { Seek(value.TotalSeconds); }
        }

        double Clock() {
            if (!playing) return basePos;
            double t = audio != null ? basePos + audio.PlayedSeconds * rate : basePos + sw.Elapsed.TotalSeconds * rate;
            return dur > 0 ? Math.Min(t, dur) : t;
        }

        // ---------------------------------------------------------------- abrir / cerrar
        void Open(Uri u) {
            CloseInternal();
            if (u == null) return;
            path = u.LocalPath;
            int myGen = ++openGen;
            string ff = FfmpegPath, p = path;
            ThreadPool.QueueUserWorkItem(delegate {
                Info info = Probe(ff, p);
                ui.BeginInvoke(new Action(delegate {
                    if (myGen != openGen) return;
                    if (info == null || info.Duration <= 0 || (info.W <= 0 && !info.HasAudio)) {
                        var f = MediaFailed; if (f != null) f(this, EventArgs.Empty); return;
                    }
                    dur = info.Duration; HasAudio = info.HasAudio; HasVideo = info.W > 0;
                    NaturalVideoWidth = info.W; NaturalVideoHeight = info.H;
                    if (HasVideo) {
                        // vista dentro de 960x960 (1080p -> 960x540), tamaños pares
                        double sc = Math.Min(1.0, Math.Min((double)maxSize / info.W, (double)maxSize / info.H));
                        vw = Math.Max(2, (int)(Math.Round(info.W * sc / 2) * 2));
                        vh = Math.Max(2, (int)(Math.Round(info.H * sc / 2) * 2));
                        vfps = info.Fps > 1 ? Math.Min(maxFps, info.Fps) : Math.Min(60.0, maxFps);
                        srcFps = info.Fps > 1 ? info.Fps : vfps;
                        Bitmap = new WriteableBitmap(vw, vh, 96, 96, PixelFormats.Bgra32, null);
                        lock (gate) pool.Clear();
                    } else Bitmap = null;
                    basePos = 0; playing = false; opened = true;
                    if (HasVideo) { Wake(); StartVideoAt(0); }
                    var h = MediaOpened; if (h != null) h(this, EventArgs.Empty);
                }));
            });
        }

        public void Close() { CloseInternal(); source = null; }

        void CloseInternal() {
            openGen++;
            playing = false; opened = false;
            StopAudio(); StopVideo();
            if (hooked) { CompositionTarget.Rendering -= OnRender; hooked = false; }
            dur = 0; basePos = 0; HasVideo = false; HasAudio = false;
        }

        static Info Probe(string ff, string p) {
            try {
                var psi = new ProcessStartInfo(ff, "-hide_banner -nostdin -i \"" + p + "\"");
                psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.RedirectStandardError = true;
                using (var pr = Process.Start(psi)) {
                    string err = pr.StandardError.ReadToEnd();
                    pr.WaitForExit(5000);
                    var inv = CultureInfo.InvariantCulture;
                    var info = new Info();
                    var m = Regex.Match(err, @"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)");
                    if (m.Success) info.Duration = int.Parse(m.Groups[1].Value) * 3600 + int.Parse(m.Groups[2].Value) * 60 + double.Parse(m.Groups[3].Value, inv);
                    var v = Regex.Match(err, @"Stream #\d+:\d+[^\r\n]*?Video:[^\r\n]*?,\s*(\d{2,5})x(\d{2,5})");
                    if (v.Success) { info.W = int.Parse(v.Groups[1].Value); info.H = int.Parse(v.Groups[2].Value); }
                    var fr = Regex.Match(err, @"Video:[^\r\n]*?,\s*([\d.]+)\s*fps");
                    if (fr.Success) info.Fps = double.Parse(fr.Groups[1].Value, inv);
                    else { var tb = Regex.Match(err, @"Video:[^\r\n]*?,\s*([\d.]+)\s*tbr"); if (tb.Success) info.Fps = double.Parse(tb.Groups[1].Value, inv); }
                    info.HasAudio = Regex.IsMatch(err, @"Stream #\d+:\d+[^\r\n]*?Audio:");
                    return info;
                }
            } catch { return null; }
        }

        // ---------------------------------------------------------------- transporte
        public void Play() {
            if (!opened) return;
            if (playing) return;
            if (dur > 0 && basePos >= dur - 0.03) basePos = 0;
            playing = true;
            sw.Restart();
            StartAudio(basePos);
            Wake();
        }

        public void Pause() {
            if (!opened) return;
            if (playing) { basePos = Clock(); playing = false; }
            StopAudio(); sw.Stop();
            Wake();
        }

        public void Stop() { Pause(); basePos = 0; Wake(); }

        void Seek(double t) {
            if (t < 0) t = 0;
            if (dur > 0 && t > dur) t = dur;
            basePos = t;
            if (playing) { StopAudio(); sw.Restart(); StartAudio(t); }
            Wake();
        }

        void StartAudio(double t) {
            if (!HasAudio || string.IsNullOrEmpty(FfmpegPath)) return;
            var a = new AudioOut(this);
            audio = a.Start(FfmpegPath, path, t, rate) ? a : null;
        }

        void StopAudio() {
            var a = audio; audio = null;
            if (a != null) a.Stop();
        }

        // ---------------------------------------------------------------- bucle de dibujo
        bool hooked;
        DateTime idleSince = DateTime.UtcNow;
        double lastClock = -1;

        public void Wake() {
            idleSince = DateTime.UtcNow;
            if (opened && !hooked) { CompositionTarget.Rendering += OnRender; hooked = true; }
        }

        void OnRender(object sender, EventArgs e) {
            if (!opened) return;
            // el audio se terminó antes que el video: se sigue con reloj de cronómetro desde ahí
            if (playing && audio != null && audio.Drained) {
                basePos += audio.PlayedSeconds * rate; StopAudio(); sw.Restart();
            }
            double c = Clock();
            if (playing && dur > 0 && c >= dur - 0.005) {
                basePos = dur; playing = false; StopAudio(); sw.Stop();
                var h = MediaEnded;
                if (h != null) ui.BeginInvoke(new Action(delegate { h(this, EventArgs.Empty); }));
            }
            bool busy = false;
            if (HasVideo) busy = RenderVideo(c);
            var now = DateTime.UtcNow;
            if (playing || busy || c != lastClock) idleSince = now;
            lastClock = c;
            if ((now - idleSince).TotalSeconds > 1.5 && hooked) { CompositionTarget.Rendering -= OnRender; hooked = false; }
        }

        // ---------------------------------------------------------------- video (FFmpeg -> WriteableBitmap)
        readonly object gate = new object();
        readonly Queue<Frame> queue = new Queue<Frame>();
        readonly Stack<byte[]> pool = new Stack<byte[]>();
        const int MaxQueue = 10;
        int vw, vh; double vfps = 60;
        Process vproc; long vgen;
        double streamStart, shownT = -1;
        DateTime lastRestart = DateTime.MinValue;

        void StopVideo() {
            lock (gate) { vgen++; queue.Clear(); Monitor.PulseAll(gate); }
            var p = vproc; vproc = null;
            if (p != null) { try { if (!p.HasExited) p.Kill(); } catch { } }
        }

        void StartVideoAt(double t) {
            StopVideo();
            if (t < 0) t = 0;
            long myGen; lock (gate) { myGen = vgen; }
            streamStart = t; shownT = -1; lastRestart = DateTime.UtcNow;
            string src = path; double fpsOut = vfps;
            if (rate < 0.99) {
                // cámara lenta: más cuadros por segundo de video para que en pantalla siga siendo fluido
                double have = srcFps;
                string slow = SlowSource;
                if (!string.IsNullOrEmpty(slow) && SlowSourceFps > srcFps + 0.5 && File.Exists(slow)) { src = slow; have = SlowSourceFps; }
                fpsOut = Math.Max(vfps, Math.Min(Math.Min(have, 240.0), vfps / rate));
            }
            string args = string.Format(CultureInfo.InvariantCulture,
                "-hide_banner -nostdin -loglevel error -threads 0 -ss {0:0.###} -i \"{1}\" -map 0:v:0 -an -sn -dn " +
                "-vf \"fps={2:0.###},scale={3}:{4}:flags=fast_bilinear\" -pix_fmt bgra -f rawvideo -",
                t, src, fpsOut, vw, vh);
            var psi = new ProcessStartInfo(FfmpegPath, args);
            psi.UseShellExecute = false; psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            Process p;
            try { p = Process.Start(psi); } catch { return; }
            p.ErrorDataReceived += delegate { };
            p.BeginErrorReadLine();
            vproc = p;
            Stream s = p.StandardOutput.BaseStream;
            int w = vw, h = vh; double fps = fpsOut;
            var th = new Thread(delegate () { ReadVideo(s, myGen, t, w, h, fps); });
            th.IsBackground = true;
            th.Start();
        }

        void ReadVideo(Stream s, long myGen, double t0, int w, int h, double fps) {
            int size = w * h * 4;
            long idx = 0;
            try {
                while (true) {
                    byte[] buf;
                    lock (gate) { buf = pool.Count > 0 ? pool.Pop() : null; }
                    if (buf == null || buf.Length != size) buf = new byte[size];
                    int got = 0;
                    while (got < size) {
                        int n = s.Read(buf, got, size - got);
                        if (n <= 0) return;
                        got += n;
                    }
                    var f = new Frame { T = t0 + idx / fps, Px = buf };
                    idx++;
                    lock (gate) {
                        while (queue.Count >= MaxQueue && myGen == vgen) Monitor.Wait(gate, 100);
                        if (myGen != vgen) return;
                        queue.Enqueue(f);
                    }
                }
            } catch { }
        }

        // devuelve true si todavía está esperando cuadros (para no dormirse)
        bool RenderVideo(double c) {
            Frame show = null;
            bool restart = false, waiting = false;
            lock (gate) {
                if (c < streamStart - 0.03 || (shownT >= 0 && c < shownT - 0.2)) restart = true;
                else {
                    while (queue.Count > 0 && queue.Peek().T <= c + 0.004) {
                        var f = queue.Dequeue();
                        if (show != null) pool.Push(show.Px);
                        show = f;
                    }
                    Monitor.PulseAll(gate);
                    double last = show != null ? show.T : (shownT >= 0 ? shownT : streamStart);
                    bool nearEnd = dur > 0 && c >= dur - 0.25;
                    if (!nearEnd && c - last > 0.5 && (DateTime.UtcNow - lastRestart).TotalMilliseconds > 250) restart = true;
                    waiting = shownT < 0 && show == null;
                }
            }
            if (show != null && Bitmap != null && show.Px.Length == vw * vh * 4) {
                Bitmap.WritePixels(new Int32Rect(0, 0, vw, vh), show.Px, vw * 4, 0);
                shownT = show.T;
                FramesShown++;
                lock (gate) pool.Push(show.Px);
            }
            if (restart && (DateTime.UtcNow - lastRestart).TotalMilliseconds >= 60) { StartVideoAt(c); waiting = true; }
            return waiting || restart;
        }

        // ---------------------------------------------------------------- audio (FFmpeg -> waveOut)
        sealed class AudioOut {
            [StructLayout(LayoutKind.Sequential, Pack = 2)]
            struct WAVEFORMATEX { public ushort wFormatTag, nChannels; public uint nSamplesPerSec, nAvgBytesPerSec; public ushort nBlockAlign, wBitsPerSample, cbSize; }
            [StructLayout(LayoutKind.Sequential)]
            struct WAVEHDR { public IntPtr lpData; public uint dwBufferLength, dwBytesRecorded; public IntPtr dwUser; public uint dwFlags, dwLoops; public IntPtr lpNext, reserved; }
            [StructLayout(LayoutKind.Explicit, Size = 12)]
            struct MMTIME { [FieldOffset(0)] public uint wType; [FieldOffset(4)] public uint u; }

            [DllImport("winmm.dll")] static extern int waveOutOpen(out IntPtr hwo, uint dev, ref WAVEFORMATEX fmt, IntPtr cb, IntPtr inst, uint flags);
            [DllImport("winmm.dll")] static extern int waveOutPrepareHeader(IntPtr hwo, IntPtr hdr, int size);
            [DllImport("winmm.dll")] static extern int waveOutUnprepareHeader(IntPtr hwo, IntPtr hdr, int size);
            [DllImport("winmm.dll")] static extern int waveOutWrite(IntPtr hwo, IntPtr hdr, int size);
            [DllImport("winmm.dll")] static extern int waveOutReset(IntPtr hwo);
            [DllImport("winmm.dll")] static extern int waveOutClose(IntPtr hwo);
            [DllImport("winmm.dll")] static extern int waveOutGetPosition(IntPtr hwo, ref MMTIME mmt, int size);

            const int Rate = 48000, BytesPerFrame = 4, BufFrames = 2400, NBuf = 8;   // 50 ms x 8
            const int WHDR_PREPARED = 2, WHDR_INQUEUE = 0x10;
            static readonly int HdrSize = Marshal.SizeOf(typeof(WAVEHDR));
            static readonly int FlagsOff = (int)Marshal.OffsetOf(typeof(WAVEHDR), "dwFlags");

            readonly ClipPlayer owner;
            IntPtr hwo;
            Process proc;
            IntPtr[] hdrs = new IntPtr[NBuf], datas = new IntPtr[NBuf];
            volatile bool stop, eof, drained;
            readonly object devLock = new object();

            public AudioOut(ClipPlayer owner) { this.owner = owner; }
            public bool Drained { get { return drained; } }

            public double PlayedSeconds {
                get {
                    lock (devLock) {
                        if (hwo == IntPtr.Zero) return 0;
                        var mm = new MMTIME { wType = 2 };   // TIME_SAMPLES
                        if (waveOutGetPosition(hwo, ref mm, 12) != 0) return 0;
                        if (mm.wType == 2) return mm.u / (double)Rate;
                        if (mm.wType == 4) return mm.u / (double)(Rate * BytesPerFrame);
                        return 0;
                    }
                }
            }

            static string Atempo(double r) {
                var parts = new List<string>();
                while (r < 0.5) { parts.Add("atempo=0.5"); r /= 0.5; }
                while (r > 2.0) { parts.Add("atempo=2.0"); r /= 2.0; }
                if (Math.Abs(r - 1) > 0.0001) parts.Add("atempo=" + r.ToString("0.####", CultureInfo.InvariantCulture));
                return string.Join(",", parts.ToArray());
            }

            public bool Start(string ff, string path, double t, double speed) {
                var fmt = new WAVEFORMATEX { wFormatTag = 1, nChannels = 2, nSamplesPerSec = Rate, nAvgBytesPerSec = Rate * BytesPerFrame, nBlockAlign = BytesPerFrame, wBitsPerSample = 16, cbSize = 0 };
                IntPtr h;
                if (waveOutOpen(out h, 0xFFFFFFFF, ref fmt, IntPtr.Zero, IntPtr.Zero, 0) != 0) return false;
                hwo = h;
                for (int i = 0; i < NBuf; i++) {
                    hdrs[i] = Marshal.AllocHGlobal(HdrSize);
                    for (int b = 0; b < HdrSize; b += 4) Marshal.WriteInt32(hdrs[i], b, 0);
                    datas[i] = Marshal.AllocHGlobal(BufFrames * BytesPerFrame);
                }
                string args = string.Format(CultureInfo.InvariantCulture,
                    "-hide_banner -nostdin -loglevel error -ss {0:0.###} -i \"{1}\" -map 0:a:0 -vn -sn -dn {3}-ac 2 -ar {2} -f s16le -", t, path, Rate,
                    Math.Abs(speed - 1) > 0.001 ? "-af \"" + Atempo(speed) + "\" " : "");
                var psi = new ProcessStartInfo(ff, args);
                psi.UseShellExecute = false; psi.CreateNoWindow = true;
                psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
                try { proc = Process.Start(psi); } catch { Cleanup(); return false; }
                proc.ErrorDataReceived += delegate { };
                proc.BeginErrorReadLine();
                var th = new Thread(Loop);
                th.IsBackground = true;
                th.Start();
                return true;
            }

            public void Stop() {
                stop = true;
                try { if (proc != null && !proc.HasExited) proc.Kill(); } catch { }
            }

            bool InQueue(int i) { return (Marshal.ReadInt32(hdrs[i], FlagsOff) & WHDR_INQUEUE) != 0; }

            void Loop() {
                int size = BufFrames * BytesPerFrame;
                var tmp = new byte[size];
                int i = 0;
                try {
                    Stream s = proc.StandardOutput.BaseStream;
                    while (!stop) {
                        while (!stop && InQueue(i)) Thread.Sleep(3);
                        if (stop) break;
                        if ((Marshal.ReadInt32(hdrs[i], FlagsOff) & WHDR_PREPARED) != 0) waveOutUnprepareHeader(hwo, hdrs[i], HdrSize);
                        int got = 0;
                        while (got < size) { int n = s.Read(tmp, got, size - got); if (n <= 0) break; got += n; }
                        got -= got % BytesPerFrame;
                        if (got <= 0) { eof = true; break; }
                        ApplyVolume(tmp, got);
                        Marshal.Copy(tmp, 0, datas[i], got);
                        var hd = new WAVEHDR { lpData = datas[i], dwBufferLength = (uint)got };
                        Marshal.StructureToPtr(hd, hdrs[i], false);
                        waveOutPrepareHeader(hwo, hdrs[i], HdrSize);
                        waveOutWrite(hwo, hdrs[i], HdrSize);
                        if (got < size) { eof = true; break; }
                        i = (i + 1) % NBuf;
                    }
                    if (eof) {
                        bool any = true;
                        while (!stop && any) { any = false; for (int k = 0; k < NBuf; k++) if (InQueue(k)) any = true; if (any) Thread.Sleep(5); }
                        drained = true;
                        while (!stop) Thread.Sleep(10);   // el dispositivo sigue abierto para que la posición siga valiendo
                    }
                } catch { }
                finally { Cleanup(); }
            }

            void ApplyVolume(byte[] b, int len) {
                if (owner.IsMuted) { Array.Clear(b, 0, len); return; }
                double v = owner.Volume;
                if (v >= 0.999) return;
                for (int k = 0; k + 1 < len; k += 2) {
                    int x = (short)(b[k] | (b[k + 1] << 8));
                    x = (int)(x * v);
                    b[k] = (byte)x; b[k + 1] = (byte)(x >> 8);
                }
            }

            void Cleanup() {
                try { if (proc != null && !proc.HasExited) proc.Kill(); } catch { }
                lock (devLock) {
                    if (hwo != IntPtr.Zero) {
                        waveOutReset(hwo);
                        for (int k = 0; k < NBuf; k++)
                            if (hdrs[k] != IntPtr.Zero && (Marshal.ReadInt32(hdrs[k], FlagsOff) & WHDR_PREPARED) != 0) waveOutUnprepareHeader(hwo, hdrs[k], HdrSize);
                        waveOutClose(hwo);
                        hwo = IntPtr.Zero;
                    }
                }
                for (int k = 0; k < NBuf; k++) {
                    if (hdrs[k] != IntPtr.Zero) { Marshal.FreeHGlobal(hdrs[k]); hdrs[k] = IntPtr.Zero; }
                    if (datas[k] != IntPtr.Zero) { Marshal.FreeHGlobal(datas[k]); datas[k] = IntPtr.Zero; }
                }
            }
        }
    }
}
'@
$nativeDll = Join-Path $PSScriptRoot 'LeetNative.dll'
$nativeOk = $false
if (Test-Path -LiteralPath $nativeDll) { try { Add-Type -Path $nativeDll -ErrorAction Stop; $nativeOk = $true } catch {} }
if (-not $nativeOk) { Add-Type -TypeDefinition $nativeSrc -ReferencedAssemblies PresentationCore, PresentationFramework, WindowsBase, System.Xaml }

# ID propio para que la barra de tareas muestre el logo de LEET y no el de PowerShell
try { [LeetNative.Shell]::SetCurrentProcessExplicitAppUserModelID('LEET.RecortadorDeClips') | Out-Null } catch {}

function Find-FFmpeg {
    # primero el ffmpeg que viene junto a la app (versión portable)
    foreach ($p in (Join-Path $PSScriptRoot 'ffmpeg.exe'), (Join-Path $PSScriptRoot 'bin\ffmpeg.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $c = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $cands = @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\ffmpeg.exe')
    )
    $wg = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path $wg) {
        $cands += Get-ChildItem $wg -Directory -Filter '*FFmpeg*' -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ChildItem $_.FullName -Recurse -Filter ffmpeg.exe -ErrorAction SilentlyContinue } |
            Select-Object -ExpandProperty FullName
    }
    foreach ($p in $cands) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
    return $null
}

function Format-ClipTime([double]$s) {
    # mm:ss.cc (o h:mm:ss.cc si pasa de una hora), redondeado a centésimas
    if ($s -lt 0) { $s = 0 }
    $c = [long][math]::Round($s * 100)
    $h = [long][math]::Floor($c / 360000)
    $m = [long][math]::Floor($c / 6000) % 60
    $sec = [long][math]::Floor($c / 100) % 60
    $cc = $c % 100
    if ($h -gt 0) { '{0}:{1:00}:{2:00}.{3:00}' -f $h, $m, $sec, $cc }
    else { '{0:00}:{1:00}.{2:00}' -f $m, $sec, $cc }
}

function ConvertFrom-ClipTime([string]$t) {
    if ($null -eq $t) { return $null }
    $t = $t.Trim().Replace(',', '.')
    if (-not $t) { return $null }
    $parts = $t.Split(':')
    if ($parts.Count -gt 3) { return $null }
    $total = 0.0
    foreach ($p in $parts) {
        $v = 0.0
        if (-not [double]::TryParse($p, [Globalization.NumberStyles]::Float, $inv, [ref]$v)) { return $null }
        $total = $total * 60 + $v
    }
    return $total
}

function Format-Sec([double]$s) { $s.ToString('0.000', $inv) }

function Get-FreePath([string]$dir, [string]$name, [string]$ext) {
    $p = Join-Path $dir ($name + $ext); $i = 2
    while (Test-Path -LiteralPath $p) { $p = Join-Path $dir ("$name $i$ext"); $i++ }
    $p
}

function Read-Shared([string]$path) {
    try {
        $fs = New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { '' }
}

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="LEET" Width="1440" Height="980" MinWidth="1060" MinHeight="760"
        Foreground="#ECECF1" FontFamily="Segoe UI" FontSize="13"
        AllowDrop="True" WindowStartupLocation="CenterScreen" UseLayoutRounding="True" SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Ideal" TextOptions.TextRenderingMode="ClearType" RenderOptions.ClearTypeHint="Enabled">
  <!-- fondo con un degradé muy suave (arriba un poco más claro) -->
  <Window.Background>
    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#16171C" Offset="0"/>
      <GradientStop Color="#0F1013" Offset="1"/>
    </LinearGradientBrush>
  </Window.Background>
  <Window.Resources>
    <FontFamily x:Key="Num">Bahnschrift, Segoe UI</FontFamily>
    <FontFamily x:Key="Icons">Segoe MDL2 Assets</FontFamily>

    <!-- curvas y tiempos de las animaciones (todo se mueve suave, nada salta) -->
    <CubicEase x:Key="Ease" EasingMode="EaseOut"/>

    <!-- botón normal: el brillo y el «apretado» van animados -->
    <Style TargetType="Button">
      <Setter Property="Background" Value="#1E2026"/>
      <Setter Property="Foreground" Value="#E4E5EA"/>
      <Setter Property="BorderBrush" Value="#2A2D35"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="14,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid x:Name="root" RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform><ScaleTransform x:Name="sc"/></Grid.RenderTransform>
              <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="10"/>
              <Border x:Name="hl" Background="#FFFFFF" CornerRadius="10" Opacity="0"/>
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="hl" Storyboard.TargetProperty="Opacity" To="0.06" Duration="0:0:0.15" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="hl" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.25" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.96" Duration="0:0:0.08"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.96" Duration="0:0:0.08"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- botón principal naranja -->
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#FF8A1F"/>
      <Setter Property="BorderBrush" Value="Transparent"/>
      <Setter Property="Foreground" Value="#141519"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="22,10"/>
    </Style>

    <!-- botón redondo oscuro con ícono (atrás / adelante / A / B) -->
    <Style x:Key="RoundBtn" TargetType="Button">
      <Setter Property="Background" Value="#1E2026"/>
      <Setter Property="Foreground" Value="#C9CBD3"/>
      <Setter Property="FontFamily" Value="{StaticResource Icons}"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="40"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform><ScaleTransform x:Name="sc"/></Grid.RenderTransform>
              <Ellipse Fill="{TemplateBinding Background}" Stroke="#2A2D35" StrokeThickness="1"/>
              <Ellipse x:Name="hl" Fill="#FFFFFF" Opacity="0"/>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter Property="Foreground" Value="#FFFFFF"/>
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="hl" Storyboard.TargetProperty="Opacity" To="0.07" Duration="0:0:0.15" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="hl" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.25" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.92" Duration="0:0:0.08"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.92" Duration="0:0:0.08"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- botón redondo de reproducir: crece un poquito al pasar el mouse -->
    <Style x:Key="PlayBtn" TargetType="Button">
      <Setter Property="Background" Value="#FF8A1F"/>
      <Setter Property="Foreground" Value="#141519"/>
      <Setter Property="FontFamily" Value="{StaticResource Icons}"/>
      <Setter Property="FontSize" Value="16"/>
      <Setter Property="Width" Value="48"/>
      <Setter Property="Height" Value="48"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform><ScaleTransform x:Name="sc"/></Grid.RenderTransform>
              <Ellipse x:Name="glow" Margin="-6" Opacity="0">
                <Ellipse.Fill>
                  <RadialGradientBrush>
                    <GradientStop Color="#66FF8A1F" Offset="0.55"/>
                    <GradientStop Color="#00FF8A1F" Offset="1"/>
                  </RadialGradientBrush>
                </Ellipse.Fill>
              </Ellipse>
              <Ellipse>
                <Ellipse.Fill>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                    <GradientStop Color="#FFA040" Offset="0"/>
                    <GradientStop Color="#FF7A1A" Offset="1"/>
                  </LinearGradientBrush>
                </Ellipse.Fill>
              </Ellipse>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.06" Duration="0:0:0.18" EasingFunction="{StaticResource Ease}"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.06" Duration="0:0:0.18" EasingFunction="{StaticResource Ease}"/>
                  <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.2"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.25" EasingFunction="{StaticResource Ease}"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.25" EasingFunction="{StaticResource Ease}"/>
                  <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.25"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- caja de texto para los tiempos -->
    <Style TargetType="TextBox">
      <Setter Property="Foreground" Value="#ECECF1"/>
      <Setter Property="CaretBrush" Value="#FF8A1F"/>
      <Setter Property="FontFamily" Value="{StaticResource Num}"/>
      <Setter Property="FontSize" Value="20"/>
      <Setter Property="HorizontalContentAlignment" Value="Center"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Grid>
              <Border Background="#14161A" BorderBrush="#2A2D35" BorderThickness="1" CornerRadius="10"/>
              <Border x:Name="focus" BorderBrush="#FF8A1F" BorderThickness="1" CornerRadius="10" Opacity="0"/>
              <ScrollViewer x:Name="PART_ContentHost" Margin="8,6"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="focus" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.15"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="focus" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.25"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="focus" Storyboard.TargetProperty="Opacity" To="0.35" Duration="0:0:0.15"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="focus" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.25"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- tarjetas de modo: el borde y el fondo cambian de color con transición -->
    <Style x:Key="Tile" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#ECECF1"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Grid>
              <Border x:Name="bd" BorderThickness="1" CornerRadius="12" Padding="14,10">
                <Border.Background><SolidColorBrush x:Name="bg" Color="#15171B"/></Border.Background>
                <Border.BorderBrush><SolidColorBrush x:Name="br" Color="#25282F"/></Border.BorderBrush>
                <ContentPresenter/>
              </Border>
              <Border x:Name="hl" Background="#FFFFFF" CornerRadius="12" Opacity="0" IsHitTestVisible="False"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="hl" Storyboard.TargetProperty="Opacity" To="0.035" Duration="0:0:0.15"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="hl" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.25"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <ColorAnimation Storyboard.TargetName="br" Storyboard.TargetProperty="Color" To="#FF8A1F" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                  <ColorAnimation Storyboard.TargetName="bg" Storyboard.TargetProperty="Color" To="#221A12" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <ColorAnimation Storyboard.TargetName="br" Storyboard.TargetProperty="Color" To="#25282F" Duration="0:0:0.25" EasingFunction="{StaticResource Ease}"/>
                  <ColorAnimation Storyboard.TargetName="bg" Storyboard.TargetProperty="Color" To="#15171B" Duration="0:0:0.25" EasingFunction="{StaticResource Ease}"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- interruptor: la bolita se desliza y el fondo cambia de color -->
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#C9CBD3"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border Width="36" Height="20" CornerRadius="10" VerticalAlignment="Center">
                <Border.Background><SolidColorBrush x:Name="track" Color="#2A2D35"/></Border.Background>
                <Ellipse Width="14" Height="14" HorizontalAlignment="Left" Margin="3,0,0,0">
                  <Ellipse.Fill><SolidColorBrush x:Name="knobFill" Color="#8B8E99"/></Ellipse.Fill>
                  <Ellipse.RenderTransform><TranslateTransform x:Name="knob"/></Ellipse.RenderTransform>
                </Ellipse>
              </Border>
              <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="knob" Storyboard.TargetProperty="X" To="16" Duration="0:0:0.18" EasingFunction="{StaticResource Ease}"/>
                  <ColorAnimation Storyboard.TargetName="track" Storyboard.TargetProperty="Color" To="#FF8A1F" Duration="0:0:0.18"/>
                  <ColorAnimation Storyboard.TargetName="knobFill" Storyboard.TargetProperty="Color" To="#141519" Duration="0:0:0.18"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="knob" Storyboard.TargetProperty="X" To="0" Duration="0:0:0.18" EasingFunction="{StaticResource Ease}"/>
                  <ColorAnimation Storyboard.TargetName="track" Storyboard.TargetProperty="Color" To="#2A2D35" Duration="0:0:0.18"/>
                  <ColorAnimation Storyboard.TargetName="knobFill" Storyboard.TargetProperty="Color" To="#8B8E99" Duration="0:0:0.18"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- barra de progreso -->
    <Style TargetType="ProgressBar">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" CornerRadius="3" Background="#1E2026"/>
              <Border x:Name="PART_Indicator" CornerRadius="3" HorizontalAlignment="Left">
                <Border.Background>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                    <GradientStop Color="#FFB347" Offset="0"/>
                    <GradientStop Color="#FF7A1A" Offset="1"/>
                  </LinearGradientBrush>
                </Border.Background>
              </Border>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- línea de tiempo -->
    <Style x:Key="SliderEmpty" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="SliderFill" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton">
            <Border Background="Transparent"><Border Height="4" CornerRadius="2" VerticalAlignment="Center">
              <Border.Background>
                <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                  <GradientStop Color="#FF7A1A" Offset="0"/>
                  <GradientStop Color="#FFB347" Offset="1"/>
                </LinearGradientBrush>
              </Border.Background>
            </Border></Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="Slider">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Slider">
            <Grid Height="20" Background="Transparent">
              <Border Height="4" CornerRadius="2" Background="#25282F" VerticalAlignment="Center" Margin="7,0"/>
              <Track x:Name="PART_Track">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource SliderFill}" Command="Slider.DecreaseLarge"/></Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource SliderEmpty}" Command="Slider.IncreaseLarge"/></Track.IncreaseRepeatButton>
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Grid Width="16" Height="16" Background="Transparent">
                          <Ellipse x:Name="dot" Width="12" Height="12" Fill="#FFFFFF"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                          <Trigger Property="IsMouseOver" Value="True">
                            <Trigger.EnterActions><BeginStoryboard><Storyboard>
                              <DoubleAnimation Storyboard.TargetName="dot" Storyboard.TargetProperty="Width" To="16" Duration="0:0:0.15" EasingFunction="{StaticResource Ease}"/>
                              <DoubleAnimation Storyboard.TargetName="dot" Storyboard.TargetProperty="Height" To="16" Duration="0:0:0.15" EasingFunction="{StaticResource Ease}"/>
                            </Storyboard></BeginStoryboard></Trigger.EnterActions>
                            <Trigger.ExitActions><BeginStoryboard><Storyboard>
                              <DoubleAnimation Storyboard.TargetName="dot" Storyboard.TargetProperty="Width" To="12" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                              <DoubleAnimation Storyboard.TargetName="dot" Storyboard.TargetProperty="Height" To="12" Duration="0:0:0.2" EasingFunction="{StaticResource Ease}"/>
                            </Storyboard></BeginStoryboard></Trigger.ExitActions>
                          </Trigger>
                        </ControlTemplate.Triggers>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- barra de desplazamiento fina (panel lateral) -->
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="8"/>
      <Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource SliderEmpty}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource SliderEmpty}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb"><Border CornerRadius="3" Background="#33363F" Margin="2,0"/></ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- carteles de ayuda oscuros (en vez del cartel blanco de Windows) -->
    <Style TargetType="ToolTip">
      <Setter Property="Foreground" Value="#E4E5EA"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToolTip">
            <Border Background="#1C1E24" BorderBrush="#2E313A" BorderThickness="1" CornerRadius="8" Padding="10,7" MaxWidth="380">
              <ContentPresenter>
                <ContentPresenter.Resources>
                  <Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style>
                </ContentPresenter.Resources>
              </ContentPresenter>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- círculo de color para el lápiz -->
    <Style x:Key="Swatch" TargetType="RadioButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Grid Width="24" Height="24" Background="Transparent">
              <Ellipse x:Name="ring" Stroke="#FFFFFF" StrokeThickness="2" Opacity="0"/>
              <Ellipse Margin="4" Fill="{TemplateBinding Background}" Stroke="#3A3D46" StrokeThickness="1"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="ring" Property="Opacity" Value="0.35"/></Trigger>
              <Trigger Property="IsChecked" Value="True"><Setter TargetName="ring" Property="Opacity" Value="1"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- botoncito de velocidad (0,25× … 2×) -->
    <Style x:Key="Pill" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#C9CBD3"/>
      <Setter Property="FontFamily" Value="{StaticResource Num}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Margin" Value="0,0,4,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="bd" BorderThickness="1" CornerRadius="8" Padding="0,6">
              <Border.Background><SolidColorBrush x:Name="bg" Color="#15171B"/></Border.Background>
              <Border.BorderBrush><SolidColorBrush x:Name="br" Color="#25282F"/></Border.BorderBrush>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="#FF8A1F"/>
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <ColorAnimation Storyboard.TargetName="br" Storyboard.TargetProperty="Color" To="#FF8A1F" Duration="0:0:0.18"/>
                  <ColorAnimation Storyboard.TargetName="bg" Storyboard.TargetProperty="Color" To="#221A12" Duration="0:0:0.18"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <ColorAnimation Storyboard.TargetName="br" Storyboard.TargetProperty="Color" To="#25282F" Duration="0:0:0.22"/>
                  <ColorAnimation Storyboard.TargetName="bg" Storyboard.TargetProperty="Color" To="#15171B" Duration="0:0:0.22"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- herramienta del lápiz (lápiz / goma / texto) -->
    <Style x:Key="ToolBtn" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#C9CBD3"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Margin" Value="0,0,4,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="bd" Width="34" Height="30" BorderThickness="1" CornerRadius="8">
              <Border.Background><SolidColorBrush x:Name="bg" Color="#1E2026"/></Border.Background>
              <Border.BorderBrush><SolidColorBrush x:Name="br" Color="#2A2D35"/></Border.BorderBrush>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="#FFD24A"/>
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                  <ColorAnimation Storyboard.TargetName="br" Storyboard.TargetProperty="Color" To="#FFD24A" Duration="0:0:0.18"/>
                  <ColorAnimation Storyboard.TargetName="bg" Storyboard.TargetProperty="Color" To="#2A2614" Duration="0:0:0.18"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                  <ColorAnimation Storyboard.TargetName="br" Storyboard.TargetProperty="Color" To="#2A2D35" Duration="0:0:0.22"/>
                  <ColorAnimation Storyboard.TargetName="bg" Storyboard.TargetProperty="Color" To="#1E2026" Duration="0:0:0.22"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background">
        <Setter.Value>
          <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
            <GradientStop Color="#1B1C22" Offset="0"/>
            <GradientStop Color="#16171C" Offset="1"/>
          </LinearGradientBrush>
        </Setter.Value>
      </Setter>
      <Setter Property="BorderBrush" Value="#23252C"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="14"/>
      <Setter Property="Padding" Value="20,16"/>
    </Style>
    <Style x:Key="Section" TargetType="TextBlock">
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="#6E717B"/>
    </Style>
    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="#8B8E99"/>
    </Style>
    <Style x:Key="Key" TargetType="Border">
      <Setter Property="Background" Value="#1A1C21"/>
      <Setter Property="BorderBrush" Value="#2E313A"/>
      <Setter Property="BorderThickness" Value="1,1,1,2"/>
      <Setter Property="CornerRadius" Value="5"/>
      <Setter Property="Padding" Value="7,2"/>
      <Setter Property="Margin" Value="12,0,6,0"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
  </Window.Resources>

  <Grid Margin="22,16,22,20">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
    </Grid.RowDefinitions>

    <!-- cabecera -->
    <Grid Grid.Row="0" Margin="0,0,0,16">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <StackPanel Orientation="Horizontal">
        <Image x:Name="Logo" Height="30" Margin="0,0,14,0" VerticalAlignment="Center" RenderOptions.BitmapScalingMode="HighQuality"/>
        <StackPanel VerticalAlignment="Center">
          <TextBlock Text="LEET" FontFamily="{StaticResource Num}" FontSize="15" FontWeight="Bold" Foreground="#FFB347"/>
          <TextBlock Text="recortador de clips" FontSize="11" Foreground="#6E717B" Margin="0,-2,0,0"/>
        </StackPanel>
      </StackPanel>
      <Border Grid.Column="1" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="24,0,10,0"
              Background="#1A1C21" BorderBrush="#24272F" BorderThickness="1" CornerRadius="8" Padding="12,8">
        <StackPanel Orientation="Horizontal">
          <TextBlock Text="&#xE714;" FontFamily="{StaticResource Icons}" Foreground="#6E717B" VerticalAlignment="Center" Margin="0,0,9,0"/>
          <TextBlock x:Name="TxtFile" Text="Ningún clip abierto" Foreground="#8B8E99" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" MaxWidth="520"/>
        </StackPanel>
      </Border>
      <StackPanel Grid.Column="2" Orientation="Horizontal">
        <!-- conversor a MP3 (archivos y links) -->
        <Button x:Name="BtnMp3" Margin="0,0,8,0" Padding="11,8" ToolTip="Convertir videos, audios o links a MP3">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE8D6;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,7,0"/>
            <TextBlock Text="MP3"/>
          </StackPanel>
        </Button>
        <!-- actualizar: se pone naranja cuando encuentra un instalador más nuevo -->
        <Button x:Name="BtnUpdate" Margin="0,0,8,0" Padding="11,8" ToolTip="Buscar actualizaciones de LEET">
          <StackPanel Orientation="Horizontal">
            <TextBlock x:Name="UpdGlyph" Text="&#xE895;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center"/>
            <TextBlock x:Name="TxtUpdate" Text="" Margin="8,0,0,0" Visibility="Collapsed"/>
          </StackPanel>
        </Button>
        <Button x:Name="BtnOpen">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE8E5;" FontFamily="{StaticResource Icons}" VerticalAlignment="Center" Margin="0,0,8,0"/>
            <TextBlock Text="Abrir clip"/>
          </StackPanel>
        </Button>
      </StackPanel>
    </Grid>

    <!-- cuerpo: a la izquierda video + línea de tiempo + controles; a la derecha el panel lateral -->
    <Grid Grid.Row="1">
      <Grid.RowDefinitions>
        <RowDefinition Height="*"/>
        <RowDefinition Height="16"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

    <Grid Grid.Row="0" Grid.IsSharedSizeScope="True">
      <Grid.RowDefinitions>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

    <!-- video -->
    <Border x:Name="VideoBox" Grid.Row="0" Background="#000000" CornerRadius="14" BorderBrush="#1F2228" BorderThickness="1">
      <Grid>
        <!-- imagen dibujada por LEET con FFmpeg (reproductor propio: LeetNative.ClipPlayer) -->
        <Image x:Name="Frame" Stretch="Uniform" IsHitTestVisible="False" RenderOptions.BitmapScalingMode="Linear"/>
        <!-- capa de dibujo: mide lo mismo que el video (en píxeles del video) y se escala igual que la imagen -->
        <Viewbox x:Name="InkBox" Stretch="Uniform" Visibility="Hidden">
          <InkCanvas x:Name="Ink" Width="1920" Height="1080" Background="Transparent" IsHitTestVisible="False" Cursor="Pen"/>
        </Viewbox>
        <MediaElement x:Name="VoicePlayer" LoadedBehavior="Manual" UnloadedBehavior="Manual" Width="0" Height="0" IsHitTestVisible="False"/>
        <MediaElement x:Name="MusicPlayer" LoadedBehavior="Manual" UnloadedBehavior="Manual" Width="0" Height="0" IsHitTestVisible="False"/>
        <Border x:Name="SpeedBadge" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="12" Padding="10,5"
                Background="#E6FF8A1F" CornerRadius="6" Visibility="Collapsed" IsHitTestVisible="False">
          <TextBlock x:Name="TxtSpeedBadge" Foreground="#141519" FontWeight="SemiBold" FontSize="12"/>
        </Border>
        <Border x:Name="PreviewBadge" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="12" Padding="10,5"
                Background="#C0111216" CornerRadius="6" Visibility="Collapsed" IsHitTestVisible="False">
          <TextBlock x:Name="TxtPreview" Foreground="#ECECF1" FontSize="11"/>
        </Border>
        <!-- pantalla vacía: ícono grande y el texto (el ícono aparece y se va junto con el texto) -->
        <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False">
          <Border Width="76" Height="76" CornerRadius="38" HorizontalAlignment="Center" Margin="0,0,0,14"
                  Visibility="{Binding Visibility, ElementName=TxtEmpty}" Background="#1A1C22" BorderBrush="#2A2D35" BorderThickness="1">
            <TextBlock Text="&#xE714;" FontFamily="{StaticResource Icons}" FontSize="30" Foreground="#FF8A1F" HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <TextBlock x:Name="TxtEmpty" Text="Arrastra un clip aquí o pulsa «Abrir clip»" HorizontalAlignment="Center"
                     Foreground="#7A7D87" FontSize="16" TextAlignment="Center" TextWrapping="Wrap" Margin="24,0"/>
        </StackPanel>
      </Grid>
    </Border>

    <!-- línea de tiempo con marcas [ ] -->
    <Grid Grid.Row="1" Margin="0,16,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto" SharedSizeGroup="mic"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto" SharedSizeGroup="pen"/>
      </Grid.ColumnDefinitions>
      <Grid.RowDefinitions><RowDefinition Height="40"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

      <!-- botón de lápiz: abre / cierra el panel de dibujo -->
      <Button x:Name="BtnPen" Grid.Column="2" Grid.RowSpan="2" Width="58" Height="44" Padding="0" Margin="14,0,0,0" VerticalAlignment="Center"
              ToolTip="Dibujo: dibuja sobre el video (D)">
        <StackPanel Orientation="Horizontal">
          <TextBlock x:Name="PenGlyph" Text="&#xE70F;" FontFamily="{StaticResource Icons}" FontSize="16" VerticalAlignment="Center"/>
          <TextBlock x:Name="PenChevron" Text="&#xE70D;" FontFamily="{StaticResource Icons}" FontSize="9" Foreground="#8B8E99" VerticalAlignment="Center" Margin="7,2,0,0"/>
        </StackPanel>
      </Button>

      <!-- botón de micrófono: abre / cierra el panel de voz -->
      <Button x:Name="BtnMic" Grid.RowSpan="2" Width="58" Height="44" Padding="0" Margin="0,0,14,0" VerticalAlignment="Center"
              ToolTip="Voz: graba tu micrófono sobre el clip (R)">
        <StackPanel Orientation="Horizontal">
          <TextBlock x:Name="MicGlyph" Text="&#xE720;" FontFamily="{StaticResource Icons}" FontSize="16" VerticalAlignment="Center"/>
          <TextBlock x:Name="MicChevron" Text="&#xE70D;" FontFamily="{StaticResource Icons}" FontSize="9" Foreground="#8B8E99" VerticalAlignment="Center" Margin="7,2,0,0"/>
        </StackPanel>
      </Button>

      <Canvas x:Name="RangeCanvas" Grid.Row="0" Grid.Column="1" Margin="7,0" Background="Transparent" Cursor="Hand" ClipToBounds="True"
              ToolTip="Toca la barra para mover A o B ahí; arrastra el tramo naranja para mover todo el recorte. Los cortes verdes se arrastran para moverlos (o desde sus bordes para alargarlos o acortarlos); clic derecho quita uno.">
        <Rectangle x:Name="RangeTrack" Height="30" Canvas.Top="5" Fill="#15171B" Stroke="#24272F" StrokeThickness="1" RadiusX="7" RadiusY="7"/>
        <Rectangle x:Name="RangeRect" Height="30" Canvas.Top="5" Fill="#4DFF8A1F" Stroke="#FF8A1F" StrokeThickness="1" RadiusX="6" RadiusY="6" Width="0" Cursor="SizeAll"/>
        <Border x:Name="MarkIn" Tag="in" Width="16" Height="40" Background="Transparent" Cursor="SizeWE" Visibility="Hidden" ToolTip="Inicio del clip (arrastrar)">
          <Path Data="M0,0 H8 V3 H3 V37 H8 V40 H0 Z" Fill="#FFFFFF" Margin="7,0,0,0"/>
        </Border>
        <Border x:Name="MarkOut" Tag="out" Width="16" Height="40" Background="Transparent" Cursor="SizeWE" Visibility="Hidden" ToolTip="Fin del clip (arrastrar)">
          <Path Data="M0,0 H8 V40 H0 V37 H5 V3 H0 Z" Fill="#FFFFFF" Margin="1,0,0,0"/>
        </Border>
      </Canvas>
      <!-- vista «unidos»: en la misma barra, los cortes uno al lado del otro; se arrastran para cambiar el orden -->
      <!-- segunda pista: los cortes ya hechos, unidos en orden (se arrastran para cambiarlo) -->
      <Grid x:Name="CutTrack" Grid.Row="2" Grid.Column="1" Margin="7,8,7,0" Height="40" Visibility="Collapsed">
        <Canvas x:Name="CutOrder" ClipToBounds="True" Background="Transparent"/>
        <TextBlock x:Name="TxtCutsEmpty" Text="Cortes: marca A–B arriba y pulsa «Cortar clip». Acá se van sumando, unidos."
                   Foreground="#6E717B" FontSize="12" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"
                   TextTrimming="CharacterEllipsis" Margin="12,0"/>
      </Grid>
      <!-- pista de arriba en modo «video armado»: los cortes puestos en orden (tapa la barra del clip) -->
      <Grid x:Name="MontageTrack" Grid.Row="0" Grid.Column="1" Margin="7,0" Background="Transparent" Visibility="Collapsed">
        <Canvas x:Name="MontageCanvas" ClipToBounds="True" Background="Transparent"/>
        <TextBlock x:Name="TxtMontageEmpty" Text="Video: arrastra acá los cortes de abajo, en el orden que quieras."
                   Foreground="#6E717B" FontSize="12" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
      </Grid>
      <Slider x:Name="Seek" Grid.Row="1" Grid.Column="1" Minimum="0" Maximum="1" IsMoveToPointEnabled="True" Margin="0,4,0,0"/>



    </Grid>

    <!-- controles de reproducción -->
    <Grid Grid.Row="2" Margin="0,10,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <TextBlock x:Name="TxtPos" Text="00:00.00" FontFamily="{StaticResource Num}" FontSize="26" Foreground="#ECECF1"/>
        <TextBlock x:Name="TxtTotal" Text="/ 00:00.00" FontFamily="{StaticResource Num}" FontSize="16" Foreground="#5F626C" VerticalAlignment="Bottom" Margin="8,0,0,4"/>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="BtnMarkIn" Style="{StaticResource RoundBtn}" Content="A" FontFamily="{StaticResource Num}" FontSize="16" FontWeight="Bold" Foreground="#FF8A1F"
                Margin="0,0,10,0" ToolTip="Poner A (inicio del recorte) donde está el video (I)"/>
        <Button x:Name="BtnBack" Style="{StaticResource RoundBtn}" Content="&#xEB9E;" ToolTip="Atrás 5 s (Shift + ←)"/>
        <Button x:Name="BtnPlay" Style="{StaticResource PlayBtn}" Content="&#xE768;" Margin="14,0" ToolTip="Reproducir / pausa (Espacio)&#10;&#10;Atajos: I / O = poner A / B · C = cortar clip · ← → = 1 s (Shift: 5 s) · R = grabar voz · D = dibujo"/>
        <Button x:Name="BtnFwd" Style="{StaticResource RoundBtn}" Content="&#xEB9D;" ToolTip="Adelante 5 s (Shift + →)"/>
        <Button x:Name="BtnMarkOut" Style="{StaticResource RoundBtn}" Content="B" FontFamily="{StaticResource Num}" FontSize="16" FontWeight="Bold" Foreground="#FF8A1F"
                Margin="10,0,0,0" ToolTip="Poner B (final del recorte) donde está el video (O)"/>
      </StackPanel>
      <!-- cortar: guarda el A–B como un corte (queda en verde en la barra) y se puede seguir con otro clip -->
      <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center" Margin="14,0,0,0">
        <Button x:Name="BtnCut" Padding="10,8" Background="#1F3A2A" BorderBrush="#36E07A"
                ToolTip="Cortar clip: guarda el tramo A–B (con su velocidad). Después marca otro o agrega otro clip; Exportar los une en orden. (C)">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE8C6;" FontFamily="{StaticResource Icons}" FontSize="13" Foreground="#36E07A" VerticalAlignment="Center" Margin="0,0,8,0"/>
            <TextBlock Text="Cortar clip" FontWeight="SemiBold"/>
            <Border x:Name="CutBadge" Background="#36E07A" CornerRadius="8" Padding="6,0" Margin="8,0,0,0" Visibility="Collapsed">
              <TextBlock x:Name="TxtCutCount" Foreground="#0E2016" FontWeight="Bold" FontSize="11" FontFamily="{StaticResource Num}"/>
            </Border>
          </StackPanel>
        </Button>
        <Button x:Name="BtnAddClip" Padding="8,8" Margin="4,0,0,0" ToolTip="Agregar otro clip para cortarlo también (los cortes hechos se guardan)">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE710;" FontFamily="{StaticResource Icons}" FontSize="12" VerticalAlignment="Center"/>
            <TextBlock Text="&#xE714;" FontFamily="{StaticResource Icons}" FontSize="13" VerticalAlignment="Center" Margin="5,0,0,0"/>
          </StackPanel>
        </Button>
        <Button x:Name="BtnCutsClear" Padding="9,8" Margin="4,0,0,0" ToolTip="Borrar todos los cortes" Visibility="Collapsed">
          <TextBlock Text="&#xE74D;" FontFamily="{StaticResource Icons}" FontSize="13"/>
        </Button>
      </StackPanel>
    </Grid>
     <!-- paneles desplegables (voz y dibujo), debajo de los controles -->
    <StackPanel Grid.Row="3">
      <!-- panel desplegable de voz -->
      <Border x:Name="VoicePanel" Visibility="Collapsed" Margin="0,12,0,0"
              Background="#18191E" BorderBrush="#212329" BorderThickness="1" CornerRadius="14" Padding="0,12,0,12">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto" SharedSizeGroup="mic"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto" SharedSizeGroup="pen"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

          <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
            <TextBlock Text="&#xE720;" FontFamily="{StaticResource Icons}" FontSize="14" Foreground="#FF8A1F" HorizontalAlignment="Center"/>
            <TextBlock Text="VOZ" Style="{StaticResource Section}" HorizontalAlignment="Center" Margin="0,4,0,0"/>
          </StackPanel>

          <Grid Grid.Column="1" Height="48" Margin="7,0">
            <Canvas x:Name="VoiceCanvas" ClipToBounds="True">
              <Rectangle x:Name="VoiceLane" Height="48" Fill="#15171B" RadiusX="8" RadiusY="8"/>
              <Border x:Name="VoiceBlock" Tag="move" Height="48" Visibility="Collapsed" Cursor="SizeAll"
                      Background="#33FF8A1F" BorderBrush="#FF8A1F" BorderThickness="1" CornerRadius="7"
                      ToolTip="Arrastra para mover la voz; usa los bordes para acortarla">
                <Grid>
                  <Path x:Name="VoiceWave" Stroke="#FFB26B" StrokeThickness="2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
                  <Border x:Name="VoiceTrimL" Tag="tl" Width="9" HorizontalAlignment="Left" Background="#FF8A1F" CornerRadius="6,0,0,6" Cursor="SizeWE"/>
                  <Border x:Name="VoiceTrimR" Tag="tr" Width="9" HorizontalAlignment="Right" Background="#FF8A1F" CornerRadius="0,6,6,0" Cursor="SizeWE"/>
                </Grid>
              </Border>
              <Rectangle x:Name="VoiceHead" Width="2" Height="48" Fill="#FFFFFF" IsHitTestVisible="False"/>
            </Canvas>
            <TextBlock x:Name="TxtVoiceEmpty" Text="Sin grabación: pon el video donde quieras empezar, pulsa Grabar y habla mientras se reproduce"
                       Foreground="#6E717B" FontSize="12" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>

          <DockPanel Grid.Row="1" Grid.Column="1" Margin="7,12,7,0" LastChildFill="False">
            <Button x:Name="BtnRec" Background="#C2414B" BorderBrush="Transparent" Foreground="#FFFFFF" FontWeight="SemiBold" Padding="16,7">
              <StackPanel Orientation="Horizontal">
                <Ellipse x:Name="RecDot" Width="10" Height="10" Fill="#FFFFFF" VerticalAlignment="Center" Margin="0,0,8,0"/>
                <TextBlock x:Name="TxtRec" Text="Grabar"/>
              </StackPanel>
            </Button>
            <CheckBox x:Name="ChkMuteRec" Content="Silenciar el clip al grabar" Margin="16,0,0,0" VerticalAlignment="Center"
                      ToolTip="Útil si usas altavoces: así el sonido del juego no se cuela en el micrófono"/>
            <Button x:Name="BtnVoiceDel" DockPanel.Dock="Right" Padding="10,7" Margin="12,0,0,0" ToolTip="Borrar la grabación" IsEnabled="False">
              <TextBlock Text="&#xE74D;" FontFamily="{StaticResource Icons}" FontSize="13"/>
            </Button>
            <TextBlock x:Name="TxtVol" DockPanel.Dock="Right" Text="100%" FontFamily="{StaticResource Num}" FontSize="14" Width="44" TextAlignment="Right" VerticalAlignment="Center"/>
            <Slider x:Name="VoiceVol" DockPanel.Dock="Right" Width="150" Minimum="0" Maximum="2" Value="1" VerticalAlignment="Center" Margin="10,0,6,0" IsMoveToPointEnabled="True"/>
            <TextBlock DockPanel.Dock="Right" Text="&#xE767;" FontFamily="{StaticResource Icons}" Foreground="#8B8E99" VerticalAlignment="Center" ToolTip="Volumen de la voz"/>
          </DockPanel>
        </Grid>
      </Border>

      <!-- panel desplegable de dibujo -->
      <Border x:Name="DrawPanel" Visibility="Collapsed" Margin="0,12,0,0"
              Background="#18191E" BorderBrush="#212329" BorderThickness="1" CornerRadius="14" Padding="0,12,0,12">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto" SharedSizeGroup="mic"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto" SharedSizeGroup="pen"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

          <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
            <TextBlock Text="&#xE70F;" FontFamily="{StaticResource Icons}" FontSize="14" Foreground="#FFD24A" HorizontalAlignment="Center"/>
            <TextBlock Text="DIBUJO" Style="{StaticResource Section}" HorizontalAlignment="Center" Margin="0,4,0,0"/>
          </StackPanel>

          <Grid Grid.Column="1" Height="40" Margin="7,0">
            <Canvas x:Name="DrawCanvas" ClipToBounds="True">
              <Rectangle x:Name="DrawLane" Height="40" Fill="#15171B" RadiusX="8" RadiusY="8"/>
              <Border x:Name="DrawBlock" Tag="move" Height="40" Visibility="Collapsed" Cursor="SizeAll"
                      Background="#33FFD24A" BorderBrush="#FFD24A" BorderThickness="1" CornerRadius="7"
                      ToolTip="Cuándo se ve el dibujo: arrástralo para moverlo, usa los bordes para alargarlo o acortarlo">
                <Grid>
                  <TextBlock x:Name="TxtDrawBlock" Text="dibujo" Foreground="#FFE08A" FontSize="12" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                  <Border x:Name="DrawTrimL" Tag="tl" Width="9" HorizontalAlignment="Left" Background="#FFD24A" CornerRadius="6,0,0,6" Cursor="SizeWE"/>
                  <Border x:Name="DrawTrimR" Tag="tr" Width="9" HorizontalAlignment="Right" Background="#FFD24A" CornerRadius="0,6,6,0" Cursor="SizeWE"/>
                </Grid>
              </Border>
              <Rectangle x:Name="DrawHead" Width="2" Height="40" Fill="#FFFFFF" IsHitTestVisible="False"/>
            </Canvas>
            <TextBlock x:Name="TxtDrawEmpty" Text="Dibuja o escribe texto sobre el video. Después elige aquí cuándo se ve."
                       Foreground="#6E717B" FontSize="12" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>

          <DockPanel Grid.Row="1" Grid.Column="1" Margin="7,12,7,0" LastChildFill="False">
            <!-- herramientas: lápiz, goma y texto -->
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,14,0">
              <RadioButton x:Name="ToolPen" GroupName="inktool" Style="{StaticResource ToolBtn}" IsChecked="True" ToolTip="Lápiz: dibuja sobre el video">
                <TextBlock Text="&#xE70F;" FontFamily="{StaticResource Icons}" FontSize="14"/>
              </RadioButton>
              <RadioButton x:Name="ChkEraser" GroupName="inktool" Style="{StaticResource ToolBtn}" ToolTip="Goma: borra el trazo que toques">
                <TextBlock Text="&#xE75C;" FontFamily="{StaticResource Icons}" FontSize="15"/>
              </RadioButton>
              <RadioButton x:Name="ChkText" GroupName="inktool" Style="{StaticResource ToolBtn}"
                           ToolTip="Texto: toca el video para escribir. Arrastra un texto para moverlo, doble clic para editarlo, clic derecho para borrarlo.">
                <TextBlock Text="T" FontFamily="Georgia" FontSize="17" FontWeight="Bold" Margin="0,-2,0,0"/>
              </RadioButton>
            </StackPanel>
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <RadioButton GroupName="inkcol" Style="{StaticResource Swatch}" Background="#FF8A1F" IsChecked="True" ToolTip="Naranja"/>
              <RadioButton GroupName="inkcol" Style="{StaticResource Swatch}" Background="#FFD24A" ToolTip="Amarillo"/>
              <RadioButton GroupName="inkcol" Style="{StaticResource Swatch}" Background="#FF3B3B" ToolTip="Rojo"/>
              <RadioButton GroupName="inkcol" Style="{StaticResource Swatch}" Background="#36E07A" ToolTip="Verde"/>
              <RadioButton GroupName="inkcol" Style="{StaticResource Swatch}" Background="#3BB8FF" ToolTip="Celeste"/>
              <RadioButton GroupName="inkcol" Style="{StaticResource Swatch}" Background="#FFFFFF" ToolTip="Blanco"/>
              <RadioButton GroupName="inkcol" Style="{StaticResource Swatch}" Background="#000000" ToolTip="Negro"/>
            </StackPanel>
            <TextBlock Text="Grosor" Style="{StaticResource Label}" VerticalAlignment="Center" Margin="18,0,8,0"/>
            <Slider x:Name="InkSize" Width="90" Minimum="4" Maximum="40" Value="10" VerticalAlignment="Center" IsMoveToPointEnabled="True"
                    ToolTip="Grosor del lápiz y tamaño del texto"/>

            <Button x:Name="BtnInkClear" DockPanel.Dock="Right" Padding="10,7" Margin="8,0,0,0" ToolTip="Borrar todo el dibujo">
              <TextBlock Text="&#xE74D;" FontFamily="{StaticResource Icons}" FontSize="13"/>
            </Button>
            <Button x:Name="BtnInkUndo" DockPanel.Dock="Right" Padding="10,7" ToolTip="Deshacer el último trazo">
              <TextBlock Text="&#xE7A7;" FontFamily="{StaticResource Icons}" FontSize="13"/>
            </Button>
          </DockPanel>
        </Grid>
      </Border>

      <!-- pista del audio de «Poner audio»: se mueve, se recorta desde los bordes y tiene volumen -->
      <Border x:Name="MusicPanel" Visibility="Collapsed" Margin="0,12,0,0"
              Background="#18191E" BorderBrush="#212329" BorderThickness="1" CornerRadius="14" Padding="0,12,0,12">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto" SharedSizeGroup="mic"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto" SharedSizeGroup="pen"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

          <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
            <TextBlock Text="&#xE8D6;" FontFamily="{StaticResource Icons}" FontSize="14" Foreground="#3BB8FF" HorizontalAlignment="Center"/>
            <TextBlock Text="AUDIO" Style="{StaticResource Section}" HorizontalAlignment="Center" Margin="0,4,0,0"/>
          </StackPanel>

          <Grid Grid.Column="1" Height="48" Margin="7,0">
            <Canvas x:Name="MusicCanvas" ClipToBounds="True">
              <Rectangle x:Name="MusicLane" Height="48" Fill="#15171B" RadiusX="8" RadiusY="8"/>
              <Border x:Name="MusicBlock" Tag="move" Height="48" Visibility="Collapsed" Cursor="SizeAll"
                      Background="#333BB8FF" BorderBrush="#3BB8FF" BorderThickness="1" CornerRadius="7"
                      ToolTip="Arrastra para adelantar o atrasar el audio; usa los bordes para recortarlo">
                <Grid>
                  <Path x:Name="MusicWave" Stroke="#8FD6FF" StrokeThickness="2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
                  <Border x:Name="MusicTrimL" Tag="tl" Width="14" HorizontalAlignment="Left" Background="#3BB8FF" CornerRadius="6,0,0,6" Cursor="SizeWE" ToolTip="Arrastra para acortar o alargar el principio">
                    <TextBlock Text="‹" Foreground="#0B2A3D" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                  </Border>
                  <Border x:Name="MusicTrimR" Tag="tr" Width="14" HorizontalAlignment="Right" Background="#3BB8FF" CornerRadius="0,6,6,0" Cursor="SizeWE" ToolTip="Arrastra para acortar o alargar el final">
                    <TextBlock Text="›" Foreground="#0B2A3D" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                  </Border>
                </Grid>
              </Border>
              <Rectangle x:Name="MusicHead" Width="2" Height="48" Fill="#FFFFFF" IsHitTestVisible="False"/>
            </Canvas>
            <TextBlock x:Name="TxtMusicEmpty" Text="Elige un audio en «Poner audio» (o arrástralo a la ventana)"
                       Foreground="#6E717B" FontSize="12" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>

          <DockPanel Grid.Row="1" Grid.Column="1" Margin="7,12,7,0" LastChildFill="False">
            <TextBlock x:Name="TxtMusicInfo" Foreground="#8B8E99" FontSize="12" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" MaxWidth="330"/>
            <Button x:Name="BtnMusicReset" DockPanel.Dock="Right" Padding="10,7" Margin="12,0,0,0" ToolTip="Volver a poner el audio al inicio del recorte (A), entero">
              <TextBlock Text="&#xE72C;" FontFamily="{StaticResource Icons}" FontSize="13"/>
            </Button>
            <TextBlock x:Name="TxtMusicVol" DockPanel.Dock="Right" Text="100%" FontFamily="{StaticResource Num}" FontSize="14" Width="44" TextAlignment="Right" VerticalAlignment="Center"/>
            <Slider x:Name="MusicVol" DockPanel.Dock="Right" Width="150" Minimum="0" Maximum="2" Value="1" VerticalAlignment="Center" Margin="10,0,6,0" IsMoveToPointEnabled="True"/>
            <TextBlock DockPanel.Dock="Right" Text="&#xE767;" FontFamily="{StaticResource Icons}" Foreground="#8B8E99" VerticalAlignment="Center" ToolTip="Volumen del audio"/>
          </DockPanel>
        </Grid>
      </Border>
    </StackPanel>
   </Grid>

    <!-- abajo, a lo ancho: recorte a la izquierda y exportar a la derecha (como la distribución del principio) -->
    <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Disabled" HorizontalScrollBarVisibility="Disabled" Focusable="False">
    <UniformGrid Columns="2">

      <!-- recorte -->
      <Border Style="{StaticResource Card}">
        <StackPanel>
          <TextBlock Text="RECORTE" Style="{StaticResource Section}"/>
          <Grid Margin="0,12,0,0">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="12"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="18"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <StackPanel>
              <TextBlock Text="A" FontFamily="{StaticResource Num}" FontSize="16" FontWeight="Bold" Foreground="#FF8A1F" ToolTip="Punto A: donde empieza el recorte"/>
              <DockPanel Margin="0,6,0,0">
                <Button x:Name="BtnGoA" DockPanel.Dock="Right" Width="38" Padding="0" Margin="6,0,0,0"
                        ToolTip="Ir a A: lleva el video ahí y lo deja en pausa (por ejemplo, para grabar la voz desde ahí)">
                  <TextBlock Text="&#xE72A;" FontFamily="{StaticResource Icons}" FontSize="13"/>
                </Button>
                <TextBox x:Name="TxtStart" Text="00:00.00"/>
              </DockPanel>
            </StackPanel>
            <StackPanel Grid.Column="2">
              <TextBlock Text="B" FontFamily="{StaticResource Num}" FontSize="16" FontWeight="Bold" Foreground="#FF8A1F" ToolTip="Punto B: donde termina el recorte"/>
              <DockPanel Margin="0,6,0,0">
                <Button x:Name="BtnGoB" DockPanel.Dock="Right" Width="38" Padding="0" Margin="6,0,0,0"
                        ToolTip="Ir a B: lleva el video ahí y lo deja en pausa">
                  <TextBlock Text="&#xE72A;" FontFamily="{StaticResource Icons}" FontSize="13"/>
                </Button>
                <TextBox x:Name="TxtEnd" Text="00:00.00"/>
              </DockPanel>
            </StackPanel>
            <!-- duración del tramo y botón para verlo -->
            <StackPanel Grid.Column="4">
              <TextBlock Text="Duración" Style="{StaticResource Label}" Margin="0,1,0,0"/>
              <DockPanel Margin="0,4,0,0">
                <Button x:Name="BtnPreview" DockPanel.Dock="Right" Width="38" Height="38" Padding="0" Margin="10,0,0,0" ToolTip="Ver recorte: reproduce de A a B">
                  <TextBlock Text="&#xE768;" FontFamily="{StaticResource Icons}" FontSize="12"/>
                </Button>
                <TextBlock x:Name="TxtDur" Text="—" FontFamily="{StaticResource Num}" FontSize="24" Foreground="#FF8A1F" VerticalAlignment="Center" MinWidth="92"/>
              </DockPanel>
            </StackPanel>
          </Grid>
          <!-- velocidad del tramo A–B: cámara lenta o rápida -->
          <Border Height="1" Background="#24272F" Margin="0,14,0,12"/>
          <DockPanel>
            <TextBlock Text="&#xE916;" FontFamily="{StaticResource Icons}" Foreground="#8B8E99" VerticalAlignment="Center" Margin="0,0,8,0"
                       ToolTip="Velocidad del tramo A–B"/>
            <UniformGrid x:Name="SpeedRow" Rows="1" Margin="0,0,-4,0">
              <RadioButton GroupName="speed" Style="{StaticResource Pill}" Tag="0.25" Content="0,25×" ToolTip="Cámara muy lenta (4 veces más lento)"/>
              <RadioButton GroupName="speed" Style="{StaticResource Pill}" Tag="0.5" Content="0,5×" ToolTip="Cámara lenta (la mitad de rápido)"/>
              <RadioButton GroupName="speed" Style="{StaticResource Pill}" Tag="1" Content="1×" IsChecked="True" ToolTip="Velocidad normal"/>
              <RadioButton GroupName="speed" Style="{StaticResource Pill}" Tag="1.5" Content="1,5×" ToolTip="Un poco más rápido"/>
              <RadioButton GroupName="speed" Style="{StaticResource Pill}" Tag="2" Content="2×" ToolTip="El doble de rápido"/>
            </UniformGrid>
          </DockPanel>
          <TextBlock x:Name="TxtSpeed" Style="{StaticResource Label}" TextWrapping="Wrap" Margin="0,6,0,0"
                     Text="Cámara lenta o rápida para el tramo A–B: se ve al reproducir y se aplica al exportar."/>

          <!-- precisión del corte (antes estaba en Exportar; acá ocupa el lugar que sobraba) -->
          <Border Height="1" Background="#24272F" Margin="0,12,0,12"/>
          <CheckBox x:Name="ChkExact" Content="Corte exacto al fotograma"/>
          <TextBlock x:Name="TxtHelp" Margin="46,2,0,0" FontSize="12" Foreground="#6E717B" TextWrapping="Wrap"/>
        </StackPanel>
      </Border>

      <!-- exportar -->
      <Border Style="{StaticResource Card}" Margin="16,0,0,0">
        <DockPanel>
          <TextBlock DockPanel.Dock="Top" Text="EXPORTAR" Style="{StaticResource Section}"/>
          <UniformGrid DockPanel.Dock="Top" Columns="4" Margin="0,12,0,0">
            <RadioButton x:Name="ModeCut" GroupName="mode" IsChecked="True" Style="{StaticResource Tile}" Margin="0,0,5,10">
              <StackPanel>
                <TextBlock Text="&#xE8C6;" FontFamily="{StaticResource Icons}" FontSize="16" Foreground="#FF8A1F"/>
                <TextBlock Text="Recortar" FontWeight="SemiBold" FontSize="14" Margin="0,8,0,0"/>
                <TextBlock Text="Video y audio" Style="{StaticResource Label}"/>
              </StackPanel>
            </RadioButton>
            <RadioButton x:Name="ModeMute" GroupName="mode" Style="{StaticResource Tile}" Margin="5,0,0,10">
              <StackPanel>
                <TextBlock Text="&#xE74F;" FontFamily="{StaticResource Icons}" FontSize="16" Foreground="#FF8A1F"/>
                <TextBlock Text="Sin audio" FontWeight="SemiBold" FontSize="14" Margin="0,8,0,0"/>
                <TextBlock Text="Solo la imagen" Style="{StaticResource Label}"/>
              </StackPanel>
            </RadioButton>
            <RadioButton x:Name="ModeBlack" GroupName="mode" Style="{StaticResource Tile}" Margin="0,0,5,0">
              <StackPanel>
                <TextBlock Text="&#xE767;" FontFamily="{StaticResource Icons}" FontSize="16" Foreground="#FF8A1F"/>
                <TextBlock Text="Solo audio" FontWeight="SemiBold" FontSize="14" Margin="0,8,0,0"/>
                <TextBlock Text="Con pantalla negra" Style="{StaticResource Label}"/>
              </StackPanel>
            </RadioButton>
            <RadioButton x:Name="ModeAudio" GroupName="mode" Style="{StaticResource Tile}" Margin="5,0,0,0">
              <StackPanel>
                <TextBlock Text="&#xE8D6;" FontFamily="{StaticResource Icons}" FontSize="16" Foreground="#FF8A1F"/>
                <TextBlock Text="Poner audio" FontWeight="SemiBold" FontSize="14" Margin="0,8,0,0"/>
                <TextBlock Text="Cambiar el sonido" Style="{StaticResource Label}"/>
              </StackPanel>
            </RadioButton>
          </UniformGrid>
          <Border x:Name="AudioPanel" DockPanel.Dock="Top" Visibility="Collapsed" Margin="0,12,0,0"
                  Background="#15171B" BorderBrush="#2E313A" BorderThickness="1" CornerRadius="10" Padding="14,10">
            <StackPanel>
              <DockPanel>
                <Button x:Name="BtnAudio" DockPanel.Dock="Right" Content="Elegir…" Padding="12,6" Margin="10,0,0,0"/>
                <TextBlock Text="&#xE8D6;" FontFamily="{StaticResource Icons}" Foreground="#FF8A1F" VerticalAlignment="Center" Margin="0,0,10,0"/>
                <TextBlock x:Name="TxtAudio" Text="Ningún audio" ToolTip="Elige un audio o arrástralo a la ventana" Foreground="#8B8E99"
                           TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
              </DockPanel>
              <DockPanel Margin="0,10,0,0">
                <CheckBox x:Name="ChkMix" DockPanel.Dock="Right" Content="Mezclar" Margin="10,0,0,0" ToolTip="Activado: se oyen los dos. Apagado: solo el audio nuevo."/>
                <TextBlock Text="Acomódalo en la pista AUDIO, debajo del video." Style="{StaticResource Label}" TextWrapping="Wrap" VerticalAlignment="Center"/>
              </DockPanel>
            </StackPanel>
          </Border>
          <StackPanel Margin="0,12,0,0">
            <Button x:Name="BtnExport" Style="{StaticResource Accent}" Content="Exportar" HorizontalAlignment="Stretch" Padding="22,11" FontSize="14"/>
            <ProgressBar x:Name="Prog" Height="5" Minimum="0" Maximum="100" Margin="0,10,0,0"/>
            <DockPanel Margin="0,8,0,0">
              <Button x:Name="BtnFolder" DockPanel.Dock="Right" Content="Mostrar archivo" Padding="10,5" FontSize="12" Margin="8,0,0,0" IsEnabled="False"/>
              <TextBlock x:Name="TxtStatus" FontSize="12" Foreground="#8B8E99" TextWrapping="Wrap" VerticalAlignment="Center"/>
            </DockPanel>
          </StackPanel>
        </DockPanel>
      </Border>
    </UniformGrid>
    </ScrollViewer>
    </Grid>
  </Grid>
</Window>
'@

# Parse directo del texto: ~0,5 s más rápido que pasar por un documento XML
$win = [Windows.Markup.XamlReader]::Parse($xaml)
$ui = @{}
foreach ($n in 'VideoBox','BtnMp3','BtnUpdate','UpdGlyph','TxtUpdate','Frame','PreviewBadge','TxtPreview','Logo','BtnOpen','TxtFile','Player','TxtEmpty','RangeCanvas','RangeRect','RangeTrack','MarkIn','MarkOut','Seek','BtnBack','BtnPlay','BtnFwd','TxtPos','TxtTotal',
               'TxtStart','BtnMarkIn','TxtEnd','BtnMarkOut','BtnGoA','BtnGoB','BtnPreview','TxtDur','BtnMic','MicGlyph','MicChevron','BtnPen','PenGlyph','PenChevron','InkBox','Ink','DrawPanel','DrawCanvas','DrawLane','DrawBlock',
               'TxtDrawBlock','DrawTrimL','DrawTrimR','DrawHead','TxtDrawEmpty','InkSize','ChkEraser','BtnInkClear','BtnInkUndo','VoicePanel','VoiceCanvas','VoiceLane','VoiceBlock','VoiceWave','VoiceTrimL','VoiceTrimR','VoiceHead',
               'TxtVoiceEmpty','BtnRec','RecDot','TxtRec','ChkMuteRec','BtnVoiceDel','TxtVol','VoiceVol','VoicePlayer',
               'ModeCut','ModeMute','ModeBlack','ModeAudio','AudioPanel','TxtAudio','BtnAudio','ChkMix','ChkExact',
               'MusicPanel','MusicCanvas','MusicLane','MusicBlock','MusicWave','MusicTrimL','MusicTrimR','MusicHead','TxtMusicEmpty',
               'TxtMusicInfo','BtnMusicReset','TxtMusicVol','MusicVol','MusicPlayer',
               'SpeedRow','TxtSpeed','SpeedBadge','TxtSpeedBadge','BtnCut','CutBadge','TxtCutCount','BtnAddClip','BtnCutsClear','ChkText','ToolPen','CutOrder','CutTrack','TxtCutsEmpty','MontageTrack','MontageCanvas','TxtMontageEmpty',
               'TxtHelp','BtnExport','BtnFolder','Prog','TxtStatus') { $ui[$n] = $win.FindName($n) }

# Reproductor propio (LeetNative.ClipPlayer): imagen y sonido con FFmpeg, sin el reproductor de Windows,
# que en algunas PCs muestra muy pocos cuadros, tarda en saltar y no abre todos los formatos.
# Tiene los mismos métodos y eventos que usaba la app (Source, Position, Play, Pause, MediaOpened…).
$ui['Player'] = New-Object LeetNative.ClipPlayer
$script:fp = $null; $script:fpOn = $false; $script:lastFpPos = -1.0
function Start-FrameVideo { }
function Stop-FrameVideo { $ui.Frame.Source = $null }

function Get-Image([string]$name) {
    $p = Join-Path $PSScriptRoot $name
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $img = New-Object Windows.Media.Imaging.BitmapImage
    $img.BeginInit(); $img.UriSource = New-Object Uri($p); $img.CacheOption = 'OnLoad'; $img.EndInit()
    $img
}
$icon = Get-Image 'leet.png'          # cuadrado "13/37": ventana y barra de tareas
$wide = Get-Image 'leet_wide.png'     # "1337" ancho: cabecera
if ($icon) { $win.Icon = $icon }
$ui.Logo.Source = if ($wide) { $wide } else { $icon }

# barra de título oscura (Windows 10/11); si falla no pasa nada
try {
    $win.Add_SourceInitialized({
        $h = (New-Object Windows.Interop.WindowInteropHelper($win)).Handle
        $on = 1;          [LeetNative.Dwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4) | Out-Null
        $col = 0x00161211; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 35, [ref]$col, 4) | Out-Null
        # Windows 11: esquinas redondeadas, borde fino oscuro (en vez del borde claro) y título gris claro
        $round = 2;       [LeetNative.Dwm]::DwmSetWindowAttribute($h, 33, [ref]$round, 4) | Out-Null
        $brd = 0x00352D2A; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 34, [ref]$brd, 4) | Out-Null
        $txt = 0x00D3CBC9; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 36, [ref]$txt, 4) | Out-Null
    })
} catch {}

$script:file = $null
$script:dur = 0.0
$script:playing = $false
$script:sync = $false
$script:previewEnd = $null
$script:proc = $null
$script:errTask = $null
$script:outTask = $null
$script:progFile = $null
$script:outPath = $null
$script:jobLen = 1.0
$script:cancelled = $false
$script:lastOut = $null
$script:audioFile = $null
$script:ff = Find-FFmpeg
$ui.Player.FfmpegPath = $script:ff

$audioExt = '.mp3', '.wav', '.m4a', '.aac', '.ogg', '.opus', '.flac', '.wma'

function Set-AudioFile([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    $script:audioFile = $path
    $ui.TxtAudio.Text = [IO.Path]::GetFileName($path)
    $ui.TxtAudio.ToolTip = $path
    $ui.TxtAudio.Foreground = '#ECECF1'
    $ui.ModeAudio.IsChecked = $true
    Start-MusicLoad $path
}

function Set-Status([string]$t) { $ui.TxtStatus.Text = $t }

function Set-Playing([bool]$p) {
    $script:playing = $p
    $ui.BtnPlay.Content = if ($p) { [string][char]0xE769 } else { [string][char]0xE768 }
}

# ---- Vista de la barra de arriba: al cortar queda solo esa parte del clip (v0..v1); lo demás desaparece ----
$script:v0 = 0.0; $script:v1 = 0.0
function Get-ViewLen { [math]::Max(0.001, $script:v1 - $script:v0) }
function Get-ViewX([double]$t, [double]$w) { $w * ($t - $script:v0) / (Get-ViewLen) }
function Get-ViewT([double]$x, [double]$w) { $script:v0 + (Get-ViewLen) * $x / [math]::Max(1.0, $w) }
function Set-View([double]$a, [double]$b) {
    if ($b - $a -lt 0.05) { $a = 0.0; $b = [math]::Max(0.0, [double]$script:dur) }
    $script:v0 = $a; $script:v1 = $b
    $script:sync = $true
    $ui.Seek.Maximum = [math]::Max($a + 0.001, $b); $ui.Seek.Minimum = $a
    $script:sync = $false
    $ui.TxtTotal.Text = '/ ' + (Format-ClipTime $b)
    if (Get-Command Update-MontageSeek -ErrorAction SilentlyContinue) { Update-MontageSeek }
    Update-Range
}

function Update-Range {    Update-RangeCore
    if (Get-Command Update-Segs -ErrorAction SilentlyContinue) { Update-SegMarks; Update-SpeedText }
}
function Update-RangeCore {
    $w = $ui.RangeCanvas.ActualWidth
    $ui.RangeTrack.Width = [math]::Max(0.0, $w)
    $s = ConvertFrom-ClipTime $ui.TxtStart.Text
    $e = ConvertFrom-ClipTime $ui.TxtEnd.Text
    if ($script:dur -le 0) {
        $ui.RangeRect.Width = 0; $ui.TxtDur.Text = '—'
        $ui.MarkIn.Visibility = 'Hidden'; $ui.MarkOut.Visibility = 'Hidden'
        return
    }
    # marcas de inicio [ y fin ] sobre la línea de tiempo (el borde mide 16 px; la barra de la marca queda en el centro)
    $ui.MarkIn.Visibility = 'Visible'; $ui.MarkOut.Visibility = 'Visible'
    if ($null -ne $s) { [Windows.Controls.Canvas]::SetLeft($ui.MarkIn, (Get-ViewX $s $w) - 8) }
    if ($null -ne $e) { [Windows.Controls.Canvas]::SetLeft($ui.MarkOut, (Get-ViewX $e $w) - 8) }
    if ($null -eq $s -or $null -eq $e -or $e -le $s) {
        $ui.RangeRect.Width = 0; $ui.TxtDur.Text = 'no válido'; return
    }
    $s = [math]::Min($s, $script:dur); $e = [math]::Min($e, $script:dur)
    [Windows.Controls.Canvas]::SetLeft($ui.RangeRect, (Get-ViewX $s $w))
    $ui.RangeRect.Width = [math]::Max(2.0, $w * ($e - $s) / (Get-ViewLen))
    $ui.TxtDur.Text = Format-ClipTime ($e - $s)
}

function Update-Help {
    $ui.AudioPanel.Visibility = if ($ui.ModeAudio.IsChecked) { 'Visible' } else { 'Collapsed' }
    $ui.MusicPanel.Visibility = $ui.AudioPanel.Visibility
    if (Get-Command Update-ClipMute -ErrorAction SilentlyContinue) {
        Update-ClipMute; Update-MusicTrack
        if (-not $ui.ModeAudio.IsChecked) { Stop-MusicPreview }
    }
    if ($ui.ModeAudio.IsChecked) {
        $ui.ChkExact.IsEnabled = $true
        $ui.TxtHelp.Text = 'El video queda igual y el sonido pasa a ser el audio que elijas (o los dos mezclados).'
    } elseif ($ui.ModeBlack.IsChecked) {
        $ui.ChkExact.IsEnabled = $false
        $ui.TxtHelp.Text = 'El audio queda igual que el original y la imagen pasa a negro. Pesa muy poco.'
    } else {
        $ui.ChkExact.IsEnabled = $true
        if ($ui.ChkExact.IsChecked) {
            $ui.TxtHelp.Text = 'Recodifica en calidad muy alta para cortar justo en la marca. Tarda más.'
        } else {
            $ui.TxtHelp.Text = 'Apagado: sin recodificar, calidad idéntica y al instante (puede empezar un pelín antes de la marca).'
        }
    }
}

function Set-Duration([double]$d) {
    $script:dur = $d
    Set-View 0.0 $d
    $ui.TxtStart.Text = Format-ClipTime 0
    $ui.TxtEnd.Text = Format-ClipTime $d
    $ui.TxtPos.Text = Format-ClipTime 0
    $ui.TxtTotal.Text = '/ ' + (Format-ClipTime $d)
    if ($script:fp) { $script:fp.Duration = [math]::Max($script:fp.Duration, $d) }
    Update-Range
    if ($script:pendingSel -and $script:pendingSel.Seg.File -eq $script:file) { $ps = $script:pendingSel; $script:pendingSel = $null; Set-SegMarks $ps.Seg $ps.Index }
    if ($script:pendingPlay) {
        $pp = $script:pendingPlay; $script:pendingPlay = $null
        if ($pp.Seg -and $pp.Seg.File -eq $script:file) {
            $a = if ($null -ne $pp.Pos) { [double]$pp.Pos } else { [double]$pp.Seg.A }
            Show-SegView $pp.Seg
            if ($pp.Play) { Start-PlayAt $a } else { $ui.Player.Position = [TimeSpan]::FromSeconds($a) }
        }
    }
}

# Lee duración exacta y si tiene audio con FFmpeg, en segundo plano (la ventana no se congela).
# Arranca junto con la carga del video y el resultado se aplica en el tic del temporizador.
$script:probeTask = $null; $script:probeFor = $null
function Start-Probe([string]$path) {
    $script:probeTask = $null
    if (-not $script:ff) { return }
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo($script:ff, "-hide_banner -nostdin -i `"$path`"")
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        try { $p.PriorityClass = 'BelowNormal' } catch {}
        $script:probeTask = $p.StandardError.ReadToEndAsync()
        $script:probeFor = $path
    } catch {}
}
function Complete-Probe {
    if (-not $script:probeTask -or -not $script:probeTask.IsCompleted) { return }
    $err = ''; try { $err = $script:probeTask.Result } catch {}
    $script:probeTask = $null
    if ($script:probeFor -ne $script:file) { return }
    $script:hasAudio = $err -match 'Stream #\d+:\d+.*Audio:'
    $m = [regex]::Match($err, 'Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)')
    if (-not $m.Success) { return }
    $d = [int]$m.Groups[1].Value * 3600 + [int]$m.Groups[2].Value * 60 + [double]::Parse($m.Groups[3].Value, $inv)

    # tamaño real del video (el dibujo se hace a esta resolución) y si conviene una vista previa liviana
    $vm = [regex]::Match($err, 'Video:\s*(\w+)[^\r\n]*?,\s*(\d{2,5})x(\d{2,5})[^\r\n]*?,\s*([\d.]+)\s*fps')
    if ($vm.Success) {
        $script:vidW = [int]$vm.Groups[2].Value; $script:vidH = [int]$vm.Groups[3].Value; $script:probedDims = $true
        $ui.Ink.Width = $script:vidW; $ui.Ink.Height = $script:vidH
        $fps = [double]::Parse($vm.Groups[4].Value, $inv)
        if ($fps -gt 1 -and $fps -le 240) { $script:vidFps = $fps; $ui.Player.SlowSource = $script:file; $ui.Player.SlowSourceFps = $fps }
        $br = [regex]::Match($err, 'bitrate:\s*(\d+)\s*kb/s')
        $kbps = if ($br.Success) { [int]$br.Groups[1].Value } else { 0 }
        $heavy = $fps -gt 61 -or $script:vidH -gt 1080 -or $vm.Groups[1].Value -ne 'h264' -or $kbps -gt 30000
        if ($heavy -and -not $script:usingProxy) { Start-Proxy $script:file $fps $d }
        # la imagen la dibuja LEET (desde la copia liviana si ya existe, que es más rápida de leer)
    }
    if ($script:dur -le 0) { Set-Duration $d; return }      # el reproductor no pudo abrirlo: se usa lo de FFmpeg
    if ($d -gt $script:dur + 0.005) {
        # el reproductor de Windows a veces redondea la duración para abajo
        $endWasFull = $ui.TxtEnd.Text -eq (Format-ClipTime $script:dur)
        $script:dur = $d
        if ($script:v1 -ge $script:dur - 0.01) { $script:v1 = $d; $ui.Seek.Maximum = $d }
        $ui.TxtTotal.Text = '/ ' + (Format-ClipTime $d)
        if ($endWasFull) { $ui.TxtEnd.Text = Format-ClipTime $d }
        Update-Range
    }
}

function Open-Clip([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    if ($script:proc) { Set-Status 'Espera a que termine la exportación actual.'; return }
    if ($script:recording) { Stop-Recording }
    if (-not $script:keepJoin) { $script:topMode = 'clip'; $script:joinView = $false; $script:joinPlay = $null; $script:pendingPlay = $null }
    $script:keepJoin = $false
    Clear-Voice
    Clear-Drawing
    $script:vidFps = 60.0
    $script:musicOffset = 0.0
    $script:file = $path
    $script:dur = 0
    $script:previewEnd = $null
    $ui.TxtFile.Text = [IO.Path]::GetFileName($path)
    $ui.TxtFile.ToolTip = $path
    $ui.TxtFile.Foreground = '#ECECF1'
    $ui.TxtEmpty.Text = 'Cargando…'
    $ui.TxtEmpty.Visibility = 'Visible'
    $ui.BtnFolder.IsEnabled = $false
    Set-Progress 0
    Set-Status ''
    $script:hasAudio = $true
    $script:probedDims = $false
    Stop-FrameVideo
    Stop-Proxy
    Start-Probe $path
    # si ya hay una vista previa liviana guardada de este clip, se abre esa (carga y se reproduce fluido)
    $cached = Get-ProxyPath $path
    $script:usingProxy = [bool]($cached -and (Test-Path -LiteralPath $cached))
    $src = if ($script:usingProxy) { $cached } else { $path }
    $ui.Player.Stop()
    $ui.Player.Source = New-Object Uri($src)
    $ui.Player.Pause()
    Set-Playing $false
    Update-Segs
}

# Reproduce desde el segundo $t. El MediaElement de Windows a veces arranca desde 0 si se movió
# el video estando en pausa, así que se vuelve a fijar la posición justo después de Play().
function Start-PlayAt([double]$t) {
    $ts = [TimeSpan]::FromSeconds([math]::Max(0.0, $t))
    $ui.Player.Position = $ts
    $ui.Player.Play()
    Set-Playing $true
}

function Switch-Play {
    if ($script:recording) { Stop-Recording; return }
    if (-not $script:file -or $script:dur -le 0) { return }
    $script:previewEnd = $null
    # vista «unidos»: se reproducen solo los cortes, uno detrás del otro
    $pl = Get-PlayList
    if ($script:topMode -eq 'montage' -and $pl.Count -gt 0 -and -not $script:playing) {
        $pos = $ui.Player.Position.TotalSeconds
        if ($script:joinPlay -and $script:joinPlay.Index -lt $pl.Count) {
            $sg = $pl[$script:joinPlay.Index]
            if ($sg.File -eq $script:file -and $pos -ge $sg.A - 0.05 -and $pos -lt $sg.B - 0.05) { Start-PlayAt $pos; return }
            Start-JoinSeg $script:joinPlay.Index $true; return
        }
        Start-JoinSeg (Get-JoinIndex $pos) $true; return
    }
    if ($script:playing) { $ui.Player.Pause(); Set-Playing $false }
    else {
        $t = $ui.Player.Position.TotalSeconds
        if ($t -ge $script:v1 - 0.05 -or $t -lt $script:v0 - 0.01) { $t = $script:v0 }
        Start-PlayAt $t
    }
}

function Move-Playhead([double]$delta) {
    if ($script:dur -le 0) { return }
    $p = [math]::Max($script:v0, [math]::Min($script:v1, $ui.Player.Position.TotalSeconds + $delta))
    $ui.Player.Position = [TimeSpan]::FromSeconds($p)
}

function Set-Mark([bool]$isStart) {
    if ($script:dur -le 0) { return }
    $t = Format-ClipTime $ui.Player.Position.TotalSeconds
    if ($isStart) { $ui.TxtStart.Text = $t } else { $ui.TxtEnd.Text = $t }
    Update-Range
}

# lleva el video a A o B y lo deja en pausa
function Move-ToMark([bool]$isA) {
    if ($script:dur -le 0 -or $script:recording) { return }
    $t = if ($isA) { ConvertFrom-ClipTime $ui.TxtStart.Text } else { ConvertFrom-ClipTime $ui.TxtEnd.Text }
    if ($null -eq $t) { return }
    $t = [math]::Max(0.0, [math]::Min($script:dur, $t))
    $script:previewEnd = $null
    $ui.Player.Pause(); Set-Playing $false
    $ui.Player.Position = [TimeSpan]::FromSeconds($t)
    $script:sync = $true; $ui.Seek.Value = $t; $script:sync = $false
    $ui.TxtPos.Text = Format-ClipTime $t
}

function Start-Preview {
    $s = ConvertFrom-ClipTime $ui.TxtStart.Text; $e = ConvertFrom-ClipTime $ui.TxtEnd.Text
    if ($null -eq $s -or $null -eq $e -or $e -le $s -or $script:dur -le 0) { return }
    Start-PlayAt $s
    $script:previewEnd = $e
}

function Show-MissingFFmpeg {
    $r = [Windows.MessageBox]::Show(
        "Para exportar hace falta FFmpeg y no está instalado.`n`n¿Quieres abrir una ventana que lo instale con winget (Gyan.FFmpeg)? winget te pedirá aceptar sus condiciones.`n`nCuando termine, vuelve a pulsar «Exportar».",
        'Falta FFmpeg', 'YesNo', 'Warning')
    if ($r -eq 'Yes') {
        Start-Process powershell.exe -ArgumentList '-NoProfile -NoExit -Command "winget install --id Gyan.FFmpeg -e"'
    }
}

# ---- Exportar ----
# Cada tramo es @{ File = $null (el clip abierto) o la ruta de otro clip; A; B; Speed; Name; HasAudio }.
# Sin tramos en la lista se exporta el A–B actual (igual que antes). Con varios, cada tramo se exporta aparte a un
# temporal y al final se unen sin recodificar con el «concat» de FFmpeg (todos salen con el mismo formato).
$script:segs = New-Object Collections.ArrayList
$script:speed = 1.0
$script:vidFps = 60.0
$script:jobs = $null; $script:jobTemps = $null; $script:jobIdx = 0; $script:jobDone = 0.0; $script:jobTotal = 1.0

function Format-Speed([double]$sp) { ($sp.ToString('0.##', $inv) -replace '\.', ',') + '×' }
function ConvertTo-Label([string]$l) { if ($l.StartsWith('[')) { $l } else { "[$l]" } }

# atempo acepta de 0,5 a 2 por filtro: para 0,25× se encadenan dos
function Get-AtempoChain([double]$sp) {
    $parts = New-Object Collections.Generic.List[string]
    $r = $sp
    while ($r -lt 0.5) { $parts.Add('atempo=0.5'); $r = $r / 0.5 }
    while ($r -gt 2.0) { $parts.Add('atempo=2.0'); $r = $r / 2.0 }
    if ([math]::Abs($r - 1) -gt 0.0001) { $parts.Add('atempo=' + $r.ToString('0.####', $inv)) }
    $parts -join ','
}

# argumentos de FFmpeg de un tramo (sin -y / -progress ni el archivo de salida)
#   $encode: recodificar el video aunque no haga falta; $multi: se une con otros tramos (formato parejo para todos)
function Get-SegArgs($seg, [bool]$encode, [bool]$multi, [bool]$wantAudio) {
    $black = [bool]$ui.ModeBlack.IsChecked; $mute = [bool]$ui.ModeMute.IsChecked; $am = [bool]$ui.ModeAudio.IsChecked
    # «otro clip»: un corte de un archivo que no es el abierto (no lleva el dibujo, la voz ni el audio puesto)
    $isExt = [bool]$seg.File -and $seg.File -ne $script:file
    $src = if ($seg.File) { $seg.File } else { $script:file }
    $hasA = if ($seg.File) { [bool]$seg.HasAudio } else { [bool]$script:hasAudio }
    $s = [double]$seg.A; $len = [double]$seg.B - $s; $sp = [double]$seg.Speed
    if ($sp -le 0) { $sp = 1.0 }
    $slow = [math]::Abs($sp - 1) -gt 0.001
    $outLen = $len / $sp
    $S = Format-Sec $s; $L = Format-Sec $len
    $W = $script:outW; $H = $script:outH
    $ins = New-Object Collections.Generic.List[string]
    $filters = New-Object Collections.Generic.List[string]
    $tags = New-Object Collections.Generic.List[string]
    $baseA = $null; $audioFiltered = $false; $extra = ''; $voice = $null; $draw = $null

    if ($black) {
        $ins.Add("-f lavfi -i color=c=black:s=$($W)x$($H):r=30")
        $ins.Add("-ss $S -t $L -i `"$src`"")
        if ($hasA) { $baseA = '1:a:0' }
        $extra = ' -shortest'
    } else {
        $ins.Add("-ss $S -i `"$src`"")
        if ($am -and -not $isExt) {
            # el audio va del ARCHIVO ORIGINAL, en el lugar, recorte y volumen de la pista AUDIO
            $mix = $ui.ChkMix.IsChecked -and $hasA
            $mp = Get-MusicPlan $s $len
            if ($mp) {
                $mi = $ins.Count
                $ins.Add("-ss $(Format-Sec $mp.Seek) -t $(Format-Sec $mp.Dur) -i `"$($script:audioFile)`"")
                $filters.Add("[$($mi):a:0]aformat=channel_layouts=stereo,volume=$($mp.Vol.ToString('0.00', $inv)),adelay=$($mp.DelayMs):all=1,apad[mus]")
                if ($mix) {
                    # las dos pistas en estéreo antes de mezclar (si una es mono, el resultado no queda mono)
                    $filters.Add('[0:a:0]aformat=channel_layouts=stereo[a0];[a0][mus]amix=inputs=2:duration=first:normalize=0[mix]'); $baseA = '[mix]'
                } else { $baseA = '[mus]' }
                $audioFiltered = $true
            } elseif ($mix) { $baseA = '0:a:0' }
        } elseif (-not $mute -and $hasA) { $baseA = '0:a:0' }
    }

    $vLabel = '0:v:0'; $vFiltered = $false
    if (-not $isExt) {
        # dibujo y texto: se pegan encima del video entre sus tiempos (obliga a recodificar el video)
        $draw = Get-DrawPlan $s $len
        if ($draw) {
            $tags.Add('dibujo')
            $di = $ins.Count
            $ins.Add("-i `"$($draw.Png)`"")
            $filters.Add("[0:v:0][$($di):v:0]overlay=0:0:enable='between(t,$(Format-Sec $draw.A),$(Format-Sec $draw.B))'[vd]")
            $vLabel = '[vd]'; $vFiltered = $true
        }
        # voz grabada con el micrófono: se mezcla encima de lo que haya
        $voice = Get-VoicePlan $s $len
        if ($voice) {
            $tags.Add('voz'); $audioFiltered = $true
            $vi = $ins.Count
            $ins.Add("-ss $(Format-Sec $voice.Seek) -t $(Format-Sec $voice.Dur) -i `"$($script:voiceFile)`"")
            $filters.Add("[$($vi):a:0]aformat=channel_layouts=stereo,volume=$($voice.Vol.ToString('0.00', $inv)),adelay=$($voice.DelayMs):all=1[vo]")
            if ($baseA) { $filters.Add("$(ConvertTo-Label $baseA)aformat=channel_layouts=stereo[base];[base][vo]amix=inputs=2:duration=first:normalize=0[aout]") }
            else { $filters.Add('[vo]apad[aout]') }
            $baseA = '[aout]'
        }
    }

    # velocidad (cámara lenta / rápida) y, si se une con otros, mismo tamaño y cuadros por segundo para todos
    $post = New-Object Collections.Generic.List[string]
    if ($slow -and -not $black) { $post.Add("setpts=(PTS-STARTPTS)/$($sp.ToString('0.####', $inv))") }
    if ($multi -and ($encode -or $black)) {
        if (-not $black -and ($isExt -or ($seg.W -and ($seg.W -ne $W -or $seg.H -ne $H)))) { $post.Add("scale=$($W):$($H):force_original_aspect_ratio=decrease,pad=$($W):$($H):(ow-iw)/2:(oh-ih)/2,setsar=1") }
        $F = if ($black) { 30.0 } else { [double]$script:outFps }
        $post.Add("fps=$($F.ToString('0.###', $inv))")
    }
    if ($post.Count -gt 0) { $filters.Add("$(ConvertTo-Label $vLabel)$($post -join ',')[vout]"); $vLabel = '[vout]'; $vFiltered = $true }
    if ($vFiltered) { $encode = $true }

    $aPost = New-Object Collections.Generic.List[string]
    if ($slow) { $aPost.Add((Get-AtempoChain $sp)) }
    if ($multi) { $aPost.Add('aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo') }
    if ($baseA -and $aPost.Count -gt 0) { $filters.Add("$(ConvertTo-Label $baseA)$($aPost -join ',')[aend]"); $baseA = '[aend]'; $audioFiltered = $true }
    if (-not $baseA -and $multi -and $wantAudio) {
        # tramo sin sonido entre tramos con sonido: silencio, para que se puedan unir
        $ni = $ins.Count; $ins.Add('-f lavfi -i anullsrc=r=48000:cl=stereo'); $baseA = "$($ni):a:0"; $audioFiltered = $true
    }

    $vcodec = if ($black) { '-c:v libx264 -preset veryfast -tune stillimage -crf 30 -pix_fmt yuv420p' }
              elseif ($encode) { '-c:v libx264 -preset fast -crf 16 -pix_fmt yuv420p' }
              else { '-c:v copy -avoid_negative_ts make_zero' }
    $vMap = if ($vLabel.StartsWith('[')) { " -map `"$vLabel`"" } else { " -map $vLabel" }
    $aMap = if (-not $baseA) { ' -an' } elseif ($baseA.StartsWith('[')) { " -map `"$baseA`"" } else { " -map $baseA" }
    $acodec = ''
    if ($baseA) {
        if ($audioFiltered -or $am -or $multi) { $acodec = ' -c:a aac -b:a 192k'; if ($multi) { $acodec += ' -ar 48000 -ac 2' } }
        else { $acodec = ' -c:a copy' }
    }
    $fc = if ($filters.Count -gt 0) { " -filter_complex `"$($filters -join ';')`"" } else { '' }
    $body = ($ins -join ' ') + $fc + $vMap + $aMap + " $vcodec" + $acodec + " -t $(Format-Sec $outLen)" + $extra
    @{ Body = $body; OutLen = $outLen; Encode = ($encode -or $black); Tags = $tags; Voice = [bool]$voice }
}

function Start-Export {
    if ($script:proc) {
        $script:cancelled = $true
        try { $script:proc.Kill() } catch {}
        return
    }
    if (-not $script:file) { Set-Status 'Primero abre un clip.'; return }
    if (-not $script:ff) { $script:ff = Find-FFmpeg }
    if (-not $script:ff) { Show-MissingFFmpeg; return }
    if ($ui.ModeAudio.IsChecked) {
        if (-not $script:audioFile -or -not (Test-Path -LiteralPath $script:audioFile)) { Set-Status 'Primero elige el audio que quieres poner.'; return }
        if ($script:musicConv -or -not $script:musicWav) { Set-Status 'Espera un segundo: todavía se está preparando el audio.'; return }
    }

    $segs = New-Object Collections.Generic.List[object]
    $playList = Get-PlayList
    if ($playList.Count -gt 0) { foreach ($sg in $playList) { $segs.Add($sg) } }
    else {
        $s = ConvertFrom-ClipTime $ui.TxtStart.Text; $e = ConvertFrom-ClipTime $ui.TxtEnd.Text
        if ($null -eq $s -or $null -eq $e) { Set-Status 'Revisa los tiempos de inicio y fin (formato mm:ss.cc).'; return }
        if ($script:dur -gt 0) { $e = [math]::Min($e, $script:dur) }
        if ($e -le $s) { Set-Status 'El fin tiene que ser posterior al inicio.'; return }
        $segs.Add(@{ File = $null; A = $s; B = $e; Speed = $script:speed })
    }
    foreach ($sg in $segs) { if ($sg.File -and -not (Test-Path -LiteralPath $sg.File)) { Set-Status "No se encuentra «$($sg.Name)»."; return } }
    # tamaño y cuadros por segundo del resultado: los del primer corte (los demás se ajustan a eso)
    $first = $segs[0]
    $script:outW = if ($first.W) { [int]$first.W } else { $script:vidW }
    $script:outH = if ($first.H) { [int]$first.H } else { $script:vidH }
    $script:outFps = if ($first.Fps) { [double]$first.Fps } else { $script:vidFps }
    $firstFile = if ($first.File) { $first.File } else { $script:file }

    $ui.Player.Pause(); Set-Playing $false

    $multi = $segs.Count -gt 1
    $black = [bool]$ui.ModeBlack.IsChecked
    $exact = [bool]$ui.ChkExact.IsChecked -and -not $black
    $dir = Split-Path -LiteralPath $firstFile
    $base = [IO.Path]::GetFileNameWithoutExtension($firstFile)
    $ext = [IO.Path]::GetExtension($firstFile)
    $suffix = if ($black) { 'pantalla negra' } elseif ($ui.ModeAudio.IsChecked) { 'con audio' } elseif ($ui.ModeMute.IsChecked) { 'sin audio' } else { 'recorte' }

    # al unir: si algún tramo tiene sonido, todos llevan pista de audio (los mudos, silencio)
    $wantAudio = $false
    if ($multi) {
        if (-not $ui.ModeMute.IsChecked) {
            foreach ($sg in $segs) { if (($sg.File -and $sg.HasAudio) -or (-not $sg.File -and $script:hasAudio)) { $wantAudio = $true } }
            if ($ui.ModeAudio.IsChecked) { $wantAudio = $true }
        }
        if ($script:voiceFile) { $wantAudio = $true }
    }

    # copia sin recodificar solo si ningún tramo lo necesita (los tramos unidos tienen que tener el mismo formato)
    # varios cortes: siempre se recodifican cortando exacto. Sin recodificar, la imagen de cada corte arranca en el
    # fotograma clave anterior (hasta varios segundos antes de A) y el audio justo en A, y al unirlos se enciman.
    $encode = $exact -or $black -or $multi
    foreach ($sg in $segs) {
        $f = if ($sg.File) { $sg.File } else { $script:file }
        if ($f -ne $firstFile -or [math]::Abs([double]$sg.Speed - 1) -gt 0.001) { $encode = $true }
    }
    $parts = New-Object Collections.Generic.List[object]
    foreach ($sg in $segs) { $parts.Add((Get-SegArgs $sg $encode $multi $wantAudio)) }
    if ($multi -and -not $encode -and @($parts | Where-Object { $_.Encode }).Count -gt 0) {
        $encode = $true; $parts.Clear()
        foreach ($sg in $segs) { $parts.Add((Get-SegArgs $sg $true $multi $wantAudio)) }
    }
    $encode = $encode -or @($parts | Where-Object { $_.Encode }).Count -gt 0
    $tagSet = @($parts | ForEach-Object { $_.Tags })
    $hasVoice = @($parts | Where-Object { $_.Voice }).Count -gt 0
    foreach ($tg in 'dibujo', 'voz') { if ($tagSet -contains $tg) { $suffix += " + $tg" } }
    if ($multi) { $suffix += " + $($segs.Count) cortes" }
    elseif ([double]$segs[0].Speed -lt 0.999) { $suffix += ' + cámara lenta' }
    elseif ([double]$segs[0].Speed -gt 1.001) { $suffix += ' + rápido' }

    $outExt = if ($black) { '.mp4' } else { $ext }
    if ($outExt -notmatch '^\.(mp4|mkv|mov|m4v)$' -and ($encode -or $multi -or $ui.ModeAudio.IsChecked -or $hasVoice)) {
        # webm, avi, flv… no aceptan H.264/AAC: se guarda en un formato que sí
        $outExt = if ($encode) { '.mp4' } else { '.mkv' }
    }
    $out = Get-FreePath $dir "$base ($suffix)" $outExt
    $faststart = if ($out -match '\.(mp4|mov|m4v)$') { ' -movflags +faststart' } else { '' }

    $jobs = New-Object Collections.Generic.List[object]
    $temps = New-Object Collections.Generic.List[string]
    if (-not $multi) {
        $jobs.Add(@{ Body = $parts[0].Body + $faststart; Out = $out; Len = $parts[0].OutLen; Weight = $parts[0].OutLen })
    } else {
        $tmpDir = Join-Path $env:TEMP 'LEET'
        New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
        $tExt = if ($encode -or $outExt -match '^\.(mp4|mov|m4v)$') { '.mp4' } else { '.mkv' }
        $stamp = '{0:yyyyMMdd_HHmmss}' -f (Get-Date)
        $list = Join-Path $tmpDir "tramos_$stamp.txt"
        $lines = New-Object Collections.Generic.List[string]
        $total = 0.0
        for ($i = 0; $i -lt $parts.Count; $i++) {
            $tp = Join-Path $tmpDir ('tramo_{0}_{1:00}{2}' -f $stamp, ($i + 1), $tExt)
            $temps.Add($tp)
            $jobs.Add(@{ Body = $parts[$i].Body; Out = $tp; Len = $parts[$i].OutLen; Weight = $parts[$i].OutLen; Part = $i + 1 })
            $lines.Add("file '" + ($tp -replace "'", "'\''") + "'")
            $total += $parts[$i].OutLen
        }
        [IO.File]::WriteAllLines($list, $lines)
        $temps.Add($list)
        # unir: copia directa de los tramos ya exportados (no se pierde nada)
        $jobs.Add(@{ Body = "-f concat -safe 0 -i `"$list`" -map 0 -c copy$faststart"; Out = $out; Len = $total; Weight = [math]::Max(0.5, $total * 0.04) })
    }

    $script:jobs = $jobs; $script:jobTemps = $temps; $script:jobIdx = 0; $script:jobDone = 0.0
    $script:jobTotal = 0.0; foreach ($j in $jobs) { $script:jobTotal += $j.Weight }
    $script:outPath = $out
    $script:cancelled = $false
    if (-not (Start-NextJob)) { Clear-JobTemps; $script:jobs = $null; return }

    Set-Progress 0
    $ui.BtnExport.Content = 'Cancelar'
    $ui.BtnExport.Background = '#C2414B'; $ui.BtnExport.Foreground = '#FFFFFF'
    $ui.BtnOpen.IsEnabled = $false
    $ui.BtnFolder.IsEnabled = $false
    Set-Status "Exportando «$([IO.Path]::GetFileName($out))»…"
}

# lanza el paso actual de la exportación (un tramo, o la unión final)
function Start-NextJob {
    $j = $script:jobs[$script:jobIdx]
    $script:progFile = [IO.Path]::GetTempFileName()
    $argLine = "-hide_banner -nostdin -y -nostats -progress `"$($script:progFile)`" $($j.Body) `"$($j.Out)`""
    $psi = New-Object Diagnostics.ProcessStartInfo($script:ff, $argLine)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true
    try { $p = [Diagnostics.Process]::Start($psi) }
    catch { Set-Status "No se pudo iniciar FFmpeg: $($_.Exception.Message)"; return $false }
    # prioridad baja: exporta usando lo que sobra de CPU, sin trabar la app ni los juegos
    try { $p.PriorityClass = 'BelowNormal' } catch {}
    $script:proc = $p
    $script:errTask = $p.StandardError.ReadToEndAsync()
    $script:outTask = $p.StandardOutput.ReadToEndAsync()
    $script:jobLen = [math]::Max(0.001, [double]$j.Len)
    $true
}

function Clear-JobTemps {
    if ($script:jobTemps) { foreach ($t in $script:jobTemps) { if (Test-OwnTemp $t) { Remove-Item -LiteralPath $t -ErrorAction SilentlyContinue } } }
    $script:jobTemps = $null
}

function Update-Job {
    if (-not $script:proc) { return }
    $j = $script:jobs[$script:jobIdx]
    $t = Read-Shared $script:progFile
    $m = [regex]::Matches($t, 'out_time_(?:us|ms)=(\d+)')
    if ($m.Count -gt 0) {
        $sec = [double]$m[$m.Count - 1].Groups[1].Value / 1e6
        $frac = [math]::Max(0.0, [math]::Min(1.0, $sec / $script:jobLen))
        $pct = [math]::Min(100.0, 100 * ($script:jobDone + $frac * $j.Weight) / $script:jobTotal)
        Set-Progress $pct
        $step = if ($j.Part) { " (tramo $($j.Part) de $($script:jobs.Count - 1))" } elseif ($script:jobs.Count -gt 1) { ' (uniendo)' } else { '' }
        Set-Status ("Exportando «{0}»… {1:0}%{2}" -f [IO.Path]::GetFileName($script:outPath), $pct, $step)
    }
    if (-not $script:proc.HasExited) { return }

    $script:proc.WaitForExit()
    $code = $script:proc.ExitCode
    $err = ''
    try { $err = $script:errTask.Result } catch {}
    $script:proc = $null
    Remove-Item -LiteralPath $script:progFile -ErrorAction SilentlyContinue

    # paso terminado bien: sigue el próximo (si queda)
    if (-not $script:cancelled -and $code -eq 0 -and (Test-Path -LiteralPath $j.Out)) {
        $script:jobDone += $j.Weight
        $script:jobIdx++
        if ($script:jobIdx -lt $script:jobs.Count) {
            if (Start-NextJob) { return }
            $code = -1; $err = 'No se pudo iniciar FFmpeg para el siguiente tramo.'
        }
    }

    $ui.BtnExport.Content = 'Exportar'
    $ui.BtnExport.Background = '#FF8A1F'; $ui.BtnExport.Foreground = '#141519'
    $ui.BtnOpen.IsEnabled = $true
    $done = $script:jobIdx -ge $script:jobs.Count
    Clear-JobTemps; $script:jobs = $null

    if ($script:cancelled) {
        Remove-Item -LiteralPath $script:outPath -ErrorAction SilentlyContinue
        Set-Progress 0
        Set-Status 'Exportación cancelada.'
    } elseif ($done -and $code -eq 0 -and (Test-Path -LiteralPath $script:outPath)) {
        Set-Progress 100
        $mb = (Get-Item -LiteralPath $script:outPath).Length / 1MB
        Set-Status ("Listo: {0}  ({1:0.0} MB)" -f [IO.Path]::GetFileName($script:outPath), $mb)
        $script:lastOut = $script:outPath
        $ui.BtnFolder.IsEnabled = $true
    } else {
        Remove-Item -LiteralPath $script:outPath -ErrorAction SilentlyContinue
        Set-Progress 0
        Set-Status 'Error al exportar.'
        $lines = ($err -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 8
        $hint = if ($err -match 'matches no streams|Stream specifier') { "`n`nAlguno de los archivos no tiene pista de audio." } else { '' }
        [Windows.MessageBox]::Show("FFmpeg terminó con error ($code):`n`n" + ($lines -join "`n") + $hint, 'Error al exportar', 'OK', 'Error') | Out-Null
    }
}

# ---- Cortes: «Cortar clip» guarda el A–B; se puede seguir con otro tramo u otro clip, y Exportar los une ----
# Cada corte es @{ File; A; B; Speed; Name; HasAudio; W; H; Fps }, en el orden en que se cortaron.
function Get-SegLen($sg) { ([double]$sg.B - [double]$sg.A) / [math]::Max(0.01, [double]$sg.Speed) }
$script:pendingSel = $null

function Update-Segs {
    $n = $script:segs.Count
    $ui.CutBadge.Visibility = if ($n -gt 0) { 'Visible' } else { 'Collapsed' }
    $ui.TxtCutCount.Text = [string]$n
    $ui.BtnCutsClear.Visibility = $ui.CutBadge.Visibility
    $tip = 'Cortar clip: guarda el tramo A–B (con su velocidad). Después marca otro o agrega otro clip; Exportar los une en orden. (C)'
    if ($n -gt 0) {
        $total = 0.0; $lines = @()
        for ($i = 0; $i -lt $n; $i++) {
            $sg = $script:segs[$i]; $total += Get-SegLen $sg
            $sp = [double]$sg.Speed
            $lines += "$($i + 1). $($sg.Name)  $(Format-ClipTime $sg.A) – $(Format-ClipTime $sg.B)" + $(if ([math]::Abs($sp - 1) -gt 0.001) { "  ($(Format-Speed $sp))" } else { '' })
        }
        $tip += "`n`nCortes ($n, total $(Format-ClipTime $total)) — se exportan unidos en este orden:`n" + ($lines -join "`n")
    }
    $ui.BtnCut.ToolTip = $tip
    # si se quitó el corte que se estaba mostrando, vuelve el clip entero
    if ($script:dur -gt 0 -and ($script:v0 -gt 0.001 -or $script:v1 -lt $script:dur - 0.01)) {
        $keep = $false
        foreach ($o in $script:segs) { if ($o.File -eq $script:file -and $o.A -lt $script:v1 - 0.01 -and $o.B -gt $script:v0 + 0.01) { $keep = $true } }
        if (-not $keep) { Set-View 0.0 $script:dur }
    }
    Update-SegMarks
    Update-CutOrder
}

# cortes del clip abierto: bloques verdes numerados en la barra A–B
function Update-SegMarks {
    $c = $ui.RangeCanvas
    foreach ($el in @($c.Children)) { if ($el.Tag -eq 'seg') { $c.Children.Remove($el) } }
    $w = $c.ActualWidth
    if ($script:dur -le 0 -or $w -le 0) { return }
    for ($i = 0; $i -lt $script:segs.Count; $i++) {
        $sg = $script:segs[$i]
        if ($sg.File -ne $script:file) { continue }
        $bd = New-Object Windows.Controls.Border
        $bd.Tag = 'seg'; $bd.Height = 30; $bd.CornerRadius = 6; $bd.IsHitTestVisible = $false
        $bd.Background = '#4036E07A'; $bd.BorderBrush = '#36E07A'; $bd.BorderThickness = 1
        $bd.Width = [math]::Max(3.0, $w * ([math]::Min($sg.B, $script:dur) - $sg.A) / (Get-ViewLen))
        if ($bd.Width -ge 16) {
            $tb = New-Object Windows.Controls.TextBlock
            $tb.Text = [string]($i + 1); $tb.Foreground = '#36E07A'; $tb.FontWeight = 'Bold'; $tb.FontSize = 11
            $tb.HorizontalAlignment = 'Left'; $tb.VerticalAlignment = 'Center'; $tb.Margin = '5,0,0,0'
            $bd.Child = $tb
        }
        [Windows.Controls.Canvas]::SetTop($bd, 5)
        [Windows.Controls.Canvas]::SetLeft($bd, (Get-ViewX $sg.A $w))
        $c.Children.Insert(1, $bd)
    }
}

function Add-CurrentSeg([bool]$quiet) {
    if (-not $script:file -or $script:dur -le 0) { Set-Status 'Primero abre un clip.'; return $false }
    $s = ConvertFrom-ClipTime $ui.TxtStart.Text; $e = ConvertFrom-ClipTime $ui.TxtEnd.Text
    if ($null -eq $s -or $null -eq $e) { Set-Status 'Revisa los tiempos de A y B (formato mm:ss.cc).'; return $false }
    $e = [math]::Min($e, $script:dur)
    if ($e - $s -lt 0.1) { Set-Status 'B tiene que estar después de A.'; return $false }
    foreach ($o in $script:segs) {
        if ($o.File -eq $script:file -and [math]::Abs($o.A - $s) -lt 0.01 -and [math]::Abs($o.B - $e) -lt 0.01 -and [math]::Abs($o.Speed - $script:speed) -lt 0.001) {
            if (-not $quiet) { Set-Status 'Ese tramo ya está cortado: mueve A y B a otra parte, o agrega otro clip.' }
            return $false
        }
    }
    $script:segs.Add(@{ File = $script:file; A = $s; B = $e; Speed = $script:speed; Name = [IO.Path]::GetFileName($script:file)
                        HasAudio = [bool]$script:hasAudio; W = $script:vidW; H = $script:vidH; Fps = $script:vidFps }) | Out-Null
    $true
}

function Invoke-Cut {
    if (Add-CurrentSeg $false) {
        # el clip desaparece: queda solo la parte cortada (abajo, lista para arrastrarla al video de arriba)
        $sg = $script:segs[$script:segs.Count - 1]
        $ui.Player.Pause(); Set-Playing $false
        $script:topMode = 'montage'; $script:joinView = $true; $script:joinPlay = $null
        Update-Segs
        Show-Seg $sg $false
        Set-Status 'Cortado: el clip se fue y quedó solo esa parte (abajo). Arrástrala hacia arriba para ponerla en el video; para cortar otro clip usa el botón de al lado.'
    }
}

# ---- Dos pistas: ARRIBA el video que se arma (montaje), ABAJO los cortes hechos (bandeja) ----
# Al cortar, el clip desaparece de arriba y el corte queda abajo. Los cortes se arrastran de abajo hacia arriba y se
# ponen donde uno quiera; arriba se reordenan arrastrando y se devuelven abajo arrastrándolos hacia abajo.
# Play y Exportar usan lo de arriba (si arriba no hay nada, todos los cortes de abajo en orden).
$script:cdrag = $null; $script:pendingSel = $null
$script:clipColors = @('#36E07A', '#2BC4A0', '#8FE07A', '#4FD6C8', '#B6F28C')   # verdes (uno por clip)
$script:montage = New-Object Collections.ArrayList
$script:topMode = 'clip'          # 'clip' = se está cortando un clip; 'montage' = se ve el video armado
$script:joinView = $false
$script:joinPlay = $null; $script:pendingPlay = $null; $script:keepJoin = $false; $script:joinHead = $null

function Get-PlayList {
    if ($script:montage.Count -gt 0) { return ,$script:montage }
    ,$script:segs
}
function Get-Bin {
    $l = New-Object Collections.ArrayList
    foreach ($sg in $script:segs) { if (-not $script:montage.Contains($sg)) { $l.Add($sg) | Out-Null } }
    ,$l
}

# dibuja una fila de cortes (bloques verdes con nombre y duración) en un Canvas
function Show-Chips($c, $list, [string]$kind) {
    $w = $c.ActualWidth
    $n = $list.Count
    if ($n -eq 0 -or $w -le 0) { return }
    $files = New-Object Collections.ArrayList
    foreach ($sg in $script:segs) { if (-not $files.Contains($sg.File)) { $files.Add($sg.File) | Out-Null } }
    $total = 0.0; foreach ($sg in $list) { $total += Get-SegLen $sg }
    $gap = 3.0; $minW = 64.0
    $avail = [math]::Max(10.0, $w - $gap * ($n - 1))
    $widths = @(); foreach ($sg in $list) { $widths += [math]::Max($minW, $avail * (Get-SegLen $sg) / [math]::Max(0.01, $total)) }
    $sum = 0.0; foreach ($x in $widths) { $sum += $x }
    if ($sum -gt $avail) { $k = $avail / $sum; $widths = @($widths | ForEach-Object { $_ * $k }) }
    $x = 0.0
    for ($i = 0; $i -lt $n; $i++) {
        $sg = $list[$i]
        $col = [Windows.Media.ColorConverter]::ConvertFromString($script:clipColors[[math]::Max(0, $files.IndexOf($sg.File)) % $script:clipColors.Count])
        $bd = New-Object Windows.Controls.Border
        $bd.Width = [math]::Max(8.0, $widths[$i]); $bd.Height = 30; $bd.CornerRadius = 6; $bd.BorderThickness = 1; [Windows.Controls.Canvas]::SetTop($bd, 5)
        $bd.BorderBrush = New-Object Windows.Media.SolidColorBrush($col)
        $bd.Background = New-Object Windows.Media.SolidColorBrush([Windows.Media.Color]::FromArgb(64, $col.R, $col.G, $col.B))
        $bd.Cursor = [Windows.Input.Cursors]::SizeAll
        $bd.Opacity = 0.88
        $bd.Add_MouseEnter({ param($sender, $e) if (-not $script:cdrag) { Start-OpacityTo $sender 1.0 } })
        $bd.Add_MouseLeave({ param($sender, $e) if (-not $script:cdrag) { Start-OpacityTo $sender 0.88 } })
        $bd.Tag =@{ Chip = $true; Kind = $kind; Index = $i; Seg = $sg }
        $sp = [double]$sg.Speed
        $spTxt = if ([math]::Abs($sp - 1) -gt 0.001) { ' · ' + (Format-Speed $sp) } else { '' }
        $how = if ($kind -eq 'bin') { 'Arrástralo hacia arriba para ponerlo en el video · clic para verlo · clic derecho para borrarlo' }
               else { 'Arrástralo para cambiar el orden · hacia abajo para sacarlo del video · clic para ir a él · clic derecho para sacarlo' }
        $bd.ToolTip = "$($sg.Name)`n$(Format-ClipTime $sg.A) – $(Format-ClipTime $sg.B)$spTxt`n`n$how"
        $tb = New-Object Windows.Controls.TextBlock
        $num = if ($kind -eq 'mont') { "$($i + 1)  " } else { '' }
        $tb.Text = $num + [IO.Path]::GetFileNameWithoutExtension($sg.Name) + '  ' + (Format-ClipTime (Get-SegLen $sg)) + $spTxt
        $tb.FontSize = 11; $tb.Margin = '8,0'; $tb.VerticalAlignment = 'Center'; $tb.TextTrimming = 'CharacterEllipsis'; $tb.IsHitTestVisible = $false
        $tb.Foreground = New-Object Windows.Media.SolidColorBrush($col)
        $bd.Child = $tb
        [Windows.Controls.Canvas]::SetLeft($bd, $x)
        $c.Children.Add($bd) | Out-Null
        $x += $bd.Width + $gap
    }
}

function Add-TrackBack($c, [bool]$active) {
    $w = $c.ActualWidth
    $track = New-Object Windows.Shapes.Rectangle
    $track.Width = [math]::Max(0.0, $w); $track.Height = 30; $track.RadiusX = 7; $track.RadiusY = 7; $track.Fill = '#15171B'; $track.IsHitTestVisible = $false
    $track.Stroke = if ($active) { '#36E07A' } else { '#24272F' }
    [Windows.Controls.Canvas]::SetTop($track, 5); $c.Children.Add($track) | Out-Null
}

# pista de abajo (bandeja) y pista de arriba (video armado)
function Update-CutOrder {
    # bandeja
    $c = $ui.CutOrder
    $c.Children.Clear()
    $bin = Get-Bin
    $ui.CutTrack.Visibility = if ($script:file -or $script:segs.Count -gt 0) { 'Visible' } else { 'Collapsed' }
    Add-TrackBack $c $false
    $ui.TxtCutsEmpty.Text = if ($script:segs.Count -eq 0) { 'Cortes: marca A–B arriba y pulsa «Cortar clip». Acá aparecen para arrastrarlos al video.' }
                            else { 'Todos los cortes están arriba, en el video.' }
    $ui.TxtCutsEmpty.Visibility = if ($bin.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    Show-Chips $c $bin 'bin'

    # video armado (arriba)
    $m = $ui.MontageCanvas
    $m.Children.Clear(); $script:joinHead = $null
    $ui.MontageTrack.Visibility = if ($script:topMode -eq 'montage') { 'Visible' } else { 'Collapsed' }
    $ui.RangeCanvas.Visibility = if ($script:topMode -eq 'montage') { 'Hidden' } else { 'Visible' }
    Add-TrackBack $m ($script:montage.Count -gt 0)
    $ui.TxtMontageEmpty.Visibility = if ($script:montage.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    Show-Chips $m $script:montage 'mont'

    # línea blanca de reproducción: sobre la pista que se reproduce
    $hc = if ($script:montage.Count -gt 0) { $m } else { $c }
    $h = New-Object Windows.Shapes.Rectangle
    $h.Width = 2; $h.Height = 34; $h.Fill = '#FFFFFF'; $h.IsHitTestVisible = $false; $h.Visibility = 'Hidden'
    [Windows.Controls.Canvas]::SetTop($h, 3); [Windows.Controls.Panel]::SetZIndex($h, 20)
    $hc.Children.Add($h) | Out-Null; $script:joinHead = $h; $script:headCanvas = $hc
    if ($script:dur -gt 0) { Update-JoinHead $ui.Player.Position.TotalSeconds }
    if (Test-MontageSeek) { Update-MontageSeek } elseif ($script:dur -gt 0 -and $ui.Seek.Minimum -eq 0 -and [math]::Abs($ui.Seek.Maximum - (Get-ViewLen) - $script:v0) -gt 0.01) { Set-View $script:v0 $script:v1 }
}

function Set-TopMode([string]$mode) {
    $script:topMode = $mode
    $script:joinView = $mode -eq 'montage'
    if ($mode -ne 'montage') { $script:joinPlay = $null }
    Update-CutOrder
}

# ver un corte (abre su clip si hace falta), en pausa en su inicio y mostrando solo esa parte
function Show-Seg($sg, [bool]$play) {
    if ($sg.File -ne $script:file) {
        if (-not (Test-Path -LiteralPath $sg.File)) { Set-Status "No se encuentra «$($sg.Name)»."; return }
        $script:pendingPlay = @{ Seg = $sg; Play = $play }
        $script:keepJoin = $true
        Open-Clip $sg.File
        return
    }
    Show-SegView $sg
    if ($play) { Start-PlayAt $sg.A }
    else { $ui.Player.Position = [TimeSpan]::FromSeconds($sg.A); $script:sync = $true; $ui.Seek.Value = $sg.A; $script:sync = $false }
}
# compatibilidad con lo que ya llamaba a Select-Seg / Set-SegMarks
function Select-Seg([int]$i) { if ($i -ge 0 -and $i -lt $script:segs.Count) { Show-Seg $script:segs[$i] $false } }
function Set-SegMarks($sg, [int]$i) { Show-SegView $sg }

function Get-CutChip($src, $root) {
    $el = $src
    while ($el -and $el -ne $root -and -not ($el -is [Windows.Controls.Border] -and $el.Tag -is [hashtable] -and $el.Tag.Chip)) {
        $el = if ($el -is [Windows.Media.Visual]) { [Windows.Media.VisualTreeHelper]::GetParent($el) } else { $null }
    }
    if ($el -and $el -ne $root) { $el } else { $null }
}

# arrastrar cortes entre las dos pistas (el bloque sigue al mouse, también hacia arriba o abajo)
$chipDown = {
    param($sender, $e)
    $el = Get-CutChip $e.OriginalSource $sender
    if (-not $el) { return }
    $p = $e.GetPosition($win)
    $script:cdrag = @{ El = $el; Src = $sender; Kind = $el.Tag.Kind; Index = $el.Tag.Index; Seg = $el.Tag.Seg; P0 = $p
                       L0 = [Windows.Controls.Canvas]::GetLeft($el); T0 = [Windows.Controls.Canvas]::GetTop($el); Moved = $false }
    $sender.CaptureMouse() | Out-Null
    $e.Handled = $true
}
$chipMove = {
    param($sender, $e)
    $d = $script:cdrag
    if (-not $d -or $d.Src -ne $sender) { return }
    $p = $e.GetPosition($win)
    $dx = $p.X - $d.P0.X; $dy = $p.Y - $d.P0.Y
    if (-not $d.Moved -and [math]::Abs($dx) -lt 5 -and [math]::Abs($dy) -lt 5) { return }
    if (-not $d.Moved) {
        $d.Moved = $true
        $sender.ClipToBounds = $false
        [Windows.Controls.Panel]::SetZIndex($d.El, 50)
        Start-OpacityTo $d.El 1.0 80
        $sh = New-Object Windows.Media.Effects.DropShadowEffect; $sh.BlurRadius = 18; $sh.ShadowDepth = 5; $sh.Opacity = 0.55; $sh.Color = [Windows.Media.Colors]::Black
        $d.El.Effect = $sh
        $d.El.RenderTransformOrigin = New-Object Windows.Point(0.5, 0.5)
        $sc = New-Object Windows.Media.ScaleTransform(1, 1); $d.El.RenderTransform = $sc
        $ga = New-Object Windows.Media.Animation.DoubleAnimation(1.05, [TimeSpan]::FromMilliseconds(120)); $ga.EasingFunction = $script:ease
        $sc.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $ga); $sc.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $ga)
        # mientras se arrastra un corte de abajo, arriba se ve el video armado (donde se suelta)
        if ($d.Kind -eq 'bin' -and $script:topMode -ne 'montage') { $script:topModeBeforeDrag = $script:topMode; $ui.MontageTrack.Visibility = 'Visible'; $ui.RangeCanvas.Visibility = 'Hidden' }
    }
    [Windows.Controls.Canvas]::SetLeft($d.El, $d.L0 + $dx)
    [Windows.Controls.Canvas]::SetTop($d.El, $d.T0 + $dy)
}
function Complete-CutDrag {
    $d = $script:cdrag
    if (-not $d) { return }
    $script:cdrag = $null
    $d.Src.ClipToBounds = $true
    if (-not $d.Moved) {
        # un clic: ir a ese corte
        $ui.Player.Pause(); Set-Playing $false
        if ($d.Kind -eq 'mont') { Set-TopMode 'montage'; Start-JoinSeg $d.Index $false }
        else { $script:joinPlay = $null; Show-Seg $d.Seg $false }
        Update-CutOrder
        return
    }
    # dónde se soltó: centro del bloque, en coordenadas de la pista de arriba y de la de abajo
    $win.UpdateLayout()          # la posición final del bloque, ya acomodada
    $cw = $d.El.Width / 2
    $ptTop = $d.El.TranslatePoint((New-Object Windows.Point($cw, 15)), $ui.MontageCanvas)
    $ptBin = $d.El.TranslatePoint((New-Object Windows.Point($cw, 15)), $ui.CutOrder)
    $onTop = $ptTop.Y -ge -20 -and $ptTop.Y -le 60
    $onBin = $ptBin.Y -ge -20 -and $ptBin.Y -le 60
    # lugar en el video armado: cuántos bloques de arriba quedan con el centro a la izquierda
    $target = 0
    foreach ($b in $ui.MontageCanvas.Children) {
        if ($b -eq $d.El -or -not ($b -is [Windows.Controls.Border]) -or -not ($b.Tag -is [hashtable])) { continue }
        if ([Windows.Controls.Canvas]::GetLeft($b) + $b.Width / 2 -lt $ptTop.X) { $target++ }
    }
    if ($d.Kind -eq 'bin' -and $onTop) {
        $script:montage.Insert([math]::Min($target, $script:montage.Count), $d.Seg)
        Set-TopMode 'montage'
        Set-Status "Corte puesto en el video (lugar $($script:montage.IndexOf($d.Seg) + 1)). Play reproduce el video armado; Exportar lo guarda."
    } elseif ($d.Kind -eq 'mont' -and $onTop) {
        $script:montage.Remove($d.Seg)
        $script:montage.Insert([math]::Min($target, $script:montage.Count), $d.Seg)
        Set-Status "Corte movido al lugar $($script:montage.IndexOf($d.Seg) + 1)."
    } elseif ($d.Kind -eq 'mont' -and ($onBin -or $ptTop.Y -gt 60)) {
        $script:montage.Remove($d.Seg)
        $script:joinPlay = $null
        Set-Status 'Corte sacado del video (sigue abajo).'
    }
    Update-Segs
}
foreach ($cv in $ui.CutOrder, $ui.MontageCanvas) {
    $cv.Add_PreviewMouseLeftButtonDown($chipDown)
    $cv.Add_MouseMove($chipMove)
    $cv.Add_MouseLeftButtonUp({ param($sender, $e) $sender.ReleaseMouseCapture(); Complete-CutDrag })
    $cv.Add_LostMouseCapture({ if ($script:cdrag) { Complete-CutDrag } })
    $cv.Add_SizeChanged({ Update-CutOrder })
}
# clic derecho: arriba saca el corte del video; abajo lo borra
$ui.MontageCanvas.Add_MouseRightButtonUp({
    param($sender, $e)
    $el = Get-CutChip $e.OriginalSource $sender
    if (-not $el) { return }
    $script:montage.Remove($el.Tag.Seg); $script:joinPlay = $null
    Update-Segs; Set-Status 'Corte sacado del video (sigue abajo).'
    $e.Handled = $true
})
$ui.CutOrder.Add_MouseRightButtonUp({
    param($sender, $e)
    $el = Get-CutChip $e.OriginalSource $sender
    if (-not $el) { return }
    $script:segs.Remove($el.Tag.Seg); $script:montage.Remove($el.Tag.Seg)
    Update-Segs; Set-Status 'Corte borrado.'
    $e.Handled = $true
})

# ---- Línea de tiempo del video armado: va de 0 a la duración total de los cortes de arriba ----
function Test-MontageSeek { $script:topMode -eq 'montage' -and (Get-PlayList).Count -gt 0 }
function Get-MontageTotal { $s = 0.0; foreach ($sg in (Get-PlayList)) { $s += Get-SegLen $sg }; $s }
# segundo del video armado que corresponde al punto $pos del clip abierto
function Get-DisplayTime([double]$pos) {
    if (-not (Test-MontageSeek)) { return $pos }
    $pl = Get-PlayList
    $idx = if ($script:joinPlay -and $script:joinPlay.Index -lt $pl.Count -and $pl[$script:joinPlay.Index].File -eq $script:file) { $script:joinPlay.Index } else { -1 }
    if ($idx -lt 0) { for ($i = 0; $i -lt $pl.Count; $i++) { $sg = $pl[$i]; if ($sg.File -eq $script:file -and $pos -ge $sg.A - 0.05 -and $pos -le $sg.B + 0.05) { $idx = $i; break } } }
    if ($idx -lt 0) { return 0.0 }
    $t = 0.0; for ($i = 0; $i -lt $idx; $i++) { $t += Get-SegLen $pl[$i] }
    $sg = $pl[$idx]
    $t + [math]::Max(0.0, [math]::Min([double]$sg.B, $pos) - [double]$sg.A) / [math]::Max(0.01, [double]$sg.Speed)
}
function Update-MontageSeek {
    if (-not (Test-MontageSeek)) { return }
    $tot = Get-MontageTotal
    $script:sync = $true
    $ui.Seek.Minimum = 0; $ui.Seek.Maximum = [math]::Max(0.001, $tot)
    $ui.Seek.Value = Get-DisplayTime $ui.Player.Position.TotalSeconds
    $script:sync = $false
    $ui.TxtTotal.Text = '/ ' + (Format-ClipTime $tot)
}
# ir al segundo $mt del video armado. Mientras se arrastra no se abre otro clip (se hace al soltar).
function Seek-Montage([double]$mt, [bool]$dragging) {
    $pl = Get-PlayList
    if ($pl.Count -eq 0) { return }
    $cum = 0.0; $idx = -1
    for ($i = 0; $i -lt $pl.Count; $i++) { $len = Get-SegLen $pl[$i]; if ($mt -lt $cum + $len) { $idx = $i; break }; $cum += $len }
    if ($idx -lt 0) { $idx = $pl.Count - 1; $cum -= Get-SegLen $pl[$idx] }     # pasado el final: al final del último
    $sg = $pl[$idx]
    $src = [double]$sg.A + [math]::Max(0.0, $mt - $cum) * [double]$sg.Speed
    $src = [math]::Max([double]$sg.A, [math]::Min([double]$sg.B - 0.02, $src))
    if ($sg.File -ne $script:file) {
        if ($dragging) { return }
        $script:joinPlay = @{ Index = $idx }
        $script:pendingPlay = @{ Seg = $sg; Play = $script:playing; Pos = $src }
        $script:keepJoin = $true
        Open-Clip $sg.File
        return
    }
    $changed = -not $script:joinPlay -or $script:joinPlay.Index -ne $idx
    $script:joinPlay = @{ Index = $idx }
    if ($changed) { $script:sync = $true; Show-SegView $sg; $script:sync = $false }
    Request-Seek $src
}
# ---- Reproducir el video armado (o todos los cortes si arriba no hay nada) ----
function Get-JoinIndex([double]$pos) {
    $pl = Get-PlayList
    for ($i = 0; $i -lt $pl.Count; $i++) {
        $sg = $pl[$i]
        if ($sg.File -eq $script:file -and $pos -ge $sg.A - 0.05 -and $pos -lt $sg.B - 0.05) { return $i }
    }
    0
}
# va al corte $i de la lista que se reproduce (abre su clip si es otro) y lo reproduce o lo deja en pausa
function Start-JoinSeg([int]$i, [bool]$play) {
    $pl = Get-PlayList
    if ($i -ge $pl.Count -or $i -lt 0) {
        $script:joinPlay = $null
        $ui.Player.Pause(); Set-Playing $false
        return
    }
    $script:joinPlay = @{ Index = $i }
    Show-Seg $pl[$i] $play
}
function Update-JoinPlay([double]$pos) {
    $j = $script:joinPlay
    $pl = Get-PlayList
    if ($j.Index -ge $pl.Count) { $script:joinPlay = $null; return }
    $sg = $pl[$j.Index]
    if ($sg.File -ne $script:file) { return }          # todavía se está abriendo el clip
    if ($pos -ge $sg.B - 0.03) { Start-JoinSeg ($j.Index + 1) $true }
}
# línea blanca: dónde va la reproducción dentro de la pista que se reproduce
function Update-JoinHead([double]$pos) {
    $h = $script:joinHead
    if (-not $h -or -not $script:headCanvas) { return }
    $pl = Get-PlayList
    $idx = if ($script:joinPlay) { $script:joinPlay.Index } else { -1 }
    if ($idx -lt 0 -or $idx -ge $pl.Count -or $pl[$idx].File -ne $script:file) {
        $idx = -1
        for ($i = 0; $i -lt $pl.Count; $i++) { $sg = $pl[$i]; if ($sg.File -eq $script:file -and $pos -ge $sg.A - 0.05 -and $pos -le $sg.B) { $idx = $i; break } }
    }
    if ($idx -lt 0) { $h.Visibility = 'Hidden'; return }
    $sg = $pl[$idx]
    $chip = $null
    foreach ($c in $script:headCanvas.Children) { if ($c -is [Windows.Controls.Border] -and $c.Tag -is [hashtable] -and $c.Tag.Seg -eq $sg) { $chip = $c; break } }
    if (-not $chip) { $h.Visibility = 'Hidden'; return }
    $frac = [math]::Max(0.0, [math]::Min(1.0, ($pos - $sg.A) / [math]::Max(0.01, $sg.B - $sg.A)))
    [Windows.Controls.Canvas]::SetLeft($h, [Windows.Controls.Canvas]::GetLeft($chip) + $chip.Width * $frac - 1)
    $h.Visibility = 'Visible'
}
# muestra en la barra de arriba solo ese corte (con A y B sobre él)
function Show-SegView($sg) {
    $ui.TxtStart.Text = Format-ClipTime $sg.A; $ui.TxtEnd.Text = Format-ClipTime $sg.B
    Set-SpeedUi ([double]$sg.Speed)
    Set-View ([double]$sg.A) ([double]$sg.B)
}
# tocar la línea de tiempo deja de encadenar cortes (pero no vuelve a mostrar el clip entero)
function Exit-JoinView { if ($script:topMode -ne 'montage') { $script:joinPlay = $null } }
function Enter-JoinView { }

# clic derecho sobre un corte verde (cuando se está cortando un clip): se borra
$ui.RangeCanvas.Add_MouseRightButtonUp({
    param($sender, $e)
    $w = $ui.RangeCanvas.ActualWidth
    if ($script:dur -le 0 -or $w -le 0) { return }
    $t = Get-ViewT $e.GetPosition($ui.RangeCanvas).X $w
    for ($i = $script:segs.Count - 1; $i -ge 0; $i--) {
        $sg = $script:segs[$i]
        if ($sg.File -eq $script:file -and $t -ge $sg.A -and $t -le $sg.B) {
            $script:segs.RemoveAt($i); $script:montage.Remove($sg); Update-Segs
            Set-Status 'Corte borrado.'
            $e.Handled = $true; return
        }
    }
})
$ui.BtnCut.Add_Click({
    if ($script:topMode -eq 'montage') {
        Set-Status 'El clip ya se cortó (quedó solo esa parte). Para cortar otro, ábrelo con el botón de al lado de «Cortar clip».'
        return
    }
    Invoke-Cut
})
$ui.BtnAddClip.Add_Click({ $ui.BtnOpen.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Button]::ClickEvent))) })
$ui.BtnCutsClear.Add_Click({
    if ($script:segs.Count -eq 0) { return }
    $r = [Windows.MessageBox]::Show("¿Borrar los $($script:segs.Count) cortes? Los videos no se tocan.", 'LEET', 'YesNo', 'Question')
    if ($r -eq 'Yes') { $script:segs.Clear(); $script:montage.Clear(); $script:joinPlay = $null; Update-Segs; Set-Status 'Cortes borrados.' }
})

function Update-SpeedText {
    $s = ConvertFrom-ClipTime $ui.TxtStart.Text; $e = ConvertFrom-ClipTime $ui.TxtEnd.Text
    if ([math]::Abs($script:speed - 1) -gt 0.001 -and $null -ne $s -and $null -ne $e -and $e -gt $s) {
        $what = if ($script:speed -lt 1) { 'Cámara lenta' } else { 'Más rápido' }
        $ui.TxtSpeed.Text = "$what`: A–B dura $(Format-ClipTime ($e - $s)) y a $(Format-Speed $script:speed) queda en $(Format-ClipTime (($e - $s) / $script:speed))."
        $ui.TxtSpeed.Foreground = '#FFB347'
    } else {
        $ui.TxtSpeed.Text = 'Cámara lenta o rápida para el tramo A–B: se ve al reproducir y se aplica al exportar.'
        $ui.TxtSpeed.Foreground = '#8B8E99'
    }
}

# cámara lenta en vivo: dentro de A–B el reproductor va a la velocidad elegida (fuera de A–B, normal)
function Get-PreviewSpeed([double]$pos) {
    if ($script:recording) { return 1.0 }
    if ($script:joinPlay) { $pl = Get-PlayList; if ($script:joinPlay.Index -lt $pl.Count) { return [double]$pl[$script:joinPlay.Index].Speed } }
    $s = ConvertFrom-ClipTime $ui.TxtStart.Text; $e = ConvertFrom-ClipTime $ui.TxtEnd.Text
    if ($null -ne $s -and $null -ne $e -and $pos -ge $s - 0.02 -and $pos -lt $e) { return $script:speed }
    1.0
}
function Update-PreviewSpeed([double]$pos) {
    $r = if ($script:playing) { Get-PreviewSpeed $pos } else { $ui.Player.SpeedRatio }
    if ([math]::Abs($ui.Player.SpeedRatio - $r) -gt 0.001) {
        $ui.Player.SpeedRatio = $r
        $ui.VoicePlayer.SpeedRatio = $r; $ui.MusicPlayer.SpeedRatio = $r
    }
    $show = $script:playing -and [math]::Abs($r - 1) -gt 0.001
    if ($show) {
        $txt = $(if ($r -lt 1) { 'Cámara lenta ' } else { 'Rápido ' }) + (Format-Speed $r)
        if ($ui.TxtSpeedBadge.Text -ne $txt) { $ui.TxtSpeedBadge.Text = $txt }
    }
    $vis = if ($show) { 'Visible' } else { 'Collapsed' }
    if ($ui.SpeedBadge.Visibility -ne $vis) { $ui.SpeedBadge.Visibility = $vis }
}

function Set-SpeedUi([double]$sp) {
    foreach ($rb in $ui.SpeedRow.Children) {
        if ([math]::Abs([double]::Parse([string]$rb.Tag, $inv) - $sp) -lt 0.001) { $rb.IsChecked = $true }
    }
}


$ui.SpeedRow.AddHandler([Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [Windows.RoutedEventHandler]{
    param($sender, $e)
    $rb = $e.OriginalSource
    if ($rb -is [Windows.Controls.RadioButton]) { $script:speed = [double]::Parse([string]$rb.Tag, $inv); Update-SpeedText }
})

# ---- Eventos ----
$ui.Player.Add_MediaOpened({
    $ui.TxtEmpty.Visibility = 'Collapsed'
    $ui.Frame.Source = $ui.Player.Bitmap
    if ($script:swapping) {
        # se cambió al video liviano: misma línea de tiempo, se vuelve al mismo punto sin tocar A/B
        $script:swapping = $false
        if ($script:swapPlay) { Start-PlayAt $script:swapPos } else { $ui.Player.Position = [TimeSpan]::FromSeconds($script:swapPos) }
        return
    }
    if (-not $script:probedDims -and $ui.Player.HasVideo -and $ui.Player.NaturalVideoWidth -gt 0) {
        $script:vidW = $ui.Player.NaturalVideoWidth; $script:vidH = $ui.Player.NaturalVideoHeight
        $ui.Ink.Width = $script:vidW; $ui.Ink.Height = $script:vidH
    }
    $d = if ($ui.Player.NaturalDuration.HasTimeSpan) { $ui.Player.NaturalDuration.TimeSpan.TotalSeconds } else { 0 }
    if ($script:dur -gt $d) { $d = $script:dur }   # FFmpeg ya respondió con la duración exacta
    if (-not $ui.Player.HasVideo) { $ui.TxtEmpty.Text = '(este archivo no tiene imagen)'; $ui.TxtEmpty.Visibility = 'Visible' }
    Set-Duration $d
    # abierto desde Windows (doble clic / Abrir con): empieza a reproducirse solo, como un reproductor
    if ($script:autoPlay) { $script:autoPlay = $false; Switch-Play }
})
$ui.Player.Add_MediaFailed({
    param($sender, $e)
    if ($script:swapping -or $script:usingProxy) {
        # la vista previa liviana falló: se vuelve al original
        $script:swapping = $false; $script:usingProxy = $false
        $ui.Player.Source = New-Object Uri($script:file); $ui.Player.Pause()
        return
    }
    if ($script:proxyProc) {
        $ui.TxtEmpty.Text = 'Preparando la vista previa…'; $ui.TxtEmpty.Visibility = 'Visible'
        return
    }
    $ui.TxtEmpty.Text = "No se puede previsualizar este archivo, pero sí exportarlo.`nEscribe los tiempos de inicio y fin a mano."
    $ui.TxtEmpty.Visibility = 'Visible'
    # la duración llega desde FFmpeg (Complete-Probe) en cuanto termine de leer el archivo
})
$ui.Player.Add_MediaEnded({
    if ($script:recording) { Stop-Recording }
    Set-Playing $false; $script:previewEnd = $null
    if ($script:joinPlay) { Start-JoinSeg ($script:joinPlay.Index + 1) $true }
})

# Mover el video mientras se arrastra obliga a decodificar un fotograma en cada movimiento del mouse;
# se limita a uno cada 70 ms y la última posición se aplica en el siguiente tic.
$script:seekPending = $null
$script:lastSeek = [DateTime]::MinValue
function Request-Seek([double]$t) {
    $now = [DateTime]::UtcNow
    if ($script:fpOn) { $script:fp.Wake() }
    if (($now - $script:lastSeek).TotalMilliseconds -ge 70) {
        $ui.Player.Position = [TimeSpan]::FromSeconds($t)
        $script:lastSeek = $now; $script:seekPending = $null
    } else { $script:seekPending = $t }
}
function Complete-Seek {
    if ($null -ne $script:seekPending) {
        $ui.Player.Position = [TimeSpan]::FromSeconds($script:seekPending)
        $script:seekPending = $null; $script:lastSeek = [DateTime]::UtcNow
    }
}

$ui.Seek.Add_PreviewMouseLeftButtonDown({ Exit-JoinView })
$ui.Seek.Add_ValueChanged({
    if ($script:sync -or $script:dur -le 0) { return }
    if (Test-MontageSeek) { Seek-Montage $ui.Seek.Value ($ui.Seek.IsMouseCaptureWithin); return }
    Request-Seek $ui.Seek.Value
})
# al soltar la línea de tiempo del video armado, se va al corte que corresponde (aunque sea de otro clip)
$ui.Seek.Add_PreviewMouseLeftButtonUp({ if (Test-MontageSeek) { $win.Dispatcher.BeginInvoke([Action]{ Seek-Montage $ui.Seek.Value $false }) | Out-Null } })

$ui.BtnOpen.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Videos|*.mp4;*.mkv;*.mov;*.flv;*.ts;*.m4v;*.webm;*.avi|Todos los archivos|*.*'
    $clips = Join-Path $env:USERPROFILE 'Downloads\Clips OBS'
    $dlg.InitialDirectory = if (Test-Path $clips) { $clips } else { [Environment]::GetFolderPath('MyVideos') }
    if ($dlg.ShowDialog($win)) { Open-Clip $dlg.FileName }
})
$ui.BtnPlay.Add_Click({ Switch-Play })
$ui.BtnBack.Add_Click({ Move-Playhead -5 })
$ui.BtnFwd.Add_Click({ Move-Playhead 5 })
$ui.BtnMarkIn.Add_Click({ Set-Mark $true })
$ui.BtnMarkOut.Add_Click({ Set-Mark $false })
$ui.BtnPreview.Add_Click({ Start-Preview })
$ui.BtnGoA.Add_Click({ Move-ToMark $true })
$ui.BtnGoB.Add_Click({ Move-ToMark $false })
$ui.TxtStart.Add_TextChanged({ Update-Range })
$ui.TxtEnd.Add_TextChanged({ Update-Range })
$ui.RangeCanvas.Add_SizeChanged({ Update-Range })

# Tocar en cualquier parte de la línea A–B:
#  - fuera del tramo naranja: la marca más cercana (A o B) salta ahí y se puede seguir arrastrando
#  - dentro del tramo naranja: se arrastra el recorte entero (mantiene su duración)
$script:rdrag = $null
$rangeDown = {
    param($sender, $e)
    Exit-JoinView
    if ($script:dur -le 0) { return }
    $w = $ui.RangeCanvas.ActualWidth
    if ($w -le 0) { return }
    $x = $e.GetPosition($ui.RangeCanvas).X
    $t = [math]::Max($script:v0, [math]::Min($script:v1, (Get-ViewT $x $w)))
    $a = ConvertFrom-ClipTime $ui.TxtStart.Text; $b = ConvertFrom-ClipTime $ui.TxtEnd.Text
    if ($null -eq $a) { $a = 0 }; if ($null -eq $b) { $b = $script:dur }
    $script:previewEnd = $null
    # (ya no se pausa: tocar la barra mientras se reproduce sigue reproduciendo desde ahí)
    # ¿se tocó un corte verde? se puede arrastrar para moverlo, o estirarlo / acortarlo desde los bordes
    $px = 7.0 * (Get-ViewLen) / $w
    for ($i = $script:segs.Count - 1; $i -ge 0; $i--) {
        $sg = $script:segs[$i]
        if ($sg.File -ne $script:file -or $t -lt $sg.A - $px -or $t -gt $sg.B + $px) { continue }
        $kind = if ([math]::Abs($t - $sg.A) -le $px) { 'segl' } elseif ([math]::Abs($t - $sg.B) -le $px) { 'segr' } else { 'segmove' }
        $linked = [math]::Abs($a - $sg.A) -lt 0.02 -and [math]::Abs($b - $sg.B) -lt 0.02   # A–B está sobre este corte: se mueven juntos
        $script:rdrag = @{ Kind = $kind; Seg = $sg; Index = $i; X0 = $x; T = $t; SA = [double]$sg.A; SB = [double]$sg.B; Linked = $linked; Moved = $false }
        $ui.RangeCanvas.CaptureMouse() | Out-Null
        $e.Handled = $true
        return
    }
    if ($t -gt $a -and $t -lt $b) {
        # dentro del tramo: si se arrastra, mueve el recorte; si es un toque, mueve la marca más cercana
        $script:rdrag = @{ Kind = 'pending'; X0 = $x; A0 = $a; B0 = $b; T = $t }
    } else {
        $kind = if ([math]::Abs($t - $a) -le [math]::Abs($t - $b)) { 'in' } else { 'out' }
        $script:rdrag = @{ Kind = $kind }
        Move-RangeMark $kind $t
    }
    $ui.RangeCanvas.CaptureMouse() | Out-Null
    $e.Handled = $true
}
function Move-RangeMark([string]$kind, [double]$t) {
    if ($kind -eq 'in') {
        $end = ConvertFrom-ClipTime $ui.TxtEnd.Text
        if ($null -ne $end) { $t = [math]::Max(0.0, [math]::Min($t, $end - 0.1)) }
        $ui.TxtStart.Text = Format-ClipTime $t
    } else {
        $st = ConvertFrom-ClipTime $ui.TxtStart.Text
        if ($null -ne $st) { $t = [math]::Min($script:dur, [math]::Max($t, $st + 0.1)) }
        $ui.TxtEnd.Text = Format-ClipTime $t
    }
    Request-Seek $t
}
$rangeMove = {
    param($sender, $e)
    if (-not $script:rdrag) {
        # sin arrastrar: el cursor avisa qué se puede hacer (mover un corte verde o estirarlo desde el borde)
        $w0 = $ui.RangeCanvas.ActualWidth
        if ($script:dur -le 0 -or $w0 -le 0) { return }
        $t0 = Get-ViewT $e.GetPosition($ui.RangeCanvas).X $w0; $px0 = 7.0 * (Get-ViewLen) / $w0
        $cur = [Windows.Input.Cursors]::Hand
        foreach ($sg in $script:segs) {
            if ($sg.File -ne $script:file -or $t0 -lt $sg.A - $px0 -or $t0 -gt $sg.B + $px0) { continue }
            $cur = if ([math]::Abs($t0 - $sg.A) -le $px0 -or [math]::Abs($t0 - $sg.B) -le $px0) { [Windows.Input.Cursors]::SizeWE } else { [Windows.Input.Cursors]::SizeAll }
        }
        if ($ui.RangeCanvas.Cursor -ne $cur) { $ui.RangeCanvas.Cursor = $cur }
        return
    }
    $w = $ui.RangeCanvas.ActualWidth
    if ($w -le 0) { return }
    $x = $e.GetPosition($ui.RangeCanvas).X
    if ($script:rdrag.Kind -like 'seg*') {
        $d = $script:rdrag
        if (-not $d.Moved -and [math]::Abs($x - $d.X0) -lt 4) { return }
        $d.Moved = $true
        $dt = (Get-ViewLen) * ($x - $d.X0) / $w
        $len = $d.SB - $d.SA
        switch ($d.Kind) {
            'segmove' { $na = [math]::Max(0.0, [math]::Min($script:dur - $len, $d.SA + $dt)); $nb = $na + $len }
            'segl'    { $na = [math]::Max(0.0, [math]::Min($d.SB - 0.2, $d.SA + $dt)); $nb = $d.SB }
            'segr'    { $na = $d.SA; $nb = [math]::Min($script:dur, [math]::Max($d.SA + 0.2, $d.SB + $dt)) }
        }
        $d.Seg.A = $na; $d.Seg.B = $nb
        if ($d.Linked) { $ui.TxtStart.Text = Format-ClipTime $na; $ui.TxtEnd.Text = Format-ClipTime $nb }
        Update-SegMarks
        Request-Seek $(if ($d.Kind -eq 'segr') { $nb } else { $na })
        return
    }
    if ($script:rdrag.Kind -eq 'pending') {
        if ([math]::Abs($x - $script:rdrag.X0) -lt 4) { return }
        if ($script:rdrag.B0 - $script:rdrag.A0 -lt $script:dur - 0.05) { $script:rdrag.Kind = 'range' }
        else { $script:rdrag.Kind = if ([math]::Abs($script:rdrag.T - $script:rdrag.A0) -le [math]::Abs($script:rdrag.T - $script:rdrag.B0)) { 'in' } else { 'out' } }
    }
    if ($script:rdrag.Kind -eq 'range') {
        $len = $script:rdrag.B0 - $script:rdrag.A0
        $na = $script:rdrag.A0 + (Get-ViewLen) * ($x - $script:rdrag.X0) / $w
        $na = [math]::Max($script:v0, [math]::Min($script:v1 - $len, $na))
        $ui.TxtStart.Text = Format-ClipTime $na
        $ui.TxtEnd.Text = Format-ClipTime ($na + $len)
        Request-Seek $na
    } else {
        Move-RangeMark $script:rdrag.Kind ([math]::Max($script:v0, [math]::Min($script:v1, (Get-ViewT $x $w))))
    }
}
$rangeUp = {
    param($sender, $e)
    if (-not $script:rdrag) { return }
    $d = $script:rdrag; $script:rdrag = $null
    if ($d.Kind -like 'seg*') {
        $ui.RangeCanvas.ReleaseMouseCapture()
        if ($d.Moved) {
            Update-Segs
            Set-Status ("Corte {0} movido: {1} – {2}." -f ($d.Index + 1), (Format-ClipTime $d.Seg.A), (Format-ClipTime $d.Seg.B))
        } else { Request-Seek $d.T }        # un toque sobre un corte: el video va ahí (sin pausar)
        Complete-Seek
        return
    }
    if ($d.Kind -eq 'pending') {
        # fue un toque dentro del tramo: la marca más cercana salta ahí
        $kind = if ([math]::Abs($d.T - $d.A0) -le [math]::Abs($d.T - $d.B0)) { 'in' } else { 'out' }
        Move-RangeMark $kind $d.T
    }
    $ui.RangeCanvas.ReleaseMouseCapture()
    Complete-Seek
}
$ui.RangeCanvas.Add_MouseLeftButtonDown($rangeDown)
$ui.RangeCanvas.Add_MouseMove($rangeMove)
$ui.RangeCanvas.Add_MouseLeftButtonUp($rangeUp)
$ui.RangeCanvas.Add_LostMouseCapture({ $script:rdrag = $null })

# arrastrar las marcas de inicio/fin; el video muestra el fotograma donde la sueltas
$script:drag = $null
$markDown = {
    param($sender, $e)
    if ($script:dur -le 0) { return }
    $script:drag = $sender.Tag
    $script:previewEnd = $null
    $sender.CaptureMouse() | Out-Null
    $e.Handled = $true
}
$markMove = {
    param($sender, $e)
    if (-not $script:drag -or $script:drag -ne $sender.Tag) { return }
    $w = $ui.RangeCanvas.ActualWidth
    if ($w -le 0) { return }
    $t = [math]::Max($script:v0, [math]::Min($script:v1, (Get-ViewT $e.GetPosition($ui.RangeCanvas).X $w)))
    if ($script:drag -eq 'in') {
        $end = ConvertFrom-ClipTime $ui.TxtEnd.Text
        if ($null -ne $end) { $t = [math]::Max(0.0, [math]::Min($t, $end - 0.1)) }
        $ui.TxtStart.Text = Format-ClipTime $t
    } else {
        $st = ConvertFrom-ClipTime $ui.TxtStart.Text
        if ($null -ne $st) { $t = [math]::Min($script:dur, [math]::Max($t, $st + 0.1)) }
        $ui.TxtEnd.Text = Format-ClipTime $t
    }
    Request-Seek $t
}
$markUp = { param($sender, $e) $script:drag = $null; $sender.ReleaseMouseCapture(); Complete-Seek }
foreach ($mk in $ui.MarkIn, $ui.MarkOut) {
    $mk.Add_MouseLeftButtonDown($markDown)
    $mk.Add_MouseMove($markMove)
    $mk.Add_MouseLeftButtonUp($markUp)
    $mk.Add_LostMouseCapture({ $script:drag = $null })
}
$ui.ModeCut.Add_Checked({ Update-Help })
$ui.ModeMute.Add_Checked({ Update-Help })
$ui.ModeBlack.Add_Checked({ Update-Help })
$ui.ModeAudio.Add_Checked({ Update-Help })
$ui.BtnAudio.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Audio|*.mp3;*.wav;*.m4a;*.aac;*.ogg;*.opus;*.flac;*.wma|Video (se usa su audio)|*.mp4;*.mkv;*.mov;*.webm|Todos los archivos|*.*'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('MyMusic')
    if ($dlg.ShowDialog($win)) { Set-AudioFile $dlg.FileName }
})
$ui.ChkExact.Add_Checked({ Update-Help })
$ui.ChkExact.Add_Unchecked({ Update-Help })
$ui.BtnExport.Add_Click({ Start-Export })
$ui.BtnFolder.Add_Click({ if ($script:lastOut) { Start-Process explorer.exe "/select,`"$($script:lastOut)`"" } })

$win.Add_Drop({
    param($sender, $e)
    $f = $e.Data.GetData([Windows.DataFormats]::FileDrop)
    if (-not $f) { return }
    # si sueltas un audio (o un video estando en "Poner audio" con un clip ya abierto) se usa como audio nuevo
    $x = [IO.Path]::GetExtension($f[0]).ToLower()
    if ($audioExt -contains $x -or ($ui.ModeAudio.IsChecked -and $script:file)) { Set-AudioFile $f[0] }
    else { Open-Clip $f[0] }
})

$win.Add_PreviewKeyDown({
    param($sender, $e)
    if ($e.OriginalSource -is [Windows.Controls.TextBox]) {
        if ($e.Key.ToString() -eq 'Escape' -and $script:textEdit -and $e.OriginalSource -eq $script:textEdit.Box) { $script:textEdit.Cancel = $true }
        if ($e.Key.ToString() -in 'Enter', 'Escape') { [Windows.Input.Keyboard]::ClearFocus(); $win.Focus() | Out-Null; $e.Handled = $true }
        return
    }
    $shift = ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Shift) -ne 0
    $step = if ($shift) { 5 } else { 1 }
    switch ($e.Key.ToString()) {
        'Space' { Switch-Play; $e.Handled = $true }
        'I'     { Set-Mark $true; $e.Handled = $true }
        'O'     { Set-Mark $false; $e.Handled = $true }
        'R'     { Switch-Recording; $e.Handled = $true }
        'D'     { Switch-DrawPanel; $e.Handled = $true }
        'C'     { Invoke-Cut; $e.Handled = $true }
        'Left'  { Move-Playhead (-$step); $e.Handled = $true }
        'Right' { Move-Playhead $step; $e.Handled = $true }
    }
})

# ---- Voz (micrófono) ----
$script:voiceFile = $null; $script:voiceLen = 0.0; $script:voiceOffset = 0.0
$script:voiceIn = 0.0; $script:voiceOut = 0.0; $script:voiceVol = 1.0
$script:voicePeaks = $null; $script:voicePlaying = $false
$script:recording = $false; $script:recPath = $null; $script:recStart = 0.0; $script:recT0 = $null
$script:vdrag = $null
if ($null -eq $script:hasAudio) { $script:hasAudio = $true }
$script:voiceEmptyText = $ui.TxtVoiceEmpty.Text

function Set-MicLook {
    $open = $ui.VoicePanel.Visibility -eq 'Visible'
    if ($script:recording) { $ui.BtnMic.Background = '#C2414B'; $ui.BtnMic.BorderBrush = '#C2414B'; $ui.MicGlyph.Foreground = '#FFFFFF' }
    elseif ($open) { $ui.BtnMic.Background = '#2A2118'; $ui.BtnMic.BorderBrush = '#FF8A1F'; $ui.MicGlyph.Foreground = '#FF8A1F' }
    else {
        $ui.BtnMic.Background = '#22252C'; $ui.BtnMic.BorderBrush = '#2E313A'
        $ui.MicGlyph.Foreground = if ($script:voiceFile) { '#FF8A1F' } else { '#ECECF1' }
    }
    $ui.MicChevron.Text = if ($open) { [string][char]0xE70E } else { [string][char]0xE70D }
}

function Switch-VoicePanel {
    $ui.VoicePanel.Visibility = if ($ui.VoicePanel.Visibility -eq 'Visible') { 'Collapsed' } else { 'Visible' }
    $ui.VoicePanel.UpdateLayout()
    Set-MicLook
    Update-VoiceTrack
}

function Stop-VoicePreview {
    if ($script:voicePlaying) { $ui.VoicePlayer.Pause(); $script:voicePlaying = $false }
}

function Update-VoiceTrack {
    $w = $ui.VoiceCanvas.ActualWidth; $h = 48.0
    $ui.VoiceLane.Width = [math]::Max(0.0, $w)
    if ($script:recording) { return }
    if (-not $script:voiceFile -or $script:dur -le 0 -or $w -le 0) {
        $ui.VoiceBlock.Visibility = 'Collapsed'
        $ui.TxtVoiceEmpty.Visibility = 'Visible'
        $ui.BtnVoiceDel.IsEnabled = $false
        return
    }
    $ui.TxtVoiceEmpty.Visibility = 'Collapsed'
    $ui.VoiceBlock.Visibility = 'Visible'
    $ui.BtnVoiceDel.IsEnabled = $true
    $x0 = $w * ($script:voiceOffset + $script:voiceIn) / $script:dur
    $bw = [math]::Max(20.0, $w * ($script:voiceOut - $script:voiceIn) / $script:dur)
    [Windows.Controls.Canvas]::SetLeft($ui.VoiceBlock, $x0)
    $ui.VoiceBlock.Width = $bw

    # forma de onda del trozo que se usa
    # (se calcula en C# y solo si cambió el tramo, el ancho o el volumen: al mover el bloque no se recalcula)
    $peaks = $script:voicePeaks
    if ($peaks -and $peaks.Length -gt 0) {
        $n = [int][math]::Floor(($bw - 18) / 3.0)
        $scale = [math]::Min(1.0, $script:voiceVol)
        $key = "$($script:voiceFile)|$($script:voiceIn)|$($script:voiceOut)|$n|$scale"
        if ($key -ne $script:waveKey) {
            $script:waveKey = $key
            $txt = [LeetNative.Wave]::WavePath($peaks, $script:voiceIn, $script:voiceOut, $n, 3.0, 9.0, $h, $scale)
            $ui.VoiceWave.Data = if ($txt) { [Windows.Media.Geometry]::Parse($txt) } else { $null }
        }
    }
}

function Clear-Voice {
    Stop-VoicePreview
    $old = $script:voiceFile
    $ui.VoicePlayer.Close()
    $ui.VoicePlayer.Source = $null
    $script:voiceFile = $null; $script:voicePeaks = $null
    # el reproductor puede tardar en soltar el archivo: se borra ahora o al cerrar / abrir la app
    # solo se borran las grabaciones propias (carpeta temporal de LEET), nunca otros archivos
    $tmpDir = [IO.Path]::GetFullPath((Join-Path $env:TEMP 'LEET')).TrimEnd('\') + '\'
    if ($old -and [IO.Path]::GetFullPath($old).StartsWith($tmpDir, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $old -ErrorAction SilentlyContinue
    }
    Update-VoiceTrack
    Set-MicLook
}

function Set-Voice([string]$path, [double]$offset) {
    $len = [LeetNative.Wave]::Length($path)
    if ($len -le 0.05) { Set-Status 'La grabación quedó vacía. ¿El micrófono está conectado y permitido en Windows?'; return }
    if ($script:voiceFile -and $script:voiceFile -ne $path) { Clear-Voice }
    $script:voiceFile = $path; $script:voiceLen = $len; $script:voiceOffset = $offset
    $script:voiceIn = 0.0; $script:voiceOut = $len
    $script:voicePeaks = [LeetNative.Wave]::Peaks($path, 100)
    $ui.VoicePlayer.Source = New-Object Uri($path)
    $ui.VoicePlayer.Volume = [math]::Min(1.0, $script:voiceVol)
    $ui.VoicePlayer.Pause()
    Update-VoiceTrack
    Set-MicLook
}

function Start-Recording {
    if ($script:recording) { return }
    if (-not $script:file -or $script:dur -le 0) { Set-Status 'Primero abre un clip.'; return }
    if ($script:proc) { Set-Status 'Espera a que termine la exportación.'; return }
    $dir = Join-Path $env:TEMP 'LEET'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $script:recPath = Join-Path $dir ('voz_{0:yyyyMMdd_HHmmss}.wav' -f (Get-Date))
    [LeetNative.Mci]::Send('close leetrec') | Out-Null
    $err = [LeetNative.Mci]::Send('open new type waveaudio alias leetrec')
    if ($err) { Set-Status "No se pudo usar el micrófono: $err"; return }
    [LeetNative.Mci]::Send('set leetrec bitspersample 16 channels 1 samplespersec 48000 bytespersec 96000 alignment 2') | Out-Null
    $pos = $ui.Player.Position.TotalSeconds
    if ($pos -ge $script:dur - 0.2) { $pos = 0.0; $ui.Player.Position = [TimeSpan]::Zero }
    Stop-VoicePreview
    $script:previewEnd = $null
    if ($ui.VoicePanel.Visibility -ne 'Visible') { Switch-VoicePanel }
    if ($ui.ChkMuteRec.IsChecked) { $ui.Player.IsMuted = $true }
    $err = [LeetNative.Mci]::Send('record leetrec')
    if ($err) {
        [LeetNative.Mci]::Send('close leetrec') | Out-Null
        Update-ClipMute
        Set-Status "No se pudo grabar: $err"; return
    }
    Start-PlayAt $pos
    $script:recording = $true; $script:recStart = $pos; $script:recT0 = Get-Date
    $ui.TxtRec.Text = 'Detener'
    $ui.BtnRec.Background = '#8E2C35'
    $ui.VoiceBlock.Visibility = 'Collapsed'
    $ui.TxtVoiceEmpty.Visibility = 'Visible'
    $ui.TxtVoiceEmpty.Foreground = '#FF6B74'
    Set-MicLook
    Set-Status 'Grabando… habla mientras se reproduce. Pulsa Detener (o R / Espacio) para terminar.'
}

function Stop-Recording {
    if (-not $script:recording) { return }
    $script:recording = $false
    [LeetNative.Mci]::Send('stop leetrec') | Out-Null
    $err = [LeetNative.Mci]::Send("save leetrec `"$($script:recPath)`"")
    [LeetNative.Mci]::Send('close leetrec') | Out-Null
    $ui.Player.Pause(); Set-Playing $false
    Update-ClipMute
    $ui.TxtRec.Text = 'Grabar'
    $ui.BtnRec.Background = '#C2414B'
    $ui.RecDot.Opacity = 1
    $ui.TxtVoiceEmpty.Foreground = '#6E717B'
    $ui.TxtVoiceEmpty.Text = $script:voiceEmptyText
    if ($err -or -not (Test-Path -LiteralPath $script:recPath)) {
        Set-Status "No se pudo guardar la grabación: $err"
        Update-VoiceTrack; Set-MicLook; return
    }
    Set-Voice $script:recPath $script:recStart
    if ($script:voiceFile -eq $script:recPath) { Set-Status 'Voz grabada. Arrástrala, acórtala desde los bordes o cambia su volumen.' }
}

function Switch-Recording { if ($script:recording) { Stop-Recording } else { Start-Recording } }

# qué parte de la voz cae dentro del recorte [s, s+len] (todo en segundos del video)
function Get-VoicePlan([double]$s, [double]$len) {
    if (-not $script:voiceFile -or -not (Test-Path -LiteralPath $script:voiceFile)) { return $null }
    $startV = [math]::Max($script:voiceOffset + $script:voiceIn, $s)
    $endV = [math]::Min($script:voiceOffset + $script:voiceOut, $s + $len)
    if ($endV - $startV -le 0.05 -or $script:voiceVol -le 0) { return $null }
    @{
        Seek    = $startV - $script:voiceOffset
        Dur     = $endV - $startV
        DelayMs = [int][math]::Round(($startV - $s) * 1000)
        Vol     = [double]$script:voiceVol
    }
}

function Update-VoiceTick([double]$pos) {
    if ($ui.VoicePanel.Visibility -eq 'Visible' -and $ui.VoiceCanvas.ActualWidth -gt 0) {
        [Windows.Controls.Canvas]::SetLeft($ui.VoiceHead, $ui.VoiceCanvas.ActualWidth * $pos / $script:dur - 1)
    }
    if ($script:recording) {
        $el = ((Get-Date) - $script:recT0).TotalSeconds
        $ui.TxtVoiceEmpty.Text = '●  Grabando  ' + (Format-ClipTime $el)
        $ui.RecDot.Opacity = if (([int]($el * 2)) % 2) { 0.3 } else { 1 }
        return
    }
    if (-not $script:voiceFile) { return }
    $vt = $pos - $script:voiceOffset
    $inside = $script:playing -and $vt -ge $script:voiceIn -and $vt -lt $script:voiceOut
    if ($inside) {
        if (-not $script:voicePlaying) {
            $ui.VoicePlayer.Position = [TimeSpan]::FromSeconds($vt); $ui.VoicePlayer.Play(); $script:voicePlaying = $true
        } elseif ([math]::Abs($ui.VoicePlayer.Position.TotalSeconds - $vt) -gt 0.3) {
            $ui.VoicePlayer.Position = [TimeSpan]::FromSeconds($vt)
        }
    } elseif ($script:voicePlaying) { Stop-VoicePreview }
}

# arrastrar la pista de voz (mover) y sus bordes (recortar)
$vDown = {
    param($sender, $e)
    if (-not $script:voiceFile -or $script:dur -le 0 -or $script:recording) { return }
    $script:vdrag = @{ Kind = [string]$sender.Tag; X0 = $e.GetPosition($ui.VoiceCanvas).X; Off0 = $script:voiceOffset }
    Stop-VoicePreview
    $sender.CaptureMouse() | Out-Null
    $e.Handled = $true
}
$vMove = {
    param($sender, $e)
    if (-not $script:vdrag -or $script:vdrag.Kind -ne [string]$sender.Tag) { return }
    $w = $ui.VoiceCanvas.ActualWidth
    if ($w -le 0) { return }
    $x = $e.GetPosition($ui.VoiceCanvas).X
    $t = [math]::Max(0.0, [math]::Min($script:dur, $script:dur * $x / $w))
    switch ($script:vdrag.Kind) {
        'move' {
            $o = $script:vdrag.Off0 + $script:dur * ($x - $script:vdrag.X0) / $w
            $lo = -$script:voiceIn; $hi = $script:dur - 0.1 - $script:voiceIn
            $script:voiceOffset = [math]::Max($lo, [math]::Min($hi, $o))
        }
        'tl' { $script:voiceIn = [math]::Max(0.0, [math]::Min($script:voiceOut - 0.2, $t - $script:voiceOffset)) }
        'tr' { $script:voiceOut = [math]::Min($script:voiceLen, [math]::Max($script:voiceIn + 0.2, $t - $script:voiceOffset)) }
    }
    Update-VoiceTrack
}
$vUp = { param($sender, $e) $script:vdrag = $null; $sender.ReleaseMouseCapture() }
foreach ($el in $ui.VoiceBlock, $ui.VoiceTrimL, $ui.VoiceTrimR) {
    $el.Add_MouseLeftButtonDown($vDown)
    $el.Add_MouseMove($vMove)
    $el.Add_MouseLeftButtonUp($vUp)
    $el.Add_LostMouseCapture({ $script:vdrag = $null })
}

$ui.BtnMic.Add_Click({ Switch-VoicePanel })
$ui.BtnRec.Add_Click({ Switch-Recording })
$ui.BtnVoiceDel.Add_Click({ Clear-Voice; Set-Status 'Grabación de voz borrada.' })
$ui.VoiceCanvas.Add_SizeChanged({ Update-VoiceTrack })
$ui.VoiceVol.Add_ValueChanged({
    $script:voiceVol = [math]::Round($ui.VoiceVol.Value, 2)
    $ui.TxtVol.Text = '{0:0}%' -f ($script:voiceVol * 100)
    $ui.VoicePlayer.Volume = [math]::Min(1.0, $script:voiceVol)
    Update-VoiceTrack
})

# ---- Dibujo (lápiz) ----
$script:drawStart = $null; $script:drawEnd = $null; $script:ddrag = $null
$script:vidW = 1920; $script:vidH = 1080

function Set-InkStyle {
    $da = $ui.Ink.DefaultDrawingAttributes
    $da.Width = $ui.InkSize.Value; $da.Height = $ui.InkSize.Value
    $da.FitToCurve = $true; $da.IgnorePressure = $true
}

function Set-InkMode {
    $open = $ui.DrawPanel.Visibility -eq 'Visible'
    if (-not $open -and $script:textEdit) { Complete-TextEdit }
    $ui.Ink.IsHitTestVisible = $open
    $ui.Ink.EditingMode = if ($ui.ChkText.IsChecked) { 'None' } elseif ($ui.ChkEraser.IsChecked) { 'EraseByStroke' } else { 'Ink' }
    $ui.Ink.Cursor = if ($ui.ChkText.IsChecked) { [Windows.Input.Cursors]::IBeam } else { [Windows.Input.Cursors]::Pen }
}

# ---- Texto sobre el video (en el panel de dibujo) ----
# Cada texto es @{ Text; X; Y; Size; Color; El }: se ve en pantalla como un Path (letras con borde negro) dentro del
# InkCanvas, en píxeles del video, y al exportar se dibuja igual en el PNG del dibujo.
$script:texts = New-Object Collections.ArrayList
$script:drawOrder = New-Object Collections.ArrayList   # trazos y textos en el orden en que se hicieron (para deshacer)
$script:textEdit = $null; $script:tdrag = $null

function Test-HasDrawing { $ui.Ink.Strokes.Count -gt 0 -or $script:texts.Count -gt 0 }

function Get-TextSize { [math]::Round($ui.InkSize.Value * 7 * [math]::Max(0.4, $script:vidH / 1080.0)) }

function New-TextGeometry([string]$text, [double]$size) {
    $tf = New-Object Windows.Media.Typeface((New-Object Windows.Media.FontFamily('Segoe UI')), [Windows.FontStyles]::Normal,
                                            [Windows.FontWeights]::Black, [Windows.FontStretches]::Normal)
    $ft = New-Object Windows.Media.FormattedText($text, [Globalization.CultureInfo]::CurrentCulture, [Windows.FlowDirection]::LeftToRight,
                                                 $tf, $size, [Windows.Media.Brushes]::White)
    $g = $ft.BuildGeometry((New-Object Windows.Point(0, 0)))
    $g.Freeze()
    $g
}

function Get-TextOutline([double]$size) { [math]::Max(3.0, $size / 9) }

function New-TextVisual($item) {
    $g = New-TextGeometry $item.Text $item.Size
    $grid = New-Object Windows.Controls.Grid
    $edge = New-Object Windows.Shapes.Path
    $edge.Data = $g; $edge.Stroke = [Windows.Media.Brushes]::Black; $edge.StrokeThickness = Get-TextOutline $item.Size
    $edge.StrokeLineJoin = 'Round'
    $fill = New-Object Windows.Shapes.Path
    $fill.Data = $g; $fill.Fill = New-Object Windows.Media.SolidColorBrush($item.Color)
    $grid.Children.Add($edge) | Out-Null; $grid.Children.Add($fill) | Out-Null
    $bd = New-Object Windows.Controls.Border
    $bd.Background = [Windows.Media.Brushes]::Transparent; $bd.Padding = '8'; $bd.Child = $grid
    $bd.Cursor = [Windows.Input.Cursors]::SizeAll; $bd.Tag = $item
    $bd.ToolTip = 'Arrastra para mover · doble clic para editar · clic derecho para borrar'
    [Windows.Controls.InkCanvas]::SetLeft($bd, $item.X); [Windows.Controls.InkCanvas]::SetTop($bd, $item.Y)
    $bd
}

function Add-TextItem([string]$text, [double]$x, [double]$y, [double]$size, $color) {
    $item = @{ Text = $text; X = $x; Y = $y; Size = $size; Color = $color; El = $null }
    $item.El = New-TextVisual $item
    $ui.Ink.Children.Add($item.El) | Out-Null
    $script:texts.Add($item) | Out-Null
    $script:drawOrder.Add($item) | Out-Null
    Initialize-DrawRange
    Update-DrawTrack; Set-PenLook
    $item
}

function Remove-TextItem($item) {
    if ($item.El) { $ui.Ink.Children.Remove($item.El) }
    $script:texts.Remove($item)
    if (-not (Test-HasDrawing)) { $script:drawStart = $null; $script:drawEnd = $null }
    Update-DrawTrack; Set-PenLook
}

# caja para escribir, en el lugar del video donde se tocó (o encima de un texto que se edita)
function Start-TextEdit([double]$x, [double]$y, $item) {
    if ($script:textEdit) { Complete-TextEdit }
    $size = if ($item) { $item.Size } else { Get-TextSize }
    $color = if ($item) { $item.Color } else { $ui.Ink.DefaultDrawingAttributes.Color }
    $tb = New-Object Windows.Controls.TextBox
    $tb.FontFamily = 'Segoe UI'; $tb.FontWeight = 'Black'; $tb.FontSize = $size
    $tb.Foreground = New-Object Windows.Media.SolidColorBrush($color)
    $tb.CaretBrush = [Windows.Media.Brushes]::White
    $tb.HorizontalContentAlignment = 'Left'; $tb.MinWidth = $size * 2
    $tb.Style = New-Object Windows.Style([Windows.Controls.TextBox])   # sin el estilo de las cajas de tiempo
    $tb.Background = New-Object Windows.Media.SolidColorBrush([Windows.Media.Color]::FromArgb(110, 0, 0, 0))
    $tb.BorderBrush = New-Object Windows.Media.SolidColorBrush($color); $tb.BorderThickness = [math]::Max(2.0, $size / 30)
    $tb.Padding = '6,0'
    if ($item) {
        $tb.Text = $item.Text
        $item.El.Visibility = 'Hidden'
        $x = $item.X; $y = $item.Y
    } else { $y = $y - $size * 0.65 }
    [Windows.Controls.InkCanvas]::SetLeft($tb, $x); [Windows.Controls.InkCanvas]::SetTop($tb, $y)
    $script:textEdit = @{ Box = $tb; Item = $item; X = $x; Y = $y; Size = $size; Color = $color; Cancel = $false }
    $ui.Ink.Children.Add($tb) | Out-Null
    $tb.Add_LostKeyboardFocus({ if ($script:textEdit -and $script:textEdit.Box -eq $this) { Complete-TextEdit } })
    $tb.Add_Loaded({ $this.Focus() | Out-Null; [Windows.Input.Keyboard]::Focus($this) | Out-Null; $this.SelectAll() })
    Set-Status 'Escribe el texto y pulsa Enter (Esc cancela).'
}

function Complete-TextEdit {
    $te = $script:textEdit
    if (-not $te) { return }
    $script:textEdit = $null
    $text = $te.Box.Text.Trim()
    $ui.Ink.Children.Remove($te.Box)
    if ($te.Item) {
        $item = $te.Item
        if ($te.Cancel) { $item.El.Visibility = 'Visible'; return }
        if (-not $text) { Remove-TextItem $item; Set-Status 'Texto borrado.'; return }
        $ui.Ink.Children.Remove($item.El)
        $item.Text = $text
        $item.El = New-TextVisual $item
        $ui.Ink.Children.Add($item.El) | Out-Null
        Set-Status 'Texto cambiado.'
    } elseif (-not $te.Cancel -and $text) {
        Add-TextItem $text $te.X $te.Y $te.Size $te.Color | Out-Null
        Set-Status 'Texto puesto. Arrástralo para moverlo; el bloque amarillo marca cuándo se ve.'
    }
}

# busca el texto (Border con Tag) que hay debajo del mouse
function Find-TextItem($src) {
    $el = $src
    while ($el -and $el -ne $ui.Ink) {
        if ($el -is [Windows.Controls.Border] -and $el.Tag -is [hashtable] -and $script:texts.Contains($el.Tag)) { return $el.Tag }
        if ($el -is [Windows.Media.Visual]) { $el = [Windows.Media.VisualTreeHelper]::GetParent($el) } else { $el = $null }
    }
    $null
}

# primer contenido: el dibujo se ve 3 s desde donde está el video (se puede cambiar con el bloque)
function Initialize-DrawRange {
    if ($null -eq $script:drawStart -and $script:dur -gt 0) {
        $p = $ui.Player.Position.TotalSeconds
        $script:drawStart = [math]::Max(0.0, [math]::Min($p, $script:dur - 0.5))
        $script:drawEnd = [math]::Min($script:dur, $script:drawStart + 3)
    }
}

function Set-PenLook {
    $open = $ui.DrawPanel.Visibility -eq 'Visible'
    if ($open) { $ui.BtnPen.Background = '#2A2614'; $ui.BtnPen.BorderBrush = '#FFD24A'; $ui.PenGlyph.Foreground = '#FFD24A' }
    else {
        $ui.BtnPen.Background = '#22252C'; $ui.BtnPen.BorderBrush = '#2E313A'
        $ui.PenGlyph.Foreground = if (Test-HasDrawing) { '#FFD24A' } else { '#ECECF1' }
    }
    $ui.PenChevron.Text = if ($open) { [string][char]0xE70E } else { [string][char]0xE70D }
}

function Switch-DrawPanel {
    $opening = $ui.DrawPanel.Visibility -ne 'Visible'
    $ui.DrawPanel.Visibility = if ($opening) { 'Visible' } else { 'Collapsed' }
    if ($opening -and $script:playing -and -not $script:recording) { $ui.Player.Pause(); Set-Playing $false }
    $ui.DrawPanel.UpdateLayout()
    Set-PenLook; Set-InkMode; Update-DrawTrack
    if ($opening) { Set-Status 'Dibuja sobre el video con el mouse. El bloque amarillo marca cuándo se ve.' }
}

function Update-DrawTrack {
    $w = $ui.DrawCanvas.ActualWidth
    $ui.DrawLane.Width = [math]::Max(0.0, $w)
    $has = (Test-HasDrawing) -and $null -ne $script:drawStart
    if (-not $has -or $script:dur -le 0 -or $w -le 0) {
        $ui.DrawBlock.Visibility = 'Collapsed'; $ui.TxtDrawEmpty.Visibility = 'Visible'; return
    }
    $ui.TxtDrawEmpty.Visibility = 'Collapsed'; $ui.DrawBlock.Visibility = 'Visible'
    [Windows.Controls.Canvas]::SetLeft($ui.DrawBlock, $w * $script:drawStart / $script:dur)
    $ui.DrawBlock.Width = [math]::Max(20.0, $w * ($script:drawEnd - $script:drawStart) / $script:dur)
    $ui.TxtDrawBlock.Text = ('{0} – {1}' -f (Format-ClipTime $script:drawStart), (Format-ClipTime $script:drawEnd))
}

function Clear-Drawing {
    if ($script:textEdit) { $script:textEdit.Cancel = $true; Complete-TextEdit }
    foreach ($it in @($script:texts)) { $ui.Ink.Children.Remove($it.El) }
    $script:texts.Clear(); $script:drawOrder.Clear()
    $ui.Ink.Strokes.Clear()
    $script:drawStart = $null; $script:drawEnd = $null
    Update-DrawTrack; Set-PenLook
}

function Update-DrawTick([double]$pos) {
    if ($ui.DrawPanel.Visibility -eq 'Visible' -and $ui.DrawCanvas.ActualWidth -gt 0) {
        [Windows.Controls.Canvas]::SetLeft($ui.DrawHead, $ui.DrawCanvas.ActualWidth * $pos / $script:dur - 1)
    }
    $hasRange = $null -ne $script:drawStart
    $inRange = $hasRange -and $pos -ge $script:drawStart - 0.001 -and $pos -le $script:drawEnd
    if ($ui.DrawPanel.Visibility -eq 'Visible') {
        # editando: siempre se ve, más tenue si el video está fuera del bloque
        $ui.InkBox.Visibility = 'Visible'
        $ui.InkBox.Opacity = if (-not $hasRange -or $inRange) { 1 } else { 0.35 }
    } else {
        $ui.InkBox.Opacity = 1
        $ui.InkBox.Visibility = if ($inRange -and (Test-HasDrawing)) { 'Visible' } else { 'Hidden' }
    }
}

# imagen PNG transparente del dibujo, al tamaño real del video
function Save-DrawingPng([string]$path) {
    $w = [int]$ui.Ink.Width; $h = [int]$ui.Ink.Height
    $dv = New-Object Windows.Media.DrawingVisual
    $dc = $dv.RenderOpen(); $ui.Ink.Strokes.Draw($dc)
    # textos: mismo borde negro y relleno que en pantalla (el Border tiene 8 px de margen interior)
    foreach ($it in $script:texts) {
        $g = New-TextGeometry $it.Text $it.Size
        $dc.PushTransform((New-Object Windows.Media.TranslateTransform(($it.X + 8), ($it.Y + 8))))
        $pen = New-Object Windows.Media.Pen([Windows.Media.Brushes]::Black, (Get-TextOutline $it.Size)); $pen.LineJoin = 'Round'
        $dc.DrawGeometry($null, $pen, $g)
        $dc.DrawGeometry((New-Object Windows.Media.SolidColorBrush($it.Color)), $null, $g)
        $dc.Pop()
    }
    $dc.Close()
    $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($dv)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [IO.File]::Create($path)
    try { $enc.Save($fs) } finally { $fs.Close() }
}

function Get-DrawPlan([double]$s, [double]$len) {
    if (-not (Test-HasDrawing) -or $null -eq $script:drawStart) { return $null }
    $a = [math]::Max($script:drawStart, $s); $b = [math]::Min($script:drawEnd, $s + $len)
    if ($b - $a -le 0.05) { return $null }
    $dir = Join-Path $env:TEMP 'LEET'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $png = Join-Path $dir ('dibujo_{0:yyyyMMdd_HHmmss}.png' -f (Get-Date))
    Save-DrawingPng $png
    @{ Png = $png; A = $a - $s; B = $b - $s }
}

$ui.Ink.DefaultDrawingAttributes.Color = [Windows.Media.ColorConverter]::ConvertFromString('#FF8A1F')
Set-InkStyle

# primer trazo: el dibujo se ve 3 s desde donde está el video (se puede cambiar con el bloque)
$ui.Ink.Add_StrokeCollected({
    param($sender, $e)
    $script:drawOrder.Add($e.Stroke) | Out-Null
    Initialize-DrawRange
    Update-DrawTrack; Set-PenLook
})
$ui.Ink.Strokes.Add_StrokesChanged({
    if (-not (Test-HasDrawing)) { $script:drawStart = $null; $script:drawEnd = $null }
    Update-DrawTrack; Set-PenLook
})

# modo Texto: tocar el video escribe; arrastrar un texto lo mueve; doble clic lo edita; clic derecho lo borra
$ui.Ink.Add_PreviewMouseLeftButtonDown({
    param($sender, $e)
    if (-not $ui.ChkText.IsChecked) { return }
    $src = $e.OriginalSource
    if ($script:textEdit) {
        # clic dentro de la caja que se está escribiendo: se deja tranquilo
        $el = $src
        while ($el -and $el -ne $ui.Ink) {
            if ($el -eq $script:textEdit.Box) { return }
            $el = if ($el -is [Windows.Media.Visual]) { [Windows.Media.VisualTreeHelper]::GetParent($el) } else { $null }
        }
        Complete-TextEdit; $e.Handled = $true; return
    }
    $p = $e.GetPosition($ui.Ink)
    $item = Find-TextItem $src
    if ($item) {
        if ($e.ClickCount -ge 2) { $script:tdrag = $null; Start-TextEdit 0 0 $item }
        else {
            $script:tdrag = @{ Item = $item; X0 = $p.X; Y0 = $p.Y; IX = $item.X; IY = $item.Y }
            $ui.Ink.CaptureMouse() | Out-Null
        }
        $e.Handled = $true; return
    }
    Start-TextEdit $p.X $p.Y $null
    $e.Handled = $true
})
$ui.Ink.Add_PreviewMouseMove({
    param($sender, $e)
    $d = $script:tdrag
    if (-not $d) { return }
    $p = $e.GetPosition($ui.Ink)
    $d.Item.X = $d.IX + $p.X - $d.X0; $d.Item.Y = $d.IY + $p.Y - $d.Y0
    [Windows.Controls.InkCanvas]::SetLeft($d.Item.El, $d.Item.X); [Windows.Controls.InkCanvas]::SetTop($d.Item.El, $d.Item.Y)
    $e.Handled = $true
})
$ui.Ink.Add_PreviewMouseLeftButtonUp({
    param($sender, $e)
    if ($script:tdrag) { $script:tdrag = $null; $ui.Ink.ReleaseMouseCapture(); $e.Handled = $true }
})
$ui.Ink.Add_LostMouseCapture({ $script:tdrag = $null })
$ui.Ink.Add_PreviewMouseRightButtonDown({
    param($sender, $e)
    $item = Find-TextItem $e.OriginalSource
    if ($item) { Remove-TextItem $item; Set-Status 'Texto borrado.'; $e.Handled = $true }
})

# arrastrar el bloque del dibujo y sus bordes
$dDown = {
    param($sender, $e)
    if ($null -eq $script:drawStart -or $script:dur -le 0) { return }
    $script:ddrag = @{ Kind = [string]$sender.Tag; X0 = $e.GetPosition($ui.DrawCanvas).X; S0 = $script:drawStart; E0 = $script:drawEnd }
    $sender.CaptureMouse() | Out-Null
    $e.Handled = $true
}
$dMove = {
    param($sender, $e)
    if (-not $script:ddrag -or $script:ddrag.Kind -ne [string]$sender.Tag) { return }
    $w = $ui.DrawCanvas.ActualWidth
    if ($w -le 0) { return }
    $x = $e.GetPosition($ui.DrawCanvas).X
    $t = [math]::Max(0.0, [math]::Min($script:dur, $script:dur * $x / $w))
    switch ($script:ddrag.Kind) {
        'move' {
            $len = $script:ddrag.E0 - $script:ddrag.S0
            $st = $script:ddrag.S0 + $script:dur * ($x - $script:ddrag.X0) / $w
            $st = [math]::Max(0.0, [math]::Min($script:dur - $len, $st))
            $script:drawStart = $st; $script:drawEnd = $st + $len
        }
        'tl' { $script:drawStart = [math]::Max(0.0, [math]::Min($script:drawEnd - 0.2, $t)) }
        'tr' { $script:drawEnd = [math]::Min($script:dur, [math]::Max($script:drawStart + 0.2, $t)) }
    }
    Update-DrawTrack
}
$dUp = { param($sender, $e) $script:ddrag = $null; $sender.ReleaseMouseCapture() }
foreach ($el in $ui.DrawBlock, $ui.DrawTrimL, $ui.DrawTrimR) {
    $el.Add_MouseLeftButtonDown($dDown)
    $el.Add_MouseMove($dMove)
    $el.Add_MouseLeftButtonUp($dUp)
    $el.Add_LostMouseCapture({ $script:ddrag = $null })
}

$ui.BtnPen.Add_Click({ Switch-DrawPanel })
$ui.DrawCanvas.Add_SizeChanged({ Update-DrawTrack })
$ui.InkSize.Add_ValueChanged({ Set-InkStyle })
$ui.ChkEraser.Add_Checked({ Set-InkMode })
$ui.ChkEraser.Add_Unchecked({ Set-InkMode })
$ui.ChkText.Add_Checked({
    Set-InkMode
    Set-Status 'Texto: toca el video donde quieras escribir. Usa el color y el grosor para elegir color y tamaño.'
})
$ui.ChkText.Add_Unchecked({ if ($script:textEdit) { Complete-TextEdit }; Set-InkMode })
# deshacer: lo último que se hizo, sea un trazo o un texto
$ui.BtnInkUndo.Add_Click({
    if ($script:textEdit) { $script:textEdit.Cancel = $true; Complete-TextEdit; return }
    while ($script:drawOrder.Count -gt 0) {
        $last = $script:drawOrder[$script:drawOrder.Count - 1]
        $script:drawOrder.RemoveAt($script:drawOrder.Count - 1)
        if ($last -is [Windows.Ink.Stroke]) { if ($ui.Ink.Strokes.Contains($last)) { $ui.Ink.Strokes.Remove($last); return } }
        elseif ($script:texts.Contains($last)) { Remove-TextItem $last; return }
    }
    if ($ui.Ink.Strokes.Count -gt 0) { $ui.Ink.Strokes.RemoveAt($ui.Ink.Strokes.Count - 1) }
})
$ui.BtnInkClear.Add_Click({ Clear-Drawing; Set-Status 'Dibujo borrado.' })
$ui.DrawPanel.AddHandler([Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [Windows.RoutedEventHandler]{
    param($sender, $e)
    $rb = $e.OriginalSource
    if ($rb -is [Windows.Controls.RadioButton] -and $rb.GroupName -eq 'inkcol') {
        $ui.Ink.DefaultDrawingAttributes.Color = $rb.Background.Color
        if ($ui.ChkEraser.IsChecked) { $ui.ToolPen.IsChecked = $true }
    }
})

# limpia grabaciones y dibujos temporales de días anteriores
try {
    Get-ChildItem (Join-Path $env:TEMP 'LEET') -File -ErrorAction Stop |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } |
        Remove-Item -ErrorAction SilentlyContinue
} catch {}

# ---- Pista de «Poner audio» ----
# Al elegir el audio se arma una copia WAV temporal SOLO para escucharlo y dibujar la onda; al exportar se usa
# siempre el archivo original. offset = segundo del video donde suena el segundo 0 del audio; in/out = recorte.
$script:musicWav = $null; $script:musicConv = $null; $script:musicConvOut = $null
$script:musicLen = 0.0; $script:musicOffset = 0.0; $script:musicIn = 0.0; $script:musicOut = 0.0; $script:musicVol = 1.0
$script:musicPeaks = $null; $script:musicPlaying = $false; $script:mdrag = $null; $script:musicWaveKey = $null

function Test-OwnTemp([string]$p) {
    if (-not $p) { return $false }
    $tmpDir = [IO.Path]::GetFullPath((Join-Path $env:TEMP 'LEET')).TrimEnd('\') + '\'
    [IO.Path]::GetFullPath($p).StartsWith($tmpDir, [StringComparison]::OrdinalIgnoreCase)
}

function Stop-MusicPreview { if ($script:musicPlaying) { $ui.MusicPlayer.Pause(); $script:musicPlaying = $false } }

function Clear-Music {
    Stop-MusicPreview
    if ($script:musicConv) { try { $script:musicConv.Kill() } catch {}; $script:musicConv = $null }
    $old = $script:musicWav
    $ui.MusicPlayer.Close(); $ui.MusicPlayer.Source = $null
    $script:musicWav = $null; $script:musicPeaks = $null; $script:musicWaveKey = $null
    if (Test-OwnTemp $old) { Remove-Item -LiteralPath $old -ErrorAction SilentlyContinue }
}

function Start-MusicLoad([string]$path) {
    Clear-Music
    if (-not $script:ff) { return }
    $dir = Join-Path $env:TEMP 'LEET'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $script:musicConvOut = Join-Path $dir ('audio_{0:yyyyMMdd_HHmmss_fff}.wav' -f (Get-Date))
    $psi = New-Object Diagnostics.ProcessStartInfo($script:ff, "-hide_banner -nostdin -loglevel error -y -i `"$path`" -map 0:a:0 -vn -ac 1 -ar 48000 -c:a pcm_s16le `"$($script:musicConvOut)`"")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardError = $true
    try {
        $p = [Diagnostics.Process]::Start($psi)
        try { $p.PriorityClass = 'BelowNormal' } catch {}
        [void]$p.StandardError.ReadToEndAsync()
        $script:musicConv = $p
    } catch { Set-Status "No se pudo leer el audio: $($_.Exception.Message)"; return }
    $ui.TxtMusicEmpty.Text = 'Preparando el audio…'
    Update-MusicTrack
}

function Complete-MusicLoad {
    if (-not $script:musicConv -or -not $script:musicConv.HasExited) { return }
    $ok = $script:musicConv.ExitCode -eq 0 -and (Test-Path -LiteralPath $script:musicConvOut)
    $script:musicConv = $null
    if (-not $ok) {
        $ui.TxtMusicEmpty.Text = 'No se pudo leer ese audio. Prueba con otro archivo.'
        Set-Status 'No se pudo leer el audio elegido.'; return
    }
    $len = [LeetNative.Wave]::Length($script:musicConvOut)
    if ($len -le 0.05) { $ui.TxtMusicEmpty.Text = 'El audio está vacío.'; return }
    $script:musicWav = $script:musicConvOut; $script:musicLen = $len
    $script:musicPeaks = [LeetNative.Wave]::Peaks($script:musicWav, 100)
    Reset-MusicPlacement
    $ui.MusicPlayer.Source = New-Object Uri($script:musicWav)
    $ui.MusicPlayer.Volume = [math]::Min(1.0, $script:musicVol)
    $ui.MusicPlayer.Pause()
    $ui.TxtMusicEmpty.Text = 'Elige un audio en «Poner audio» (o arrástralo a la ventana)'
    Set-Status 'Audio listo: arrástralo en la pista AUDIO para acomodarlo, o recórtalo desde los bordes.'
}

# el audio empieza en A y se ajusta para que entre en el clip (así se ven y se agarran los dos bordes)
function Reset-MusicPlacement {
    $a = ConvertFrom-ClipTime $ui.TxtStart.Text
    if ($null -eq $a) { $a = 0.0 }
    $script:musicOffset = [math]::Max(0.0, [math]::Min([math]::Max(0.0, $script:dur - 0.1), $a))
    $script:musicIn = 0.0
    $room = $script:dur - $script:musicOffset
    $script:musicOut = if ($script:dur -gt 0) { [math]::Min($script:musicLen, [math]::Max(0.5, $room)) } else { $script:musicLen }
    Update-MusicTrack
}

function Update-MusicTrack {
    $w = $ui.MusicCanvas.ActualWidth; $h = 48.0
    $ui.MusicLane.Width = [math]::Max(0.0, $w)
    if (-not $script:musicWav -or $script:dur -le 0 -or $w -le 0) {
        $ui.MusicBlock.Visibility = 'Collapsed'; $ui.TxtMusicEmpty.Visibility = 'Visible'
        $ui.TxtMusicInfo.Text = ''; return
    }
    $ui.TxtMusicEmpty.Visibility = 'Collapsed'; $ui.MusicBlock.Visibility = 'Visible'
    $x0 = $w * ($script:musicOffset + $script:musicIn) / $script:dur
    $bw = [math]::Max(20.0, $w * ($script:musicOut - $script:musicIn) / $script:dur)
    [Windows.Controls.Canvas]::SetLeft($ui.MusicBlock, $x0)
    $ui.MusicBlock.Width = $bw
    $ui.TxtMusicInfo.Text = ('{0}   ·   suena de {1} a {2}' -f [IO.Path]::GetFileName($script:audioFile),
        (Format-ClipTime ([math]::Max(0.0, $script:musicOffset + $script:musicIn))), (Format-ClipTime ([math]::Min($script:dur, $script:musicOffset + $script:musicOut))))
    if ($script:musicPeaks -and $script:musicPeaks.Length -gt 0) {
        $n = [int][math]::Floor(($bw - 28) / 3.0)
        $scale = [math]::Min(1.0, $script:musicVol)
        $key = "$($script:musicWav)|$($script:musicIn)|$($script:musicOut)|$n|$scale"
        if ($key -ne $script:musicWaveKey) {
            $script:musicWaveKey = $key
            $txt = [LeetNative.Wave]::WavePath($script:musicPeaks, $script:musicIn, $script:musicOut, $n, 3.0, 14.0, $h, $scale)
            $ui.MusicWave.Data = if ($txt) { [Windows.Media.Geometry]::Parse($txt) } else { $null }
        }
    }
}

# en «Poner audio» sin «Mezclar», al reproducir no se oye el sonido original del clip (como va a quedar)
function Update-ClipMute {
    $ui.Player.IsMuted = [bool]($ui.ModeAudio.IsChecked -and $script:audioFile -and -not $ui.ChkMix.IsChecked)
}

function Update-MusicTick([double]$pos) {
    if ($ui.MusicPanel.IsVisible -and $ui.MusicCanvas.ActualWidth -gt 0) {
        [Windows.Controls.Canvas]::SetLeft($ui.MusicHead, $ui.MusicCanvas.ActualWidth * $pos / $script:dur - 1)
    }
    if (-not $script:musicWav -or -not $ui.ModeAudio.IsChecked -or $script:mdrag) { Stop-MusicPreview; return }
    $vt = $pos - $script:musicOffset
    $inside = $script:playing -and $vt -ge $script:musicIn -and $vt -lt $script:musicOut
    if ($inside) {
        if (-not $script:musicPlaying) {
            $ui.MusicPlayer.Position = [TimeSpan]::FromSeconds($vt); $ui.MusicPlayer.Play(); $script:musicPlaying = $true
        } elseif ([math]::Abs($ui.MusicPlayer.Position.TotalSeconds - $vt) -gt 0.3) {
            $ui.MusicPlayer.Position = [TimeSpan]::FromSeconds($vt)
        }
    } elseif ($script:musicPlaying) { Stop-MusicPreview }
}

# qué parte del audio cae dentro del recorte [s, s+len] (en segundos del video)
function Get-MusicPlan([double]$s, [double]$len) {
    if (-not $script:musicWav) { return $null }
    $startV = [math]::Max($script:musicOffset + $script:musicIn, $s)
    $endV = [math]::Min($script:musicOffset + $script:musicOut, $s + $len)
    if ($endV - $startV -le 0.05 -or $script:musicVol -le 0) { return $null }
    @{ Seek = $startV - $script:musicOffset; Dur = $endV - $startV; DelayMs = [int][math]::Round(($startV - $s) * 1000); Vol = [double]$script:musicVol }
}

# arrastrar la pista (mover) y sus bordes (recortar)
$mDown = {
    param($sender, $e)
    if (-not $script:musicWav -or $script:dur -le 0) { return }
    $script:mdrag = @{ Kind = [string]$sender.Tag; X0 = $e.GetPosition($ui.MusicCanvas).X; Off0 = $script:musicOffset; In0 = $script:musicIn; Out0 = $script:musicOut }
    Stop-MusicPreview
    $sender.CaptureMouse() | Out-Null
    $e.Handled = $true
}
$mMove = {
    param($sender, $e)
    if (-not $script:mdrag -or $script:mdrag.Kind -ne [string]$sender.Tag) { return }
    $w = $ui.MusicCanvas.ActualWidth
    if ($w -le 0) { return }
    $x = $e.GetPosition($ui.MusicCanvas).X
    $t = [math]::Max(0.0, [math]::Min($script:dur, $script:dur * $x / $w))
    switch ($script:mdrag.Kind) {
        'move' {
            # A la derecha: el audio entra más tarde en el video. A la izquierda, pasado el inicio del video:
            # el bloque queda al principio y "pasa" la canción (suena desde más adelante), con el mismo largo.
            $d = $script:mdrag; $len = $script:musicLen
            $o = $d.Off0 + $script:dur * ($x - $d.X0) / $w
            $o = [math]::Min($o, $script:dur - 0.3 - $d.In0)           # el inicio siempre dentro del video
            $o = [math]::Max($o, -($len - 0.3))                        # no pasarse del final del audio
            $in = [math]::Max($d.In0, -$o)
            $out = [math]::Min($len, $d.Out0 + ($in - $d.In0))          # mismo largo al "pasar" la canción
            $out = [math]::Min($out, [math]::Max($in + 0.2, $script:dur - $o))   # que el final se vea en la pista
            $script:musicOffset = $o; $script:musicIn = $in; $script:musicOut = [math]::Max($in + 0.2, $out)
        }
        'tl' { $script:musicIn = [math]::Max(0.0, [math]::Min($script:musicOut - 0.2, $t - $script:musicOffset)) }
        'tr' { $script:musicOut = [math]::Min($script:musicLen, [math]::Max($script:musicIn + 0.2, $t - $script:musicOffset)) }
    }
    Update-MusicTrack
}
$mUp = { param($sender, $e) $script:mdrag = $null; $sender.ReleaseMouseCapture() }
foreach ($el in $ui.MusicBlock, $ui.MusicTrimL, $ui.MusicTrimR) {
    $el.Add_MouseLeftButtonDown($mDown)
    $el.Add_MouseMove($mMove)
    $el.Add_MouseLeftButtonUp($mUp)
    $el.Add_LostMouseCapture({ $script:mdrag = $null })
}
$ui.MusicCanvas.Add_SizeChanged({ Update-MusicTrack })
$ui.BtnMusicReset.Add_Click({ if ($script:musicWav) { Reset-MusicPlacement; Set-Status 'El audio volvió a empezar en A, entero.' } })
$ui.MusicVol.Add_ValueChanged({
    $script:musicVol = [math]::Round($ui.MusicVol.Value, 2)
    $ui.TxtMusicVol.Text = '{0:0}%' -f ($script:musicVol * 100)
    $ui.MusicPlayer.Volume = [math]::Min(1.0, $script:musicVol)
    Update-MusicTrack
})
$ui.ChkMix.Add_Checked({ Update-ClipMute })
$ui.ChkMix.Add_Unchecked({ Update-ClipMute })

# ---- Vista previa liviana ----
# Los clips pesados (120 FPS, 4K, HEVC…) se ven a tirones en el reproductor de Windows. Se arma en segundo
# plano una copia 720p a 60 FPS SOLO para mirar; al exportar se usa siempre el original en calidad completa.
# Queda guardada (por 7 días) así la próxima vez que abras ese clip carga al instante.
$script:previewDir = Join-Path $env:LOCALAPPDATA 'LEET\vista'
$script:proxyProc = $null; $script:proxyPart = $null; $script:proxyFinal = $null; $script:proxyProg = $null
$script:proxyFor = $null; $script:proxyLen = 1.0; $script:proxyReady = $null
$script:swapping = $false; $script:swapPos = 0.0; $script:swapPlay = $false
$script:usingProxy = $false; $script:badgeHideAt = $null

function Get-ProxyPath([string]$path) {
    try {
        $fi = Get-Item -LiteralPath $path -ErrorAction Stop
        $sha = [Security.Cryptography.SHA1]::Create()
        $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$($fi.FullName)|$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)"))
        Join-Path $script:previewDir ((-join ($h[0..9] | ForEach-Object { $_.ToString('x2') })) + '.mp4')
    } catch { $null }
}

function Show-Badge([string]$text, [double]$hideAfter = 0) {
    $ui.TxtPreview.Text = $text
    $ui.PreviewBadge.Visibility = 'Visible'
    $script:badgeHideAt = if ($hideAfter -gt 0) { (Get-Date).AddSeconds($hideAfter) } else { $null }
}

function Stop-Proxy {
    if ($script:proxyProc) {
        try { if (-not $script:proxyProc.HasExited) { $script:proxyProc.Kill(); $script:proxyProc.WaitForExit(2000) | Out-Null } } catch {}
        Remove-Item -LiteralPath $script:proxyPart, $script:proxyProg -ErrorAction SilentlyContinue
    }
    $script:proxyProc = $null; $script:proxyReady = $null
    $ui.PreviewBadge.Visibility = 'Collapsed'
}

function Start-Proxy([string]$path, [double]$fps, [double]$len) {
    if (-not $script:ff -or $script:proxyProc) { return }
    $final = Get-ProxyPath $path
    if (-not $final) { return }
    New-Item -ItemType Directory -Force -Path $script:previewDir | Out-Null
    $part = $final -replace '\.mp4$', '.part.mp4'
    $prog = [IO.Path]::GetTempFileName()
    $vf = if ($fps -gt 61) { "fps=60,scale=-2:'min(720,ih)'" } else { "scale=-2:'min(720,ih)'" }
    $argLine = "-hide_banner -nostdin -y -loglevel error -nostats -progress `"$prog`" -i `"$path`" -map 0:v:0 -map 0:a:0? " +
               "-vf $vf -c:v libx264 -preset ultrafast -crf 26 -g 30 -pix_fmt yuv420p -c:a aac -b:a 128k -movflags +faststart `"$part`""
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo($script:ff, $argLine)
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        try { $p.PriorityClass = 'BelowNormal' } catch {}
        [void]$p.StandardError.ReadToEndAsync()
    } catch { Remove-Item -LiteralPath $prog -ErrorAction SilentlyContinue; return }
    $script:proxyProc = $p; $script:proxyPart = $part; $script:proxyFinal = $final; $script:proxyProg = $prog
    $script:proxyFor = $path; $script:proxyLen = [math]::Max(0.1, $len)
    Show-Badge 'Preparando vista previa fluida… 0%'
}

function Update-Proxy {
    if ($script:badgeHideAt -and (Get-Date) -gt $script:badgeHideAt) { $ui.PreviewBadge.Visibility = 'Collapsed'; $script:badgeHideAt = $null }
    if ($script:proxyProc) {
        $t = Read-Shared $script:proxyProg
        $m = [regex]::Matches($t, 'out_time_(?:us|ms)=(\d+)')
        if ($m.Count -gt 0) {
            $pct = [math]::Min(99.0, 100 * ([double]$m[$m.Count - 1].Groups[1].Value / 1e6) / $script:proxyLen)
            Show-Badge ('Preparando vista previa fluida… {0:0}%' -f $pct)
        }
        if ($script:proxyProc.HasExited) {
            $ok = $script:proxyProc.ExitCode -eq 0 -and (Test-Path -LiteralPath $script:proxyPart)
            Remove-Item -LiteralPath $script:proxyProg -ErrorAction SilentlyContinue
            $script:proxyProc = $null
            if ($ok) {
                Move-Item -LiteralPath $script:proxyPart -Destination $script:proxyFinal -Force
                $script:proxyReady = $script:proxyFinal
            } else {
                Remove-Item -LiteralPath $script:proxyPart -ErrorAction SilentlyContinue
                $ui.PreviewBadge.Visibility = 'Collapsed'
            }
        }
    }
    # se cambia al video liviano cuando no estás grabando ni arrastrando nada
    if ($script:proxyReady -and $script:proxyFor -eq $script:file -and -not $script:recording -and -not $script:drag -and -not $script:rdrag -and
        -not $script:vdrag -and -not $script:ddrag -and -not $ui.Seek.IsMouseCaptureWithin) {
        $src = $script:proxyReady; $script:proxyReady = $null
        $script:swapPos = $ui.Player.Position.TotalSeconds
        $script:swapPlay = $script:playing
        $script:swapping = $true; $script:usingProxy = $true
        Stop-VoicePreview
        $ui.Player.Source = New-Object Uri($src); $ui.Player.Pause(); Set-Playing $false
        if ($script:fpOn) { $script:fp.SetSource($src) }
        Show-Badge 'Vista previa fluida lista ✓  (al exportar se usa el original)' 3
    }
}

# vistas previas de más de 7 días se borran
try {
    Get-ChildItem $script:previewDir -File -ErrorAction Stop |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) -or $_.Name -like '*.part.mp4' } |
        Remove-Item -ErrorAction SilentlyContinue
} catch {}

$win.Add_Closing({
    Clear-Music
    Stop-Proxy
    Stop-FrameVideo
    if ($script:proc) {
        $script:cancelled = $true
        try { $script:proc.Kill(); $script:proc.WaitForExit(3000) } catch {}
        Remove-Item -LiteralPath $script:outPath -ErrorAction SilentlyContinue
    }
    if ($script:recording) { [LeetNative.Mci]::Send('close leetrec') | Out-Null; $script:recording = $false }
    $ui.Player.Close()
    Clear-Voice
})

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(100)
$script:restored = $false
$timer.Add_Tick({
    if (-not $script:restored) {
        # el acceso directo arranca minimizado para ocultar la consola; mostramos la ventana normal
        $script:restored = $true
        $win.WindowState = 'Normal'; $win.Activate() | Out-Null
    }
    Complete-Seek
    if ($script:probeTask) { Complete-Probe }
    if ($script:dur -gt 0 -and $script:file) {
        $pos = $ui.Player.Position.TotalSeconds
        # quedó solo una parte del clip: la reproducción para al final de esa parte
        if ($script:playing -and -not $script:joinPlay -and $script:v1 -lt $script:dur - 0.01 -and $pos -ge $script:v1 - 0.01) {
            $ui.Player.Pause(); Set-Playing $false; $ui.Player.Position = [TimeSpan]::FromSeconds($script:v1)
        }
        if ($null -ne $script:previewEnd -and $pos -ge $script:previewEnd) {
            $ui.Player.Pause(); Set-Playing $false; $script:previewEnd = $null
        }
        # solo se toca la interfaz si algo cambió (cada cambio obliga a redibujar)
        $shown = Get-DisplayTime $pos
        if (-not $ui.Seek.IsMouseCaptureWithin -and [math]::Abs($ui.Seek.Value - $shown) -gt 0.02) {
            $script:sync = $true; $ui.Seek.Value = $shown; $script:sync = $false
        }
        $txt = Format-ClipTime $shown
        if ($txt -ne $script:lastPosText) { $ui.TxtPos.Text = $txt; $script:lastPosText = $txt }
        # despierta al dibujante de cuadros si el video se mueve (al estar quieto se duerme solo)
        if ($script:fpOn -and ($script:playing -or $pos -ne $script:lastFpPos)) { $script:fp.Wake(); $script:lastFpPos = $pos }
        if ($script:voiceFile -or $script:recording -or $ui.VoicePanel.IsVisible) { Update-VoiceTick $pos }
        if ((Test-HasDrawing) -or $ui.DrawPanel.IsVisible) { Update-DrawTick $pos }
        if ($script:musicWav -or $ui.MusicPanel.IsVisible) { Update-MusicTick $pos }
        if ($script:joinPlay -and $script:playing) { Update-JoinPlay $pos }
        if ($script:segs.Count -gt 0) { Update-JoinHead $pos }
        Update-PreviewSpeed $pos
    }
    if ($script:musicConv) { Complete-MusicLoad }
    if ($script:cvCur -or $script:ytdlpDl) { Update-Cv }
    if ($script:proc) { Update-Job }
    if ($script:proxyProc -or $script:proxyReady -or $script:badgeHideAt) { Update-Proxy }
})
$timer.Start()

# ---- Conversor a MP3 (archivos y links) ----
# Archivos: FFmpeg (ya incluido). Links (YouTube y otros): yt-dlp, que se baja la primera vez que se usa un
# link (con permiso) a %LOCALAPPDATA%\LEET\bin y se actualiza solo cada 7 días.
$script:cv = $null; $cvUi = $null; $script:cvLastOut = $null
$script:cvItems = New-Object Collections.Generic.List[object]
$script:cvCur = $null
$script:ytdlp = Join-Path $env:LOCALAPPDATA 'LEET\bin\yt-dlp.exe'
$script:ytdlpChecked = $false
$script:ytdlpDl = $null

$cvXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Convertir a MP3 — LEET" Width="760" Height="620" MinWidth="560" MinHeight="460"
        Background="#111216" Foreground="#ECECF1" FontFamily="Segoe UI" FontSize="13" AllowDrop="True"
        WindowStartupLocation="CenterOwner" UseLayoutRounding="True">
  <Grid Margin="22,18,22,20">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>
    <StackPanel Orientation="Horizontal">
      <TextBlock Text="&#xE8D6;" FontFamily="Segoe MDL2 Assets" FontSize="20" Foreground="#FF8A1F" VerticalAlignment="Center" Margin="0,0,12,0"/>
      <StackPanel>
        <TextBlock Text="Convertir a MP3" FontSize="18" FontWeight="SemiBold"/>
        <TextBlock Text="Videos, audios o links. Los MP3 quedan junto al original (los de links, en Descargas\LEET MP3)." Foreground="#8B8E99" FontSize="12"/>
      </StackPanel>
    </StackPanel>

    <!-- archivos -->
    <Border Grid.Row="1" x:Name="CvDrop" Margin="0,16,0,0" Background="#15171B" BorderBrush="#2E313A" BorderThickness="1" CornerRadius="12" Padding="16,14">
      <DockPanel>
        <Button x:Name="CvAddFiles" DockPanel.Dock="Right" Content="Agregar archivos…"/>
        <TextBlock Text="&#xE896;" FontFamily="Segoe MDL2 Assets" FontSize="18" Foreground="#6E717B" VerticalAlignment="Center" Margin="0,0,12,0"/>
        <TextBlock Text="Arrastra aquí videos o audios (MP4, MKV, MOV, WAV, M4A, OGG, FLAC…)" Foreground="#8B8E99" VerticalAlignment="Center" TextWrapping="Wrap"/>
      </DockPanel>
    </Border>

    <!-- links -->
    <StackPanel Grid.Row="2" Margin="0,12,0,0">
      <DockPanel>
        <Button x:Name="CvAddLink" DockPanel.Dock="Right" Content="Agregar link" Margin="8,0,0,0"/>
        <Grid><TextBox x:Name="CvLink" FontFamily="Segoe UI" FontSize="13" HorizontalContentAlignment="Left" ToolTip="Pega un link de YouTube (u otro sitio de video) y toca «Agregar link»"/><TextBlock x:Name="CvLinkHint" Text="Pega un link de YouTube…" Foreground="#5F626C" Margin="12,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/></Grid>
      </DockPanel>
      <TextBlock Text="Para links se usa yt-dlp. Baja solo contenido tuyo o que tengas permiso de usar (las reglas de YouTube no permiten bajar el resto)."
                 Foreground="#6E717B" FontSize="11" TextWrapping="Wrap" Margin="2,6,0,0"/>
    </StackPanel>

    <!-- lista -->
    <Border Grid.Row="3" Margin="0,14,0,0" Background="#15171B" BorderBrush="#24272F" BorderThickness="1" CornerRadius="12">
      <Grid>
        <ScrollViewer VerticalScrollBarVisibility="Auto" Margin="6">
          <StackPanel x:Name="CvList"/>
        </ScrollViewer>
        <TextBlock x:Name="CvEmpty" Text="Todavía no agregaste nada" Foreground="#5F626C" HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Grid>
    </Border>

    <!-- abajo -->
    <DockPanel Grid.Row="4" Margin="0,14,0,0">
      <Button x:Name="CvGo" DockPanel.Dock="Right" Style="{DynamicResource Accent}" Content="Convertir" MinWidth="140"/>
      <Button x:Name="CvOpen" DockPanel.Dock="Right" Content="Abrir carpeta" Margin="0,0,8,0" IsEnabled="False"/>
      <TextBlock Text="Calidad" Foreground="#8B8E99" VerticalAlignment="Center" Margin="0,0,8,0"/>
      <ComboBox x:Name="CvQuality" Width="110" VerticalAlignment="Center" SelectedIndex="1">
        <ComboBoxItem Content="128 kbps"/><ComboBoxItem Content="192 kbps"/><ComboBoxItem Content="256 kbps"/><ComboBoxItem Content="320 kbps"/>
      </ComboBox>
      <TextBlock x:Name="CvStatus" Foreground="#8B8E99" FontSize="12" VerticalAlignment="Center" Margin="14,0,8,0" TextTrimming="CharacterEllipsis"/>
    </DockPanel>
  </Grid>
</Window>
'@

function Add-CvItem([string]$kind, [string]$src) {
    $name = if ($kind -eq 'file') { [IO.Path]::GetFileName($src) } else { $src }
    $row = New-Object Windows.Controls.Border
    $row.Background = '#1A1C21'; $row.CornerRadius = 8; $row.Padding = '12,9'; $row.Margin = '0,0,0,6'
    $g = New-Object Windows.Controls.Grid
    foreach ($wd in 'Auto', '*', 'Auto') { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $wd; [void]$g.ColumnDefinitions.Add($cd) }
    $ic = New-Object Windows.Controls.TextBlock; $ic.FontFamily = 'Segoe MDL2 Assets'; $ic.Text = if ($kind -eq 'file') { [string][char]0xE8A5 } else { [string][char]0xE71B }
    $ic.Foreground = '#FF8A1F'; $ic.VerticalAlignment = 'Center'; $ic.Margin = '0,0,10,0'
    $sp2 = New-Object Windows.Controls.StackPanel; [Windows.Controls.Grid]::SetColumn($sp2, 1)
    $nt = New-Object Windows.Controls.TextBlock; $nt.Text = $name; $nt.TextTrimming = 'CharacterEllipsis'; $nt.ToolTip = $src
    $st = New-Object Windows.Controls.TextBlock; $st.Text = 'En espera'; $st.Foreground = '#8B8E99'; $st.FontSize = 11; $st.Margin = '0,2,0,4'; $st.TextTrimming = 'CharacterEllipsis'
    $pb = New-Object Windows.Controls.ProgressBar; $pb.Height = 4; $pb.Minimum = 0; $pb.Maximum = 100
    [void]$sp2.Children.Add($nt); [void]$sp2.Children.Add($st); [void]$sp2.Children.Add($pb)
    $rm = New-Object Windows.Controls.Button; $rm.Content = [string][char]0xE711; $rm.FontFamily = 'Segoe MDL2 Assets'; $rm.FontSize = 10
    $rm.Padding = '8,5'; $rm.Margin = '10,0,0,0'; $rm.VerticalAlignment = 'Center'; $rm.ToolTip = 'Quitar'; [Windows.Controls.Grid]::SetColumn($rm, 2)
    [void]$g.Children.Add($ic); [void]$g.Children.Add($sp2); [void]$g.Children.Add($rm)
    $row.Child = $g
    $item = [pscustomobject]@{ Kind = $kind; Src = $src; Name = $name; State = 'pending'; Stage = ''; Out = $null; Proc = $null; Log = $null; Dur = 0.0; TmpDir = $null; Downloaded = $null; Row = $row; Status = $st; Bar = $pb; Remove = $rm }
    $rm.Tag = $item
    $rm.Add_Click({ param($s, $e) $it = $s.Tag; if ($it.State -eq 'working') { try { $it.Proc.Kill() } catch {}; $it.State = 'error' }; [void]$script:cvItems.Remove($it); [void]$cvUi.CvList.Children.Remove($it.Row); Update-CvEmpty })
    $script:cvItems.Add($item); [void]$cvUi.CvList.Children.Add($row)
    Update-CvEmpty
}

function Update-CvEmpty { $cvUi.CvEmpty.Visibility = if ($script:cvItems.Count -gt 0) { 'Collapsed' } else { 'Visible' } }

function Get-CvBitrate { @(128, 192, 256, 320)[[math]::Max(0, $cvUi.CvQuality.SelectedIndex)] }

function Get-LinkDir {
    $d = Join-Path (Join-Path $env:USERPROFILE 'Downloads') 'LEET MP3'
    New-Item -ItemType Directory -Force -Path $d | Out-Null; $d
}

# yt-dlp: si no está, pide permiso y lo baja (oficial, GitHub); devuelve $true si ya se puede usar
function Initialize-YtDlp {
    if (Test-Path -LiteralPath $script:ytdlp) { return $true }
    if ($script:ytdlpDl) { return $false }
    $r = [Windows.MessageBox]::Show($script:cv, "Para convertir links LEET necesita yt-dlp (gratis, de código abierto).`n`nSe descarga una sola vez (~18 MB) desde su página oficial:`ngithub.com/yt-dlp/yt-dlp`n`n¿Descargarlo ahora?", 'Convertir links', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return $false }
    New-Item -ItemType Directory -Force -Path (Split-Path $script:ytdlp) | Out-Null
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $wc = New-Object Net.WebClient
    $tmp = $script:ytdlp + '.part'
    $script:ytdlpDl = @{ Task = $wc.DownloadFileTaskAsync('https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe', $tmp); Tmp = $tmp; Client = $wc }
    $cvUi.CvStatus.Text = 'Descargando yt-dlp…'
    return $false
}

function Add-CvFiles([string[]]$paths) {
    foreach ($p in $paths) {
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        if ($script:cvItems | Where-Object { $_.Src -eq $p -and $_.State -ne 'done' }) { continue }
        Add-CvItem 'file' $p
    }
}

function Add-CvLink {
    $u = $cvUi.CvLink.Text.Trim()
    if ($u -notmatch '^https?://\S+$') { $cvUi.CvStatus.Text = 'Pega un link que empiece con http:// o https://'; return }
    Add-CvItem 'link' $u
    $cvUi.CvLink.Text = ''
}

# pasa un archivo a MP3 con FFmpeg (archivos y lo bajado de links); devuelve $false si no se pudo empezar
function Get-FFInfo([string]$path) {
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo($script:ff, "-hide_banner -nostdin -i `"$path`"")
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi); $t = $p.StandardError.ReadToEnd(); $p.WaitForExit(); $t
    } catch { '' }
}

function Start-CvConvert($it, [string]$src, [string]$out) {
    $info = Get-FFInfo $src
    if ($info -notmatch 'Stream #\d+:\d+.*Audio:') { $it.State = 'error'; $it.Status.Text = 'No tiene audio'; $it.Status.Foreground = '#FF6B74'; $script:cvCur = $null; return $false }
    $m = [regex]::Match($info, 'Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)')
    $it.Dur = if ($m.Success) { [int]$m.Groups[1].Value * 3600 + [int]$m.Groups[2].Value * 60 + [double]::Parse($m.Groups[3].Value, $inv) } else { 0 }
    $it.Out = $out
    $it.Log = Join-Path (Join-Path $env:TEMP 'LEET') ("mp3_{0}.txt" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
    $kbps = Get-CvBitrate
    $a = "-hide_banner -nostdin -y -nostats -loglevel error -progress `"$($it.Log)`" -i `"$src`" -map 0:a:0 -vn -c:a libmp3lame -b:a $($kbps)k -map_metadata 0 -id3v2_version 3 `"$out`""
    $psi = New-Object Diagnostics.ProcessStartInfo($script:ff, $a)
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardError = $true
    $it.Proc = [Diagnostics.Process]::Start($psi); [void]$it.Proc.StandardError.ReadToEndAsync()
    try { $it.Proc.PriorityClass = 'BelowNormal' } catch {}
    $it.Stage = 'convert'; $it.State = 'working'
    $it.Status.Text = 'Convirtiendo a MP3…'
    $script:cvCur = $it
    $true
}

# arranca el siguiente de la lista (uno a la vez)
function Start-NextCv {
    if ($script:cvCur) { return }
    $it = $script:cvItems | Where-Object { $_.State -eq 'pending' } | Select-Object -First 1
    if (-not $it) {
        $done = @($script:cvItems | Where-Object { $_.State -eq 'done' }).Count; $bad = @($script:cvItems | Where-Object { $_.State -eq 'error' }).Count
        if ($done + $bad -gt 0) { $cvUi.CvStatus.Text = "Terminado: $done listo(s)" + $(if ($bad) { ", $bad con error" } else { '' }) }
        $cvUi.CvGo.IsEnabled = $true; return
    }
    $logDir = Join-Path $env:TEMP 'LEET'; New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    if ($it.Kind -eq 'file') {
        $dir = Split-Path -LiteralPath $it.Src
        if (-not (Start-CvConvert $it $it.Src (Get-FreePath $dir ([IO.Path]::GetFileNameWithoutExtension($it.Src)) '.mp3'))) { Start-NextCv; return }
    } else {
        if (-not (Initialize-YtDlp)) {
            if (-not $script:ytdlpDl) { $it.State = 'error'; $it.Status.Text = 'Sin yt-dlp no se pueden convertir links'; $it.Status.Foreground = '#FF6B74'; Start-NextCv }
            return   # espera a que termine de bajar yt-dlp (lo retoma el temporizador)
        }
        $it.Log = Join-Path $logDir ("yt_{0}.txt" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        # cada 7 días, primero se actualiza yt-dlp (YouTube cambia seguido)
        if (-not $script:ytdlpChecked -and ((Get-Date) - (Get-Item -LiteralPath $script:ytdlp).LastWriteTime).TotalDays -gt 7) {
            $script:ytdlpChecked = $true
            $it.Proc = [LeetNative.ProcTee]::Start($script:ytdlp, '-U', $it.Log); $it.State = 'updating'; $it.Status.Text = 'Actualizando yt-dlp…'
            $script:cvCur = $it; return
        }
        $script:ytdlpChecked = $true
        # yt-dlp solo baja el audio (en su formato original) a una carpeta temporal; después lo pasa a MP3
        # el FFmpeg de LEET, igual que con los archivos
        $it.TmpDir = Join-Path $logDir ("yt_{0}" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path $it.TmpDir | Out-Null
        $tpl = Join-Path $it.TmpDir '%(title).150B.%(ext)s'
        $args2 = "--newline --no-playlist --no-mtime --encoding utf-8 --ffmpeg-location `"$(Split-Path $script:ff)`" -f `"bestaudio/best`" -o `"$tpl`" --print after_move:filepath --no-simulate `"$($it.Src)`""
        $it.Proc = [LeetNative.ProcTee]::Start($script:ytdlp, $args2, $it.Log)
        $it.Stage = 'download'
        $it.Status.Text = 'Conectando…'
    }
    $it.State = 'working'; $script:cvCur = $it
    $cvUi.CvStatus.Text = ''
}

function Update-Cv {
    # descarga de yt-dlp
    if ($script:ytdlpDl -and $script:ytdlpDl.Task.IsCompleted) {
        $d = $script:ytdlpDl; $script:ytdlpDl = $null
        if ($d.Task.IsFaulted -or -not (Test-Path -LiteralPath $d.Tmp) -or (Get-Item -LiteralPath $d.Tmp).Length -lt 1MB) {
            Remove-Item -LiteralPath $d.Tmp -ErrorAction SilentlyContinue
            $cvUi.CvStatus.Text = 'No se pudo descargar yt-dlp (¿hay internet?).'
            foreach ($x in @($script:cvItems | Where-Object { $_.Kind -eq 'link' -and $_.State -eq 'pending' })) { $x.State = 'error'; $x.Status.Text = 'Falta yt-dlp'; $x.Status.Foreground = '#FF6B74' }
        } else {
            Move-Item -LiteralPath $d.Tmp -Destination $script:ytdlp -Force
            $script:ytdlpChecked = $true
            $cvUi.CvStatus.Text = 'yt-dlp listo.'
        }
        Start-NextCv
    }
    $it = $script:cvCur
    if (-not $it) { return }
    $t = Read-Shared $it.Log
    $isLinkDl = $it.Kind -eq 'link' -and $it.Stage -eq 'download'
    if ($it.Stage -eq 'convert') {
        $m = [regex]::Matches($t, 'out_time_(?:us|ms)=(\d+)')
        $base = if ($it.Kind -eq 'link') { 80.0 } else { 0.0 }
        if ($m.Count -gt 0 -and $it.Dur -gt 0) { $it.Bar.Value = [math]::Min(99.0, $base + (100 - $base) * ([double]$m[$m.Count - 1].Groups[1].Value / 1e6) / $it.Dur) }
    } elseif ($isLinkDl) {
        $m = [regex]::Matches($t, '\[download\]\s+([\d.]+)%')
        if ($m.Count -gt 0) { $p = [double]::Parse($m[$m.Count - 1].Groups[1].Value, $inv); $it.Bar.Value = [math]::Min(80.0, $p * 0.8); $it.Status.Text = ('Descargando el audio… {0:0}%' -f $p) }
    }
    if (-not $it.Proc.HasExited) { return }
    $code = $it.Proc.ExitCode
    if ($it.State -eq 'updating') { $it.State = 'pending'; $script:cvCur = $null; Start-NextCv; return }
    if ($isLinkDl) {
        # terminó de bajar: se pasa a MP3 con FFmpeg, con el título del video como nombre
        $got = ($t -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Last 1
        if ($code -eq 0 -and $got) {
            Remove-Item -LiteralPath $it.Log -ErrorAction SilentlyContinue
            $out = Get-FreePath (Get-LinkDir) ([IO.Path]::GetFileNameWithoutExtension($got)) '.mp3'
            $it.Downloaded = $got
            if (Start-CvConvert $it $got $out) { return }
        }
    }
    if ($code -eq 0 -and $it.Out -and (Test-Path -LiteralPath $it.Out)) {
        $it.State = 'done'; $it.Bar.Value = 100
        $it.Status.Text = ('Listo: {0}  ({1:0.0} MB)' -f [IO.Path]::GetFileName($it.Out), ((Get-Item -LiteralPath $it.Out).Length / 1MB))
        $it.Status.Foreground = '#36E07A'
        $script:cvLastOut = $it.Out; $cvUi.CvOpen.IsEnabled = $true
    } else {
        $it.State = 'error'; $it.Bar.Value = 0; $it.Status.Foreground = '#FF6B74'
        $err = ($t -split "`r?`n") | Where-Object { $_ -match 'ERROR' } | Select-Object -Last 1
        $it.Status.Text = if ($err) { ($err -replace '^.*?ERROR:\s*', 'Error: ') } else { "No se pudo convertir (código $code)" }
        $it.Status.ToolTip = $t
        if ($it.Out -and $it.Stage -eq 'convert') { Remove-Item -LiteralPath $it.Out -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $it.Log -ErrorAction SilentlyContinue
    if ($it.TmpDir -and (Test-OwnTemp $it.TmpDir)) { Remove-Item -LiteralPath $it.TmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    $script:cvCur = $null
    Start-NextCv
}

function Show-Mp3Converter {
    if ($script:cv) { $script:cv.Activate() | Out-Null; return }
    $script:cv = [Windows.Markup.XamlReader]::Parse($cvXaml)
    $script:cv.Resources.MergedDictionaries.Add($win.Resources)
    $script:cv.Owner = $win
    if ($win.Icon) { $script:cv.Icon = $win.Icon }
    $script:cvUi = @{}
    foreach ($n in 'CvLinkHint','CvDrop','CvAddFiles','CvAddLink','CvLink','CvList','CvEmpty','CvGo','CvOpen','CvQuality','CvStatus') { $script:cvUi[$n] = $script:cv.FindName($n) }
    Set-Variable -Name cvUi -Value $script:cvUi -Scope Script
    $script:cv.Add_SourceInitialized({
        try { $h = (New-Object Windows.Interop.WindowInteropHelper($script:cv)).Handle; $on = 1; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4) | Out-Null; $col = 0x00161211; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 35, [ref]$col, 4) | Out-Null; $round = 2; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 33, [ref]$round, 4) | Out-Null; $brd = 0x00352D2A; [LeetNative.Dwm]::DwmSetWindowAttribute($h, 34, [ref]$brd, 4) | Out-Null } catch {}
    })
    $cvUi.CvAddFiles.Add_Click({
        $dlg = New-Object Microsoft.Win32.OpenFileDialog; $dlg.Multiselect = $true
        $dlg.Filter = 'Videos y audios|*.mp4;*.mkv;*.mov;*.webm;*.m4v;*.avi;*.ts;*.flv;*.wmv;*.wav;*.m4a;*.aac;*.ogg;*.opus;*.flac;*.wma;*.mp3|Todos los archivos|*.*'
        if ($dlg.ShowDialog($script:cv)) { Add-CvFiles $dlg.FileNames }
    })
    $cvUi.CvAddLink.Add_Click({ Add-CvLink })
    $cvUi.CvLink.Add_TextChanged({ $cvUi.CvLinkHint.Visibility = if ($cvUi.CvLink.Text) { 'Collapsed' } else { 'Visible' } })
    $cvUi.CvLink.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Add-CvLink; $e.Handled = $true } })
    $script:cv.Add_Drop({
        param($s, $e)
        $f = $e.Data.GetData([Windows.DataFormats]::FileDrop)
        if ($f) { Add-CvFiles $f; return }
        $txt = $e.Data.GetData([Windows.DataFormats]::Text)
        if ($txt -and $txt -match '^https?://') { $cvUi.CvLink.Text = $txt.Trim(); Add-CvLink }
    })
    $cvUi.CvGo.Add_Click({
        if (-not ($script:cvItems | Where-Object { $_.State -eq 'pending' })) { $cvUi.CvStatus.Text = 'Agrega archivos o links primero.'; return }
        $cvUi.CvGo.IsEnabled = $false; Start-NextCv
    })
    $cvUi.CvOpen.Add_Click({ if ($script:cvLastOut) { Start-Process explorer.exe "/select,`"$($script:cvLastOut)`"" } })
    $script:cv.Add_Closing({ if ($script:cvCur) { try { $script:cvCur.Proc.Kill() } catch {}; $script:cvCur = $null } })
    $script:cv.Add_Closed({ $script:cv = $null; $script:cvItems.Clear() })
    Update-CvEmpty
    $script:cv.Show()
}
$ui.BtnMp3.Add_Click({ Show-Mp3Converter })

# ---- Actualizaciones ----
# LEET busca un "Instalar LEET*.exe" más nuevo que la versión instalada en Descargas, Escritorio y Documentos.
# Si lo encuentra, el botón de actualizar se pone naranja; al tocarlo LEET se cierra, se actualiza solo
# (el instalador en modo --update) y se vuelve a abrir.
$script:LeetVersion = '3.3'      # versión de este archivo (por si LEET se usa sin instalar)
$script:update = $null

function ConvertTo-LeetVer([string]$s) {
    try { $v = [version]($s.Trim()) } catch { return [version]'0.0.0.0' }
    New-Object Version($v.Major, $v.Minor, [math]::Max(0, $v.Build), [math]::Max(0, $v.Revision))
}
function Get-InstalledLeetVersion {
    try { (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\LEET' -ErrorAction Stop).DisplayVersion } catch { $script:LeetVersion }
}
function Get-LeetInstallerVersion([string]$path) {
    try {
        $vi = (Get-Item -LiteralPath $path -ErrorAction Stop).VersionInfo
        if ($vi.ProductName -notlike '*LEET*') { return $null }
        ConvertTo-LeetVer $vi.FileVersion
    } catch { $null }
}
function Find-LeetUpdate {
    $cur = ConvertTo-LeetVer (Get-InstalledLeetVersion)
    $best = $null
    $dirs = @((Join-Path $env:USERPROFILE 'Downloads'), [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('MyDocuments'))
    foreach ($d in $dirs) {
        if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
        foreach ($f in (Get-ChildItem -LiteralPath $d -Filter 'Instalar LEET*.exe' -File -ErrorAction SilentlyContinue)) {
            $v = Get-LeetInstallerVersion $f.FullName
            if ($v -and $v -gt $cur -and (-not $best -or $v -gt $best.Version)) { $best = @{ Path = $f.FullName; Version = $v } }
        }
    }
    $best
}
function Show-UpdateState {
    if ($script:update) {
        $v = $script:update.Version
        $ui.TxtUpdate.Text = "Actualizar a $($v.Major).$($v.Minor)"
        $ui.TxtUpdate.Visibility = 'Visible'
        $ui.BtnUpdate.Background = '#FF8A1F'; $ui.BtnUpdate.Foreground = '#141519'
        $ui.BtnUpdate.ToolTip = "Hay una versión nueva de LEET: " + [IO.Path]::GetFileName($script:update.Path)
    } else {
        $ui.TxtUpdate.Visibility = 'Collapsed'
        $ui.BtnUpdate.ClearValue([Windows.Controls.Control]::BackgroundProperty); $ui.BtnUpdate.ClearValue([Windows.Controls.Control]::ForegroundProperty)
        $ui.BtnUpdate.ToolTip = "Buscar actualizaciones de LEET (tienes la $(Get-InstalledLeetVersion))"
    }
}
function Start-LeetUpdate([string]$installer) {
    if ($script:proc) { [Windows.MessageBox]::Show('Espera a que termine la exportación y vuelve a intentarlo.', 'LEET') | Out-Null; return }
    if ($script:recording) { Stop-Recording }
    Start-Process -FilePath $installer -ArgumentList '--update --relaunch'
    $win.Close()
}
$ui.BtnUpdate.Add_Click({
    $script:update = Find-LeetUpdate
    Show-UpdateState
    $cur = Get-InstalledLeetVersion
    if ($script:update) {
        $v = $script:update.Version
        $r = [Windows.MessageBox]::Show("Hay una versión nueva de LEET: $($v.Major).$($v.Minor) (tienes la $cur).`n`nArchivo: $($script:update.Path)`n`nLEET se va a cerrar, se actualiza en unos segundos y se vuelve a abrir. Si estás editando algo sin exportar, se pierde.`n`n¿Actualizar ahora?", 'Actualizar LEET', 'YesNo', 'Question')
        if ($r -eq 'Yes') { Start-LeetUpdate $script:update.Path }
        return
    }
    $r = [Windows.MessageBox]::Show("No encontré una versión más nueva que la tuya ($cur) en Descargas, Escritorio ni Documentos.`n`n¿Tienes un «Instalar LEET.exe» más nuevo en otra carpeta? Elige «Sí» para buscarlo.", 'Actualizar LEET', 'YesNo', 'Information')
    if ($r -ne 'Yes') { return }
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Instalador de LEET|Instalar LEET*.exe|Programas|*.exe'
    if (-not $dlg.ShowDialog($win)) { return }
    $v = Get-LeetInstallerVersion $dlg.FileName
    if (-not $v) { [Windows.MessageBox]::Show('Ese archivo no es un instalador de LEET.', 'Actualizar LEET') | Out-Null; return }
    if ($v -le (ConvertTo-LeetVer $cur)) {
        $r2 = [Windows.MessageBox]::Show("Ese instalador es la versión $($v.Major).$($v.Minor), y ya tienes la $cur. ¿Reinstalarlo igual?", 'Actualizar LEET', 'YesNo', 'Question')
        if ($r2 -ne 'Yes') { return }
    }
    Start-LeetUpdate $dlg.FileName
})
# búsqueda automática al abrir (en segundo plano, apenas se dibuja la ventana)
$win.Add_ContentRendered({
    $win.Dispatcher.BeginInvoke([Action]{ try { $script:update = Find-LeetUpdate; Show-UpdateState } catch {} }, [Windows.Threading.DispatcherPriority]::ApplicationIdle) | Out-Null
})



# el video se recorta a las esquinas redondeadas del recuadro (antes la imagen tapaba las esquinas)
$ui.VideoBox.Add_SizeChanged({
    $b = $ui.VideoBox
    $r = New-Object Windows.Media.RectangleGeometry((New-Object Windows.Rect(0, 0, $b.ActualWidth, $b.ActualHeight)), 14, 14)
    $r.Freeze(); $b.Clip = $r
})

# mientras se reproduce, la bolita de la línea de tiempo y el tiempo se mueven en cada cuadro de pantalla
# (antes saltaban cada 100 ms); quieto no gasta nada
[Windows.Media.CompositionTarget]::add_Rendering({
    if (-not $script:playing -or $script:dur -le 0 -or $ui.Seek.IsMouseCaptureWithin) { return }
    $pos = $ui.Player.Position.TotalSeconds
    $shown = Get-DisplayTime $pos
    $script:sync = $true; $ui.Seek.Value = $shown; $script:sync = $false
    $txt = Format-ClipTime $shown
    if ($txt -ne $script:lastPosText) { $ui.TxtPos.Text = $txt; $script:lastPosText = $txt }
})
# ---- Transiciones suaves: los paneles, carteles y el video aparecen con un fundido y un pequeño deslizamiento ----
$script:ease = New-Object Windows.Media.Animation.CubicEase; $script:ease.EasingMode = 'EaseOut'
function Start-FadeIn($el, [double]$dy = 8, [int]$ms = 220) {
    $tt = New-Object Windows.Media.TranslateTransform(0, $dy)
    $el.RenderTransform = $tt
    $da = New-Object Windows.Media.Animation.DoubleAnimation(0.0, 1.0, [TimeSpan]::FromMilliseconds($ms)); $da.EasingFunction = $script:ease
    $el.BeginAnimation([Windows.UIElement]::OpacityProperty, $da)
    if ($dy -ne 0) {
        $dt = New-Object Windows.Media.Animation.DoubleAnimation($dy, 0.0, [TimeSpan]::FromMilliseconds($ms + 40)); $dt.EasingFunction = $script:ease
        $tt.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, $dt)
    }
}
# barra de progreso que avanza suave (en vez de saltar)
function Set-Progress([double]$v) {
    $da = New-Object Windows.Media.Animation.DoubleAnimation($v, [TimeSpan]::FromMilliseconds(260)); $da.EasingFunction = $script:ease
    $ui.Prog.BeginAnimation([Windows.Controls.Primitives.RangeBase]::ValueProperty, $da)
}
# opacidad animada (brillo de los cortes al pasar el mouse)
function Start-OpacityTo($el, [double]$to, [int]$ms = 140) {
    $da = New-Object Windows.Media.Animation.DoubleAnimation($to, [TimeSpan]::FromMilliseconds($ms)); $da.EasingFunction = $script:ease
    $el.BeginAnimation([Windows.UIElement]::OpacityProperty, $da)
}
# el texto de estado aparece con un fundido corto (menos el porcentaje de exportación, que cambia todo el tiempo)
$dpd = [ComponentModel.DependencyPropertyDescriptor]::FromProperty([Windows.Controls.TextBlock]::TextProperty, [Windows.Controls.TextBlock])
$dpd.AddValueChanged($ui.TxtStatus, [EventHandler]{ if ($ui.TxtStatus.Text -and $ui.TxtStatus.Text -notlike 'Exportando*') { Start-FadeIn $ui.TxtStatus 0 220 } })
foreach ($n in 'VoicePanel', 'DrawPanel', 'MusicPanel', 'AudioPanel', 'CutTrack') {
    $ui[$n].Add_IsVisibleChanged({ param($sender, $e) if ($e.NewValue) { Start-FadeIn $sender 8 } })
}
foreach ($n in 'SpeedBadge', 'PreviewBadge') {
    $ui[$n].Add_IsVisibleChanged({ param($sender, $e) if ($e.NewValue) { Start-FadeIn $sender -4 180 } })
}
$ui.Player.Add_MediaOpened({ if (-not $script:swapping) { Start-FadeIn $ui.Frame 0 260 } })
# toda la ventana entra con un fundido (sigue al de la pantalla de carga)
$win.Content.Opacity = 0
$win.Add_ContentRendered({ Start-FadeIn $win.Content 6 320 })
# la ventana entra en la pantalla (en pantallas chicas o con escala alta se achica sola)
$wa = [Windows.SystemParameters]::WorkArea
if ($win.Height -gt $wa.Height - 16) { $win.Height = [math]::Max($win.MinHeight, $wa.Height - 16) }
if ($win.Width -gt $wa.Width - 16) { $win.Width = [math]::Max($win.MinWidth, $wa.Width - 16) }
# un error en medio del uso no cierra LEET: se anota en %LOCALAPPDATA%\LEET\errores.log y se avisa abajo
$win.Dispatcher.add_UnhandledException({
    param($sender, $e)
    $e.Handled = $true
    try {
        $dir = Join-Path $env:LOCALAPPDATA 'LEET'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $msg = $e.Exception.Message
        $er = $e.Exception.ErrorRecord
        if ($er) { $msg += ' | ' + $er.InvocationInfo.PositionMessage }
        [IO.File]::AppendAllText((Join-Path $dir 'errores.log'), ("{0:yyyy-MM-dd HH:mm:ss}  v{1}  {2}`r`n" -f (Get-Date), $script:LeetVersion, $msg))
        Set-Status ('Algo falló, pero LEET sigue abierto: ' + $e.Exception.Message)
    } catch {}
})
Update-Help
if (-not $script:ff) { Set-Status 'FFmpeg no está instalado: hace falta para exportar (pulsa «Exportar» para instalarlo).' }
if ($InitialFile) { $script:autoPlay = $true; $win.Add_ContentRendered({ Open-Clip $InitialFile }) }

$win.ShowDialog() | Out-Null
