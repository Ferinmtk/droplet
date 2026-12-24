using System.Net.WebSockets;
using System.Text;
using System.Threading.Channels;

namespace Droplet.Core.Iphone;

/// <summary>
/// An iPhone's data channel as the <see cref="WebSocket"/> a <see cref="Mesh.MeshLink"/>
/// reads and writes, so a connected iPhone is a link like any other in the mesh node: what
/// it sends (once it has proved who it is) is pushed in by the bridge, in order, and what
/// the node sends goes out as text frames on the channel.
/// </summary>
internal sealed class BrowserSocket(IphoneConn conn) : WebSocket
{
    readonly Channel<byte[]> inbox = Channel.CreateUnbounded<byte[]>(new UnboundedChannelOptions { SingleReader = true });
    byte[]? current;
    int offset;
    int state = (int)WebSocketState.Open;

    /// <summary>A text frame from the app, for the node.</summary>
    public void Push(string frame) => inbox.Writer.TryWrite(Encoding.UTF8.GetBytes(frame));

    /// <summary>The channel closed: the link reads a close.</summary>
    public void Ended()
    {
        inbox.Writer.TryComplete();
    }

    public override WebSocketCloseStatus? CloseStatus => State == WebSocketState.Open ? null : WebSocketCloseStatus.NormalClosure;

    public override string? CloseStatusDescription => null;

    public override WebSocketState State => (WebSocketState)Volatile.Read(ref state);

    public override string? SubProtocol => null;

    public override void Abort()
    {
        Volatile.Write(ref state, (int)WebSocketState.Aborted);
        inbox.Writer.TryComplete();
        conn.Close();
    }

    public override Task CloseAsync(WebSocketCloseStatus closeStatus, string? statusDescription, CancellationToken cancellationToken)
    {
        Volatile.Write(ref state, (int)WebSocketState.Closed);
        inbox.Writer.TryComplete();
        conn.Close();
        return Task.CompletedTask;
    }

    public override Task CloseOutputAsync(WebSocketCloseStatus closeStatus, string? statusDescription, CancellationToken cancellationToken) =>
        CloseAsync(closeStatus, statusDescription, cancellationToken);

    public override void Dispose()
    {
        inbox.Writer.TryComplete();
    }

    public override async Task<WebSocketReceiveResult> ReceiveAsync(ArraySegment<byte> buffer, CancellationToken cancellationToken)
    {
        if (current is null)
        {
            try
            {
                current = await inbox.Reader.ReadAsync(cancellationToken).ConfigureAwait(false);
                offset = 0;
            }
            catch (ChannelClosedException)
            {
                if (State == WebSocketState.Open)
                {
                    Volatile.Write(ref state, (int)WebSocketState.CloseReceived);
                }
                return new WebSocketReceiveResult(0, WebSocketMessageType.Close, true, WebSocketCloseStatus.NormalClosure, null);
            }
        }
        var n = Math.Min(buffer.Count, current.Length - offset);
        current.AsSpan(offset, n).CopyTo(buffer.AsSpan());
        offset += n;
        var end = offset >= current.Length;
        if (end)
        {
            current = null;
        }
        return new WebSocketReceiveResult(n, WebSocketMessageType.Text, end);
    }

    public override Task SendAsync(ArraySegment<byte> buffer, WebSocketMessageType messageType, bool endOfMessage, CancellationToken cancellationToken)
    {
        if (State != WebSocketState.Open || conn.IsClosed)
        {
            throw new WebSocketException(WebSocketError.InvalidState, "the iPhone's channel closed");
        }
        if (messageType != WebSocketMessageType.Text || !endOfMessage)
        {
            throw new WebSocketException(WebSocketError.InvalidMessageType, "only whole text frames go to an iPhone");
        }
        if (!conn.Channel.SendText(Encoding.UTF8.GetString(buffer)))
        {
            throw new WebSocketException(WebSocketError.ConnectionClosedPrematurely, "the iPhone's channel closed");
        }
        return Task.CompletedTask;
    }
}
