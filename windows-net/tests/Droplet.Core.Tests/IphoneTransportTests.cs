using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using Droplet.Core.Iphone;
using Droplet.Core.Mesh;

namespace Droplet.Core.Tests;

/// <summary>
/// The iPhone link's transport (the Go helper process, driven from .NET). Its browser side is tested
/// with real browsers by tests/iphone/test_browser.mjs; here, that it loads, listens, and
/// answers a browser's ICE check signed with the ufrag it chose for this side, and goes when the app does.
/// </summary>
public sealed class IphoneTransportTests : IDisposable
{
    readonly string dir = TestDirs.Make("iphone-transport");

    public void Dispose() => TestDirs.Remove(dir);

    static void NeedLibrary()
    {
        var why = IphoneTransport.Find() is null ? $"the iPhone link's helper ({IphoneTransport.HelperName}) wasn't built" : null;
        // CI builds the library and sets this, so a missing one fails there instead of skipping
        if (why is not null && Environment.GetEnvironmentVariable("DROPLET_IPHONE_REQUIRED") == "1")
        {
            Assert.Fail(why);
        }
        Assert.SkipWhen(why is not null, why ?? "");
    }

    [Fact]
    public void The_mesh_key_signs_a_digest_its_certificate_verifies()
    {
        using var id = MeshIdentity.LoadOrCreate(new FileIdentityStore(dir));
        var digest = SHA256.HashData("handshake"u8);
        var sig = id.SignDigest(digest);
        using var cert = X509CertificateLoader.LoadCertificate(id.Der);
        using var pub = cert.GetECDsaPublicKey()!;
        Assert.True(pub.VerifyHash(digest, sig, DSASignatureFormat.Rfc3279DerSequence));
    }

    [Fact]
    public async Task It_answers_a_browsers_ice_check_on_its_udp_port()
    {
        NeedLibrary();
        using var id = MeshIdentity.LoadOrCreate(new FileIdentityStore(dir));
        using var transport = IphoneTransport.Start(id, 0, 1, _ => null);
        Assert.True(transport.Port > 0);

        var address = Here();
        using var udp = new UdpClient(new IPEndPoint(address, 0));
        var to = new IPEndPoint(address, transport.Port);
        var local = "droplet+v1/" + RandomIce(24);
        var check = Stun.BindingRequest($"{local}:{RandomIce(8)}", local, out var tx);
        byte[]? answer = null;
        for (var i = 0; i < 25 && answer is null; i++)
        {
            await udp.SendAsync(check, to);
            using var cts = new CancellationTokenSource(TimeSpan.FromMilliseconds(300));
            try
            {
                var r = await udp.ReceiveAsync(cts.Token);
                if (r.Buffer.Length >= 20 && r.Buffer.AsSpan(8, 12).SequenceEqual(tx))
                {
                    answer = r.Buffer;
                }
            }
            catch (OperationCanceledException)
            {
            }
        }
        Assert.NotNull(answer);
        Assert.Equal(0x0101, BinaryPrimitives.ReadUInt16BigEndian(answer)); // Binding success
        Assert.True(Stun.IntegrityOk(answer, local), "the answer is signed with the ufrag as the password");
    }

