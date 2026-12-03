using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Win32;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        ApplicationConfiguration.Initialize();
        using var host = new DesktopWindow(args.SequenceEqual(["--smoke-test"]));
        Application.Run(host);
        return host.ExitCode;
    }
}

internal sealed class DesktopWindow : Form
{
    private const string Origin = "https://allonsy.test/index.html";
    private const string ClipboardUrl = "UniformResourceLocatorW";
    private const string ExplorerPolicy = @"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer";
    private const string Bridge = """
        (() => {
          const pending = new Map();
          let id = 0;
          window.allonsyHasTray = true;
          window.chrome.webview.addEventListener("message", ({ data }) => {
            const request = pending.get(data.id);
            if (!request) return;
            pending.delete(data.id);
            if (data.error) request.reject(new Error(data.error));
            else request.resolve(data.response);
          });
          window.allonsyRequest = request => new Promise((resolve, reject) => {
            const current = ++id;
            pending.set(current, { resolve, reject });
            window.chrome.webview.postMessage({ id: current, request });
          });
        })();
        """;

    private readonly WebView2 browser = new() { Dock = DockStyle.Fill };
    private readonly NotifyIcon tray = new() { Text = "Allonsy" };
    private readonly ContextMenuStrip trayMenu = new();
    private readonly ToolStripMenuItem traySummary = new("Allonsy") { Enabled = false };
    private readonly ToolStripMenuItem trayRun = new("Run queue") { Enabled = false };
    private readonly ToolStripMenuItem trayPause = new("Pause download") { Enabled = false };
    private readonly ToolStripMenuItem trayResume = new("Resume paused download") { Enabled = false };
    private readonly System.Windows.Forms.Timer trayRecovery = new() { Interval = 2000 };
    private readonly string stateDirectory = StateDirectory();
    private readonly bool smoke;
    private readonly Icon? customTrayIcon;
    private bool closeToTray;
    private bool quitting;
    private IntPtr taskbarAtHide;

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string className, string? title);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyIcon(IntPtr icon);

    internal int ExitCode { get; private set; }

    internal DesktopWindow(bool smokeTest)
    {
        smoke = smokeTest;
        ExitCode = smoke ? 1 : 0;
        Text = "Allonsy";
        ClientSize = new Size(1090, 750);
        MinimumSize = new Size(740, 530);
        closeToTray = !smoke && File.Exists(TrayPreferencePath);
        customTrayIcon = LoadTrayIcon();
        InstallTray();
        Controls.Add(browser);
        Shown += (_, _) => Initialize();
    }

    private static string StateDirectory()
    {
        var data = Environment.GetEnvironmentVariable("XDG_STATE_HOME");
        if (data is null || !Path.IsPathFullyQualified(data))
            data = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return Path.Combine(data, "Allonsy");
    }

    private string TrayPreferencePath => Path.Combine(stateDirectory, "close-to-tray");

    private static IntPtr TaskbarWindow
    {
        get
        {
            var taskbar = FindWindow("Shell_TrayWnd", null);
            if (taskbar == IntPtr.Zero) return IntPtr.Zero;
            try
            {
                return Registry.GetValue(ExplorerPolicy, "NoTrayItemsDisplay", 0) is int hidden && hidden != 0
                    ? IntPtr.Zero : taskbar;
            }
            catch (Exception error) when (error is UnauthorizedAccessException or System.Security.SecurityException or IOException)
            {
                return IntPtr.Zero;
            }
        }
    }

    private bool TrayAvailable => tray.Visible && TaskbarWindow != IntPtr.Zero;

    private static Icon? LoadTrayIcon()
    {
        var path = Path.Combine(AppContext.BaseDirectory, "resources", "allonsy-mark.png");
        if (!File.Exists(path)) return null;
        using var image = new Bitmap(path);
        using var scaled = new Bitmap(image, new Size(32, 32));
        var handle = scaled.GetHicon();
        try
        {
            using var icon = Icon.FromHandle(handle);
            return (Icon)icon.Clone();
        }
        finally
        {
            DestroyIcon(handle);
        }
    }

    private void InstallTray()
    {
        trayRun.Click += (_, _) => TrayAction("run");
        trayPause.Click += (_, _) => TrayAction("pause");
        trayResume.Click += (_, _) => TrayAction("resume");
        trayMenu.Items.AddRange([
            traySummary,
            new ToolStripSeparator(),
            new ToolStripMenuItem("Show Allonsy", null, (_, _) => RestoreWindow()),
            new ToolStripMenuItem("Review clipboard links", null, (_, _) => TrayAction("paste")),
            trayRun,
            trayPause,
            trayResume,
            new ToolStripSeparator(),
            new ToolStripMenuItem("Quit Allonsy", null, (_, _) => Quit()),
        ]);
        trayMenu.Opening += (_, _) => RunTrayScript("void window.allonsyTrayRefresh?.()");
        tray.ContextMenuStrip = trayMenu;
        tray.Icon = customTrayIcon ?? SystemIcons.Application;
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) RestoreWindow(); };
        tray.Visible = true;
        trayRecovery.Tick += (_, _) =>
        {
            // Explorer may recreate the taskbar between checks. NotifyIcon exposes only
            // the requested visibility, so restore the window if that registration may be lost.
            if (!tray.Visible || TaskbarWindow != taskbarAtHide) RestoreWindow();
        };
    }

    private void RestoreWindow()
    {
        trayRecovery.Stop();
        Show();
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        Activate();
    }

    private void TrayAction(string action)
    {
        if (action == "paste") RestoreWindow();
        RunTrayScript($"void window.allonsyTrayAction?.({JsonSerializer.Serialize(action)})");
    }

    private async void RunTrayScript(string script)
    {
        if (browser.CoreWebView2 is not { } web) return;
        try
        {
            await web.ExecuteScriptAsync(script);
        }
        catch (Exception error) when (error is InvalidOperationException or COMException)
        {
            if (!quitting && !IsDisposed) RestoreWindow();
        }
    }

    private void Quit()
    {
        quitting = true;
        Close();
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        base.OnFormClosing(e);
        if (!quitting && e.CloseReason == CloseReason.UserClosing && closeToTray && tray.Visible)
        {
            var taskbar = TaskbarWindow;
            if (taskbar == IntPtr.Zero) return;
            taskbarAtHide = taskbar;
            e.Cancel = true;
            Hide();
            trayRecovery.Start();
        }
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        quitting = true;
        trayRecovery.Dispose();
        tray.Dispose();
        trayMenu.Dispose();
        customTrayIcon?.Dispose();
        base.OnFormClosed(e);
    }

    private object TraySetting()
    {
        return new { ok = true, data = new { available = TrayAvailable, enabled = closeToTray } };
    }

    private bool TestTrayClose()
    {
        var closing = new FormClosingEventArgs(CloseReason.UserClosing, false);
        OnFormClosing(closing);
        if (closing.Cancel) return false;
        if (!TrayAvailable) return true;
        closeToTray = true;
        OnFormClosing(closing);
        var hidden = closing.Cancel && !Visible;
        RestoreWindow();
        closeToTray = false;
        return hidden && Visible;
    }

    private object SetTraySetting(bool enabled)
    {
        if (enabled && !TrayAvailable) throw new InvalidOperationException("The Windows notification area is unavailable.");
        if (!smoke)
        {
            if (enabled)
            {
                Directory.CreateDirectory(stateDirectory);
                using var preference = File.Open(TrayPreferencePath, FileMode.OpenOrCreate, FileAccess.Write);
            }
            else File.Delete(TrayPreferencePath);
        }
        closeToTray = enabled;
        return TraySetting();
    }

    private object UpdateTrayStatus(JsonElement report)
    {
        var summary = report.GetProperty("summary").GetString();
        if (summary is { Length: <= 100 }) traySummary.Text = summary;
        trayRun.Enabled = report.GetProperty("run").GetBoolean();
        trayPause.Enabled = report.GetProperty("pause").GetBoolean();
        trayResume.Enabled = report.GetProperty("resume").GetBoolean();
        return new { ok = true };
    }

    private async void Initialize()
    {
        try
        {
            var environment = await CoreWebView2Environment.CreateAsync(userDataFolder: Path.Combine(stateDirectory, "WebView2"));
            await browser.EnsureCoreWebView2Async(environment);
            var web = browser.CoreWebView2;
            web.SetVirtualHostNameToFolderMapping("allonsy.test", Path.Combine(AppContext.BaseDirectory, "resources"),
                CoreWebView2HostResourceAccessKind.Deny);
            web.Settings.AreDevToolsEnabled = false;
            web.Settings.AreHostObjectsAllowed = false;
            web.NavigationStarting += (_, e) => e.Cancel = e.Uri != Origin;
            web.FrameNavigationStarting += (_, e) => e.Cancel = true;
            web.NewWindowRequested += (_, e) => e.Handled = true;
            web.WebMessageReceived += Receive;
            await web.AddScriptToExecuteOnDocumentCreatedAsync(Bridge);
            if (smoke) web.NavigationCompleted += TestBridge;
            web.Navigate(Origin);
        }
        catch (Exception error)
        {
            if (!smoke) MessageBox.Show(this, error.Message, "Could not start Allonsy", MessageBoxButtons.OK, MessageBoxIcon.Error);
            ExitCode = 1;
            Quit();
        }
    }

    private async void TestBridge(object? sender, CoreWebView2NavigationCompletedEventArgs e)
    {
        if (!e.IsSuccess) { Close(); return; }
        var testPlayback = Environment.GetEnvironmentVariable("ALLONSY_TEST_PLAYBACK") == "1";
        await browser.CoreWebView2.ExecuteScriptAsync($$"""
            (async () => {
              const [reply, tray] = await Promise.all([window.allonsyRequest({ op: 'snapshot' }), window.allonsyRequest({ op: 'tray_get' })]);
              const snapshot = JSON.parse(reply);
              if (!snapshot.ok || !tray.ok || typeof tray.data.available !== 'boolean' || tray.data.enabled ||
                  typeof linksIn !== 'function' || document.styleSheets[0].cssRules.length === 0) return false;
              if (!{{(testPlayback ? "true" : "false")}}) return true;
              const [file] = snapshot.data.media;
              await refresh();
              document.querySelector('[data-page=library]').click();
              const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
              const playButton = () => document.querySelector(`[data-control=play-${file.id}]`);
              for (let attempt = 0; !playButton() && attempt < 30; attempt++) await sleep(100);
              playButton().click();
              const video = document.querySelector('#library-player-media');
              for (let attempt = 0; video.readyState < 2 && attempt < 100; attempt++) await sleep(100);
              if (video.readyState < 2) throw new Error(document.querySelector('#library-player-status').textContent);
              const endpoint = video.src.replace(/media$/, 'status');
              video.currentTime = 0.25;
              video.muted = true;
              await video.play();
              for (let attempt = 0; video.currentTime < 0.31 && attempt < 30; attempt++) await sleep(100);
              if (video.currentTime < 0.31) throw new Error('Playback did not advance');
              document.querySelector('#close-library-player').click();
              for (let attempt = 0; attempt < 10; attempt++) {
                await sleep(250);
                if (await fetch(endpoint, {cache: 'no-store'}).then(() => false, () => true)) return true;
              }
              throw new Error('Playback worker stayed active after close');
            })().then(ok => window.chrome.webview.postMessage({ id: 0, request: { op: 'smoke_result', ok } }))
              .catch(error => window.chrome.webview.postMessage({ id: 0, request: { op: 'smoke_result', ok: false, message: String(error) } }));
            """);
    }

    private async void Receive(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        if (e.Source != Origin) return;
        long id = 0;
        try
        {
            using var message = JsonDocument.Parse(e.WebMessageAsJson);
            id = message.RootElement.GetProperty("id").GetInt64();
            var request = message.RootElement.GetProperty("request");
            var op = request.GetProperty("op").GetString();
            if (smoke && op == "smoke_result")
            {
                if (request.TryGetProperty("message", out var diagnostic)) Console.Error.WriteLine(diagnostic.GetString());
                ExitCode = request.GetProperty("ok").GetBoolean() && TestTrayClose() ? 0 : 1;
                Quit();
                return;
            }
            object response = op switch
            {
                "tray_get" => TraySetting(),
                "tray_set" => SetTraySetting(request.GetProperty("enabled").GetBoolean()),
                "tray_status" => UpdateTrayStatus(request),
                "clipboard_available" => new { ok = true, data = Clipboard.ContainsText() || Clipboard.ContainsData(ClipboardUrl) },
                "paste_links" => new { ok = true, data = PasteLinks() },
                "choose_directory" or "choose_file" or "save_file" => new { ok = true, data = PickPath(op, request) },
                _ => await EngineRequest(request.GetRawText()),
            };
            if (!IsDisposed) browser.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(new { id, response }));
        }
        catch (Exception error)
        {
            if (!IsDisposed) browser.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(new { id, error = error.Message }));
        }
    }

    private static string PasteLinks()
    {
        var text = Clipboard.GetText();
        if (text.Length == 0)
        {
            text = Clipboard.GetData(ClipboardUrl) switch
            {
                string url => url,
                MemoryStream bytes when bytes.Length <= 96 * 1024 => Encoding.Unicode.GetString(bytes.ToArray()).TrimEnd('\0'),
                _ => "",
            };
        }
        if (text.Length > 48 * 1024) throw new InvalidOperationException("Paste a smaller batch of links.");
        return text;
    }

    private string? PickPath(string operation, JsonElement request)
    {
        if (operation == "choose_directory")
        {
            using var chooser = new FolderBrowserDialog();
            return chooser.ShowDialog(this) == DialogResult.OK ? chooser.SelectedPath : null;
        }
        using FileDialog dialog = operation == "choose_file" ? new OpenFileDialog() : new SaveFileDialog { OverwritePrompt = false };
        if (operation == "save_file" && request.TryGetProperty("name", out var name)) dialog.FileName = Path.GetFileName(name.GetString()) ?? "";
        return dialog.ShowDialog(this) == DialogResult.OK ? dialog.FileName : null;
    }

    private static async Task<string> EngineRequest(string request)
    {
        if (Encoding.UTF8.GetByteCount(request) > 128 * 1024) throw new InvalidOperationException("The desktop request is too large.");
        using var process = Process.Start(new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "allonsy-engine.exe"))
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = Encoding.UTF8,
        }) ?? throw new InvalidOperationException("Could not start the Allonsy engine.");
        var output = process.StandardOutput.ReadToEndAsync();
        var diagnostics = process.StandardError.ReadToEndAsync();
        await process.StandardInput.WriteAsync(request);
        process.StandardInput.Close();
        await process.WaitForExitAsync();
        await diagnostics;
        var result = await output;
        if (process.ExitCode != 0 || result.Length == 0) throw new InvalidOperationException("The Allonsy engine exited before replying.");
        return result;
    }
}
