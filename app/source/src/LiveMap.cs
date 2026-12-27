using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("DCS Live Map")]
[assembly: AssemblyVersion("0.42.0.0")]

static class Program
{
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();

    [STAThread]
    static void Main(string[] args)
    {
        bool local = Array.IndexOf(args, "--local") >= 0; // this PC only, for testing
        string saves = DcsScript.FindSaves();
        foreach (string a in args) if (a.StartsWith("--saves=")) saves = a.Substring(8); // for testing
        if (Array.IndexOf(args, "--watch") >= 0) { AutoStart.Watch(); return; } // waits for DCS, no window
        // without a window, for setup scripts: put the DCS script in place, or take it out again
        if (Array.IndexOf(args, "--install-script") >= 0) { if (!DcsScript.DcsRunning) DcsScript.Install(saves); return; }
        if (Array.IndexOf(args, "--remove-script") >= 0) { if (!DcsScript.DcsRunning) DcsScript.Remove(saves); return; }
        bool minimized = Array.IndexOf(args, "--minimized") >= 0; // opened by the watcher, so stay out of the way
        bool first;
        using (new Mutex(true, "DcsLiveMap", out first))
        {
            SetProcessDPIAware();
            Application.EnableVisualStyles();
            if (!first)
            {
                MessageBox.Show("DCS Live Map is already running.", "DCS Live Map");
                return;
            }
            try
            {
                Layout.Load();
                Options.Load();
                Hub hub = new Hub();
                hub.SetConfig(Layout.Message);
                new ZoneWatcher(hub, saves);
                Server server = new Server(hub, LoadCode(), local);
                MainForm form = new MainForm(hub, server, local, saves, minimized);
                if (minimized) form.WindowState = FormWindowState.Minimized;
                Application.Run(form);
            }
            catch (SocketException ex)
            {
                MessageBox.Show("Could not start: another program is using port " + Server.Port + " or " + Hub.Port
                    + ".\n\n" + ex.Message, "DCS Live Map");
            }
        }
    }

