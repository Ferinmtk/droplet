using System.Net.Http;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Droplet.Core.Mesh;
using Droplet.Windows.Services;

namespace Droplet.Windows.Views;

/// <summary>
/// droplet's main window: the devices and how each is reached, what can be done with them,
/// devices asking to pair, and pairing a new one (both sides compare a four-digit code).
/// </summary>
public partial class DevicesWindow : Window
{
    readonly App app;
    readonly DispatcherTimer pairPoll;
    readonly DispatcherTimer gatewayScan;
    bool scanning;
    string? selectedKey;
    string deviceKey = "", requestKey = "", nearbyKey = "";
    string? pairRequest;
    string pairPeer = "";
    bool selecting;
    readonly HashSet<string> chosen = [];
    string transfersKey = "";

    internal DevicesWindow(App app)
    {
        this.app = app;
        InitializeComponent();
        Card.SendFilesButton.Click += SendFiles_Click;
        Card.MessageButton.Click += Message_Click;
        Card.LinkButton.Click += Link_Click;
        Card.NicknameButton.Click += Nickname_Click;
        Card.CancelRequested += id => _ = Host.CancelTransferAsync(id);
        app.Host.TransfersChanged += ShowTransfers;
        Card.ClipboardButton.Click += Clipboard_Click;
        Card.RingButton.Click += Ring_Click;
        Card.PauseButton.Click += Pause_Click;
        Card.PermissionsButton.Click += Permissions_Click;
        Card.UnpairButton.Click += Unpair_Click;
        pairPoll = new DispatcherTimer(TimeSpan.FromSeconds(1), DispatcherPriority.Normal, (_, _) => PollPairing(), Dispatcher);
        // while pairing is open: ask the gateway who it is, for a phone's hotspot (docs/mesh.md §9.10)
        gatewayScan = new DispatcherTimer(TimeSpan.FromSeconds(5), DispatcherPriority.Background, (_, _) => _ = ScanGatewaysAsync(), Dispatcher);
        app.Host.Changed += Refresh;
        Closed += (_, _) =>
        {
            app.Host.Changed -= Refresh;
            app.Host.TransfersChanged -= ShowTransfers;
            pairPoll.Stop();
            gatewayScan.Stop();
        };
        Refresh();
    }

    AppHost Host => app.Host;

    Destination? Selected => (List.SelectedItem as DeviceRow)?.Item as Destination;

