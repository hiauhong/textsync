using System.Runtime.InteropServices;

namespace TextSync.Host
{
    internal static class MdnsServiceFactory
    {
        public static IMdnsService Create(int port)
        {
            if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
            {
                try
                {
                    return new WindowsMdnsService(port);
                }
                catch
                {
                    return new DummyMdnsService();
                }
            }
            return new DummyMdnsService();
        }
    }

    internal class DummyMdnsService : IMdnsService
    {
        public void Start() { }
        public void Stop() { }
    }
}