    // The pairing code is kept next to the app so the iPad stays paired.
    static string CodeFile { get { return Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "pairing-code.txt"); } }

    static string LoadCode()
    {
        try
        {
            string saved = File.ReadAllText(CodeFile).Trim();
            if (saved.Length == 8) return saved;
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        return NewCode();
    }

    public static string NewCode()
    {
        const string letters = "ABCDEFGHJKMNPQRSTUVWXYZ23456789X"; // 32 symbols, no look-alikes
        byte[] random = new byte[8];
        using (RandomNumberGenerator rng = RandomNumberGenerator.Create()) rng.GetBytes(random);
        StringBuilder code = new StringBuilder();
        foreach (byte b in random) code.Append(letters[b % 32]);
        try { File.WriteAllText(CodeFile, code.ToString()); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        return code.ToString();
    }
}

// The small script DCS runs to send your position. It is kept inside this program and put in
// Saved Games\DCS\Scripts (never in the DCS game folder), with one line added to Export.lua to load it.
static class DcsScript
{
    const string Line = "pcall(function() dofile(require('lfs').writedir()..[[Scripts\\LiveMap\\LiveMap.lua]]) end)";
    const string Mark = "LiveMap\\LiveMap.lua"; // how our line in Export.lua is recognised
    static readonly Encoding Plain = new UTF8Encoding(false);

    [DllImport("shell32.dll")]
    static extern int SHGetKnownFolderPath([MarshalAs(UnmanagedType.LPStruct)] Guid id, uint flags, IntPtr token, out IntPtr path);

    // Saved Games can be moved to another drive, and DCS uses "DCS" or "DCS.openbeta": take the one used most recently.
    public static string FindSaves()
    {
        string games = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Saved Games");
        IntPtr p;
        if (SHGetKnownFolderPath(new Guid("4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4"), 0, IntPtr.Zero, out p) == 0)
        {
            games = Marshal.PtrToStringUni(p);
            Marshal.FreeCoTaskMem(p);
        }
        string best = Path.Combine(games, "DCS");
        DateTime newest = DateTime.MinValue;
        foreach (string name in new[] { "DCS", "DCS.openbeta" })
        {
            string dir = Path.Combine(games, name), log = Path.Combine(dir, "Logs", "dcs.log");
            DateTime when = File.Exists(log) ? File.GetLastWriteTimeUtc(log) : Directory.Exists(dir) ? DateTime.MinValue.AddDays(1) : DateTime.MinValue;
            if (when > newest) { newest = when; best = dir; }
        }
        return best;
    }

    static byte[] Packed()
    {
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("LiveMap.lua"))
        using (MemoryStream m = new MemoryStream()) { s.CopyTo(m); return m.ToArray(); }
    }

    static string ScriptFile(string saves) { return Path.Combine(saves, "Scripts", "LiveMap", "LiveMap.lua"); }
    static string ExportFile(string saves) { return Path.Combine(saves, "Scripts", "Export.lua"); }

    public static bool DcsRunning
    {
        get
        {
            System.Diagnostics.Process[] found = System.Diagnostics.Process.GetProcessesByName("DCS");
            foreach (System.Diagnostics.Process p in found) p.Dispose();
            return found.Length > 0;
        }
    }

    // 0 = not installed, 1 = an older version is installed, 2 = installed and current
    public static int State(string saves)
    {
        try
        {
            string script = ScriptFile(saves), export = ExportFile(saves);
            if (!File.Exists(script) || !File.Exists(export) || File.ReadAllText(export).IndexOf(Mark, StringComparison.OrdinalIgnoreCase) < 0) return 0;
            byte[] have = File.ReadAllBytes(script), want = Packed();
            if (have.Length != want.Length) return 1;
            for (int i = 0; i < have.Length; i++) if (have[i] != want[i]) return 1;
            return 2;
        }
        catch (IOException) { return 0; }
        catch (UnauthorizedAccessException) { return 0; }
    }

    public static void Install(string saves) // throws IOException / UnauthorizedAccessException
    {
        string script = ScriptFile(saves), export = ExportFile(saves);
        Directory.CreateDirectory(Path.GetDirectoryName(script));
        File.WriteAllBytes(script, Packed());
        string text = File.Exists(export) ? File.ReadAllText(export) : "";
        if (text.IndexOf(Mark, StringComparison.OrdinalIgnoreCase) >= 0) return;
        string backup = export + ".before-livemap.bak";
        if (File.Exists(export) && !File.Exists(backup)) File.Copy(export, backup); // your own Export.lua, as it was
        File.WriteAllText(export, text + (text.Length > 0 && !text.EndsWith("\n") ? "\r\n" : "") + Line + "\r\n", Plain);
    }

    public static void Remove(string saves) // takes our line out of Export.lua and deletes our script; nothing else
    {
        string script = ScriptFile(saves), export = ExportFile(saves);
        if (File.Exists(export))
        {
            StringBuilder kept = new StringBuilder();
            foreach (string line in File.ReadAllText(export).Replace("\r\n", "\n").Split('\n'))
                if (line.IndexOf(Mark, StringComparison.OrdinalIgnoreCase) < 0) kept.Append(line).Append("\r\n");
            File.WriteAllText(export, kept.ToString().TrimEnd('\r', '\n') + "\r\n", Plain);
        }
        if (File.Exists(script)) File.Delete(script);
        string dir = Path.GetDirectoryName(script);
        if (Directory.Exists(dir) && Directory.GetFileSystemEntries(dir).Length == 0) Directory.Delete(dir);
    }
}

// The display layout made in the designer (pages, the panels on them, colour). It is kept as one line of JSON in
// layout.json next to the app. Every open map page gets it when it connects and again whenever it is changed.
static class Layout
{
    public const int MaxLength = 32768;
    public static string Current = "{}";

    static string Path_ { get { return Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "layout.json"); } }

    public static string Message { get { return "{\"t\":\"cfg\",\"cfg\":" + Current + "}"; } }

    public static void Load()
    {
        try { string s = File.ReadAllText(Path_).Trim(); if (Valid(s)) Current = s; }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public static bool Set(string json)
    {
        if (!Valid(json)) return false;
        Current = json;
        try { File.WriteAllText(Path_, json); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        return true;
    }

    // One JSON object on one line: brackets pair up, text is closed, no control characters. The page checks the rest.
    static bool Valid(string s)
    {
        if (s.Length < 2 || s.Length > MaxLength || s[0] != '{') return false;
        int depth = 0;
        bool text = false;
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (c < ' ') return false;
            if (text) { if (c == '\\') i++; else if (c == '"') text = false; }
            else if (c == '"') text = true;
            else if (c == '{' || c == '[') depth++;
            else if (c == '}' || c == ']')
            {
                if (--depth < 0 || (depth == 0 && i != s.Length - 1)) return false;
            }
        }
        return depth == 0 && !text;
    }
}

// The one choice kept next to the app: may a paired tablet press the C-130J's CNI-MU keys? On unless switched off.
static class Options
{
    public static volatile bool Keys = true;

