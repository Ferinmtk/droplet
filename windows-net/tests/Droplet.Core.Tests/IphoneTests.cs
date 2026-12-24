using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using Droplet.Core.Common;
using Droplet.Core.Iphone;
using Droplet.Core.Mesh;
using Droplet.Core.Tests.Support;

namespace Droplet.Core.Tests;

/// <summary>
/// The iPhone link's protocol (docs/iphone.md §3) on Windows, as the reference's
/// agent/tests/test_webrtc.py and the Android app's IphoneTest: a fake web app (its key made
/// the way WebCrypto makes one) on a fake channel, against a real node. Pairing with the same
/// code on both sides, the challenge bound to the DTLS session, messages, links and files both
/// ways, the clipboard, Pause and unpairing. The transport itself is tested against real
/// browsers by tests/iphone/test_browser.mjs.
/// </summary>
public sealed class IphoneTests : IAsyncLifetime
{
    readonly string root = TestDirs.Make("iphone");
    readonly List<DotNetPeer> peers = [];

    public ValueTask InitializeAsync() => ValueTask.CompletedTask;

    public async ValueTask DisposeAsync()
    {
        foreach (var p in peers)
        {
            await p.DisposeAsync();
        }
        TestDirs.Remove(root);
    }

    /// <summary>The web app: a P-256 key, its own DTLS fingerprint, and what the PC sent it.</summary>
    sealed class Browser : IIphoneChannel, IDisposable
    {
        public Browser(string? dtlsFp = null, byte[]? pkcs8 = null)
        {
            DtlsFp = dtlsFp ?? Hex.Random(32);
            if (pkcs8 is not null)
            {
                Key.ImportPkcs8PrivateKey(pkcs8, out _);
            }
            Spki = Convert.ToBase64String(Key.ExportSubjectPublicKeyInfo());
            Fp = Fingerprint.Of(Key.ExportSubjectPublicKeyInfo());
        }

        public ECDsa Key { get; } = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        public string Spki { get; }
        public string Fp { get; }
        public BlockingCollection<object> Got { get; } = [];
        public volatile bool Closed;
        public IphoneConn Conn { get; set; } = null!;

        public string Address => "192.168.1.50";
        public string DtlsFp { get; }
        public long Buffered => 0;

        public bool SendText(string text)
        {
            Got.Add(text);
            return !Closed;
        }

        public bool SendBinary(ReadOnlySpan<byte> data)
        {
            Got.Add(data.ToArray());
            return !Closed;
        }

        public void Close() => Closed = true;

        public void Send(JsonObject msg) => Conn.OnText(msg.ToJsonString());

        /// <summary>WebCrypto's signature: raw r‖s, 64 bytes (or DER).</summary>
        public string Sign(byte[] data, bool raw = true) =>
            Convert.ToBase64String(Key.SignData(data, HashAlgorithmName.SHA256,
                raw ? DSASignatureFormat.IeeeP1363FixedFieldConcatenation : DSASignatureFormat.Rfc3279DerSequence));

        /// <summary>The next text frame of type <paramref name="t"/> (others before it are skipped).</summary>
        public JsonObject Next(string t, int seconds = 10)
        {
            var end = DateTime.UtcNow.AddSeconds(seconds);
            while (true)
            {
                var left = end - DateTime.UtcNow;
                object? f = null;
                if (left <= TimeSpan.Zero || !Got.TryTake(out f, left))
                {
                    Assert.Fail($"no {t}");
                }
                if (f is string s && Json.ParseObject(s) is { } m && m.Str("t") == t)
                {
                    return m;
                }
            }
        }

        public void Dispose()
        {
            Key.Dispose();
            Got.Dispose();
        }
    }

    async Task<(DotNetPeer Peer, IphoneBridge Bridge)> SetupAsync()
    {
        var peer = await DotNetPeer.StartAsync(Path.Combine(root, $"pc-{peers.Count}"), "t15", announce: false);
        peers.Add(peer);
        var bridge = peer.Node.UseIphoneBridge();
        bridge.FixedPort = 1739;
        return (peer, bridge);
    }

    static JsonObject Connect(IphoneBridge bridge, Browser b)
    {
        b.Conn = bridge.Opened(b);
        return b.Next("server-hello");
    }