    /// <summary>Shows what's current.</summary>
    internal void Refresh()
    {
        var tray = Host.Tray;
        StatusText.Text = tray.Tooltip().Replace("droplet — ", "", StringComparison.Ordinal);
        // the hub's web app: only for a PC that has a hub (it's optional, and hidden until then)
        WebButton.Visibility = tray.UsesHub ? Visibility.Visible : Visibility.Collapsed;
        RingBanner.Visibility = tray.RingingFrom is null ? Visibility.Collapsed : Visibility.Visible;
        RingText.Text = $"{tray.RingingFrom} is ringing this PC.";
        ControlBanner.Visibility = tray.ControlledBy is null || tray.RemotePaused ? Visibility.Collapsed : Visibility.Visible;
        ControlText.Text = $"{tray.ControlledBy} is controlling this PC (or did in the last two minutes).";
        PausedBanner.Visibility = tray.PausedAll ? Visibility.Visible : Visibility.Collapsed;

        // the list is rebuilt only when it changed, so selection, focus and scrolling stay put
        var rows = Host.Destinations.Select(d => new DeviceRow(d.Name, RowRoute(d), d.Online, d.Os, d, d.RealName, selecting, chosen.Contains(d.Key))).ToList();
        if (Changed(ref deviceKey, rows.Select(r =>
                $"{((Destination)r.Item).Key}|{r.Name}|{r.RealName}|{r.Route}|{r.Online}|{r.Os}|{r.Selecting}|{r.Checked}|{SharingKey((Destination)r.Item)}")))
        {
            List.ItemsSource = rows;
            List.SelectedItem = rows.FirstOrDefault(r => ((Destination)r.Item).Key == selectedKey) ?? (selectedKey is null ? rows.FirstOrDefault() : null);
        }
        EmptyText.Visibility = rows.Count == 0 && PairCard.Visibility != Visibility.Visible ? Visibility.Visible : Visibility.Collapsed;

        var mesh = Host.Engine?.Mesh;
        var requests = mesh?.Incoming.Waiting()
            .Select(r => new RequestRow($"{r.Name} wants to pair{(r.Browser ? " (iPhone)" : r.Os.Length > 0 ? $" ({r.Os})" : "")}", r.Code, r.Request, r.Name)).ToList() ?? [];
        if (Changed(ref requestKey, requests.Select(r => r.Request + r.Code)))
        {
            Requests.ItemsSource = requests;
        }
        RequestsCard.Visibility = requests.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        if (mesh is not null)
        {
            var trusted = mesh.Trust.All().Select(t => t.Fp).ToHashSet();
            var nearby = mesh.Nearby.Where(s => !trusted.Contains(s.Fp)).GroupBy(s => s.Fp).Select(g => g.First())
                .Select(s => new NearbyRow(s.Name, $"{(s.Os.Length > 0 ? s.Os + " · " : "")}{string.Join(", ", s.Addresses)}", s.Fp)).ToList();
            if (Changed(ref nearbyKey, nearby.Select(n => n.Target + n.Name + n.Detail)))
            {
                Nearby.ItemsSource = nearby;
            }
            NoNearby.Visibility = nearby.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        ShowDetail();
    }

    /// <summary>The line under a device's name: how it's reached, and whether it's paused or someone else's.</summary>
    internal static string RowRoute(Destination d)
    {
        if (d.IsHub)
        {
            return d.Online ? "files and messages go here" : "offline";
        }
        var route = d.Paused ? "paused" : d.PausedByPeer ? $"{d.Route} · paused by it" : d.Route;
        return d.Other ? $"{route} · someone else's" : route;
    }

    /// <summary>What the detail card shows about sharing, so a change rebuilds the list (and the card) even when the line under the name stays.</summary>
    static string SharingKey(Destination d) =>
        string.Join(",", Perms.Capabilities.Select(c => d.Allow?.GetValueOrDefault(c, true) == false ? "0" : "1")) +
        $"|{d.Paused}|{d.PausedByPeer}|{d.Other}|{d.Refused}|{d.Caps.Count}|" +
        (d.Remote is { } r ? string.Join(",", r.Allow.Select(p => $"{p.Key}={p.Value}")) : "-");

    static bool Changed(ref string last, IEnumerable<string> parts)
    {
        var now = string.Join("\n", parts);
        if (now == last)
        {
            return false;
        }
        last = now;
        return true;
    }

    void ShowDetail()
    {
        if (selecting)
        {
            DetailCard.Visibility = Visibility.Collapsed;
            SeveralCard.Visibility = Visibility.Visible;
            ShowSeveral();
            return;
        }
        SeveralCard.Visibility = Visibility.Collapsed;
        if (Selected is not { } d)
        {
            DetailCard.Visibility = Visibility.Collapsed;
            return;
        }
        selectedKey = d.Key;
        DetailCard.Visibility = Visibility.Visible;
        Card.Show(d, Host.Tray.PausedAll);
        transfersKey = "";
        ShowTransfers();
    }

    /// <summary>The files on their way to or from the device shown (at most 4 times a second while they move).</summary>
    void ShowTransfers()
    {
        if (selecting || Selected is not { } d)
        {
            return;
        }
        var rows = d.Fp is { } fp ? Host.TransferRows(fp) : [];
        if (Changed(ref transfersKey, rows.Select(r => $"{r.Id}|{r.Percent}|{r.Status}|{r.CanCancel}")))
        {
            Card.ShowTransfers(rows);
        }
    }

    // --- several devices at once ---------------------------------------------------------------------

    List<Destination> Chosen => Host.Destinations.Where(d => chosen.Contains(d.Key)).ToList();

    void Select_Click(object sender, RoutedEventArgs e)
    {
        selecting = !selecting;
        SelectButton.Content = selecting ? "Done" : "Select";
        ListTitle.Text = selecting ? "Tick the devices to send to" : "Your devices";
        if (selecting && Selected is { } d && chosen.Count == 0)
        {
            chosen.Add(d.Key);
        }
        SeveralResults.ItemsSource = null;
        SeveralSummary.Visibility = Visibility.Collapsed;
        deviceKey = "";
        Refresh();
    }

    void Check_Click(object sender, RoutedEventArgs e)
    {
        if (sender is CheckBox { Tag: Destination d } box)
        {
            if (box.IsChecked == true)
            {
                chosen.Add(d.Key);
            }
            else
            {
                chosen.Remove(d.Key);
            }
            deviceKey = "";
            Refresh();
        }
    }

    void AllMine_Click(object sender, RoutedEventArgs e)
    {
        chosen.Clear();
        foreach (var d in Destinations.Mine(Host.Destinations, Perms.Files))
        {
            chosen.Add(d.Key);
        }
        deviceKey = "";
        Refresh();
    }

    void None_Click(object sender, RoutedEventArgs e)
    {
        chosen.Clear();
        deviceKey = "";
        Refresh();
    }

    void ShowSeveral()
    {
        var n = Chosen.Count;
        SeveralTitle.Text = n switch
        {
            0 => "Pick devices to send to",
            1 => "1 device",
            _ => $"{n} devices",
        };
        foreach (var b in new[] { SeveralFiles, SeveralMessage, SeveralLink, SeveralClip })
        {
            b.IsEnabled = n > 0;
        }
    }

    async Task SendSeveralAsync(string what, Func<Destination, Task<Core.Mesh.DeviceResult>> one)
    {
        var dests = Chosen;
        if (dests.Count == 0)
        {
            return;
        }
        SeveralSummary.Text = $"{what}: sending to {dests.Count}…";
        SeveralSummary.Visibility = Visibility.Visible;
        SeveralResults.ItemsSource = null;
        var results = await Host.SendToSeveralAsync(dests, what, one);
        SeveralSummary.Text = $"{what}: {Core.Mesh.Several.Summary(results)}";
        SeveralResults.ItemsSource = results.Select(Core.Mesh.Several.Line).ToList();
    }

    async void SeveralFiles_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new Microsoft.Win32.OpenFileDialog { Multiselect = true, Title = $"Send to {Chosen.Count} devices with droplet", CheckFileExists = true };
        if (dialog.ShowDialog(this) == true && dialog.FileNames.Length > 0)
        {
            var files = dialog.FileNames;
            await SendSeveralAsync(files.Length == 1 ? System.IO.Path.GetFileName(files[0]) : $"{files.Length} files", d => Host.FilesToAsync(d, files));
        }
    }