    static string File_ { get { return Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "options.txt"); } }

    public static void Load()
    {
        try { Keys = File.ReadAllText(File_).IndexOf("cni-keys=off", StringComparison.OrdinalIgnoreCase) < 0; }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public static void SetKeys(bool on)
    {
        Keys = on;
        try { File.WriteAllText(File_, "cni-keys=" + (on ? "on" : "off") + "\r\n"); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}

// "Start with DCS": a copy of this app with no window waits in the background from sign-in.
// It opens the app when DCS starts and closes it again when DCS ends. It only looks at the
// list of running programs; it never touches DCS.
static class AutoStart
{
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run", RunName = "DCS Live Map";
    const string WatchName = "DcsLiveMapWatch", StopName = "DcsLiveMapWatchStop";

    static string Exe { get { return Assembly.GetExecutingAssembly().Location; } }
    static string Command { get { return "\"" + Exe + "\" --watch"; } }

    public static bool Enabled
    {
        get
        {
            try
            {
                using (Microsoft.Win32.RegistryKey k = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(RunKey))
                    return k != null && string.Equals(k.GetValue(RunName) as string, Command, StringComparison.OrdinalIgnoreCase);
            }
            catch (System.Security.SecurityException) { return false; }
        }
    }

    public static void Set(bool on) // throws when Windows refuses
    {
        using (Microsoft.Win32.RegistryKey k = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(RunKey))
        {
            if (on) k.SetValue(RunName, Command);
            else k.DeleteValue(RunName, false);
        }
        if (on) System.Diagnostics.Process.Start(Exe, "--watch").Dispose();
        else
            try { using (EventWaitHandle stop = EventWaitHandle.OpenExisting(StopName)) stop.Set(); }
            catch (WaitHandleCannotBeOpenedException) { } // no watcher is running
    }

    static bool Running(string program)
    {
        System.Diagnostics.Process[] found = System.Diagnostics.Process.GetProcessesByName(program);
        foreach (System.Diagnostics.Process p in found) p.Dispose();
        return found.Length > 0;
    }

    static bool AppOpen()
    {
        try { using (Mutex.OpenExisting("DcsLiveMap")) return true; }
        catch (WaitHandleCannotBeOpenedException) { return false; }
        catch (UnauthorizedAccessException) { return true; }
    }

    public static void Watch()
    {
        bool first;
        using (new Mutex(true, WatchName, out first))
        using (EventWaitHandle stop = new EventWaitHandle(false, EventResetMode.AutoReset, StopName))
        {
            if (!first) return;
            System.Diagnostics.Process opened = null;
            bool was = false;
            do
            {
                bool now = Running("DCS");
                try
                {
                    if (now && !was && !AppOpen()) opened = System.Diagnostics.Process.Start(Exe, "--minimized");
                    if (!now && was && opened != null)
                    {
                        if (!opened.HasExited) opened.CloseMainWindow(); // only the one opened here
                        opened.Dispose();
                        opened = null;
                    }
                }
                catch (System.ComponentModel.Win32Exception) { }
                catch (InvalidOperationException) { }
                was = now;
            } while (!stop.WaitOne(5000));
        }
    }
}

// Receives messages from the DCS script and passes them to every open map page.
class Hub
{
    public const int Port = 42691;
    readonly UdpClient udp;
    readonly List<BlockingCollection<string>> clients = new List<BlockingCollection<string>>();
    string lastRoute, config;
    IPEndPoint dcs; // where the DCS script last sent from: keys for the CNI go back there
    long lastMessage; // ticks
    MapMarks marks;
    int side; // 0 unknown, 1 red, 2 blue
    int marksRev = Environment.TickCount & 0x3fffffff; // differs after a restart, so an open page reloads

    public Hub()
    {
        udp = new UdpClient(new IPEndPoint(IPAddress.Loopback, Port));
        Thread t = new Thread(Receive);
        t.IsBackground = true;
        t.Start();
    }

    public bool DcsConnected
    {
        get { return DateTime.UtcNow.Ticks - Interlocked.Read(ref lastMessage) < TimeSpan.TicksPerSecond * 3; }
    }

    public int Clients { get { lock (clients) return clients.Count; } }

    void Receive()
    {
        while (true)
        {
            try
            {
                IPEndPoint from = null;
                string text = Encoding.UTF8.GetString(udp.Receive(ref from));
                if (!text.StartsWith("{\"t\":\"") || text.IndexOf('\n') >= 0 || text.IndexOf('\r') >= 0) continue;
                bool stop = text.StartsWith("{\"t\":\"stop\"");
                Interlocked.Exchange(ref lastMessage, stop ? 0 : DateTime.UtcNow.Ticks);
                lock (clients)
                {
                    dcs = stop ? null : from;
                    int at = text.IndexOf("\"side\":", StringComparison.Ordinal);
                    if (at > 0 && at + 7 < text.Length)
                    {
                        int now = text[at + 7] - '0';
                        if ((now == 1 || now == 2) && now != side) { side = now; TellMarks(); }
                    }
                    if (stop) lastRoute = null;
                    else if (text.StartsWith("{\"t\":\"route\"")) lastRoute = text;
                    foreach (BlockingCollection<string> c in clients) c.TryAdd(text); // a slow page just misses some
                }
            }
            catch (SocketException) { } // a sender went away
        }
    }

    // A key of the C-130J's CNI-MU, tapped on the app's CNI page. It goes to the DCS script over the same local connection
    // the script sends on, and nowhere else. The script accepts only the CNI-MU's own keys, and only in a C-130J.
    public bool SendKey(string unitAndKey)
    {
        IPEndPoint to;
        lock (clients) to = dcs;
        if (to == null || !DcsConnected) return false;
        byte[] bytes = Encoding.ASCII.GetBytes("cni " + unitAndKey);
        try { udp.Send(bytes, bytes.Length, to); return true; }
        catch (SocketException) { return false; }
    }

    string MarksNotice { get { return "{\"t\":\"marks\",\"rev\":" + marksRev + "}"; } }

    void TellMarks() // call while holding the lock
    {
        marksRev++;
        foreach (BlockingCollection<string> c in clients) c.TryAdd(MarksNotice);
    }

    public void SetMarks(MapMarks m) { lock (clients) { marks = m; TellMarks(); } }

    public void SetConfig(string json) // the display settings: to every open page now, and to each new one
    {
        lock (clients) { config = json; foreach (BlockingCollection<string> c in clients) c.TryAdd(json); }
    }

    public string MarksJson()
    {
        MapMarks m;
        int s, rev;
        lock (clients) { m = marks; s = side; rev = marksRev; }
        return (m ?? new MapMarks()).Json(s, rev);
    }

    public KneeboardPage Page(string number)
    {
        MapMarks m;
        lock (clients) m = marks;
        int n;
        return m != null && int.TryParse(number, out n) && n >= 0 && n < m.Pages.Count ? m.Pages[n] : null;
    }

    public string ZoneStatus
    {
        get
        {
            MapMarks m;
            lock (clients) m = marks;
            if (m == null) return "Zones: waiting for a mission";
            if (m.Count == 0) return "Zones: none saved for this mission yet";
            if (m.Grid == null) return "Zones: this map isn't supported yet";
            return m.Recorded ? "Zones: from your visit " + m.AsOf.ToString("MMM d, h:mm tt") : "Zones: from the mission file";
        }
    }

    public BlockingCollection<string> Join()
    {
        BlockingCollection<string> queue = new BlockingCollection<string>(100);
        lock (clients)
        {
            if (config != null) queue.TryAdd(config);
            if (lastRoute != null) queue.TryAdd(lastRoute);
            queue.TryAdd(MarksNotice);
            clients.Add(queue);
        }
        return queue;
    }

    public void Leave(BlockingCollection<string> queue) { lock (clients) clients.Remove(queue); }
}

// A very small web server: the map page, pairing, and the live data stream.
class Server
{
    public const int Port = 8642;
    const int MaxConnections = 32;
    readonly Hub hub;
    readonly TcpListener listener;
    readonly byte[] page, designer, icon, cniPhoto; // cniPhoto: a picture of the C-130J's CNI-MU for the CNI page, or null
    readonly object guard = new object();
    string code, session;
    int connections, wrongTries;
    DateTime lockedUntil = DateTime.MinValue;

    public Server(Hub hub, string code, bool local)
    {
        this.hub = hub;
        this.code = code;
        session = NewSession();
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("index.html"))
        using (MemoryStream m = new MemoryStream()) { s.CopyTo(m); page = m.ToArray(); }
        using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("design.html"))
        using (MemoryStream m = new MemoryStream()) { s.CopyTo(m); designer = m.ToArray(); }
        icon = MakeIcon();
        // The picture: a cni.webp next to the app if there is one, else the one built in (a build made for others has none).
        try
        {
            string own = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "cni.webp");
            if (File.Exists(own) && new FileInfo(own).Length < 8000000) cniPhoto = File.ReadAllBytes(own);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        if (cniPhoto == null)
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("cni.webp"))
                if (s != null) using (MemoryStream m = new MemoryStream()) { s.CopyTo(m); cniPhoto = m.ToArray(); }
        listener = new TcpListener(local ? IPAddress.Loopback : IPAddress.Any, Port);
        listener.Start();
        Thread t = new Thread(Accept);
        t.IsBackground = true;
        t.Start();
    }

    public string Code { get { lock (guard) return code; } }

    public void ResetCode()
    {
        string fresh = Program.NewCode();
        lock (guard) { code = fresh; session = NewSession(); wrongTries = 0; lockedUntil = DateTime.MinValue; }
    }

    static string NewSession()
    {
        byte[] b = new byte[24];
        using (RandomNumberGenerator rng = RandomNumberGenerator.Create()) rng.GetBytes(b);
        return BitConverter.ToString(b).Replace("-", "");
    }

    void Accept()
    {
        while (true)
        {
            TcpClient client;
            try { client = listener.AcceptTcpClient(); }
            catch (SocketException) { continue; }
            if (Interlocked.Increment(ref connections) > MaxConnections)
            {
                Interlocked.Decrement(ref connections);
                client.Close();
                continue;
            }
            Thread t = new Thread(delegate()
            {
                try { using (client) Handle(client); }
                catch (IOException) { }
                catch (SocketException) { }
                catch (ObjectDisposedException) { }
                finally { Interlocked.Decrement(ref connections); }
            });
            t.IsBackground = true;
            t.Start();
        }
    }

    void Handle(TcpClient client)
    {
        client.NoDelay = true;
        client.ReceiveTimeout = 10000;
        client.SendTimeout = 10000;
        NetworkStream stream = client.GetStream();

        StringBuilder head = new StringBuilder();
        while (head.Length < 8192)
        {
            int b = stream.ReadByte();
            if (b < 0) return;
            head.Append((char)b);
            if (b == '\n' && head.ToString(Math.Max(0, head.Length - 4), Math.Min(4, head.Length)) == "\r\n\r\n") break;
        }
        string[] lines = head.ToString().Split(new[] { "\r\n" }, StringSplitOptions.None);
        string[] request = lines[0].Split(' ');
        if (request.Length < 2) return;
        string cookie = "";
        int length = 0;
        foreach (string line in lines)
        {
            if (line.StartsWith("Cookie:", StringComparison.OrdinalIgnoreCase)) cookie = line.Substring(7);
            if (line.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase))
                int.TryParse(line.Substring(15).Trim(), out length);
        }

        string route = request[0] + " " + request[1].Split('?')[0];
        if (route == "GET /") Reply(stream, "200 OK", "text/html; charset=utf-8", page, "");
        else if (route == "GET /design") Reply(stream, "200 OK", "text/html; charset=utf-8", designer, "");
        else if (route == "GET /cni.webp" && cniPhoto != null) Reply(stream, "200 OK", "image/webp", cniPhoto, "");
        else if (route == "GET /icon.png" || route == "GET /apple-touch-icon.png" || route == "GET /favicon.ico")
            Reply(stream, "200 OK", "image/png", icon, "");
        else if (route == "POST /pair") Pair(stream, length);
        else if (route == "GET /events" || route == "GET /marks" || route == "GET /config" || route == "POST /config" || route == "POST /cni" || route.StartsWith("GET /page/"))
        {
            string current;
            lock (guard) current = session;
            if (cookie.IndexOf("livemap=" + current, StringComparison.Ordinal) < 0) Text(stream, "401 Unauthorized", "pair first", "");
            else if (route == "POST /cni") Key(stream, length);
            else if (route == "GET /config") Reply(stream, "200 OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(Layout.Current), "");
            else if (route == "POST /config") SetLayout(client, stream, length);
            else if (route == "GET /marks")
                Reply(stream, "200 OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(hub.MarksJson()), "");
            else if (route.StartsWith("GET /page/"))
            {
                KneeboardPage p = hub.Page(route.Substring(10));
                if (p == null) Text(stream, "404 Not Found", "not found", "");
                else Reply(stream, "200 OK", p.Type, p.Data, "");
            }
            else Events(stream, current);
        }
        else Text(stream, "404 Not Found", "not found", "");
    }

    void SetLayout(TcpClient client, NetworkStream stream, int length) // from the designer, which runs on this PC only
    {
        IPEndPoint from = client.Client.RemoteEndPoint as IPEndPoint;
        if (from == null || !IPAddress.IsLoopback(from.Address)) { Text(stream, "403 Forbidden", "this PC only", ""); return; }
        if (length < 2 || length > Layout.MaxLength * 4) { Text(stream, "400 Bad Request", "bad layout", ""); return; }
        byte[] body = new byte[length];
        for (int got = 0; got < length;)
        {
            int n = stream.Read(body, got, length - got);
            if (n <= 0) return;
            got += n;
        }
        if (!Layout.Set(Encoding.UTF8.GetString(body).Trim())) { Text(stream, "400 Bad Request", "bad layout", ""); return; }
        hub.SetConfig(Layout.Message);
        Text(stream, "200 OK", "ok", "");
    }

    // A CNI-MU key from a paired page: "<unit 0-2> <KEY_NAME>". Anything else is refused here, and again by the DCS script.
    void Key(NetworkStream stream, int length)
    {
        if (length < 3 || length > 24) { Text(stream, "400 Bad Request", "bad key", ""); return; }
        byte[] body = new byte[length];
        for (int got = 0; got < length;)
        {
            int n = stream.Read(body, got, length - got);
            if (n <= 0) return;
            got += n;
        }
        string key = Encoding.ASCII.GetString(body);
        bool good = key[0] >= '0' && key[0] <= '2' && key[1] == ' ';
        for (int i = 2; good && i < key.Length; i++) good = (key[i] >= 'A' && key[i] <= 'Z') || (key[i] >= '0' && key[i] <= '9') || key[i] == '_';
        if (!good) Text(stream, "400 Bad Request", "bad key", "");
        else if (!Options.Keys) Text(stream, "403 Forbidden", "keys are switched off", "");
        else if (!hub.SendKey(key)) Text(stream, "409 Conflict", "no flight", "");
        else Text(stream, "200 OK", "ok", "");
    }

    void Pair(NetworkStream stream, int length)
    {
        if (length < 1 || length > 64) { Text(stream, "400 Bad Request", "bad code", ""); return; }
        byte[] body = new byte[length];
        for (int got = 0; got < length;)
        {
            int n = stream.Read(body, got, length - got);
            if (n <= 0) return;
            got += n;
        }
        string given = Encoding.ASCII.GetString(body).Trim().ToUpperInvariant();
        string current = null;
        bool wait = false;
        lock (guard)
        {
            if (DateTime.UtcNow < lockedUntil) wait = true;
            else if (given == code) { wrongTries = 0; current = session; }
            else if (++wrongTries >= 10) { wrongTries = 0; lockedUntil = DateTime.UtcNow.AddMinutes(1); }
        }
        if (wait) Text(stream, "429 Too Many Requests", "wait a minute", "");
        else if (current == null) Text(stream, "403 Forbidden", "wrong code", "");
        else Text(stream, "200 OK", "ok", "Set-Cookie: livemap=" + current + "; Path=/; HttpOnly; SameSite=Strict\r\n");
    }

    void Events(NetworkStream stream, string mine)
    {
        byte[] head = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n");
        stream.Write(head, 0, head.Length);
        BlockingCollection<string> queue = hub.Join();
        try
        {
            while (true)
            {
                string text;
                if (!queue.TryTake(out text, 2000)) text = "{\"t\":\"ping\"}";
                lock (guard) if (session != mine) return; // the code was changed
                byte[] bytes = Encoding.UTF8.GetBytes("data: " + text + "\n\n");
                stream.Write(bytes, 0, bytes.Length);
            }
        }
        finally { hub.Leave(queue); }
    }

    static void Text(NetworkStream stream, string status, string text, string extra)
    {
        Reply(stream, status, "text/plain", Encoding.ASCII.GetBytes(text), extra);
    }

    static void Reply(NetworkStream stream, string status, string type, byte[] body, string extra)
    {
        byte[] head = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\nContent-Type: " + type
            + "\r\nContent-Length: " + body.Length
            + "\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: SAMEORIGIN"
            + "\r\nContent-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
            + "img-src 'self' https://server.arcgisonline.com https://services.arcgisonline.com"
            + "\r\nConnection: close\r\n" + extra + "\r\n");
        stream.Write(head, 0, head.Length);
        stream.Write(body, 0, body.Length);
    }

    static byte[] MakeIcon()
    {
        using (Bitmap b = new Bitmap(180, 180))
        using (MemoryStream m = new MemoryStream())
        {
            using (Graphics g = Graphics.FromImage(b)) { g.Clear(Color.FromArgb(16, 24, 32)); Art.Plane(g, 90, 90, 62); }
            b.Save(m, ImageFormat.Png);
            return m.ToArray();
        }
    }
}

