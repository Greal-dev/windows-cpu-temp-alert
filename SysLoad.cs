using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

// Lecture CPU / GPU / RAM en % via PDH (noms de compteurs anglais, indépendants de la langue de Windows).
public static class SysLoad {
  [DllImport("pdh.dll", CharSet = CharSet.Unicode)] static extern uint PdhOpenQuery(string src, IntPtr user, out IntPtr q);
  [DllImport("pdh.dll", CharSet = CharSet.Unicode)] static extern uint PdhAddEnglishCounter(IntPtr q, string path, IntPtr user, out IntPtr c);
  [DllImport("pdh.dll")] static extern uint PdhCollectQueryData(IntPtr q);
  [DllImport("pdh.dll")] static extern uint PdhGetFormattedCounterValue(IntPtr c, uint fmt, IntPtr type, out FmtValue v);
  [DllImport("pdh.dll", CharSet = CharSet.Unicode)] static extern uint PdhGetFormattedCounterArray(IntPtr c, uint fmt, ref uint size, out uint count, IntPtr buf);
  [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx(ref MemStatus m);

  [StructLayout(LayoutKind.Explicit)] struct FmtValue { [FieldOffset(0)] public uint Status; [FieldOffset(8)] public double Value; }
  [StructLayout(LayoutKind.Sequential)] struct MemStatus {
    public uint Length; public uint Load; public ulong TotalPhys, AvailPhys, TotalPage, AvailPage, TotalVirt, AvailVirt, AvailExt;
  }

  const uint PDH_FMT_DOUBLE = 0x200, PDH_FMT_NOCAP100 = 0x8000;
  static IntPtr query, cpu, gpu;
  static bool gpuOk;

  public static void Init() {
    PdhOpenQuery(null, IntPtr.Zero, out query);
    PdhAddEnglishCounter(query, @"\Processor Information(_Total)\% Processor Utility", IntPtr.Zero, out cpu);
    gpuOk = PdhAddEnglishCounter(query, @"\GPU Engine(*)\Utilization Percentage", IntPtr.Zero, out gpu) == 0;
    PdhCollectQueryData(query);
  }

  public static void Collect() { PdhCollectQueryData(query); }

  // % comme le Gestionnaire des tâches (utilité processeur, plafonnée à 100).
  public static double Cpu() {
    FmtValue v;
    if (PdhGetFormattedCounterValue(cpu, PDH_FMT_DOUBLE | PDH_FMT_NOCAP100, IntPtr.Zero, out v) != 0) return -1;
    return Math.Min(100, Math.Max(0, v.Value));
  }

  // % GPU comme le Gestionnaire des tâches : somme par moteur (tous processus), puis maximum des moteurs.
  public static double Gpu() {
    if (!gpuOk) return -1;
    uint size = 0, count;
    PdhGetFormattedCounterArray(gpu, PDH_FMT_DOUBLE, ref size, out count, IntPtr.Zero);
    if (size == 0) return 0;
    IntPtr buf = Marshal.AllocHGlobal((int)size);
    try {
      if (PdhGetFormattedCounterArray(gpu, PDH_FMT_DOUBLE, ref size, out count, buf) != 0) return -1;
      var perEngine = new Dictionary<string, double>();
      int item = IntPtr.Size + 16; // PDH_FMT_COUNTERVALUE_ITEM : nom (pointeur) + valeur (16 octets)
      for (int i = 0; i < count; i++) {
        IntPtr p = new IntPtr(buf.ToInt64() + i * item);
        string name = Marshal.PtrToStringUni(Marshal.ReadIntPtr(p));
        uint status = (uint)Marshal.ReadInt32(p, IntPtr.Size);
        if (status != 0 || name == null) continue;
        double val = BitConverter.Int64BitsToDouble(Marshal.ReadInt64(p, IntPtr.Size + 8));
        int k = name.IndexOf("_luid_");
        string engine = k >= 0 ? name.Substring(k) : name; // retire pid_XXXX
        double acc; perEngine.TryGetValue(engine, out acc);
        perEngine[engine] = acc + val;
      }
      double max = 0;
      foreach (var x in perEngine.Values) if (x > max) max = x;
      return Math.Min(100, max);
    } finally { Marshal.FreeHGlobal(buf); }
  }

  public static double Ram() {
    var m = new MemStatus(); m.Length = (uint)Marshal.SizeOf(typeof(MemStatus));
    return GlobalMemoryStatusEx(ref m) ? (double)m.Load : -1.0;
  }
}