    async void SeveralMessage_Click(object sender, RoutedEventArgs e)
    {
        if (AskWindow.Ask(this, $"A message for {Chosen.Count} devices", "Each gets it in its own conversation.", "Send") is { Length: > 0 } text)
        {
            await SendSeveralAsync("The message", d => Host.TextToAsync(d, text));
        }
    }

    async void SeveralLink_Click(object sender, RoutedEventArgs e)
    {
        if (App.AskLink(this, $"Send a link to {Chosen.Count} devices") is { } url)
        {
            await SendSeveralAsync("The link", d => Host.LinkToOneAsync(d, url));
        }
    }

    async void SeveralClip_Click(object sender, RoutedEventArgs e)
    {
        var clip = App.ReadClipboard();
        await SendSeveralAsync("The clipboard", d => Host.ClipToAsync(d, clip));
    }

    void Link_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is { } d)
        {
            app.SendLink(d, this);
        }
    }

    void Nickname_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is not { Fp: not null } d)
        {
            return;
        }
        var own = d.RealName.Length > 0 ? d.RealName : d.Name;
        if (AskWindow.Ask(this, $"What do you call {own}?",
                "Only this PC uses the nickname, everywhere it shows the device, with its own name small beside it. It's never sent. Leave it empty for none.",
                "Save", d.Nickname, s => Core.Mesh.Names.Check(s, "a nickname", emptyOk: true), emptyOk: true) is { } nick)
        {
            try
            {
                Host.SetNickname(d, nick);
            }
            catch (ArgumentException ex)
            {
                App.ShowError(ex.Message);
            }
        }
    }

    void List_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (Selected is { } d)
        {
            selectedKey = d.Key;
        }
        ShowDetail();
    }

    void OpenWeb_Click(object sender, RoutedEventArgs e) => app.OpenWeb();

    void Settings_Click(object sender, RoutedEventArgs e) => app.ShowSettings();

    async void StopRing_Click(object sender, RoutedEventArgs e) => await Host.StopRingAsync();

    void PauseRemote_Click(object sender, RoutedEventArgs e)
    {
        Host.SetRemotePaused(true);
        Refresh();
    }

    void SendFiles_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is { } d)
        {
            app.PickAndSend(d);
        }
    }

    void Message_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is { } d)
        {
            app.ShowChat(d);
        }
    }

    void Clipboard_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is { } d)
        {
            app.SendClipboard(d);
        }
    }

    async void Ring_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is { } d)
        {
            await Host.RingAsync(d);
        }
    }

    async void Unpair_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is not { Fp: { } fp } d || Host.Engine?.Mesh is not { } m)
        {
            return;
        }
        if (MessageBox.Show(this, $"Stop trusting {d.Name}? It won't reach this PC directly until you pair again.", "Unpair",
                MessageBoxButton.OKCancel, MessageBoxImage.Question) != MessageBoxResult.OK)
        {
            return;
        }
        try
        {
            await m.UnpairAsync(fp);
            selectedKey = null;
        }
        catch (InvalidOperationException ex)
        {
            App.ShowError(ex.Message);
        }
        Host.Refresh();
    }

    void Accept_Click(object sender, RoutedEventArgs e)
    {
        // whose device it is decides what it may do: asked here, never sent to it
        if ((sender as FrameworkElement)?.Tag is RequestRow r && RelationWindow.Ask(this, r.Name) is { } relation)
        {
            Host.AnswerPairing(r.Request, true, relation);
            Refresh();
        }
    }

    void Deny_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is RequestRow r)
        {
            Host.AnswerPairing(r.Request, false);
            Refresh();
        }
    }

    void ResumeAll_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Host.SetPausedAll(false);
        }
        catch (InvalidOperationException ex)
        {
            App.ShowError(ex.Message);
        }
    }

    void Pause_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is { Fp: not null } d)
        {
            Host.SetPeerPaused(d, !d.Paused);
        }
    }

    void Permissions_Click(object sender, RoutedEventArgs e)
    {
        if (Selected is { Fp: { } fp })
        {
            app.ShowPermissions(fp, this);
        }
    }

    // --- pairing a new device ----------------------------------------------------------------------

    void ShowPairing_Click(object sender, RoutedEventArgs e) => OpenPairing();

    /// <summary>Shows the pairing section.</summary>
    internal void OpenPairing()
    {
        PairCard.Visibility = Visibility.Visible;
        EmptyText.Visibility = Visibility.Collapsed;
        if (!gatewayScan.IsEnabled)
        {
            gatewayScan.Start();
            _ = ScanGatewaysAsync();
        }
        Address.Focus();
    }

    /// <summary>
    /// On a phone's hotspot nothing announces itself: the device serving it is the gateway, so
    /// it's asked who it is (each gateway has its own back-off), and devices that asked this PC
    /// show up too. Then the list is shown again.
    /// </summary>
    async Task ScanGatewaysAsync()
    {
        if (scanning || Host.Engine?.Mesh is not { } m)
        {
            return;
        }
        scanning = true;
        try
        {
            await m.ScanGatewaysAsync().ConfigureAwait(true);
        }
        catch (Exception ex) when (ex is ObjectDisposedException or InvalidOperationException)
        {
            // the mesh stopped meanwhile
        }
        finally
        {
            scanning = false;
        }
        if (IsLoaded)
        {
            Refresh();
        }
    }

    void PairNearby_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is string fp && Host.Engine?.Mesh?.Nearby.FirstOrDefault(s => s.Fp == fp) is { } peer)
        {
            // by fingerprint: the pairing then checks the device it reaches is the one announced
            _ = StartPairingAsync(fp, peer.Name);
        }
    }

    void PairAddress_Click(object sender, RoutedEventArgs e)
    {
        if (Address.Text.Trim() is { Length: > 0 } target)
        {
            _ = StartPairingAsync(target, target);
        }
    }

    async Task StartPairingAsync(string target, string shown)
    {
        if (Host.Engine?.Mesh is not { } m)
        {
            PairFailed("Direct connections are switched off in Settings (Mesh).");
            return;
        }
        PairError.Visibility = Visibility.Collapsed;
        PairProgress.Visibility = Visibility.Visible;
        PairButtons.Visibility = Visibility.Collapsed;
        PairCode.Text = "";
        PairText.Text = $"Asking {shown}…";
        try
        {
            var start = await m.PairStartAsync(target);
            (pairRequest, pairPeer) = (start.Request, start.PeerName);
            PairText.Text = $"{start.PeerName} shows a code too. Does it match this one?";
            PairCode.Text = start.Code;
            PairButtons.Visibility = Visibility.Visible;
        }
        catch (Exception ex) when (ex is PairException or ArgumentException or InvalidOperationException or HttpRequestException)
        {
            PairFailed(ex.Message);
        }
    }

    async void PairMatch_Click(object sender, RoutedEventArgs e)
    {
        if (pairRequest is null || Host.Engine?.Mesh is not { } m)
        {
            return;
        }
        // whose device it is decides what it may do: asked here, never sent to it
        if (RelationWindow.Ask(this, pairPeer) is not { } relation)
        {
            return;
        }
        try
        {
            await m.PairConfirmAsync(pairRequest, true, relation);
            PairButtons.Visibility = Visibility.Collapsed;
            PairText.Text = $"Waiting for {pairPeer} to say yes too…";
            pairPoll.Start();
        }
        catch (ArgumentException ex)
        {
            PairFailed(ex.Message);
        }
    }

    async void PairCancel_Click(object sender, RoutedEventArgs e)
    {
        if (pairRequest is { } r && Host.Engine?.Mesh is { } m)
        {
            try
            {
                await m.PairConfirmAsync(r, false);
            }
            catch (Exception ex) when (ex is ArgumentException or HttpRequestException or PairException)
            {
                // it's gone either way
            }
        }
        pairRequest = null;
        pairPoll.Stop();
        PairProgress.Visibility = Visibility.Collapsed;
    }

    void PollPairing()
    {
        if (pairRequest is null || Host.Engine?.Mesh is not { } m)
        {
            pairPoll.Stop();
            return;
        }
        var state = m.PairStatus(pairRequest);
        if (!PairState.IsFinal(state))
        {
            return;
        }
        pairPoll.Stop();
        pairRequest = null;
        PairButtons.Visibility = Visibility.Collapsed;
        PairCode.Text = "";
        PairText.Text = state switch
        {
            PairState.Accepted => m.Trust.Find(pairPeer).FirstOrDefault() is { IsOther: true }
                ? $"Paired with {pairPeer}, as someone else's device: files, messages and ring (Permissions… changes that)."
                : $"Paired with {pairPeer}.",
            PairState.Denied => $"{pairPeer} said no.",
            PairState.Cancelled => "Cancelled.",
            _ => $"{pairPeer} didn't answer in time. Try again.",
        };
        Host.Refresh();
    }

    string? iphoneLink;

    void PairIphone_Click(object sender, RoutedEventArgs e) => ShowIphoneCode();

    /// <summary>Shows a QR code for the iPhone web app (docs/iphone.md §2), with a new one-time token.</summary>
    internal void ShowIphoneCode()
    {
        PairError.Visibility = Visibility.Collapsed;
        IphoneCard.Visibility = Visibility.Collapsed;
        if (Host.Engine?.Mesh is not { } m)
        {
            PairFailed("Direct connections are switched off in Settings (Mesh).");
            return;
        }
        if (m.Iphone is not { } iphone)
        {
            PairFailed(m.IphoneOff is { } why ? $"iPhones can't connect: {why}." : "The iPhone link is switched off.");
            return;
        }
        if (iphone.QrLink() is not { } link)
        {
            PairFailed("This PC has no network address an iPhone could reach. Connect it to Wi-Fi or a network cable first.");
            return;
        }
        iphoneLink = link;
        IphoneQr.Source = IphoneQrCode.Image(link);
        IphoneCard.Visibility = Visibility.Visible;
    }

    void IphoneCopy_Click(object sender, RoutedEventArgs e)
    {
        if (iphoneLink is { } link)
        {
            try
            {
                Clipboard.SetText(link);
            }
            catch (System.Runtime.InteropServices.COMException)
            {
                // the clipboard is busy: try again
            }
        }
    }

    void IphoneHide_Click(object sender, RoutedEventArgs e)
    {
        IphoneCard.Visibility = Visibility.Collapsed;
        iphoneLink = null;
    }

    void PairFailed(string message)
    {
        PairProgress.Visibility = Visibility.Collapsed;
        PairError.Text = message;
        PairError.Visibility = Visibility.Visible;
    }
}