static class Art
{
    public static void Plane(Graphics g, float x, float y, float r)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (SolidBrush brush = new SolidBrush(Color.FromArgb(77, 208, 225)))
            g.FillPolygon(brush, new[] {
                new PointF(x, y - r), new PointF(x + r * 0.75f, y + r * 0.8f),
                new PointF(x, y + r * 0.4f), new PointF(x - r * 0.75f, y + r * 0.8f) });
    }
}

class MainForm : Form
{
    readonly Hub hub;
    readonly Server server;
    readonly bool local;
    readonly float scale;
    readonly PictureBox qr = new PictureBox();
    readonly ComboBox addresses = new ComboBox();
    readonly Label dcs = new Label(), pads = new Label(), zones = new Label(), codeLabel = new Label(), scriptLabel = new Label();
    readonly Button scriptButton = new Button();
    readonly string saves;
    int scriptState = -1;

    public MainForm(Hub hub, Server server, bool local, string saves, bool quiet)
    {
        this.saves = saves;
        this.hub = hub;
        this.server = server;
        this.local = local;
        SuspendLayout();
        AutoScaleMode = AutoScaleMode.None; // scaled by hand in At()
        using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) scale = g.DpiX / 96f;
        Text = "DCS Live Map";
        Font = new Font("Segoe UI", 10);
        ClientSize = new Size((int)(380 * scale), (int)(832 * scale));
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Color.White;

