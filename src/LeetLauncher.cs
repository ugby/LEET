// LEET.exe (lanzador del editor y del reproductor) y, compilado con /define:INSTALLER junto a Payload.cs,
// "Instalar LEET.exe": instalador de un solo archivo en dos pasos (primero el editor, después LEET Player).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

#if INSTALLER
[assembly: AssemblyTitle("Instalar LEET")]
[assembly: AssemblyProduct("Instalador de LEET")]
#else
[assembly: AssemblyTitle("LEET")]
[assembly: AssemblyProduct("LEET - recortador de clips")]
#endif
[assembly: AssemblyVersion("3.3.0.0")]
[assembly: AssemblyFileVersion("3.3.0.0")]

static class Program
{
    const string AppName = "LEET";
    public const string Version = "3.3";

    // versión instalada (la que guardó el instalador), o null si no hay instalación
    public static string InstalledVersion()
    {
        try
        {
            if (!File.Exists(Path.Combine(InstallDir, "LEET.ps1"))) return null;
            using (var k = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Uninstall\LEET"))
                return k == null ? "?" : (k.GetValue("DisplayVersion") ?? "?").ToString();
        }
        catch { return null; }
    }
    public static bool PlayerInstalled() { return File.Exists(Path.Combine(InstallDir, "LEETPlayer.ps1")); }
    const string UninstallKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\LEET";
    const string EditorProgId = "LEET.Video";
    const string PlayerProgId = "LEET.Player";
    const string PlayerScript = "LEETPlayer.ps1";
    public static readonly string[] VideoExts = { ".mp4", ".mkv", ".mov", ".webm", ".m4v", ".avi", ".ts", ".flv", ".wmv" };

    public static string InstallDir { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "LEET"); } }
    static string ProgramsDir { get { return Environment.GetFolderPath(Environment.SpecialFolder.Programs); } }
    static string EditorLink { get { return Path.Combine(ProgramsDir, "LEET.lnk"); } }
    static string PlayerLink { get { return Path.Combine(ProgramsDir, "LEET Player.lnk"); } }
    static string DesktopLink { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), "LEET.lnk"); } }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool DeleteFile(string path);
    [DllImport("shell32.dll")] static extern void SHChangeNotify(int eventId, int flags, IntPtr item1, IntPtr item2);

    [STAThread]
    static void Main(string[] args)
    {
#if INSTALLER
        Installer.Main(args);
#else
        string here = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
        string first = args.Length > 0 ? args[0] : "";
        if (first == "--uninstall") { Uninstall(Array.IndexOf(args, "--quiet") >= 0); return; }
        if (first == "--install") { string e = InstallFrom(here, true, true, false); if (e != null) Console.Error.WriteLine(e); return; }
        bool player = first == "--play";
        string file = player ? (args.Length > 1 ? args[1] : "") : first;

        bool runningInstalled = string.Equals(Path.GetFullPath(here), Path.GetFullPath(InstallDir), StringComparison.OrdinalIgnoreCase);
        if (!runningInstalled && File.Exists(Path.Combine(here, "LEET.ps1")))
        {
            bool already = File.Exists(Path.Combine(InstallDir, "LEET.ps1"));
            if (!(already && SameContent(Path.Combine(here, "LEET.ps1"), Path.Combine(InstallDir, "LEET.ps1"))))
            {
                string msg = already
                    ? "Hay otra versión de LEET instalada en esta PC.\n\n¿Quieres actualizarla con esta?"
                    : "¿Instalar LEET en esta PC?\n\nVas a poder abrirlo desde el menú Inicio buscando «LEET».\nNo hace falta ser administrador.\n\n(Si eliges «No», se abre sin instalar.)";
                if (MessageBox.Show(msg, "LEET", MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes)
                {
                    string err = InstallFrom(here, true, true, false);
                    if (err == null) { Launch(InstallDir, file, player); return; }
                    MessageBox.Show("No se pudo instalar LEET:\n\n" + err, "LEET", MessageBoxButtons.OK, MessageBoxIcon.Error);
                }
            }
        }
        Launch(here, file, player);
#endif
    }

    // ------------------------------------------------------------------ abrir editor / reproductor
    public static void Launch(string dir, string file, bool player)
    {
        string script = Path.Combine(dir, player ? PlayerScript : "LEET.ps1");
        if (!File.Exists(script))
        {
            MessageBox.Show("No encuentro " + Path.GetFileName(script) + " al lado de LEET.exe.", "LEET", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return;
        }
        string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
        string arguments = "-NoProfile -NoLogo -NonInteractive -ExecutionPolicy Bypass -STA -File \"" + script + "\"";
        if (!string.IsNullOrEmpty(file) && !file.StartsWith("--")) arguments += " \"" + file + "\"";
        var psi = new ProcessStartInfo(ps, arguments);
        psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WorkingDirectory = dir;
        Process proc;
        try { proc = Process.Start(psi); }
        catch (Exception e) { MessageBox.Show("No se pudo abrir LEET:\n\n" + e.Message, "LEET", MessageBoxButtons.OK, MessageBoxIcon.Error); return; }
        ShowSplash(proc, dir);
    }

    static void ShowSplash(Process proc, string dir)
    {
        try
        {
            bool player = proc.StartInfo.Arguments.IndexOf(PlayerScript, StringComparison.OrdinalIgnoreCase) >= 0;
            var form = new SplashForm(dir, player);
            var timer = new System.Windows.Forms.Timer(); timer.Interval = 100;
            var started = DateTime.UtcNow;
            timer.Tick += delegate {
                bool ready;
                try { proc.Refresh(); ready = proc.HasExited || proc.MainWindowHandle != IntPtr.Zero; } catch { ready = true; }
                if (ready || (DateTime.UtcNow - started).TotalSeconds > 20) { timer.Stop(); form.FadeOutAndClose(); }
            };
            form.Shown += delegate { timer.Start(); };
            Application.Run(form);
        }
        catch { }
    }
    // ------------------------------------------------------------------ instalar
    public static bool SameContent(string a, string b)
    {
        try
        {
            if (!File.Exists(b)) return false;
            var fa = new FileInfo(a); var fb = new FileInfo(b);
            if (fa.Length != fb.Length) return false;
            using (var sa = new FileStream(a, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var sb = new FileStream(b, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                var ba = new byte[1 << 20]; var bb = new byte[1 << 20];
                while (true)
                {
                    int na = sa.Read(ba, 0, ba.Length), nb = sb.Read(bb, 0, bb.Length);
                    if (na != nb) return false;
                    if (na == 0) return true;
                    for (int i = 0; i < na; i++) if (ba[i] != bb[i]) return false;
                }
            }
        }
        catch { return false; }
    }

    // Instala desde una carpeta con los archivos. editor: todo menos el reproductor; player: el reproductor
    // (necesita el editor instalado, comparte FFmpeg y el motor). Devuelve el error o null.
    public static string InstallFrom(string src, bool editor, bool player, bool desktop)
    {
        try
        {
            string dst = InstallDir;
            Directory.CreateDirectory(dst);
            foreach (string f in Directory.GetFiles(src))
            {
                string name = Path.GetFileName(f);
                if (name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase) || name.StartsWith("__") || name.StartsWith("Instalar", StringComparison.OrdinalIgnoreCase)) continue;
                bool isPlayer = name.Equals(PlayerScript, StringComparison.OrdinalIgnoreCase);
                if (isPlayer ? !player : !editor) continue;
                string to = Path.Combine(dst, name);
                if (SameContent(f, to)) continue;          // igual al instalado: no se copia
                File.Copy(f, to, true);
                DeleteFile(to + ":Zone.Identifier");    // quita la marca de "descargado de internet"
            }
            string exe = Path.Combine(dst, "LEET.exe");
            if (!File.Exists(exe)) return "Falta LEET.exe: primero hay que instalar el editor.";
            Directory.CreateDirectory(ProgramsDir);
            if (editor)
            {
                CreateShortcut(EditorLink, exe, "", dst, "LEET - recortador de clips");
                if (desktop) CreateShortcut(DesktopLink, exe, "", dst, "LEET - recortador de clips");
                // el editor ya no se anota como programa para abrir videos: con doble clic los videos se abren con el
                // reproductor de Windows (y muestran su miniatura normal). LEET queda en «Abrir con» (Applications\LEET.exe).
                RemoveEditorAssociation();
                using (var k = Registry.CurrentUser.CreateSubKey(@"Software\Classes\Applications\LEET.exe"))
                {
                    k.SetValue("FriendlyAppName", "LEET");
                    using (var c = k.CreateSubKey(@"shell\open\command")) c.SetValue("", "\"" + exe + "\" \"%1\"");
                    using (var st = k.CreateSubKey("SupportedTypes")) foreach (var e in VideoExts) st.SetValue(e, "");
                }
            }
            if (player)
            {
                CreateShortcut(PlayerLink, exe, "--play", dst, "LEET Player - reproductor de video");
                RegisterProgId(PlayerProgId, "LEET Player", exe, "--play");
                RegisterCapabilities(@"Software\LEET\Player\Capabilities", "LEET Player", "Reproductor de video liviano", exe, PlayerProgId);
                // aparece en «Abrir con» de cada video (con el ícono de video normal): Abrir con > LEET Player > Siempre.
                AddOpenWith(PlayerProgId);
            }
            long bytes = 0; foreach (var f in Directory.GetFiles(dst)) bytes += new FileInfo(f).Length;
            using (var k = Registry.CurrentUser.CreateSubKey(UninstallKey))
            {
                k.SetValue("DisplayName", File.Exists(Path.Combine(dst, PlayerScript)) ? "LEET y LEET Player" : AppName);
                k.SetValue("DisplayVersion", Version);
                k.SetValue("Publisher", "LEET");
                k.SetValue("DisplayIcon", exe);
                k.SetValue("InstallLocation", dst);
                k.SetValue("UninstallString", "\"" + exe + "\" --uninstall");
                k.SetValue("NoModify", 1, RegistryValueKind.DWord);
                k.SetValue("NoRepair", 1, RegistryValueKind.DWord);
                k.SetValue("EstimatedSize", (int)(bytes / 1024), RegistryValueKind.DWord);
            }
            SHChangeNotify(0x08000000, 0, IntPtr.Zero, IntPtr.Zero);   // SHCNE_ASSOCCHANGED
            return null;
        }
        catch (Exception e) { return e.Message; }
    }

    // ------------------------------------------------------------------ tipos de video (solo este usuario)
    static void RegisterProgId(string progId, string appName, string exe, string args)
    {
        string open = "\"" + exe + "\" " + (string.IsNullOrEmpty(args) ? "" : args + " ") + "\"%1\"";
        using (var k = Registry.CurrentUser.CreateSubKey(@"Software\Classes\" + progId))
        {
            k.SetValue("", "Video"); k.SetValue("FriendlyTypeName", "Video");
            using (var a = k.CreateSubKey("Application")) { a.SetValue("ApplicationName", appName); a.SetValue("ApplicationIcon", exe + ",0"); }
            // los videos llevan el ícono de video normal de Windows (no el logo 1337), aunque se abran con LEET Player
            string vidIcon = File.Exists(Path.Combine(Environment.SystemDirectory, "wmploc.dll")) ? @"%SystemRoot%\System32\wmploc.dll,-730" : @"%SystemRoot%\System32\imageres.dll,-23";
            using (var i = k.CreateSubKey("DefaultIcon")) i.SetValue("", vidIcon, RegistryValueKind.ExpandString);
            using (var c = k.CreateSubKey(@"shell\open\command")) c.SetValue("", open);
        }
    }

    static void RegisterCapabilities(string key, string appName, string description, string exe, string progId)
    {
        using (var cap = Registry.CurrentUser.CreateSubKey(key))
        {
            cap.SetValue("ApplicationName", appName); cap.SetValue("ApplicationDescription", description); cap.SetValue("ApplicationIcon", exe + ",0");
            using (var fa = cap.CreateSubKey("FileAssociations")) foreach (var e in VideoExts) fa.SetValue(e, progId);
        }
        using (var ra = Registry.CurrentUser.CreateSubKey(@"Software\RegisteredApplications")) ra.SetValue(appName, key);
    }

    // borra lo que versiones anteriores registraban para que el editor abriera los videos con doble clic
    static void RemoveEditorAssociation()
    {
        try { Registry.CurrentUser.DeleteSubKeyTree(@"Software\Classes\" + EditorProgId, false); } catch { }
        try { Registry.CurrentUser.DeleteSubKeyTree(@"Software\LEET\Capabilities", false); } catch { }
        try { using (var ra = Registry.CurrentUser.OpenSubKey(@"Software\RegisteredApplications", true)) if (ra != null) ra.DeleteValue("LEET", false); } catch { }
        foreach (var e in VideoExts)
            try { using (var ow = Registry.CurrentUser.OpenSubKey(@"Software\Classes\" + e + @"\OpenWithProgids", true)) if (ow != null) ow.DeleteValue(EditorProgId, false); } catch { }
    }

    static void AddOpenWith(string progId)
    {
        foreach (var e in VideoExts)
            using (var ow = Registry.CurrentUser.CreateSubKey(@"Software\Classes\" + e + @"\OpenWithProgids"))
                ow.SetValue(progId, new byte[0], RegistryValueKind.None);
    }

    public static void OpenDefaultAppsSettings()
    {
        try { Process.Start(new ProcessStartInfo("ms-settings:defaultapps?registeredAppUser=LEET%20Player") { UseShellExecute = true }); }
        catch { try { Process.Start(new ProcessStartInfo("ms-settings:defaultapps") { UseShellExecute = true }); } catch { } }
    }

    // ¿Windows bloquea que este usuario cambie la app de los .mp4? (algunas versiones modificadas lo hacen)
    public static bool DefaultAppLocked()
    {
        try
        {
            using (var k = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.mp4\UserChoice"))
            {
                if (k == null) return false;
                foreach (System.Security.AccessControl.RegistryAccessRule r in k.GetAccessControl().GetAccessRules(true, true, typeof(System.Security.Principal.NTAccount)))
                    if (r.AccessControlType == System.Security.AccessControl.AccessControlType.Deny && (r.RegistryRights & System.Security.AccessControl.RegistryRights.SetValue) != 0) return true;
            }
        }
        catch { }
        return false;
    }

    static void CreateShortcut(string lnk, string target, string args, string workDir, string description)
    {
        Type t = Type.GetTypeFromProgID("WScript.Shell");
        object shell = Activator.CreateInstance(t);
        object sc = t.InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { lnk });
        Type st = sc.GetType();
        st.InvokeMember("TargetPath", BindingFlags.SetProperty, null, sc, new object[] { target });
        st.InvokeMember("Arguments", BindingFlags.SetProperty, null, sc, new object[] { args });
        st.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, sc, new object[] { workDir });
        st.InvokeMember("IconLocation", BindingFlags.SetProperty, null, sc, new object[] { target + ",0" });
        st.InvokeMember("Description", BindingFlags.SetProperty, null, sc, new object[] { description });
        st.InvokeMember("Save", BindingFlags.InvokeMethod, null, sc, null);
        Marshal.FinalReleaseComObject(sc); Marshal.FinalReleaseComObject(shell);
    }

    // ------------------------------------------------------------------ desinstalar (editor y reproductor)
    public static void Uninstall(bool quiet)
    {
        if (!quiet && MessageBox.Show("¿Desinstalar LEET (editor y LEET Player) de esta PC?\n\nTus clips y los videos que exportaste no se tocan.",
                "LEET", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;
        foreach (var l in new[] { EditorLink, PlayerLink, DesktopLink }) try { if (File.Exists(l)) File.Delete(l); } catch { }
        foreach (var k in new[] { UninstallKey, @"Software\Classes\" + PlayerProgId, @"Software\Classes\" + EditorProgId, @"Software\Classes\Applications\LEET.exe", @"Software\LEET" })
            try { Registry.CurrentUser.DeleteSubKeyTree(k, false); } catch { }
        try { using (var ra = Registry.CurrentUser.OpenSubKey(@"Software\RegisteredApplications", true)) if (ra != null) { ra.DeleteValue("LEET", false); ra.DeleteValue("LEET Player", false); } } catch { }
        foreach (var e in VideoExts)
            try { using (var ow = Registry.CurrentUser.OpenSubKey(@"Software\Classes\" + e + @"\OpenWithProgids", true)) if (ow != null) { ow.DeleteValue(PlayerProgId, false); ow.DeleteValue(EditorProgId, false); } } catch { }
        SHChangeNotify(0x08000000, 0, IntPtr.Zero, IntPtr.Zero);
        try { Directory.Delete(Path.Combine(Path.GetTempPath(), "LEET"), true); } catch { }
        try { Directory.Delete(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "LEET"), true); } catch { }
        // la carpeta del programa se borra unos segundos después (este programa puede estar corriendo desde ahí)
        var psi = new ProcessStartInfo("cmd.exe", "/c timeout /t 2 /nobreak >nul & rmdir /s /q \"" + InstallDir + "\"");
        psi.CreateNoWindow = true; psi.UseShellExecute = false;
        try { Process.Start(psi); } catch { }
        if (!quiet) MessageBox.Show("LEET se desinstaló.", "LEET", MessageBoxButtons.OK, MessageBoxIcon.Information);
    }
}

#if INSTALLER
// ======================================================================================== instalador
static class Installer
{
    public static void Main(string[] args)
    {
        bool desktop = Array.IndexOf(args, "--desktop") >= 0;
        if (Array.IndexOf(args, "--simulate") >= 0)
        {
            string rep = Simulate(desktop, Array.IndexOf(args, "--no-default") < 0);
            int ri = Array.IndexOf(args, "--report");
            if (ri >= 0 && args.Length > ri + 1) File.WriteAllText(args[ri + 1], rep, new System.Text.UTF8Encoding(true));
            else MessageBox.Show(rep, "Simulación de instalación");
            return;
        }
        if (Array.IndexOf(args, "--silent") >= 0)
        {
            string err = Install("editor.pkg", true, false, desktop, null);
            if (err == null && Array.IndexOf(args, "--no-player") < 0) err = Install("player.pkg", false, true, false, null);
            if (err != null) { Console.Error.WriteLine(err); Environment.Exit(1); }
            return;
        }
        if (Array.IndexOf(args, "--uninstall") >= 0) { Program.Uninstall(Array.IndexOf(args, "--quiet") >= 0); return; }
        Application.EnableVisualStyles();
        // --update: lo usa LEET para actualizarse solo (ventanita de progreso, sin preguntas) y --relaunch lo reabre
        if (Array.IndexOf(args, "--update") >= 0)
        {
            var up = new Updater();
            Application.Run(up);
            if (up.Succeeded && Array.IndexOf(args, "--relaunch") >= 0) Program.Launch(Program.InstallDir, "", false);
            return;
        }
        var form = new Wizard();
        int at = Array.IndexOf(args, "--at");
        if (at >= 0 && args.Length > at + 2) { form.StartPosition = FormStartPosition.Manual; form.Location = new Point(int.Parse(args[at + 1]), int.Parse(args[at + 2])); }
        int page = Array.IndexOf(args, "--page");
        if (page >= 0 && args.Length > page + 1) form.Shown += delegate { form.ShowPage(int.Parse(args[page + 1])); };
        Application.Run(form);
    }

    static Stream Res(string name) { return Assembly.GetExecutingAssembly().GetManifestResourceStream(name); }

    // descomprime un paquete en una carpeta temporal y lo instala; devuelve el error o null
    public static string Install(string pkg, bool editor, bool player, bool desktop, Action<int> progress)
    {
        string tmp = Path.Combine(Path.GetTempPath(), "LEET_instalar_" + Guid.NewGuid().ToString("N").Substring(0, 8));
        try
        {
            if (progress != null) progress(5);
            List<KeyValuePair<string, byte[]>> files;
            using (var s = Res(pkg)) files = LeetPkg.Read(s);          // descomprime y verifica cada archivo
            if (progress != null) progress(55);
            Directory.CreateDirectory(tmp);
            int i = 0;
            foreach (var f in files) { File.WriteAllBytes(Path.Combine(tmp, f.Key), f.Value); i++; if (progress != null) progress(55 + 30 * i / files.Count); }
            files = null; GC.Collect();
            string err = Program.InstallFrom(tmp, editor, player, desktop);
            if (progress != null) progress(100);
            return err;
        }
        catch (Exception ex) { return ex.Message; }
        finally { try { Directory.Delete(tmp, true); } catch { } }
    }

    public static Image LogoFromPackage()
    {
        try
        {
            using (var s = Res("logo.png")) { var ms = new MemoryStream(); s.CopyTo(ms); ms.Position = 0; return Image.FromStream(ms); }
        }
        catch { return null; }
    }

    // ------------------------------------------------ simulación (no cambia nada)
    [DllImport("winmm.dll")] static extern int waveOutGetNumDevs();
    [DllImport("winmm.dll")] static extern int waveInGetNumDevs();

    public static string Simulate(bool desktop, bool setDefault)
    {
        var sb = new System.Text.StringBuilder();
        int problems = 0, warnings = 0;
        Action<string> ok = delegate (string m) { sb.AppendLine("  [OK]    " + m); };
        Action<string> warn = delegate (string m) { warnings++; sb.AppendLine("  [AVISO] " + m); };
        Action<string> bad = delegate (string m) { problems++; sb.AppendLine("  [ERROR] " + m); };
        sb.AppendLine("SIMULACIÓN DE INSTALACIÓN DE LEET " + Program.Version + "  (no se instaló ni se cambió nada)");
        sb.AppendLine("PC: " + Environment.MachineName + "   usuario: " + Environment.UserName + "   " + DateTime.Now.ToString("yyyy-MM-dd HH:mm"));
        sb.AppendLine();
        sb.AppendLine("1) REQUISITOS");
        try
        {
            using (var k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion"))
            {
                string name = (k.GetValue("ProductName") ?? "").ToString(), build = (k.GetValue("CurrentBuild") ?? "").ToString();
                int b; int.TryParse(build, out b);
                if (b >= 22000 && name.Contains("Windows 10")) name = name.Replace("Windows 10", "Windows 11");
                if (b >= 17763) ok("Windows: " + name + " (compilación " + build + ")"); else bad("Windows demasiado viejo (" + build + "); hace falta Windows 10 1809 o más nuevo");
            }
        }
        catch { warn("No se pudo leer la versión de Windows"); }
        try
        {
            using (var k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full"))
            {
                int rel = k == null ? 0 : (int)k.GetValue("Release", 0);
                if (rel >= 461808) ok(".NET Framework 4.7.2 o más nuevo (release " + rel + ")"); else if (rel > 0) warn(".NET Framework viejo (release " + rel + ")"); else bad("No está .NET Framework 4");
            }
        }
        catch { warn("No se pudo comprobar .NET Framework"); }
        string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
        if (File.Exists(ps)) ok("Windows PowerShell 5.1 presente"); else bad("No se encontró Windows PowerShell");
        if (Environment.Is64BitOperatingSystem) ok("Sistema de 64 bits"); else bad("Hace falta Windows de 64 bits");
        try
        {
            int outs = waveOutGetNumDevs(), ins = waveInGetNumDevs();
            if (outs > 0) ok("Salida de audio: " + outs + " dispositivo(s)"); else warn("No hay salida de audio: los videos se verán sin sonido");
            if (ins > 0) ok("Micrófono: " + ins + " dispositivo(s) (para grabar voz)"); else warn("No se detectó micrófono: la grabación de voz no va a funcionar");
        }
        catch { warn("No se pudo revisar el audio"); }

        sb.AppendLine();
        sb.AppendLine("2) PAQUETES (se descomprimen y se verifica cada archivo)");
        long total = 0; int count = 0; string ffTmp = null;
        foreach (var pkg in new[] { "editor.pkg", "player.pkg" })
        {
            try
            {
                List<KeyValuePair<string, byte[]>> files;
                using (var s = Res(pkg)) files = LeetPkg.Read(s);
                long sz = 0; foreach (var f in files) { sz += f.Value.Length; if (f.Key.Equals("ffmpeg.exe", StringComparison.OrdinalIgnoreCase)) { ffTmp = Path.Combine(Path.GetTempPath(), "LEET_sim_ffmpeg_" + Guid.NewGuid().ToString("N").Substring(0, 6) + ".exe"); File.WriteAllBytes(ffTmp, f.Value); } }
                total += sz; count += files.Count;
                ok((pkg == "editor.pkg" ? "Editor" : "LEET Player") + ": " + files.Count + " archivo(s), " + (sz / 1048576.0).ToString("0.0") + " MB, todos sin daños (CRC32)");
                files = null; GC.Collect();
            }
            catch (Exception ex) { bad("Paquete " + pkg + ": " + ex.Message); }
        }
        if (ffTmp != null)
        {
            try
            {
                var psi = new ProcessStartInfo(ffTmp, "-hide_banner -version"); psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.RedirectStandardOutput = true;
                using (var p = Process.Start(psi))
                {
                    string first = p.StandardOutput.ReadLine() ?? ""; p.WaitForExit(10000);
                    if (p.ExitCode == 0) ok("FFmpeg funciona en esta PC (" + first.Replace("ffmpeg version ", "").Split(' ')[0] + ")"); else bad("FFmpeg no arrancó (código " + p.ExitCode + ")");
                }
            }
            catch (Exception ex) { bad("FFmpeg no arrancó: " + ex.Message); }
            finally { try { File.Delete(ffTmp); } catch { } }
        }

        sb.AppendLine();
        sb.AppendLine("3) LUGAR DE INSTALACIÓN");
        string dir = Program.InstallDir;
        try
        {
            string parent = Path.GetDirectoryName(dir);
            Directory.CreateDirectory(parent);
            string probe = Path.Combine(parent, "leet_sim_" + Guid.NewGuid().ToString("N").Substring(0, 6) + ".tmp");
            File.WriteAllText(probe, "x"); File.Delete(probe);
            ok("Se puede escribir en " + parent + " (sin administrador)");
        }
        catch (Exception ex) { bad("No se puede escribir en la carpeta de instalación: " + ex.Message); }
        try
        {
            var drive = new DriveInfo(Path.GetPathRoot(dir)); long freeMb = drive.AvailableFreeSpace / 1048576, need = total / 1048576 + 300;
            if (freeMb > need) ok("Espacio libre en " + drive.Name + ": " + freeMb.ToString("N0") + " MB (necesita ~" + need + " MB durante la instalación)"); else bad("Poco espacio en " + drive.Name + ": " + freeMb + " MB");
        }
        catch { warn("No se pudo medir el espacio libre"); }
        if (File.Exists(Path.Combine(dir, "LEET.ps1"))) ok("Ya hay una instalación en " + dir + ": se actualizaría"); else ok("Instalación nueva en " + dir);
        int running = 0;
        foreach (var p in Process.GetProcessesByName("powershell")) try { if (p.MainWindowTitle == "LEET" || p.MainWindowTitle.EndsWith("LEET Player")) running++; } catch { }
        if (running > 0) warn("LEET está abierto: conviene cerrarlo antes de instalar"); else ok("LEET no está abierto");

        sb.AppendLine();
        sb.AppendLine("4) REPRODUCTOR PREDETERMINADO");
        if (!setDefault) ok("No se pidió cambiar el reproductor predeterminado");
        else if (Program.DefaultAppLocked()) warn("Windows tiene BLOQUEADO cambiar la app de los videos para tu usuario (permiso «Denegar»). LEET Player quedará en «Abrir con», pero no como predeterminado hasta quitar ese bloqueo.");
        else ok("Se podrá elegir LEET Player como predeterminado (Windows pide confirmarlo)");

        sb.AppendLine();
        sb.AppendLine("5) LO QUE HARÍA LA INSTALACIÓN");
        sb.AppendLine("   Paso 1 · LEET (editor)");
        sb.AppendLine("          - Copiar el editor, el motor y FFmpeg a " + dir);
        sb.AppendLine("          - Menú Inicio: «LEET»" + (desktop ? " y acceso en el escritorio" : ""));
        sb.AppendLine("          - «Abrir con» → LEET (editor) para " + string.Join(", ", Program.VideoExts));
        sb.AppendLine("          - Entrada en Configuración > Aplicaciones para desinstalar");
        sb.AppendLine("   Paso 2 · LEET Player (opcional)");
        sb.AppendLine("          - Agregar el reproductor y su acceso «LEET Player» en el menú Inicio");
        sb.AppendLine("          - «Abrir con» → LEET Player para los mismos formatos");
        if (setDefault) sb.AppendLine("          - Abrir la pantalla de Windows para elegirlo como predeterminado");
        sb.AppendLine("   Total instalado: " + count + " archivos, " + (total / 1048576.0).ToString("0.0") + " MB");
        sb.AppendLine();
        sb.AppendLine(problems == 0 ? (warnings == 0 ? "RESULTADO: todo listo, la instalación funcionaría sin problemas." : "RESULTADO: se puede instalar (" + warnings + " aviso/s arriba).")
                                    : "RESULTADO: hay " + problems + " problema(s) que impedirían instalar.");
        return sb.ToString();
    }

    // ------------------------------------------------ actualización automática (la pide LEET)
    // Espera a que se cierren las ventanas de LEET, actualiza el editor y, si estaba, LEET Player.
    sealed class Updater : Form
    {
        public bool Succeeded;
        readonly ProgressBar bar; readonly Label lbl;

        public Updater()
        {
            FormBorderStyle = FormBorderStyle.None; StartPosition = FormStartPosition.CenterScreen; ShowInTaskbar = true;
            Text = "Actualizando LEET"; ClientSize = new Size(380, 120); BackColor = Color.FromArgb(17, 18, 22);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
            var logo = new PictureBox(); logo.SizeMode = PictureBoxSizeMode.Zoom; logo.SetBounds(20, 18, 110, 32); logo.Image = LogoFromPackage(); Controls.Add(logo);
            lbl = new Label(); lbl.ForeColor = Color.FromArgb(236, 236, 241); lbl.Font = new Font("Segoe UI", 10f); lbl.SetBounds(20, 62, 340, 22);
            string cur = Program.InstalledVersion();
            lbl.Text = "Actualizando LEET" + (cur != null && cur != "?" ? " de " + cur : "") + " a " + Program.Version + "…";
            Controls.Add(lbl);
            bar = new ProgressBar(); bar.SetBounds(20, 92, 340, 8); bar.Style = ProgressBarStyle.Continuous; Controls.Add(bar);
            Shown += delegate {
                var th = new Thread(Work); th.IsBackground = true; th.Start();
            };
        }

        void Say(string t, int pct) { BeginInvoke(new Action(delegate { lbl.Text = t; bar.Value = Math.Max(0, Math.Min(100, pct)); })); }

        void Work()
        {
            // 1) esperar a que LEET se cierre (si alguna ventana sigue abierta a los 15 s, se cierra)
            var until = DateTime.UtcNow.AddSeconds(15);
            while (true)
            {
                var open = new List<Process>();
                foreach (var p in Process.GetProcessesByName("powershell"))
                    try { if (p.MainWindowTitle == "LEET" || p.MainWindowTitle.EndsWith("LEET Player")) open.Add(p); } catch { }
                if (open.Count == 0) break;
                if (DateTime.UtcNow > until) { foreach (var p in open) try { p.Kill(); p.WaitForExit(3000); } catch { } break; }
                Say("Esperando que se cierre LEET…", 2);
                Thread.Sleep(300);
            }
            Thread.Sleep(500);
            bool hadPlayer = Program.PlayerInstalled();
            string err = Install("editor.pkg", true, false, false, delegate (int pct) { Say("Actualizando el editor…", pct * (hadPlayer ? 80 : 100) / 100); });
            if (err == null && hadPlayer)
                err = Install("player.pkg", false, true, false, delegate (int pct) { Say("Actualizando LEET Player…", 80 + pct / 5); });
            BeginInvoke(new Action(delegate {
                if (err != null)
                {
                    MessageBox.Show(this, "No se pudo actualizar LEET:\n\n" + err + "\n\nPrueba abrir «Instalar LEET.exe» a mano.", "LEET", MessageBoxButtons.OK, MessageBoxIcon.Error);
                    Close(); return;
                }
                Succeeded = true; bar.Value = 100; lbl.Text = "¡Listo! LEET " + Program.Version;
                var t = new System.Windows.Forms.Timer(); t.Interval = 700; t.Tick += delegate { t.Stop(); Close(); }; t.Start();
            }));
        }
    }

    // ------------------------------------------------ ventana: paso 1 editor → paso 2 reproductor → listo
    sealed class Wizard : Form
    {
        static readonly Color Bg = Color.FromArgb(17, 18, 22), Card = Color.FromArgb(26, 28, 33), Text1 = Color.FromArgb(236, 236, 241),
                              Muted = Color.FromArgb(139, 142, 153), Orange = Color.FromArgb(255, 138, 31), Green = Color.FromArgb(54, 224, 122), Red = Color.FromArgb(255, 107, 116);
        readonly Panel[] pages = new Panel[3];
        readonly ProgressBar bar;
        readonly Label status, stepLbl;
        CheckBox chkDesktop, chkDefault;
        Button btnEditor, btnSim, btnPlayer, btnSkip;
        bool playerInstalled, updating, hadPlayer;
        string installedVer;

        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            try { int on = 1; DwmSetWindowAttribute(Handle, 20, ref on, 4); int col = 0x00161211; DwmSetWindowAttribute(Handle, 35, ref col, 4); } catch { }
        }

        public Wizard()
        {
            Text = "Instalar LEET"; FormBorderStyle = FormBorderStyle.FixedSingle; MaximizeBox = false; StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(540, 420); BackColor = Bg; ForeColor = Text1; Font = new Font("Segoe UI", 10f);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            var logo = new PictureBox(); logo.SizeMode = PictureBoxSizeMode.Zoom; logo.SetBounds(28, 24, 140, 40); logo.Image = LogoFromPackage(); Controls.Add(logo);
            stepLbl = new Label(); stepLbl.ForeColor = Muted; stepLbl.AutoSize = true; stepLbl.Location = new Point(184, 36); Controls.Add(stepLbl);

            // --- página 1: editor (o actualización, si ya está instalado)
            installedVer = Program.InstalledVersion();
            updating = installedVer != null;
            hadPlayer = Program.PlayerInstalled();
            var p1 = NewPage();
            if (updating)
            {
                AddTitle(p1, "Actualizar LEET");
                AddText(p1, "Ya tienes LEET " + installedVer + " instalado. Esto lo actualiza a la versión " + Program.Version +
                    (hadPlayer ? " (el editor y LEET Player)." : ".") + " Tus clips y lo que exportaste no se tocan.", 34, 64);
                AddText(p1, "Si LEET está abierto, ciérralo antes de actualizar.", 104, 22).ForeColor = Muted;
            }
            else
            {
                AddTitle(p1, "Paso 1 · LEET (editor)");
                AddText(p1, "Recorta clips sin perder calidad, quita o cambia el audio, graba tu voz y dibuja sobre el video. Abre cualquier grabación (MP4, MKV, MOV, HEVC, AV1…) fluida hasta 1080p 120 FPS.", 34, 64);
                AddText(p1, "Se instala solo para tu usuario, sin pedir administrador.", 104, 22).ForeColor = Muted;
            }
            chkDesktop = AddCheck(p1, "Crear acceso directo en el escritorio", 140, false);
            btnSim = AddButton(p1, "Probar sin instalar", 0, false); btnSim.Width = 170;
            btnSim.Click += delegate { RunSimulation(); };
            btnEditor = AddButton(p1, updating ? "Actualizar" : "Instalar editor", 344, true);
            btnEditor.Click += delegate { InstallEditor(); };

            // --- página 2: reproductor
            var p2 = NewPage();
            AddTitle(p2, "Paso 2 · LEET Player");
            AddText(p2, "El editor ya está instalado. ¿Quieres también LEET Player? Es un reproductor liviano para ver tus clips fluidos y en calidad completa (hasta 4K / 120 FPS), con pantalla completa, volumen y atajos.", 34, 64);
            chkDefault = AddCheck(p2, "Usar LEET Player como reproductor de videos predeterminado", 112, true);
            var note = AddText(p2, Program.DefaultAppLocked()
                ? "Aviso: en esta PC Windows tiene bloqueado cambiar la app de los videos. LEET Player quedará en «Abrir con», pero no como predeterminado."
                : "Windows te va a pedir confirmarlo en su pantalla: solo toca «Establecer predeterminado».", 142, 40);
            note.ForeColor = Muted; note.Font = new Font("Segoe UI", 8.5f); note.Left = 22; note.Width = 460;
            btnSkip = AddButton(p2, "Omitir", 0, false);
            btnSkip.Click += delegate { Done(); };
            btnPlayer = AddButton(p2, "Instalar reproductor", 314, true); btnPlayer.Width = 170;
            btnPlayer.Click += delegate { InstallPlayer(); };

            // --- página 3: listo
            var p3 = NewPage();
            AddTitle(p3, "¡Listo!");
            var doneTxt = AddText(p3, "", 34, 80); doneTxt.Name = "doneTxt";
            var bEd = AddButton(p3, "Abrir LEET", 0, false); bEd.Click += delegate { Program.Launch(Program.InstallDir, "", false); Close(); };
            var bPl = AddButton(p3, "Abrir LEET Player", 154, false); bPl.Width = 170; bPl.Name = "btnOpenPlayer";
            bPl.Click += delegate { Program.Launch(Program.InstallDir, "", true); Close(); };
            var bClose = AddButton(p3, "Cerrar", 344, true); bClose.Click += delegate { Close(); };

            bar = new ProgressBar(); bar.SetBounds(28, 318, 484, 8); bar.Style = ProgressBarStyle.Continuous; Controls.Add(bar);
            status = new Label(); status.ForeColor = Muted; status.SetBounds(28, 332, 484, 22); Controls.Add(status);
            bar.BringToFront(); status.BringToFront();   // por encima de las páginas
            ShowPage(0);
        }

        Panel NewPage()
        {
            var p = new Panel(); p.SetBounds(28, 84, 484, 318); p.BackColor = Bg; Controls.Add(p);
            pages[Array.IndexOf(pages, null)] = p; return p;
        }
        void AddTitle(Panel p, string t) { var l = new Label(); l.Text = t; l.Font = new Font("Segoe UI Semibold", 13f); l.ForeColor = Text1; l.AutoSize = true; l.Location = new Point(0, 0); p.Controls.Add(l); }
        Label AddText(Panel p, string t, int y, int h) { var l = new Label(); l.Text = t; l.ForeColor = Text1; l.SetBounds(0, y, 484, h); p.Controls.Add(l); return l; }
        CheckBox AddCheck(Panel p, string t, int y, bool on) { var c = new CheckBox(); c.Text = t; c.Checked = on; c.ForeColor = Text1; c.FlatStyle = FlatStyle.Flat; c.SetBounds(0, y, 484, 26); c.Cursor = Cursors.Hand; p.Controls.Add(c); return c; }
        Button AddButton(Panel p, string t, int x, bool accent)
        {
            var b = new Button(); b.Text = t; b.SetBounds(x, 278, 140, 38); b.FlatStyle = FlatStyle.Flat; b.Cursor = Cursors.Hand;
            b.FlatAppearance.BorderSize = 0; b.Font = new Font("Segoe UI Semibold", 10f);
            b.BackColor = accent ? Orange : Card; b.ForeColor = accent ? Color.FromArgb(20, 21, 25) : Text1;
            p.Controls.Add(b); return b;
        }

        public void ShowPage(int i)
        {
            for (int k = 0; k < pages.Length; k++) pages[k].Visible = k == i;
            stepLbl.Text = updating ? (i < 2 ? "Actualización de " + installedVer + " a " + Program.Version : "Actualización terminada")
                         : i == 0 ? "Instalación · paso 1 de 2" : i == 1 ? "Instalación · paso 2 de 2" : "Instalación terminada";
            bar.Visible = status.Visible = i < 2;
            if (i == 2)
            {
                var t = (Label)pages[2].Controls.Find("doneTxt", false)[0];
                if (updating) t.Text = "LEET quedó actualizado a la versión " + Program.Version + (playerInstalled ? " (editor y LEET Player)." : ".") + "\n\nLo abres como siempre desde el menú Inicio.";
                else t.Text = playerInstalled
                    ? "Quedaron instalados LEET (editor) y LEET Player. Los encuentras en el menú Inicio, y en «Abrir con» de tus videos.\n\nPara desinstalarlos: Configuración > Aplicaciones > LEET."
                    : "Quedó instalado LEET (editor). Lo encuentras en el menú Inicio.\n\nSi después quieres LEET Player, vuelve a abrir este instalador.";
                pages[2].Controls.Find("btnOpenPlayer", false)[0].Visible = playerInstalled;
            }
        }

        void SetBusy(bool busy, string text) { status.ForeColor = Muted; status.Text = text; UseWaitCursor = busy; }

        void RunSimulation()
        {
            bool d = chkDesktop.Checked;
            btnSim.Enabled = btnEditor.Enabled = false; SetBusy(true, "Revisando tu PC (no se instala nada)…");
            var t = new Thread(delegate () {
                string r = Simulate(d, true);
                BeginInvoke(new Action(delegate { SetBusy(false, ""); btnSim.Enabled = btnEditor.Enabled = true; ShowReport(r); }));
            });
            t.IsBackground = true; t.Start();
        }

        void InstallEditor()
        {
            bool d = chkDesktop.Checked;
            btnSim.Enabled = btnEditor.Enabled = chkDesktop.Enabled = false; SetBusy(true, "Instalando el editor…");
            Run("editor.pkg", true, false, d, delegate (string err) {
                if (err != null) { Fail(err); btnSim.Enabled = btnEditor.Enabled = chkDesktop.Enabled = true; btnEditor.Text = "Reintentar"; return; }
                if (updating && hadPlayer)
                {
                    // actualización: LEET Player ya estaba, se actualiza también sin preguntar
                    SetBusy(true, "Actualizando LEET Player…");
                    Run("player.pkg", false, true, false, delegate (string err2) {
                        if (err2 != null) { Fail(err2); btnEditor.Enabled = true; btnEditor.Text = "Reintentar"; return; }
                        playerInstalled = true; Done();
                    });
                    return;
                }
                bar.Value = 0; status.Text = ""; ShowPage(1);
            });
        }

        void InstallPlayer()
        {
            bool def = chkDefault.Checked;
            btnPlayer.Enabled = btnSkip.Enabled = chkDefault.Enabled = false; SetBusy(true, "Instalando LEET Player…");
            Run("player.pkg", false, true, false, delegate (string err) {
                if (err != null) { Fail(err); btnPlayer.Enabled = btnSkip.Enabled = chkDefault.Enabled = true; btnPlayer.Text = "Reintentar"; return; }
                playerInstalled = true;
                if (def) Program.OpenDefaultAppsSettings();
                Done();
            });
        }

        void Done() { ShowPage(2); }

        void Fail(string err) { UseWaitCursor = false; bar.Value = 0; status.ForeColor = Red; status.Text = "No se pudo instalar: " + err; }

        void Run(string pkg, bool editor, bool player, bool desktop, Action<string> after)
        {
            var th = new Thread(delegate () {
                string err = Install(pkg, editor, player, desktop, delegate (int pct) { BeginInvoke(new Action(delegate { bar.Value = Math.Max(0, Math.Min(100, pct)); })); });
                BeginInvoke(new Action(delegate { UseWaitCursor = false; if (err == null) { status.ForeColor = Green; } after(err); }));
            });
            th.IsBackground = true; th.Start();
        }

        void ShowReport(string text)
        {
            var f = new Form();
            f.Text = "Simulación de instalación"; f.StartPosition = FormStartPosition.CenterParent;
            f.ClientSize = new Size(740, 540); f.BackColor = Bg; f.ForeColor = Text1; f.Icon = Icon;
            var tb = new TextBox(); tb.Multiline = true; tb.ReadOnly = true; tb.ScrollBars = ScrollBars.Vertical;
            tb.Font = new Font("Consolas", 9.5f); tb.BackColor = Card; tb.ForeColor = Text1; tb.BorderStyle = BorderStyle.None;
            tb.SetBounds(16, 16, 708, 460); tb.Text = text.Replace("\r\n", "\n").Replace("\n", "\r\n"); f.Controls.Add(tb);
            var close = new Button(); close.Text = "Cerrar"; close.SetBounds(604, 490, 120, 34); close.FlatStyle = FlatStyle.Flat;
            close.FlatAppearance.BorderSize = 0; close.BackColor = Orange; close.ForeColor = Color.FromArgb(20, 21, 25);
            close.Click += delegate { f.Close(); }; f.Controls.Add(close);
            f.ShowDialog(this);
        }
    }
}
#endif

// Pantalla de carga de LEET: una tarjeta oscura con esquinas redondeadas, sombra, el logo, el nombre y una barra
// naranja animada mientras se abre el editor (o LEET Player). Aparece y se va con un fundido.
public sealed class SplashForm : Form
{
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
    readonly Image logo;
    readonly bool player;
    readonly System.Windows.Forms.Timer anim = new System.Windows.Forms.Timer();
    readonly Stopwatch clock = Stopwatch.StartNew();
    bool closing;

    public SplashForm(string dir, bool player)
    {
        this.player = player;
        string p = Path.Combine(dir, "leet.png");
        if (File.Exists(p)) { try { using (var fs = new FileStream(p, FileMode.Open, FileAccess.Read)) logo = Image.FromStream(fs); } catch { } }
        FormBorderStyle = FormBorderStyle.None; StartPosition = FormStartPosition.CenterScreen;
        ShowInTaskbar = false; TopMost = false; ClientSize = new Size(420, 236);
        BackColor = Color.FromArgb(22, 24, 29);
        DoubleBuffered = true; Opacity = 0;
        Text = player ? "LEET Player" : "LEET";
        anim.Interval = 16;
        anim.Tick += delegate {
            if (closing) { Opacity = Math.Max(0, Opacity - 0.12); if (Opacity <= 0.01) { anim.Stop(); Close(); return; } }
            else if (Opacity < 1) Opacity = Math.Min(1, Opacity + 0.12);
            Invalidate(new Rectangle(0, 170, ClientSize.Width, 40));
        };
        Shown += delegate { anim.Start(); };
    }

    protected override CreateParams CreateParams
    {
        get { var cp = base.CreateParams; cp.ClassStyle |= 0x20000; /* CS_DROPSHADOW */ return cp; }
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        try { int round = 2; DwmSetWindowAttribute(Handle, 33, ref round, 4); } catch { }   // esquinas redondeadas (Windows 11)
        try { int dark = 1; DwmSetWindowAttribute(Handle, 20, ref dark, 4); } catch { }
    }

    public void FadeOutAndClose() { closing = true; if (!anim.Enabled) Close(); }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
        g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
        int w = ClientSize.Width, h = ClientSize.Height;

        // fondo con un brillo naranja muy suave arriba y borde fino
        using (var bg = new System.Drawing.Drawing2D.LinearGradientBrush(new Rectangle(0, 0, w, h), Color.FromArgb(30, 27, 24), Color.FromArgb(19, 20, 24), 90f))
            g.FillRectangle(bg, 0, 0, w, h);
        using (var pen = new Pen(Color.FromArgb(46, 49, 58))) g.DrawRectangle(pen, 0, 0, w - 1, h - 1);

        // logo cuadrado con un halo
        var lr = new Rectangle(36, 46, 96, 96);
        using (var gp = new System.Drawing.Drawing2D.GraphicsPath())
        {
            gp.AddEllipse(lr.X - 40, lr.Y - 40, lr.Width + 80, lr.Height + 80);
            using (var glow = new System.Drawing.Drawing2D.PathGradientBrush(gp))
            {
                glow.CenterColor = Color.FromArgb(70, 255, 138, 31);
                glow.SurroundColors = new[] { Color.FromArgb(0, 255, 138, 31) };
                g.FillPath(glow, gp);
            }
        }
        if (logo != null) g.DrawImage(logo, lr);

        // nombre y descripción
        using (var fTitle = new Font("Bahnschrift", 30f, FontStyle.Bold, GraphicsUnit.Pixel))
        using (var fSub = new Font("Segoe UI", 13f, FontStyle.Regular, GraphicsUnit.Pixel))
        using (var fVer = new Font("Segoe UI", 11f, FontStyle.Regular, GraphicsUnit.Pixel))
        using (var orange = new System.Drawing.Drawing2D.LinearGradientBrush(new Rectangle(156, 58, 200, 40), Color.FromArgb(255, 210, 74), Color.FromArgb(255, 122, 26), 0f))
        using (var gray = new SolidBrush(Color.FromArgb(139, 142, 153)))
        using (var dim = new SolidBrush(Color.FromArgb(95, 98, 108)))
        {
            g.DrawString(player ? "LEET Player" : "LEET", fTitle, orange, 154, 60);
            g.DrawString(player ? "reproductor de video" : "recortador de clips", fSub, gray, 157, 100);
            g.DrawString("v" + Program.Version, fVer, dim, 157, 122);
            string msg = player ? "Abriendo el video…" : "Abriendo LEET…";
            g.DrawString(msg, fSub, gray, 36, 172);
        }

        // barra de carga: un tramo naranja que va y viene
        var track = new Rectangle(36, 198, w - 72, 4);
        using (var tb = new SolidBrush(Color.FromArgb(38, 41, 49))) FillRound(g, tb, track, 2);
        double t = clock.Elapsed.TotalSeconds;
        double ph = (t % 1.4) / 1.4;                               // 0..1
        double ease = 0.5 - 0.5 * Math.Cos(ph * Math.PI * 2);      // va y vuelve suave
        int seg = track.Width / 3;
        int x = track.X + (int)((track.Width - seg) * ease);
        var bar = new Rectangle(x, track.Y, seg, track.Height);
        using (var ob = new System.Drawing.Drawing2D.LinearGradientBrush(bar, Color.FromArgb(255, 179, 71), Color.FromArgb(255, 122, 26), 0f)) FillRound(g, ob, bar, 2);
    }

    static void FillRound(Graphics g, Brush b, Rectangle r, int rad)
    {
        using (var path = new System.Drawing.Drawing2D.GraphicsPath())
        {
            int d = rad * 2;
            path.AddArc(r.X, r.Y, d, d, 180, 90); path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90); path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            path.CloseFigure(); g.FillPath(b, path);
        }
    }

    protected override void Dispose(bool disposing) { if (disposing) { anim.Dispose(); if (logo != null) logo.Dispose(); } base.Dispose(disposing); }
}