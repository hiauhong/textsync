using System;
using System.IO;
using System.Text.Json;

namespace TextSync.Host;

/// <summary>
/// 极简设置持久化。目前只有服务端口一项，存放在
/// <c>%LOCALAPPDATA%\TextSync\settings.json</c>（跟日志同一个目录）。
/// </summary>
internal static class SettingsStore
{
    public const int DefaultPort = 8765;
    public const int MinPort = 1024;
    public const int MaxPort = 65535;

    private static readonly object SyncRoot = new();
    private static readonly string FilePath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "TextSync",
        "settings.json");

    private sealed class Payload
    {
        public int ServerPort { get; set; } = DefaultPort;

        /// <summary>诊断面板是否展开。默认收起 —— 只在排查问题时才需要看。</summary>
        public bool ShowDiagnostics { get; set; }
    }

    private static Payload? cached;

    /// <summary>读一次缓存在内存里，避免每次读写都碰磁盘、也避免写回时丢掉别的字段。</summary>
    private static Payload Current
    {
        get
        {
            lock (SyncRoot)
            {
                if (cached is not null)
                {
                    return cached;
                }

                try
                {
                    if (File.Exists(FilePath))
                    {
                        cached = JsonSerializer.Deserialize<Payload>(File.ReadAllText(FilePath));
                    }
                }
                catch
                {
                    // 解析失败就退回默认值
                }

                cached ??= new Payload();
                if (!IsValid(cached.ServerPort))
                {
                    cached.ServerPort = DefaultPort;
                }

                return cached;
            }
        }
    }

    /// <summary>读取端口；文件缺失、解析失败或值越界时一律回退到默认端口。</summary>
    public static int LoadPort() => Current.ServerPort;

    public static bool LoadShowDiagnostics() => Current.ShowDiagnostics;

    public static bool SavePort(int port)
    {
        lock (SyncRoot)
        {
            Current.ServerPort = port;
            return Persist();
        }
    }

    public static bool SaveShowDiagnostics(bool expanded)
    {
        lock (SyncRoot)
        {
            Current.ShowDiagnostics = expanded;
            return Persist();
        }
    }

    private static bool Persist()
    {
        try
        {
            var directory = Path.GetDirectoryName(FilePath);
            if (!string.IsNullOrEmpty(directory))
            {
                Directory.CreateDirectory(directory);
            }

            File.WriteAllText(FilePath, JsonSerializer.Serialize(Current));
            return true;
        }
        catch (Exception ex)
        {
            WindowsDiagnostics.LogWarning($"保存设置失败: {ex.Message}");
            return false;
        }
    }

    public static bool IsValid(int port) => port is >= MinPort and <= MaxPort;
}
