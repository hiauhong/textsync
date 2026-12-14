using System.Runtime.InteropServices;
using TextSync.Core;

namespace TextSync.Host;

internal sealed class WindowsMdnsService(int port) : IMdnsService
{
    private const uint RequestPending = 9506;
    private static readonly RegisterComplete Completion = OnComplete;
    private static readonly SemaphoreSlim Operations = new(1);

    private Task<IntPtr>? _registration;

    public void Start() => _registration ??= RegisterAsync();

    public void Stop()
    {
        if (_registration is not { } registration) return;
        _registration = null;
        _ = DeregisterAsync(registration);
    }

    private async Task<IntPtr> RegisterAsync()
    {
        await Operations.WaitAsync().ConfigureAwait(false);
        try
        {
            var host = Environment.MachineName;
            var name = $"{host}.{TextSyncProtocol.ServiceType}local";
            // Include a TXT entry so strict DNS-SD clients accept the announcement.
            var instance = DnsServiceConstructInstance(
                name, $"{host}.local", IntPtr.Zero, IntPtr.Zero, checked((ushort)port),
                0, 0, 1, ["name"], [host]);
            if (instance == IntPtr.Zero)
                throw new InvalidOperationException("无法创建 mDNS 服务");

            var registered = await ChangeRegistrationAsync(instance, register: true).ConfigureAwait(false);
            WindowsDiagnostics.LogInfo($"mDNS 已发布：{name}（端口 {port}）");
            return registered;
        }
        catch (Exception ex)
        {
            WindowsDiagnostics.LogError("mDNS 发布失败", ex);
            return IntPtr.Zero;
        }
        finally { Operations.Release(); }
    }

    private static async Task DeregisterAsync(Task<IntPtr> registration)
    {
        await Operations.WaitAsync().ConfigureAwait(false);
        try
        {
            var instance = await registration.ConfigureAwait(false);
            if (instance == IntPtr.Zero) return;
            var removed = await ChangeRegistrationAsync(instance, register: false).ConfigureAwait(false);
            if (removed != IntPtr.Zero) DnsServiceFreeInstance(removed);
            WindowsDiagnostics.LogInfo("mDNS 已停止");
        }
        catch (Exception ex) { WindowsDiagnostics.LogError("mDNS 停止失败", ex); }
        finally { Operations.Release(); }
    }

    private static async Task<IntPtr> ChangeRegistrationAsync(IntPtr instance, bool register)
    {
        var result = new TaskCompletionSource<(uint Status, IntPtr Instance)>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var handle = GCHandle.Alloc(result);
        try
        {
            var request = new RegisterRequest
            {
                Version = 1,
                Instance = instance,
                Completion = Marshal.GetFunctionPointerForDelegate(Completion),
                Context = GCHandle.ToIntPtr(handle),
            };
            var code = register
                ? DnsServiceRegister(ref request, IntPtr.Zero)
                : DnsServiceDeRegister(ref request, IntPtr.Zero);
            if (code != RequestPending)
                throw new InvalidOperationException($"DNS-SD 请求失败（{code}）");

            var (status, responseInstance) = await result.Task.ConfigureAwait(false);
            if (status != 0 || (register && responseInstance == IntPtr.Zero))
            {
                if (responseInstance != IntPtr.Zero && responseInstance != instance)
                    DnsServiceFreeInstance(responseInstance);
                throw new InvalidOperationException($"DNS-SD 操作失败（{status}）");
            }
            if (responseInstance == instance) instance = IntPtr.Zero;
            return responseInstance;
        }
        finally
        {
            handle.Free();
            if (instance != IntPtr.Zero) DnsServiceFreeInstance(instance);
        }
    }

    private static void OnComplete(uint status, IntPtr context, IntPtr instance)
    {
        var result = (TaskCompletionSource<(uint, IntPtr)>)GCHandle.FromIntPtr(context).Target!;
        result.TrySetResult((status, instance));
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RegisterRequest
    {
        public uint Version;
        public uint InterfaceIndex;
        public IntPtr Instance;
        public IntPtr Completion;
        public IntPtr Context;
        public IntPtr Credentials;
        public int UnicastEnabled;
    }

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate void RegisterComplete(uint status, IntPtr context, IntPtr instance);

    [DllImport("dnsapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern IntPtr DnsServiceConstructInstance(
        string serviceName, string hostName, IntPtr ipv4, IntPtr ipv6,
        ushort port, ushort priority, ushort weight, uint propertyCount,
        [MarshalAs(UnmanagedType.LPArray, ArraySubType = UnmanagedType.LPWStr)] string[] keys,
        [MarshalAs(UnmanagedType.LPArray, ArraySubType = UnmanagedType.LPWStr)] string[] values);

    [DllImport("dnsapi.dll")]
    private static extern uint DnsServiceRegister(ref RegisterRequest request, IntPtr cancel);

    [DllImport("dnsapi.dll")]
    private static extern uint DnsServiceDeRegister(ref RegisterRequest request, IntPtr cancel);

    [DllImport("dnsapi.dll")]
    private static extern void DnsServiceFreeInstance(IntPtr instance);
}
