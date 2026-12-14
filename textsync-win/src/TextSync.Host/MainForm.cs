using System.Drawing;
using System.Windows.Forms;

namespace TextSync;

internal sealed class MainForm : Form
{
    private readonly TextSyncServerEngine _engine;
    
    private Label _statusLabel = null!;
    private Label _devicesHeaderLabel = null!;
    private Label _devicesLabel = null!;
    private Label _lastTextHeaderLabel = null!;
    private TextBox _lastTextBox = null!;
    private Label _historyHeaderLabel = null!;
    private ListBox _historyListBox = null!;
    private Label _pendingTextLabel = null!;

    public MainForm(TextSyncServerEngine engine)
    {
        _engine = engine;
        InitializeComponent();
        SubscribeToEvents();
        UpdateUI();
    }

    private void InitializeComponent()
    {
        Text = "TextSync Server";
        Size = new Size(500, 750);
        StartPosition = FormStartPosition.CenterScreen;
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        BackColor = Color.White;

        var mainPanel = new Panel
        {
            Dock = DockStyle.Fill,
            Padding = new Padding(20)
        };

        var yOffset = 0;

        // Title and status
        var titleLabel = new Label
        {
            Text = "TextSync Server",
            Font = new Font("Segoe UI", 18, FontStyle.Bold),
            Location = new Point(0, yOffset),
            Size = new Size(440, 30)
        };
        mainPanel.Controls.Add(titleLabel);
        yOffset += 35;

        _statusLabel = new Label
        {
            Text = _engine.Status,
            Font = new Font("Segoe UI", 9),
            ForeColor = Color.Gray,
            Location = new Point(0, yOffset),
            Size = new Size(440, 20)
        };
        mainPanel.Controls.Add(_statusLabel);
        yOffset += 30;

        // Divider
        var divider1 = new Label
        {
            Text = "",
            BorderStyle = BorderStyle.Fixed3D,
            Height = 2,
            Location = new Point(0, yOffset),
            Size = new Size(440, 2)
        };
        mainPanel.Controls.Add(divider1);
        yOffset += 20;

        // Pending text
        _pendingTextLabel = new Label
        {
            Text = "",
            Font = new Font("Segoe UI", 8),
            ForeColor = Color.Gray,
            Location = new Point(0, yOffset),
            Size = new Size(440, 30),
            Visible = false
        };
        mainPanel.Controls.Add(_pendingTextLabel);
        yOffset += 30;

        // Connected devices
        _devicesHeaderLabel = new Label
        {
            Text = "已连接设备",
            Font = new Font("Segoe UI", 10, FontStyle.Bold),
            Location = new Point(0, yOffset),
            Size = new Size(350, 20)
        };
        mainPanel.Controls.Add(_devicesHeaderLabel);

        var portLabel = new Label
        {
            Text = $"端口 {TextSyncProtocol.DefaultPort}",
            Font = new Font("Segoe UI", 8),
            ForeColor = Color.Gray,
            TextAlign = ContentAlignment.TopRight,
            Location = new Point(350, yOffset),
            Size = new Size(90, 20)
        };
        mainPanel.Controls.Add(portLabel);
        yOffset += 25;

        _devicesLabel = new Label
        {
            Text = "暂无设备连接",
            Font = new Font("Segoe UI", 9),
            ForeColor = Color.Gray,
            Location = new Point(0, yOffset),
            Size = new Size(440, 20)
        };
        mainPanel.Controls.Add(_devicesLabel);
        yOffset += 40;

        // Last received text
        _lastTextHeaderLabel = new Label
        {
            Text = "最近收到的文本",
            Font = new Font("Segoe UI", 10, FontStyle.Bold),
            Location = new Point(0, yOffset),
            Size = new Size(440, 20)
        };
        mainPanel.Controls.Add(_lastTextHeaderLabel);
        yOffset += 25;

        _lastTextBox = new TextBox
        {
            Text = "还没有收到文本",
            Font = new Font("Segoe UI", 9),
            BackColor = Color.FromArgb(245, 245, 245),
            BorderStyle = BorderStyle.FixedSingle,
            Multiline = true,
            ScrollBars = ScrollBars.Vertical,
            ReadOnly = true,
            Location = new Point(0, yOffset),
            Size = new Size(440, 120)
        };
        mainPanel.Controls.Add(_lastTextBox);
        yOffset += 130;

        // Sync history
        _historyHeaderLabel = new Label
        {
            Text = "同步历史",
            Font = new Font("Segoe UI", 10, FontStyle.Bold),
            Location = new Point(0, yOffset),
            Size = new Size(440, 20)
        };
        mainPanel.Controls.Add(_historyHeaderLabel);
        yOffset += 25;

        _historyListBox = new ListBox
        {
            Font = new Font("Segoe UI", 9),
            BackColor = Color.FromArgb(245, 245, 245),
            BorderStyle = BorderStyle.FixedSingle,
            Location = new Point(0, yOffset),
            Size = new Size(440, 130),
            ScrollAlwaysVisible = true
        };
        _historyListBox.Items.Add("完成一次同步后，会在这里保留历史记录。");
        mainPanel.Controls.Add(_historyListBox);
        yOffset += 140;

        Controls.Add(mainPanel);
    }