    /// <summary>Pairs the way the web app does; returns the code both screens showed.</summary>
    static string Pair(MeshNode node, IphoneBridge bridge, Browser b, string relation = Perms.Own)
    {
        Connect(bridge, b);
        var nC = PairingCrypto.NewNonce();
        b.Send(new JsonObject
        {
            ["t"] = "pair", ["v"] = 1, ["key"] = b.Spki, ["name"] = "Ferrin's iPhone", ["os"] = "ios", ["token"] = bridge.NewToken(),
            ["commit"] = PairingCrypto.Commitment(nC),
        });
        var nR = b.Next("pair-nonce").Str("nonce")!;
        b.Send(new JsonObject
        {
            ["t"] = "pair-confirm", ["nonce"] = nC, ["sig"] = b.Sign(PairingCrypto.Transcript(b.Fp, node.Identity.Fingerprint, nC, nR)),
        });
        Assert.Equal("waiting", b.Next("pair-state").Str("state"));
        var req = Assert.Single(node.Incoming.Waiting());
        Assert.True(req.Browser);
        var code = PairingCrypto.Code(b.Fp, node.Identity.Fingerprint, nC, nR);
        Assert.Equal(code, req.Code); // both screens show the same code
        node.PairAnswer(req.Request, true, relation);
        Assert.Equal("accepted", b.Next("pair-state").Str("state"));
        return code;
    }

    static JsonObject Auth(MeshNode node, Browser b, bool raw = true)
    {
        b.Send(new JsonObject
        {
            ["t"] = "auth", ["v"] = 1, ["key"] = b.Spki, ["name"] = "Ferrin's iPhone", ["features"] = Json.Array(["cancel", "link", "rename"]),
            ["sig"] = b.Sign(IphoneProtocol.AuthTranscript(b.Fp, node.Identity.Fingerprint, b.DtlsFp, b.Conn.Nonce), raw),
        });
        var end = DateTime.UtcNow.AddSeconds(10);
        while (DateTime.UtcNow < end)
        {
            if (b.Got.TryTake(out var f, TimeSpan.FromSeconds(1)) && f is string s && Json.ParseObject(s) is { } m &&
                m.Str("t") is "welcome" or "auth-failed")
            {
                return m;
            }
        }
        Assert.Fail("no answer to auth");
        return [];
    }

    async Task<(DotNetPeer Peer, Browser B)> PairedAsync(string relation = Perms.Own)
    {
        var (peer, bridge) = await SetupAsync();
        var b = new Browser();
        Pair(peer.Node, bridge, b, relation);
        Assert.Equal("welcome", Auth(peer.Node, b).Str("t"));
        await Wait.For(() => peer.Node.OpenLink(b.Fp) is not null, 10, "the link");
        return (peer, b);
    }

    // --- the QR code ------------------------------------------------------------------

    [Fact]
    public async Task The_qr_code_says_where_this_pc_is_and_what_to_pin()
    {
        var (peer, bridge) = await SetupAsync();
        Assert.SkipWhen(bridge.Addresses().Count == 0, "no IPv4 address here");
        var link = bridge.QrLink()!;
        Assert.StartsWith("https://droplet.noxeratech.com/app/#pair=", link, StringComparison.Ordinal);
        var b64 = link[(link.IndexOf("#pair=", StringComparison.Ordinal) + 6)..].Replace('-', '+').Replace('_', '/');
        var data = Json.ParseObject(Convert.FromBase64String(b64.PadRight((b64.Length + 3) / 4 * 4, '=')))!;
        Assert.Equal(1, data.Int("v"));
        Assert.Equal("t15", data.Str("n"));
        Assert.Equal(peer.Node.PeerId, data.Str("i"));
        var f = data.Str("f")!.Replace('-', '+').Replace('_', '/');
        Assert.Equal(peer.Node.Identity.Fingerprint, Convert.ToHexStringLower(Convert.FromBase64String(f.PadRight((f.Length + 3) / 4 * 4, '='))));
        Assert.Equal(bridge.Addresses(), data.Strings("a"));
        Assert.Equal(1739, data.Int("p"));
        Assert.True(bridge.TokenOk(data.Str("t")));
        Assert.False(bridge.TokenOk("not-a-token"));
    }

    // --- pairing and who it is ----------------------------------------------------------

