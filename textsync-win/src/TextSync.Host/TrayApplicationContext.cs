using System.Diagnostics;
using System.Drawing;

namespace TextSync;

internal sealed class TrayApplicationContext : ApplicationContext
{
    private readonly NotifyIcon _tray;
    private readonly Form _invoker;
    private readonly TextSyncServerEngine _engine;
    private readonly MainForm _mainForm;
    private readonly IMdnsService _mdnsService;

    public TrayApplicationContext()
    {
        _invoker = new Form
        {
            ShowInTaskbar = false,
            Visible = false,
            FormBorderStyle = FormBorderStyle.FixedToolWindow,
            Width = 0,
            Height = 0,
        };
        _invoker.Load += (_, _) => { _invoker.Hide(); };

        var injector = new WindowsTextInjector(_invoker);
        _engine = new TextSyncServerEngine(injector);
        _engine.StatusChanged += OnStatus;
        _engine.DevicesChanged += OnDevices;

        _tray = new NotifyIcon
        {
            Icon = SystemIcons.Application,
            Visible = true,
            Text = "TextSync Server",
        };

        _tray.ContextMenuStrip = BuildMenu();
        _tray.DoubleClick += (_, _) => { ShowMainWindow(); };

        _mainForm = new MainForm(_engine);
        _mainForm.Show();

        _mdnsService = MdnsServiceFactory.Create();

        _invoker.Show();
        _engine.Start();
        _mdnsService.Start();
        OnStatus(_engine.Status);
    }

    private void ShowMainWindow()
    {
        if (_mainForm.Visible)
        {
            _mainForm.BringToFront();
        }
        else
        {
            _mainForm.Show();
        }
    }

    private ContextMenuStrip BuildMenu()
    {
        var menu = new ContextMenuStrip();
        menu.Items.Add("TextSync Server", null, (_, _) => { });
        menu.Items.Add(new ToolStripSeparator());
        var statusItem = new ToolStripMenuItem("状态: …") { Enabled = false };
        menu.Items.Add(statusItem);
        menu.Items.Add(new ToolStripSeparator());
        
        // Device list
        var devicesMenuItem = new ToolStripMenuItem("已连接设备:") { Enabled = false };
        menu.Items.Add(devicesMenuItem);
        _devicesMenuItem = devicesMenuItem;
        
        // Add a separator if devices are present
        if (_engine.ConnectedDevices.Count > 0)
            menu.Items.Add(new ToolStripSeparator());
        
        menu.Items.Add("显示窗口", null, (_, _) => ShowMainWindow());
        menu.Items.Add("打开防火墙端口说明", null, (_, _) => TryOpenFirewallHelp());
        menu.Items.Add("退出", null, (_, _) => ExitFromTray());
        _statusMenuItem = statusItem;
        return menu;
    }

    private ToolStripMenuItem? _devicesMenuItem;

    private ToolStripMenuItem? _statusMenuItem;

    private void OnStatus(string s)
    {
        try
        {
            if (_tray != null)
                _tray.Text = $"TextSync — {s}";
            if (_statusMenuItem != null)
                _statusMenuItem.Text = $"状态: {s}";
        }
        catch
        {
            /* ignore */
        }
    }

    private void OnDevices(IReadOnlyList<string> devices)
    {
        if (_tray?.ContextMenuStrip == null || _devicesMenuItem == null)
            return;

        // Find the index of devices menu item
        var menu = _tray.ContextMenuStrip;
        var devicesIndex = menu.Items.IndexOf(_devicesMenuItem);
        if (devicesIndex == -1)
            return;

        // Remove existing device entries
        int i = devicesIndex + 1;
        while (i < menu.Items.Count)
        {
            var item = menu.Items[i];
            if (item is ToolStripSeparator)
                break;
            menu.Items.RemoveAt(i);
        }

        // Add new device entries
        if (devices.Count > 0)
        {
            foreach (var device in devices)
            {
                menu.Items.Insert(devicesIndex + 1, new ToolStripMenuItem(device) { Enabled = false });
            }
            // Add separator after devices
            menu.Items.Insert(devicesIndex + devices.Count + 1, new ToolStripSeparator());
        }
    }

    private static void TryOpenFirewallHelp()
    {
        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = "https://textsync.app/firewall-help",
                UseShellExecute = true,
            });
        }
        catch
        {
            /* ignore */
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _engine.Dispose();
            _mdnsService.Stop();
            _mainForm.Dispose();
            _tray.Visible = false;
            _tray.Dispose();
            _invoker.Dispose();
        }

        base.Dispose(disposing);
    }

    private void ExitFromTray()
    {
        _engine.Stop();
        _mdnsService.Stop();
        _tray.Visible = false;
        ExitThread();
    }
}
