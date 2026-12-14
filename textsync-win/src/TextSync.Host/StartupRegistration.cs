using System;
using System.IO;
using System.Reflection;
using Microsoft.Win32;

namespace TextSync.Host;

/// <summary>
/// 「开机自动启动」开关。
///
/// 写的是 <c>HKCU\Software\Microsoft\Windows\CurrentVersion\Run</c>，不是启动文件夹里的
/// 快捷方式：不需要 COM（WScript.Shell）也不需要管理员权限，卸载时删掉这一个值就干净了。
/// 关掉时只删自己的值，绝不动整个 Run 键。
/// </summary>
internal static class StartupRegistration
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string ValueName = "TextSync";

    /// <summary>
    /// 登录项命令里的参数：只驻留托盘，不显示主窗口。
    /// 和 Mac 端 `--background` 同名，行为也一致。
    /// </summary>
    public const string BackgroundArgument = "--background";

    /// <summary>以注册表为准判断是否已登记（注册表就是真相，不额外存一份到 settings.json）。</summary>
    public static bool IsEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: false);
            return key?.GetValue(ValueName) is string value && !string.IsNullOrWhiteSpace(value);
        }
        catch (Exception ex)
        {
            WindowsDiagnostics.LogWarning($"读取开机启动设置失败: {ex.Message}");
            return false;
        }
    }

    /// <summary>
    /// 给已经登记过的登录项补上 <see cref="BackgroundArgument"/>。
    ///
    /// 老版本写进 Run 的命令没有这个参数，升级后如果用户本来就开着自启，
    /// 不补的话登录时仍会弹出主窗口。只往原命令后面追加、不重写路径 ——
    /// 用户可能是从别的目录（比如取件卷）启动的，别把登录项改到临时副本上。
    /// </summary>
    public static void EnsureBackgroundArgument()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: true);
            if (key?.GetValue(ValueName) is not string current || string.IsNullOrWhiteSpace(current))
            {
                return;
            }

            if (current.IndexOf(BackgroundArgument, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return;
            }

            key.SetValue(ValueName, $"{current} {BackgroundArgument}", RegistryValueKind.String);
        }
        catch (Exception ex)
        {
            WindowsDiagnostics.LogWarning($"更新开机启动命令失败: {ex.Message}");
        }
    }

    /// <summary>打开或关闭开机启动。返回给用户看的提示；<c>null</c> 表示成功。</summary>
    public static string? Set(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath, writable: true);
            if (key is null)
            {
                return "无法打开注册表启动项";
            }

            if (enabled)
            {
                var command = BuildLaunchCommand();
                if (command is null)
                {
                    return "无法确定本程序路径";
                }

                key.SetValue(ValueName, command, RegistryValueKind.String);
            }
            else
            {
                key.DeleteValue(ValueName, throwOnMissingValue: false);
            }

            return null;
        }
        catch (Exception ex)
        {
            return $"设置失败：{ex.Message}";
        }
    }

    /// <summary>
    /// 拼出登录时要执行的命令行（带引号，路径里有空格也不会被截断）。
    /// 正常双击 .exe 启动时就是它自己；用 `dotnet TextSync.Host.dll` 启动时
    /// <see cref="Environment.ProcessPath"/> 是 dotnet 宿主，必须把 dll 一起带上。
    /// 末尾固定带 <see cref="BackgroundArgument"/>：登录时只驻留托盘，不弹主窗口。
    /// </summary>
    private static string? BuildLaunchCommand()
    {
        var processPath = Environment.ProcessPath;
        if (string.IsNullOrEmpty(processPath))
        {
            return null;
        }

        if (Path.GetFileName(processPath).Equals("dotnet.exe", StringComparison.OrdinalIgnoreCase))
        {
            var assemblyPath = Assembly.GetEntryAssembly()?.Location;
            if (string.IsNullOrEmpty(assemblyPath))
            {
                return null;
            }

            return $"\"{processPath}\" \"{assemblyPath}\" {BackgroundArgument}";
        }

        return $"\"{processPath}\" {BackgroundArgument}";
    }
}