        Label title = Line("Scan this with your iPad camera", 18);
        title.Font = new Font("Segoe UI Semibold", 13);
        At(qr, 50, 56, 280, 280);
        qr.SizeMode = PictureBoxSizeMode.Zoom;
        Line("or open this address in Safari:", 348);
        At(addresses, 50, 374, 280, 28);
        addresses.DropDownStyle = ComboBoxStyle.DropDownList;
        addresses.SelectedIndexChanged += delegate { DrawCode(); };
        Button open = new Button(), copy = new Button();
        open.Text = "Open in browser";
        At(open, 50, 410, 135, 32);
        open.Click += delegate { OpenHere(); };
        copy.Text = "Copy link";
        At(copy, 195, 410, 135, 32);
        copy.Click += delegate { CopyLink(copy); };
        Place(codeLabel, 454);
        codeLabel.Font = new Font("Segoe UI Semibold", 11);
        Place(dcs, 492);
        Place(pads, 518);
        Place(zones, 544);
        Place(scriptLabel, 574);
        At(scriptButton, 105, 602, 170, 32);
        scriptButton.Click += delegate { ChangeScript(); };
        if (!quiet) Shown += delegate
        {
            if (DcsScript.State(saves) == 0 && MessageBox.Show("DCS needs one small script to send your position to this app.\n\n"
                + "It goes in:\n" + Path.Combine(saves, "Scripts") + "\n\nNothing in the DCS game folder is changed. Install it now?",
                "DCS Live Map", MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes) ChangeScript();
        };

        Button refresh = new Button(), fresh = new Button();
        refresh.Text = "Refresh address";
        At(refresh, 50, 692, 135, 32);
        refresh.Click += delegate { LoadAddresses(); };
        fresh.Text = "New pairing code";
        At(fresh, 195, 692, 135, 32);
        fresh.Click += delegate { server.ResetCode(); DrawCode(); };
        CheckBox auto = new CheckBox();
        auto.Text = "Open by itself when DCS starts";
        At(auto, 76, 734, 260, 28);
        auto.Checked = AutoStart.Enabled;
        auto.CheckedChanged += delegate
        {
            if (auto.Checked == AutoStart.Enabled) return;
            try { AutoStart.Set(auto.Checked); }
            catch (Exception ex)
            {
                if (!(ex is UnauthorizedAccessException || ex is System.Security.SecurityException || ex is IOException
                    || ex is System.ComponentModel.Win32Exception)) throw;
                MessageBox.Show("Windows did not allow that change.\n\n" + ex.Message, "DCS Live Map");
                auto.Checked = AutoStart.Enabled;
            }
        };
        CheckBox keys = new CheckBox();
        keys.Text = "iPad can press the C-130J CNI keys";
        At(keys, 76, 762, 280, 28);
        keys.Checked = Options.Keys;
        keys.CheckedChanged += delegate { Options.SetKeys(keys.Checked); };
        Controls.Add(keys);
        Line("Keep this window open while you fly.", 795).ForeColor = Color.DimGray;
        Button custom = new Button();
        custom.Text = "Customize the display...";
        At(custom, 50, 650, 280, 32);
        custom.Click += delegate { OpenDesigner(); };
        Controls.AddRange(new Control[] { qr, addresses, open, copy, refresh, fresh, auto, scriptButton, custom });

        LoadAddresses();
        System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
        timer.Interval = 500;
        timer.Tick += delegate { ShowStatus(); };
        timer.Start();
        ShowStatus();
        ResumeLayout();
    }

