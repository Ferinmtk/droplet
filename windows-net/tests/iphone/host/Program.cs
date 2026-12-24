// A .NET mesh node with the iPhone link on, driven by test_browser.mjs over stdin and stdout:
// one JSON object a line each way. It says {"t":"ready","link"} (the QR code's link) once it
// listens, then what happens (pair, text, file, clip, job); it takes {"cmd":…}: accept, text,
// file, clip, unpair, quit.
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Droplet.Core.Common;
using Droplet.Core.Mesh;
using Droplet.Core.Platform;
using Droplet.Core.Remote;
using Microsoft.Extensions.Logging;

var root = args.Length > 0 ? args[0] : Path.Combine(Path.GetTempPath(), "droplet-iphone-host-" + Guid.NewGuid().ToString("N"));
Directory.CreateDirectory(root);
var output = Console.Out;
var outGate = new Lock();
void Say(JsonObject o)
{
    lock (outGate)
    {
        output.WriteLine(o.ToJsonString());
        output.Flush();
    }
}

using var logs = LoggerFactory.Create(b => b.AddProvider(new StderrLogs()));
var clipboard = new MemClipboard(text => Say(new JsonObject { ["t"] = "clip", ["text"] = text }));
var services = new PlatformServices { Clipboard = clipboard };
await using var dispatcher = new RemoteDispatcher(services, () => new HashSet<string>(), () => "winhost", logs.CreateLogger("droplet.remote"));
var node = new MeshNode(new NoHubHost("winhost"), new MeshOptions
{
    ConfigDir = Path.Combine(root, "mesh"),
    DataDir = Path.Combine(root, "mesh", "data"),
    Downloads = Path.Combine(root, "Downloads"),
    Announce = false,
    Gateways = () => [],
    RetryEvery = TimeSpan.FromSeconds(2),
    Iphone = true,
    IphoneHelper = Environment.GetEnvironmentVariable("DROPLET_IPHONE_HELPER"),
    LoggerFactory = logs,
}, dispatcher, services);
node.PairingRequested += r => Say(new JsonObject { ["t"] = "pair", ["request"] = r.Request, ["code"] = r.Code, ["browser"] = r.Browser, ["name"] = r.Name });
node.TextReceived += c => Say(new JsonObject { ["t"] = "text", ["body"] = c.Body });
node.FileReceived += (_, path) => Say(new JsonObject
{
    ["t"] = "file", ["name"] = Path.GetFileName(path), ["sha256"] = Convert.ToHexStringLower(SHA256.HashData(File.ReadAllBytes(path))),
});
node.JobFinished += j => Say(new JsonObject { ["t"] = "job", ["id"] = j.Id, ["kind"] = j.Kind, ["state"] = j.State, ["error"] = j.Error });
await node.StartAsync();
if (node.Iphone?.QrLink() is not { } link)
{
    Say(new JsonObject { ["t"] = "error", ["error"] = node.IphoneOff ?? "no address an iPhone could reach" });
    await node.DisposeAsync();
    return 1;
}
Say(new JsonObject { ["t"] = "ready", ["link"] = link, ["port"] = node.Iphone.Port, ["fp"] = node.Identity.Fingerprint });

string IphoneFp() => node.Trust.All().First(e => e.IsBrowser).Fp;
while (Console.In.ReadLine() is { } line)
{
    if (Json.ParseObject(line) is not { } cmd)
    {
        continue;
    }
    try
    {
        switch (cmd.Str("cmd"))
        {
            case "accept":
                node.PairAnswer(cmd.Str("request")!, true, Perms.Own);
                break;
            case "text":
                Say(new JsonObject { ["t"] = "queued", ["id"] = node.SendText(IphoneFp(), cmd.Str("body")!).Id });
                break;
            case "file":
                Say(new JsonObject { ["t"] = "queued", ["id"] = node.SendFile(IphoneFp(), cmd.Str("path")!).Id });
                break;
            case "clip":
                Say(new JsonObject { ["t"] = "clip-sent", ["route"] = await node.ClipAsync(IphoneFp(), cmd.Str("text")!) });
                break;
            case "unpair":
                Say(new JsonObject { ["t"] = "unpaired", ["told"] = await node.UnpairAsync(IphoneFp()) });
                break;
            case "quit":
                await node.DisposeAsync();
                return 0;
        }
    }
    catch (Exception e)
    {
        Say(new JsonObject { ["t"] = "error", ["error"] = e.Message });
    }
}
await node.DisposeAsync();
return 0;

/// <summary>A clipboard in memory that says what was put on it.</summary>
sealed class MemClipboard(Action<string> written) : IClipboard
{
    string text = "";
    uint seq;

    public uint Sequence => seq;

    public bool TryReadText(out string value)
    {
        value = text;
        return true;
    }

    public void WriteText(string value)
    {
        text = value;
        seq++;
        written(value);
    }
}

/// <summary>Log lines to stderr, which the test passes through.</summary>
sealed class StderrLogs : ILoggerProvider
{
    public ILogger CreateLogger(string categoryName) => new Logger(categoryName);

    public void Dispose()
    {
    }

    sealed class Logger(string category) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => logLevel >= LogLevel.Information;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) =>
            Console.Error.WriteLine($"{logLevel} {category}: {formatter(state, exception)}");
    }
}
