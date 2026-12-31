// The Windows service around manager.ps1. Install-LlamaShare.ps1 compiles it on the server with the
// C# 5 compiler that is part of Windows. Windows needs a program that answers the service control
// manager; powershell.exe does not.
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using System.Threading;

public class LlamaShareService : ServiceBase
{
    const int StopWaitMs = 20000;
    readonly string dir;
    readonly object logLock = new object();
    EventWaitHandle stopEvent;
    Process manager;
    IntPtr job;
    volatile bool stopping;

    public LlamaShareService(string installDir)
    {
        ServiceName = "LlamaShare";
        CanShutdown = true;
        dir = installDir;
    }

    public static int Main(string[] args)
    {
        if (args.Length != 1) { Console.Error.WriteLine("Started by Windows as a service, with the install folder as its argument."); return 2; }
        ServiceBase.Run(new LlamaShareService(args[0]));
        return 0;
    }

    string LogPath { get { return Path.Combine(dir, "data", "service.log"); } }

    void Log(string text)
    {
        if (string.IsNullOrEmpty(text)) return;
        try { lock (logLock) File.AppendAllText(LogPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss ") + text + "\r\n"); } catch { }
    }

    protected override void OnStart(string[] args)
    {
        try { File.Delete(LogPath); } catch { }
        string eventName = "Local\\LlamaShare-stop-" + Guid.NewGuid().ToString("N");
        stopEvent = new EventWaitHandle(false, EventResetMode.ManualReset, eventName);
        job = CreateKillJob();

        ProcessStartInfo info = new ProcessStartInfo();
        info.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell\\v1.0\\powershell.exe");
        info.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + Path.Combine(dir, "app", "manager.ps1") +
                         "\" -InstallDir \"" + dir + "\" -StopEvent \"" + eventName + "\"";
        info.WorkingDirectory = dir;
        info.UseShellExecute = false;
        info.CreateNoWindow = true;
        info.RedirectStandardOutput = true;
        info.RedirectStandardError = true;

        manager = new Process();
        manager.StartInfo = info;
        manager.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) { Log(e.Data); };
        manager.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { Log(e.Data); };
        manager.Exited += delegate { OnManagerExited(); };
        manager.EnableRaisingEvents = true;
        manager.Start();
        // Everything the manager starts joins the job, and Windows ends the job with this process.
        if (!AssignProcessToJobObject(job, manager.Handle)) Log("job object: " + new Win32Exception().Message);
        manager.BeginOutputReadLine();
        manager.BeginErrorReadLine();
        Log("manager started, pid " + manager.Id);
    }

    void OnManagerExited()
    {
        if (stopping) return;
        int code = manager.ExitCode;
        Log("manager ended with code " + code);
        // 0 is "Quit manager" in the GUI. Anything else is a crash: ending without reporting a stop
        // makes Windows apply the restart that is set for the service.
        if (code == 0) Stop(); else Environment.Exit(code);
    }

    protected override void OnStop()
    {
        stopping = true;
        RequestAdditionalTime(StopWaitMs + 5000);
        EndManager();
    }

    protected override void OnShutdown()
    {
        stopping = true;
        EndManager();
    }

    void EndManager()
    {
        if (manager == null) return;
        stopEvent.Set();
        // Closing the job kills whatever did not stop in time.
        if (!manager.WaitForExit(StopWaitMs)) Log("the manager did not stop in time");
        if (job != IntPtr.Zero) { CloseHandle(job); job = IntPtr.Zero; }
    }

    static IntPtr CreateKillJob()
    {
        IntPtr handle = CreateJobObject(IntPtr.Zero, null);
        if (handle == IntPtr.Zero) throw new Win32Exception();
        ExtendedLimits limits = new ExtendedLimits();
        limits.Basic.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if (!SetInformationJobObject(handle, 9, ref limits, Marshal.SizeOf(typeof(ExtendedLimits)))) throw new Win32Exception();
        return handle;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct BasicLimits
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct ExtendedLimits
    {
        public BasicLimits Basic;
        public ulong ReadOperations, WriteOperations, OtherOperations, ReadBytes, WriteBytes, OtherBytes;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimits info, int size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);
}
