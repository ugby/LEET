using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

// Paquete del instalador: archivos juntos en un bloque, con CRC32 por archivo, comprimido con LZMS
// (API de compresión de Windows, cabinet.dll). Formato del recurso:
//   "LEETPKG1" | int64 tamaño sin comprimir | int64 tamaño comprimido | datos LZMS
//   bloque: int32 cantidad | por archivo: int32 largo nombre | nombre UTF-8 | int64 tamaño | uint32 crc | datos
public static class LeetPkg
{
    const uint LZMS = 5;
    [DllImport("cabinet.dll", SetLastError = true)] static extern bool CreateCompressor(uint alg, IntPtr r, out IntPtr h);
    [DllImport("cabinet.dll", SetLastError = true)] static extern bool Compress(IntPtr h, byte[] s, UIntPtr ss, byte[] d, UIntPtr ds, out UIntPtr n);
    [DllImport("cabinet.dll")] static extern bool CloseCompressor(IntPtr h);
    [DllImport("cabinet.dll", SetLastError = true)] static extern bool CreateDecompressor(uint alg, IntPtr r, out IntPtr h);
    [DllImport("cabinet.dll", SetLastError = true)] static extern bool Decompress(IntPtr h, byte[] s, UIntPtr ss, byte[] d, UIntPtr ds, out UIntPtr n);
    [DllImport("cabinet.dll")] static extern bool CloseDecompressor(IntPtr h);

    static readonly uint[] crcTable = MakeTable();
    static uint[] MakeTable()
    {
        var t = new uint[256];
        for (uint i = 0; i < 256; i++) { uint c = i; for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1; t[i] = c; }
        return t;
    }
    public static uint Crc32(byte[] b, int off, int len)
    {
        uint c = 0xFFFFFFFFu;
        for (int i = off; i < off + len; i++) c = crcTable[(c ^ b[i]) & 0xFF] ^ (c >> 8);
        return c ^ 0xFFFFFFFFu;
    }

    // ---- armar (se usa al compilar el instalador)
    public static void Build(string[] files, string outPath)
    {
        var ms = new MemoryStream();
        var w = new BinaryWriter(ms);
        w.Write(files.Length);
        foreach (var f in files)
        {
            byte[] data = File.ReadAllBytes(f);
            byte[] name = Encoding.UTF8.GetBytes(Path.GetFileName(f));
            w.Write(name.Length); w.Write(name); w.Write((long)data.Length); w.Write(Crc32(data, 0, data.Length)); w.Write(data);
        }
        w.Flush();
        byte[] raw = ms.ToArray();
        IntPtr h;
        if (!CreateCompressor(LZMS, IntPtr.Zero, out h)) throw new Exception("CreateCompressor " + Marshal.GetLastWin32Error());
        byte[] dst = new byte[raw.Length + raw.Length / 8 + 65536];
        UIntPtr n;
        try { if (!Compress(h, raw, (UIntPtr)raw.Length, dst, (UIntPtr)dst.Length, out n)) throw new Exception("Compress " + Marshal.GetLastWin32Error()); }
        finally { CloseCompressor(h); }
        using (var o = File.Create(outPath))
        {
            var ow = new BinaryWriter(o);
            ow.Write(Encoding.ASCII.GetBytes("LEETPKG1")); ow.Write((long)raw.Length); ow.Write((long)n); ow.Write(dst, 0, (int)n);
        }
    }

    // ---- abrir (en el instalador): devuelve nombre -> contenido, verificando el CRC de cada archivo
    public static List<KeyValuePair<string, byte[]>> Read(Stream s)
    {
        var r = new BinaryReader(s);
        if (Encoding.ASCII.GetString(r.ReadBytes(8)) != "LEETPKG1") throw new Exception("paquete no válido");
        long rawLen = r.ReadInt64(), packLen = r.ReadInt64();
        byte[] packed = r.ReadBytes((int)packLen);
        if (packed.Length != packLen) throw new Exception("paquete incompleto");
        byte[] raw = new byte[rawLen];
        IntPtr h;
        if (!CreateDecompressor(LZMS, IntPtr.Zero, out h)) throw new Exception("CreateDecompressor " + Marshal.GetLastWin32Error());
        UIntPtr n;
        try { if (!Decompress(h, packed, (UIntPtr)packed.Length, raw, (UIntPtr)raw.Length, out n) || (long)n != rawLen) throw new Exception("el paquete está dañado (no se pudo descomprimir)"); }
        finally { CloseDecompressor(h); }
        var list = new List<KeyValuePair<string, byte[]>>();
        var br = new BinaryReader(new MemoryStream(raw));
        int count = br.ReadInt32();
        for (int i = 0; i < count; i++)
        {
            string name = Encoding.UTF8.GetString(br.ReadBytes(br.ReadInt32()));
            long len = br.ReadInt64(); uint crc = br.ReadUInt32();
            byte[] data = br.ReadBytes((int)len);
            if (Crc32(data, 0, data.Length) != crc) throw new Exception("el archivo " + name + " del paquete está dañado");
            list.Add(new KeyValuePair<string, byte[]>(name, data));
        }
        return list;
    }
}