    [Fact]
    public async Task An_iphone_pairs_with_the_same_code_and_then_proves_who_it_is()
    {
        var (peer, bridge) = await SetupAsync();
        var node = peer.Node;
        using var b = new Browser();
        var hello = Connect(bridge, b);
        Assert.Equal(node.Identity.Fingerprint, hello.Str("fp"));
        Assert.Equal("windows", hello.Str("os"));
        // not paired yet
        b.Send(new JsonObject
        {
            ["t"] = "auth", ["v"] = 1, ["key"] = b.Spki, ["name"] = "x",
            ["sig"] = b.Sign(IphoneProtocol.AuthTranscript(b.Fp, node.Identity.Fingerprint, b.DtlsFp, hello.Str("nonce")!)),
        });
        Assert.False(b.Next("auth-failed").Bool("paired"));
        b.Conn.Close();

        var code = Pair(node, bridge, b);
        Assert.Equal(4, code.Length);
        var e = node.Trust.Get(b.Fp)!;
        Assert.True(e.IsBrowser);
        Assert.Equal("Ferrin's iPhone", e.Name);
        Assert.Equal("", e.CertPem);
        Assert.Null(node.Trusted(b.Fp)); // a browser is never a TLS peer

        var welcome = Auth(node, b);
        Assert.Equal("welcome", welcome.Str("t"));
        Assert.Equal(node.PeerId, welcome.Str("id"));
        Assert.NotNull(welcome["perm"] as JsonObject);
        Assert.Contains("link", welcome.Strings("features")!);
        await Wait.For(() => node.OpenLink(b.Fp) is not null, 10, "the link");
        Assert.Equal("webrtc", node.OpenLink(b.Fp)!.Kind);
    }

    [Fact]
    public async Task A_pairing_needs_a_token_from_a_qr_code_shown_here()
    {
        var (_, bridge) = await SetupAsync();
        using var b = new Browser();
        Connect(bridge, b);
        b.Send(new JsonObject
        {
            ["t"] = "pair", ["v"] = 1, ["key"] = b.Spki, ["name"] = "x", ["token"] = "made-up", ["commit"] = PairingCrypto.Commitment(PairingCrypto.NewNonce()),
        });
        Assert.Contains("expired", b.Next("pair-failed").Str("error"), StringComparison.Ordinal);
    }

    [Fact]
    public async Task The_proof_is_bound_to_this_dtls_session()
    {
        var (peer, bridge) = await SetupAsync();
        var node = peer.Node;
        using var b = new Browser();
        Pair(node, bridge, b);
        b.Conn.Close();
        // someone relaying the app's messages has their own DTLS certificate
        using var relay = new Browser();
        var hello = Connect(bridge, relay);
        relay.Send(new JsonObject
        {
            ["t"] = "auth", ["v"] = 1, ["key"] = b.Spki, ["name"] = "x",
            ["sig"] = b.Sign(IphoneProtocol.AuthTranscript(b.Fp, node.Identity.Fingerprint, b.DtlsFp, hello.Str("nonce")!)),
        });
        Assert.True(relay.Next("auth-failed").Bool("paired"));
        Assert.True(relay.Closed);
        // and a DER signature is fine too
        using var again = new Browser(b.DtlsFp);
        var h2 = Connect(bridge, again);
        again.Send(new JsonObject
        {
            ["t"] = "auth", ["v"] = 1, ["key"] = b.Spki, ["name"] = "x",
            ["sig"] = b.Sign(IphoneProtocol.AuthTranscript(b.Fp, node.Identity.Fingerprint, b.DtlsFp, h2.Str("nonce")!), raw: false),
        });
        Assert.Equal("welcome", again.Next("welcome").Str("t"));
    }

    // --- messages, links, files and the clipboard ------------------------------------------

    [Fact]
    public async Task Messages_go_both_ways()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        b.Send(new JsonObject { ["t"] = "text", ["id"] = "msg-0001", ["body"] = "hi from the iPhone", ["ts"] = 1.0 });
        Assert.Equal("msg-0001", b.Next("ack").Str("id"));
        await Wait.For(() => peer.Node.Chat.Recent().Any(c => c.Body == "hi from the iPhone" && c.Dir == "in"), 10, "the message");