    [Fact]
    public async Task A_check_for_a_ufrag_of_another_scheme_gets_no_answer()
    {
        NeedLibrary();
        using var id = MeshIdentity.LoadOrCreate(new FileIdentityStore(dir));
        using var transport = IphoneTransport.Start(id, 0, 1, _ => null);
        var address = Here();
        using var udp = new UdpClient(new IPEndPoint(address, 0));
        var local = "someone/" + RandomIce(24);
        var check = Stun.BindingRequest($"{local}:{RandomIce(8)}", local, out _);
        await udp.SendAsync(check, new IPEndPoint(address, transport.Port));
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(1));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(async () => await udp.ReceiveAsync(cts.Token));
    }

    /// <summary>A LAN address of this machine, as a browser would reach it; loopback when there's none.</summary>
    static IPAddress Here() =>
        Droplet.Core.Common.Addresses.Lan().Select(a => IPAddress.TryParse(a, out var ip) ? ip : null)
            .FirstOrDefault(ip => ip is { AddressFamily: AddressFamily.InterNetwork } && !IPAddress.IsLoopback(ip)) ?? IPAddress.Loopback;

    static string RandomIce(int n)
    {
        const string chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        return new string(Enumerable.Range(0, n).Select(_ => chars[RandomNumberGenerator.GetInt32(chars.Length)]).ToArray());
    }

    /// <summary>Just enough STUN (RFC 8489, 8445) to send a browser's connectivity check.</summary>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Security", "CA5350", Justification = "STUN's MESSAGE-INTEGRITY is HMAC-SHA1 by definition")]
    static class Stun
    {
        const uint Magic = 0x2112A442;

        public static byte[] BindingRequest(string username, string password, out byte[] tx)
        {
            tx = RandomNumberGenerator.GetBytes(12);
            var attrs = new List<byte>();
            Attr(attrs, 0x0006, Encoding.UTF8.GetBytes(username));
            var prio = new byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(prio, 1853824767);
            Attr(attrs, 0x0024, prio);
            Attr(attrs, 0x802A, RandomNumberGenerator.GetBytes(8)); // ICE-CONTROLLING
            Attr(attrs, 0x0025, []);                                // USE-CANDIDATE
            var msg = Header(0x0001, attrs.Count + 24, tx).Concat(attrs).ToList();
            var mac = HMACSHA1.HashData(Encoding.UTF8.GetBytes(password), msg.ToArray());
            Attr(attrs, 0x0008, mac);
            msg = Header(0x0001, attrs.Count + 8, tx).Concat(attrs).ToList();
            var crc = new byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(crc, Crc32(msg.ToArray()) ^ 0x5354554e);
            Attr(attrs, 0x8028, crc);
            return [.. Header(0x0001, attrs.Count, tx), .. attrs];
        }

        public static bool IntegrityOk(byte[] m, string password)
        {
            var pos = 20;
            while (pos + 4 <= m.Length)
            {
                var type = BinaryPrimitives.ReadUInt16BigEndian(m.AsSpan(pos));
                var len = BinaryPrimitives.ReadUInt16BigEndian(m.AsSpan(pos + 2));
                if (type == 0x0008)
                {
                    var copy = m[..pos];
                    BinaryPrimitives.WriteUInt16BigEndian(copy.AsSpan(2), (ushort)(pos - 20 + 24));
                    var mac = HMACSHA1.HashData(Encoding.UTF8.GetBytes(password), copy);
                    return mac.AsSpan().SequenceEqual(m.AsSpan(pos + 4, 20));
                }
                pos += 4 + ((len + 3) & ~3);
            }
            return false;
        }

        static byte[] Header(ushort type, int length, byte[] tx)
        {
            var h = new byte[20];
            BinaryPrimitives.WriteUInt16BigEndian(h, type);
            BinaryPrimitives.WriteUInt16BigEndian(h.AsSpan(2), (ushort)length);
            BinaryPrimitives.WriteUInt32BigEndian(h.AsSpan(4), Magic);
            tx.CopyTo(h, 8);
            return h;
        }

        static void Attr(List<byte> to, ushort type, byte[] value)
        {
            var h = new byte[4];
            BinaryPrimitives.WriteUInt16BigEndian(h, type);
            BinaryPrimitives.WriteUInt16BigEndian(h.AsSpan(2), (ushort)value.Length);
            to.AddRange(h);
            to.AddRange(value);
            while (to.Count % 4 != 0)
            {
                to.Add(0);
            }
        }

        static uint Crc32(byte[] data)
        {
            var crc = 0xFFFFFFFFu;
            foreach (var b in data)
            {
                crc ^= b;
                for (var k = 0; k < 8; k++)
                {
                    crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320u : crc >> 1;
                }
            }
            return ~crc;
        }
    }
}
