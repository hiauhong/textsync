using System;
using System.Linq;
using System.Windows;

namespace TextSync.Host
{
    public static class Program
    {
        [STAThread]
        public static void Main(string[] args)
        {
            var app = new System.Windows.Application();
            var mainWindow = new MainWindow();

            // 登录项拉起时（注册表命令里带 `--background`）只驻留托盘，不显示主窗口。
            //
            // 不能把窗口传给 Run：WPF 的 `Run(window)` 会在消息循环起来后 `Show()` 它。
            // 这里用无参 `Run()`，`MainWindow` 照样建好（托盘图标、服务、悬浮条都在构造里），
            // 只是不显示；托盘双击 / 菜单「显示窗口」再 `RestoreFromTray()`。
            // 用 MainWindow 属性强引用住它，避免窗口没上屏时被回收。
            var launchedInBackground = args.Any(arg =>
                string.Equals(arg, StartupRegistration.BackgroundArgument, StringComparison.OrdinalIgnoreCase));

            if (launchedInBackground)
            {
                app.MainWindow = mainWindow;
                app.Run();
            }
            else
            {
                app.Run(mainWindow);
            }
        }
    }
}