    void At(Control c, int x, int y, int w, int h)
    {
        c.SetBounds((int)(x * scale), (int)(y * scale), (int)(w * scale), (int)(h * scale));
    }

    Label Line(string text, int top)
    {
        Label l = new Label();
        l.Text = text;
        Place(l, top);
        return l;
    }

    void Place(Label l, int top)
    {
        At(l, 0, top, 380, 26);
        l.TextAlign = ContentAlignment.MiddleCenter;
        Controls.Add(l);
    }

    void LoadAddresses()
    {
        List<string> list = new List<string>();
        if (!local)
            foreach (NetworkInterface nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                IPInterfaceProperties p = nic.GetIPProperties();
                bool gateway = false;
                foreach (GatewayIPAddressInformation g in p.GatewayAddresses)
                    if (g.Address.AddressFamily == AddressFamily.InterNetwork) gateway = true;
                foreach (UnicastIPAddressInformation a in p.UnicastAddresses)
                {
                    if (a.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    string url = "http://" + a.Address + ":" + Server.Port + "/";
                    if (gateway) list.Insert(0, url); else list.Add(url); // the home network first
                }
            }
        if (list.Count == 0) list.Add("http://127.0.0.1:" + Server.Port + "/");
        addresses.Items.Clear();
        foreach (string s in list) addresses.Items.Add(s);
        addresses.SelectedIndex = 0;
    }

    // The link holds the pairing code, so nothing has to be typed.
    string Link { get { return addresses.SelectedItem + "#" + server.Code; } }

    void OpenHere() // on this PC, so use its own address: no network or firewall needed
    {
        try { System.Diagnostics.Process.Start("http://127.0.0.1:" + Server.Port + "/#" + server.Code); }
        catch (System.ComponentModel.Win32Exception ex) { MessageBox.Show("Could not open the browser. Use Copy link instead.\n\n" + ex.Message, "DCS Live Map"); }
    }

    void OpenDesigner() // the designer is a page of its own; Edge shows it as a plain app window, else the usual browser does
    {
        string url = "http://127.0.0.1:" + Server.Port + "/design#" + server.Code;
        try
        {
            foreach (Environment.SpecialFolder root in new[] { Environment.SpecialFolder.ProgramFilesX86, Environment.SpecialFolder.ProgramFiles })
            {
                string edge = Path.Combine(Environment.GetFolderPath(root), @"Microsoft\Edge\Application\msedge.exe");
                if (!File.Exists(edge)) continue;
                System.Diagnostics.Process.Start(edge, "--app=" + url + " --window-size=1500,940").Dispose();
                return;
            }
            System.Diagnostics.Process.Start(url);
        }
        catch (System.ComponentModel.Win32Exception ex) { MessageBox.Show("Could not open the designer.\n\n" + ex.Message, "DCS Live Map"); }
    }

    void CopyLink(Button button)
    {
        try { Clipboard.SetText(Link); button.Text = "Copied"; }
        catch (ExternalException) { button.Text = "Try again"; } // another program is using the clipboard
        System.Windows.Forms.Timer back = new System.Windows.Forms.Timer();
        back.Interval = 2000;
        back.Tick += delegate { button.Text = "Copy link"; back.Dispose(); };
        back.Start();
    }

    void DrawCode()
    {
        string code = server.Code;
        codeLabel.Text = "Pairing code: " + code;
        bool[,] cells = Qr.Encode(Link);
        const int px = 12, quiet = 4;
        int n = cells.GetLength(0);
        Bitmap b = new Bitmap((n + quiet * 2) * px, (n + quiet * 2) * px);
        using (Graphics g = Graphics.FromImage(b))
        {
            g.Clear(Color.White);
            for (int r = 0; r < n; r++)
                for (int c = 0; c < n; c++)
                    if (cells[r, c]) g.FillRectangle(Brushes.Black, (c + quiet) * px, (r + quiet) * px, px, px);
        }
        Image old = qr.Image;
        qr.Image = b;
        if (old != null) old.Dispose();
    }

    // Installs or updates the DCS script, or removes it when it is already current.
    void ChangeScript()
    {
        if (DcsScript.DcsRunning) { MessageBox.Show("Close DCS first, then try again.", "DCS Live Map"); return; }
        try
        {
            if (DcsScript.State(saves) == 2)
            {
                if (MessageBox.Show("Remove the DCS Live Map script from DCS?\n\nThe map stops receiving your position until you install it again.",
                    "DCS Live Map", MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes) DcsScript.Remove(saves);
            }
            else DcsScript.Install(saves);
        }
        catch (Exception ex)
        {
            if (!(ex is IOException || ex is UnauthorizedAccessException)) throw;
            MessageBox.Show("That could not be done.\n\n" + ex.Message, "DCS Live Map");
        }
        scriptState = -1;
        ShowStatus();
    }

    void ShowStatus()
    {
        int state = DcsScript.State(saves);
        if (state != scriptState)
        {
            scriptState = state;
            scriptLabel.Text = state == 2 ? "DCS script: installed" : state == 1 ? "DCS script: an update is ready" : "DCS script: not installed yet";
            scriptLabel.ForeColor = state == 2 ? Color.FromArgb(0, 120, 60) : Color.FromArgb(176, 96, 0);
            scriptButton.Text = state == 2 ? "Remove from DCS" : state == 1 ? "Update DCS script" : "Install DCS script";
        }
        bool on = hub.DcsConnected;
        dcs.Text = on ? "DCS: receiving your position" : "DCS: waiting for a mission";
        dcs.ForeColor = on ? Color.FromArgb(0, 120, 60) : Color.DimGray;
        zones.Text = hub.ZoneStatus;
        zones.ForeColor = Color.DimGray;
        int n = hub.Clients;
        pads.Text = n == 0 ? "iPad: not connected" : "Maps connected: " + n;
        pads.ForeColor = n > 0 ? Color.FromArgb(0, 120, 60) : Color.DimGray;
    }
}
