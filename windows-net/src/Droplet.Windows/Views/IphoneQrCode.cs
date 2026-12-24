using System.IO;
using System.Windows.Media.Imaging;
using QRCoder;

namespace Droplet.Windows.Views;

/// <summary>The "Pair an iPhone" QR code, drawn with QRCoder: black on white, as cameras read best.</summary>
internal static class IphoneQrCode
{
    /// <summary>The link as a QR code image (low error correction keeps it small: it's read off a screen).</summary>
    public static BitmapImage Image(string link)
    {
        using var generator = new QRCodeGenerator();
        using var data = generator.CreateQrCode(link, QRCodeGenerator.ECCLevel.L);
        var png = new PngByteQRCode(data).GetGraphic(8, drawQuietZones: true);
        var image = new BitmapImage();
        using var stream = new MemoryStream(png);
        image.BeginInit();
        image.CacheOption = BitmapCacheOption.OnLoad;
        image.StreamSource = stream;
        image.EndInit();
        image.Freeze();
        return image;
    }
}
