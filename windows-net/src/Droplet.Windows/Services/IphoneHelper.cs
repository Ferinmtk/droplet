using System.IO;
using System.Security.Cryptography;
using Droplet.Core.Iphone;
using Microsoft.Extensions.Logging;

namespace Droplet.Windows.Services;

/// <summary>
/// Where the iPhone link's helper (droplet-iphone.exe, docs/iphone.md) is. In the MSIX it's
/// next to droplet.exe. The plain single-file droplet.exe carries it inside, and writes it
/// once to the app's own folder, under a name with its hash, so an update brings its own.
/// </summary>
internal static class IphoneHelper
{
    const string Resource = "droplet-iphone.exe";

    /// <summary>The helper's path, or null when this build has none.</summary>
    public static string? Locate(string root, ILogger log)
    {
        var beside = Path.Combine(AppContext.BaseDirectory, IphoneTransport.HelperName);
        if (File.Exists(beside))
        {
            return beside;
        }
        using var res = typeof(IphoneHelper).Assembly.GetManifestResourceStream(Resource);
        if (res is null)
        {
            return null;
        }
        try
        {
            using var copy = new MemoryStream();
            res.CopyTo(copy);
            var bytes = copy.ToArray();
            var hash = Convert.ToHexStringLower(SHA256.HashData(bytes))[..12];
            var dir = Path.Combine(root, "iphone");
            Directory.CreateDirectory(dir);
            var path = Path.Combine(dir, $"droplet-iphone-{hash}.exe");
            if (!File.Exists(path) || new FileInfo(path).Length != bytes.Length)
            {
                var tmp = path + ".tmp";
                File.WriteAllBytes(tmp, bytes);
                File.Move(tmp, path, overwrite: true);
            }
            foreach (var old in Directory.GetFiles(dir, "droplet-iphone-*.exe").Where(f => !string.Equals(f, path, StringComparison.OrdinalIgnoreCase)))
            {
                try
                {
                    File.Delete(old);
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException)
                {
                    // still running from before an update: next time
                }
            }
            return path;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            log.LogWarning("iphone: can't write the iPhone link's helper: {Error}", e.Message);
            return null;
        }
    }
}
