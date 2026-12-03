using System.Diagnostics;
using System.Text;
using System.Text.Json;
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
    private const string Bridge = """
        (() => {
          const pending = new Map();
          let id = 0;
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
    private readonly bool smoke;

    internal int ExitCode { get; private set; }

    internal DesktopWindow(bool smokeTest)
    {
        smoke = smokeTest;
        ExitCode = smoke ? 1 : 0;
        Text = "Allonsy";
        ClientSize = new Size(1090, 750);
        MinimumSize = new Size(740, 530);
        Controls.Add(browser);
        Shown += (_, _) => Initialize();
    }

    private async void Initialize()
    {
        try
        {
            var data = Environment.GetEnvironmentVariable("XDG_STATE_HOME");
            if (data is null || !Path.IsPathFullyQualified(data))
                data = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var environment = await CoreWebView2Environment.CreateAsync(userDataFolder: Path.Combine(data, "Allonsy", "WebView2"));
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
            Close();
        }
    }

    private async void TestBridge(object? sender, CoreWebView2NavigationCompletedEventArgs e)
    {
        if (!e.IsSuccess) { Close(); return; }
        await browser.CoreWebView2.ExecuteScriptAsync("""
            window.allonsyRequest({ op: 'snapshot' }).then(reply => {
              const ok = JSON.parse(reply).ok && typeof linksIn === 'function' && document.styleSheets[0].cssRules.length > 0;
              window.chrome.webview.postMessage({ id: 0, request: { op: 'smoke_result', ok } });
            }).catch(() => window.chrome.webview.postMessage({ id: 0, request: { op: 'smoke_result', ok: false } }));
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
                ExitCode = request.GetProperty("ok").GetBoolean() ? 0 : 1;
                Close();
                return;
            }
            object response = op switch
            {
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