        var job = peer.Node.SendText(b.Fp, "hello iPhone");
        var got = b.Next("text");
        Assert.Equal("hello iPhone", got.Str("body"));
        b.Send(new JsonObject { ["t"] = "ack", ["id"] = got.Str("id") });
        await Wait.For(() => peer.Node.Outbox.Get(job.Id)?.State == JobState.Done, 10, "delivered");
    }

    [Fact]
    public async Task What_waits_for_an_iphone_goes_when_it_connects()
    {
        var (peer, bridge) = await SetupAsync();
        using var b = new Browser();
        Pair(peer.Node, bridge, b);
        b.Conn.Close();
        var job = peer.Node.SendText(b.Fp, "while you were away");
        await Task.Delay(500);
        Assert.Equal(JobState.Queued, peer.Node.Outbox.Get(job.Id)?.State);
        using var back = new Browser(pkcs8: b.Key.ExportPkcs8PrivateKey());
        Connect(bridge, back);
        Assert.Equal("welcome", Auth(peer.Node, back).Str("t"));
        var got = back.Next("text");
        Assert.Equal("while you were away", got.Str("body"));
        back.Send(new JsonObject { ["t"] = "ack", ["id"] = got.Str("id") });
        await Wait.For(() => peer.Node.Outbox.Get(job.Id)?.State == JobState.Done, 10, "delivered");
    }

    [Fact]
    public async Task A_link_from_your_own_iphone_opens_here()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        b.Send(new JsonObject { ["t"] = "link", ["id"] = "link-0001", ["url"] = "https://example.com/from-iphone", ["ts"] = 1.0 });
        Assert.Equal("link-0001", b.Next("ack").Str("id"));
        await Wait.For(() => peer.Fakes.Browser.Opened.Contains("https://example.com/from-iphone"), 10, "opened");
    }

    [Fact]
    public async Task A_file_from_the_iphone_is_saved_and_acknowledged()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        var data = RandomNumberGenerator.GetBytes(40_000);
        var fid = Hex.Random(16);
        b.Send(new JsonObject { ["t"] = "file", ["id"] = fid, ["name"] = "Homework.jpg", ["size"] = data.Length, ["mime"] = "image/jpeg" });
        var key = Convert.FromHexString(fid[..16]);
        for (var at = 0; at < data.Length; at += IphoneProtocol.Chunk)
        {
            var n = Math.Min(IphoneProtocol.Chunk, data.Length - at);
            b.Conn.OnBinary([.. key, .. data.AsSpan(at, n)]);
        }
        b.Send(new JsonObject { ["t"] = "file-end", ["id"] = fid });
        Assert.Equal(fid, b.Next("ack").Str("id"));
        Assert.Equal(data, await File.ReadAllBytesAsync(Path.Combine(peer.Downloads, "Homework.jpg")));
        Assert.Equal(TransferState.Done, peer.Node.Transfers.Get(fid)?.State);
        // sent again (the ack was lost): acknowledged, not saved twice
        b.Send(new JsonObject { ["t"] = "file", ["id"] = fid, ["name"] = "Homework.jpg", ["size"] = data.Length, ["mime"] = "image/jpeg" });
        Assert.Equal(fid, b.Next("ack").Str("id"));
        Assert.Single(Directory.GetFiles(peer.Downloads));
    }

    [Fact]
    public async Task A_file_that_comes_short_is_refused()
    {
        var (_, b) = await PairedAsync();
        using var _b = b;
        var fid = Hex.Random(16);
        b.Send(new JsonObject { ["t"] = "file", ["id"] = fid, ["name"] = "x.bin", ["size"] = 100, ["mime"] = "application/octet-stream" });
        b.Conn.OnBinary([.. Convert.FromHexString(fid[..16]), .. new byte[60]]);
        b.Send(new JsonObject { ["t"] = "file-end", ["id"] = fid });
        Assert.Contains("60 of 100", b.Next("nack").Str("error"), StringComparison.Ordinal);
    }

    [Fact]
    public async Task A_file_goes_to_the_iphone_over_the_channel()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        var src = Path.Combine(root, "Payslip_October.pdf");
        await File.WriteAllBytesAsync(src, RandomNumberGenerator.GetBytes(50_000));
        var job = peer.Node.SendFile(b.Fp, src);
        var offer = b.Next("file");
        var fid = offer.Str("id")!;
        Assert.Equal("Payslip_October.pdf", offer.Str("name"));
        Assert.Equal(50_000, offer.Int("size"));
        using var output = new MemoryStream();
        var end = DateTime.UtcNow.AddSeconds(10);
        while (DateTime.UtcNow < end && b.Got.TryTake(out var f, TimeSpan.FromSeconds(5)))
        {
            if (f is byte[] bytes)
            {
                Assert.Equal(fid[..16], Convert.ToHexStringLower(bytes, 0, 8));
                Assert.True(bytes.Length <= 8 + IphoneProtocol.Chunk);
                output.Write(bytes, 8, bytes.Length - 8);
            }
            else if (Json.ParseObject((string)f)?.Str("t") == "file-end")
            {
                break;
            }
        }
        Assert.Equal(await File.ReadAllBytesAsync(src), output.ToArray());
        b.Send(new JsonObject { ["t"] = "ack", ["id"] = fid });
        await Wait.For(() => peer.Node.Outbox.Get(job.Id)?.State == JobState.Done, 10, "delivered");
    }

    [Fact]
    public async Task The_iphones_clipboard_is_applied_and_answered_even_with_clipboard_sync_off()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        b.Send(new JsonObject { ["t"] = "clip", ["id"] = "clip-0001", ["text"] = "M-PESA code QJK7XH2L5P" });
        Assert.Equal("clip-0001", b.Next("ack").Str("id"));
        Assert.Contains("M-PESA code QJK7XH2L5P", peer.Fakes.Clipboard.Written);
    }

    [Fact]
    public async Task Someone_elses_iphone_gets_no_clipboard_in()
    {
        var (peer, b) = await PairedAsync(Perms.Other);
        using var _ = b;
        b.Send(new JsonObject { ["t"] = "clip", ["id"] = "clip-0002", ["text"] = "secret" });
        var no = b.Next("nack");
        Assert.Equal("clipboard", no.Str("cap"));
        Assert.DoesNotContain("secret", peer.Fakes.Clipboard.Written);
    }

    [Fact]
    public async Task The_clipboard_goes_to_the_iphone_when_sent_on_purpose()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        Assert.Equal("webrtc", await peer.Node.ClipAsync(b.Fp, "from the PC"));
        Assert.Equal("from the PC", b.Next("clip").Str("text"));
        await Assert.ThrowsAsync<ArgumentException>(() => peer.Node.ClipAsync(b.Fp, new string('a', MeshProtocol.MaxClip - 10)));
    }

    [Fact]
    public async Task A_paused_iphone_is_refused_and_told()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        peer.Node.SetPerms(b.Fp, paused: true);
        Assert.True(b.Next("perm").Bool("paused"));
        b.Send(new JsonObject { ["t"] = "text", ["id"] = "msg-0002", ["body"] = "anyone?", ["ts"] = 1.0 });
        var no = b.Next("refused");
        Assert.Equal("paused", no.Str("why"));
        Assert.Equal("msg-0002", no.Str("id"));
    }

    [Fact]
    public async Task A_ring_reaches_the_iphone()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        Assert.Equal("webrtc", await peer.Node.RingAsync(b.Fp));
        b.Next("ring");
        b.Send(new JsonObject { ["t"] = "ring" });
        await Wait.For(() => peer.Fakes.Sound.Rings > 0, 10, "ringing here");
    }

    [Fact]
    public async Task Unpairing_tells_a_connected_iphone()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        await peer.Node.UnpairAsync(b.Fp);
        b.Next("unpair");
        Assert.Null(peer.Node.Trust.Get(b.Fp));
    }

    [Fact]
    public async Task The_iphone_saying_unpair_removes_it()
    {
        var (peer, b) = await PairedAsync();
        using var _ = b;
        b.Send(new JsonObject { ["t"] = "unpair" });
        await Wait.For(() => peer.Node.Trust.Get(b.Fp) is null, 10, "removed");
    }

    [Fact]
    public async Task A_paired_iphone_survives_a_restart()
    {
        var (peer, bridge) = await SetupAsync();
        using var b = new Browser();
        Pair(peer.Node, bridge, b);
        var again = new TrustList(Path.Combine(peer.Root, "mesh", "trust.json"), peer.Node.Identity.Fingerprint);
        var e = again.Get(b.Fp)!;
        Assert.True(e.IsBrowser);
        Assert.Equal(b.Spki, e.Key);
    }

    [Fact]
    public void A_browser_key_must_be_p256()
    {
        using var p384 = ECDsa.Create(ECCurve.NamedCurves.nistP384);
        Assert.Throws<FormatException>(() => TrustEntry.P256Spki(Convert.ToBase64String(p384.ExportSubjectPublicKeyInfo())));
        Assert.Throws<FormatException>(() => TrustEntry.P256Spki("not base64!"));
        using var p256 = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        Assert.Equal(p256.ExportSubjectPublicKeyInfo(), TrustEntry.P256Spki(Convert.ToBase64String(p256.ExportSubjectPublicKeyInfo())));
    }

    [Fact]
    public void Frames_go_as_utf8_not_escapes()
    {
        var frame = IphoneProtocol.Encode(new JsonObject { ["t"] = "clip", ["text"] = "é ✓" });
        Assert.Contains("é ✓", frame, StringComparison.Ordinal);
        Assert.Equal(Encoding.UTF8.GetByteCount(frame), Json.ToUtf8(new JsonObject { ["t"] = "clip", ["text"] = "é ✓" }).Length);
    }
}