    private void SubscribeToEvents()
    {
        _engine.StatusChanged += OnStatusChanged;
        _engine.DevicesChanged += OnDevicesChanged;
        _engine.LastReceivedTextChanged += OnLastReceivedTextChanged;
        _engine.PendingTextChanged += OnPendingTextChanged;
        _engine.SyncedHistoryChanged += OnSyncedHistoryChanged;
    }

    private void OnStatusChanged(string status)
    {
        if (InvokeRequired)
        {
            Invoke(() => OnStatusChanged(status));
            return;
        }
        _statusLabel.Text = status;
    }

    private void OnDevicesChanged(IReadOnlyList<string> devices)
    {
        if (InvokeRequired)
        {
            Invoke(() => OnDevicesChanged(devices));
            return;
        }
        UpdateDevices(devices);
    }

    private void OnLastReceivedTextChanged(string text)
    {
        if (InvokeRequired)
        {
            Invoke(() => OnLastReceivedTextChanged(text));
            return;
        }
        _lastTextBox.Text = string.IsNullOrEmpty(text) ? "还没有收到文本" : text;
    }

    private void OnPendingTextChanged(string text)
    {
        if (InvokeRequired)
        {
            Invoke(() => OnPendingTextChanged(text));
            return;
        }
        if (string.IsNullOrEmpty(text))
        {
            _pendingTextLabel.Visible = false;
        }
        else
        {
            _pendingTextLabel.Text = "有暂存文本，切换到输入框后会自动重试。";
            _pendingTextLabel.Visible = true;
        }
    }

    private void OnSyncedHistoryChanged(IReadOnlyList<string> history)
    {
        if (InvokeRequired)
        {
            Invoke(() => OnSyncedHistoryChanged(history));
            return;
        }
        UpdateHistory(history);
    }

    private void UpdateHistory(IReadOnlyList<string> history)
    {
        _historyListBox.Items.Clear();
        if (history.Count == 0)
        {
            _historyListBox.Items.Add("完成一次同步后，会在这里保留历史记录。");
        }
        else
        {
            foreach (var item in history)
            {
                _historyListBox.Items.Add(item);
            }
        }
    }

    private void UpdateDevices(IReadOnlyList<string> devices)
    {
        if (devices.Count == 0)
        {
            _devicesLabel.Text = "暂无设备连接";
        }
        else
        {
            _devicesLabel.Text = string.Join("\n", devices);
            _devicesLabel.Size = new Size(440, devices.Count * 20);
        }
    }

    private void UpdateUI()
    {
        _statusLabel.Text = _engine.Status;
        UpdateDevices(_engine.ConnectedDevices);
        UpdateHistory(_engine.SyncedHistory);
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (e.CloseReason == CloseReason.UserClosing)
        {
            e.Cancel = true;
            Hide();
        }
        base.OnFormClosing(e);
    }
}
