using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

// F10 map drawings (zones, borders, labels, bullseye), read from files DCS has
// already saved: its log, to see which mission is loaded, and the recording
// (.trk) of your last visit to that server. Everything is opened read-only.

// Converts a map's flat x (north) / z (east) metres to latitude and longitude.
// The constants were checked against the beacon positions DCS ships for each map.
class MapGrid
{
    readonly double lon0, falseEast, falseNorth;

    MapGrid(double lon0, double falseEast, double falseNorth)
    {
        this.lon0 = lon0; this.falseEast = falseEast; this.falseNorth = falseNorth;
    }

    public static MapGrid For(string theatre)
    {
        switch (theatre)
        {
            case "Caucasus": return new MapGrid(33, -99517, -4998115);
            case "Syria": return new MapGrid(39, 282801, -3879866);
            case "PersianGulf": return new MapGrid(57, 75756, -2894933);
            case "MarianaIslands": return new MapGrid(147, 238418, -1491840);
            case "Kola": return new MapGrid(21, -62702, -7543625);
            default: return null;
        }
    }

    // Inverse transverse Mercator on WGS84.
    public void Geo(double x, double z, out double lat, out double lon)
    {
        const double a = 6378137, f = 1 / 298.257223563, k = 0.9996, rad = Math.PI / 180;
        double e2 = f * (2 - f), ep = e2 / (1 - e2), root = Math.Sqrt(1 - e2), e1 = (1 - root) / (1 + root);
        double mu = (x - falseNorth) / k / (a * (1 - e2 / 4 - 3 * e2 * e2 / 64 - 5 * e2 * e2 * e2 / 256));
        double p = mu + (3 * e1 / 2 - 27 * Math.Pow(e1, 3) / 32) * Math.Sin(2 * mu)
            + (21 * e1 * e1 / 16 - 55 * Math.Pow(e1, 4) / 32) * Math.Sin(4 * mu)
            + 151 * Math.Pow(e1, 3) / 96 * Math.Sin(6 * mu) + 1097 * Math.Pow(e1, 4) / 512 * Math.Sin(8 * mu);
        double s = Math.Sin(p), c = Math.Cos(p), t = s / c, T = t * t, C = ep * c * c;
        double n = a / Math.Sqrt(1 - e2 * s * s), r = a * (1 - e2) / Math.Pow(1 - e2 * s * s, 1.5), d = (z - falseEast) / (n * k);
        lat = (p - n * t / r * (d * d / 2 - (5 + 3 * T + 10 * C - 4 * C * C - 9 * ep) * Math.Pow(d, 4) / 24
            + (61 + 90 * T + 298 * C + 45 * T * T - 252 * ep - 3 * C * C) * Math.Pow(d, 6) / 720)) / rad;
        lon = lon0 + (d - (1 + 2 * T + C) * Math.Pow(d, 3) / 6
            + (5 - 2 * C + 28 * T - 3 * C * C + 8 * ep + 24 * T * T) * Math.Pow(d, 5) / 120) / c / rad;
    }
}

// One shape on the F10 map. Points are x, z pairs in map metres.
class Mark
{
    public const int Pin = 0, Line = 1, Circle = 2, Text = 5;
    public int Type, Side = -1, Style = 1; // side: 1 red, 2 blue, anything else everyone; style 0 = no outline
    public float[] Stroke = { 1, 1, 1, 1 }, Fill = { 0, 0, 0, 0 };
    public double Radius;
    public string Label = "";
    public List<double> Points = new List<double>();
}

// Reads the Lua tables in a mission file. It only understands data, it never runs anything.
class LuaData
{
    readonly string s;
    int i;

    LuaData(string text) { s = text; }

    // Parses: name = { ... }
    public static Dictionary<string, object> Read(string text)
    {
        LuaData d = new LuaData(text);
        d.i = text.IndexOf('{');
        return d.i < 0 ? new Dictionary<string, object>() : (Dictionary<string, object>)d.Value(0);
    }

    void Skip()
    {
        while (i < s.Length)
        {
            if (char.IsWhiteSpace(s[i])) i++;
            else if (s[i] == '-' && i + 1 < s.Length && s[i + 1] == '-') while (i < s.Length && s[i] != '\n') i++;
            else break;
        }
    }

    object Value(int depth)
    {
        if (depth > 100) throw new FormatException("nested too deep");
        Skip();
        if (i >= s.Length) throw new FormatException("ended early");
        if (s[i] == '"') return Quoted();
        if (s[i] == '[') return Long();
        if (s[i] != '{')
        {
            int from = i;
            while (i < s.Length && s[i] != ',' && s[i] != ';' && s[i] != '}' && s[i] != ']' && !char.IsWhiteSpace(s[i])) i++;
            string word = s.Substring(from, i - from);
            double n;
            if (double.TryParse(word, NumberStyles.Float, CultureInfo.InvariantCulture, out n)) return n;
            return word == "true" ? true : word == "false" ? (object)false : word;
        }
        i++;
        Dictionary<string, object> table = new Dictionary<string, object>();
        int next = 1; // for values without a key
        while (true)
        {
            Skip();
            if (i >= s.Length) throw new FormatException("ended early");
            if (s[i] == '}') { i++; return table; }
            if (s[i] == ',' || s[i] == ';') { i++; continue; }
            if (s[i] != '[' || IsLong())
            {
                int from = i;
                while (i < s.Length && (char.IsLetterOrDigit(s[i]) || s[i] == '_')) i++;
                string name = s.Substring(from, i - from);
                Skip();
                if (name.Length > 0 && i < s.Length && s[i] == '=') { i++; table[name] = Value(depth + 1); }
                else { i = from; table[(next++).ToString(CultureInfo.InvariantCulture)] = Value(depth + 1); }
                if (i == from) throw new FormatException("unexpected data");
                continue;
            }
            i++;
            string key = Convert.ToString(Value(depth + 1), CultureInfo.InvariantCulture);
            Skip();
            if (i < s.Length && s[i] == ']') i++;
            Skip();
            if (i >= s.Length || s[i] != '=') throw new FormatException("unexpected data");
            i++;
            table[key] = Value(depth + 1);
        }
    }

    // Long strings: [[ text ]] or [=[ text ]=]
    bool IsLong()
    {
        int j = i + 1;
        while (j < s.Length && s[j] == '=') j++;
        return s[i] == '[' && j < s.Length && s[j] == '[';
    }

    string Long()
    {
        if (!IsLong()) throw new FormatException("unexpected data");
        int from = s.IndexOf('[', i + 1) + 1;
        string end = "]" + new string('=', from - i - 2) + "]";
        int to = s.IndexOf(end, from, StringComparison.Ordinal);
        if (to < 0) throw new FormatException("ended early");
        i = to + end.Length;
        return s.Substring(from, to - from);
    }

    string Quoted()
    {
        StringBuilder b = new StringBuilder();
        for (i++; i < s.Length && s[i] != '"'; i++)
        {
            if (s[i] != '\\' || i + 1 >= s.Length) { b.Append(s[i]); continue; }
            i++;
            b.Append(s[i] == 'n' ? '\n' : s[i]);
        }
        i++;
        return b.ToString();
    }

    public static Dictionary<string, object> Table(object o, params string[] path)
    {
        foreach (string p in path)
        {
            Dictionary<string, object> t = o as Dictionary<string, object>;
            if (t == null || !t.TryGetValue(p, out o)) return null;
        }
        return o as Dictionary<string, object>;
    }

    public static string Str(Dictionary<string, object> t, string key)
    {
        object o;
        return t != null && t.TryGetValue(key, out o) ? o as string ?? "" : "";
    }

    public static double Num(Dictionary<string, object> t, string key)
    {
        object o;
        return t != null && t.TryGetValue(key, out o) && o is double ? (double)o : 0;
    }

    public static bool Flag(Dictionary<string, object> t, string key, bool otherwise)
    {
        object o;
        return t != null && t.TryGetValue(key, out o) && o is bool ? (bool)o : otherwise;
    }
}

// One picture from the mission's kneeboard.
class KneeboardPage
{
    public string Name, Aircraft, Type; // Aircraft is empty for pages every aircraft gets
    public byte[] Data;
}

// All drawings of one mission, ready to send to the map page.
class MapMarks
{
    public string Name = "";
    public DateTime AsOf;         // when the recording ended
    public bool Recorded;         // true when it includes what the server's scripts drew
    public MapGrid Grid;
    public readonly List<KneeboardPage> Pages = new List<KneeboardPage>();
    string theatre = "";
    readonly List<Mark> marks = new List<Mark>();
    readonly double[][] bullseye = new double[3][]; // by side

    public int Count { get { return marks.Count; } }

    public static MapMarks Load(string path)
    {
        MapMarks m = new MapMarks();
        m.AsOf = File.GetLastWriteTime(path);
        // Share everything, so DCS is never blocked from using its own file.
        using (FileStream file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        using (ZipArchive zip = new ZipArchive(file, ZipArchiveMode.Read))
        {
            ZipArchiveEntry mission = zip.GetEntry("mission"), net = zip.GetEntry("track/net");
            if (mission == null) return m;
            m.ReadKneeboard(zip);
            m.ReadMission(Text(mission), zip.GetEntry("l10n/DEFAULT/dictionary"));
            if (net != null)
                using (BufferedStream s = new BufferedStream(net.Open(), 1 << 16)) m.ReadRecording(s);
        }
        return m;
    }

    static string Text(ZipArchiveEntry e)
    {
        using (StreamReader r = new StreamReader(e.Open(), Encoding.UTF8)) return r.ReadToEnd();
    }

    // Kneeboard pictures are KNEEBOARD/IMAGES/x.png, or KNEEBOARD/<aircraft>/IMAGES/x.png.
    void ReadKneeboard(ZipArchive zip)
    {
        long total = 0;
        foreach (ZipArchiveEntry e in zip.Entries)
        {
            string[] path = e.FullName.Split('/', '\\');
            if (path.Length < 3 || path.Length > 4 || !path[0].Equals("KNEEBOARD", StringComparison.OrdinalIgnoreCase)) continue;
            if (!path[path.Length - 2].Equals("IMAGES", StringComparison.OrdinalIgnoreCase)) continue;
            total += e.Length;
            if (Pages.Count >= 100 || total > 100 << 20) break;
            byte[] data = new byte[e.Length];
            using (Stream s = e.Open()) if (!Fill(s, data, data.Length)) continue;
            string type = data.Length > 8 && data[0] == 0x89 && data[1] == 'P' ? "image/png"
                : data.Length > 8 && data[0] == 0xFF && data[1] == 0xD8 ? "image/jpeg" : null;
            if (type == null) continue;
            Pages.Add(new KneeboardPage { Name = Path.GetFileNameWithoutExtension(path[path.Length - 1]), Aircraft = path.Length == 4 ? path[1] : "", Type = type, Data = data });
        }
        Pages.Sort(delegate(KneeboardPage a, KneeboardPage b) { return string.CompareOrdinal(SortKey(a.Name), SortKey(b.Name)); });
    }

    static string SortKey(string name) // so that page 2 comes before page 10
    {
        return Regex.Replace(name.ToLowerInvariant(), @"\d+", delegate(Match d) { return d.Value.PadLeft(9, '0'); });
    }

    // ---- Shapes drawn in the Mission Editor

    void ReadMission(string text, ZipArchiveEntry dictionary)
    {
        Dictionary<string, object> root = LuaData.Read(text), words = null;
        theatre = LuaData.Str(root, "theatre");
        Grid = MapGrid.For(theatre);
        foreach (int side in new[] { 1, 2 })
        {
            Dictionary<string, object> b = LuaData.Table(root, "coalition", side == 1 ? "red" : "blue", "bullseye");
            if (b != null) bullseye[side] = new[] { LuaData.Num(b, "x"), LuaData.Num(b, "y") };
        }
        Dictionary<string, object> layers = LuaData.Table(root, "drawings", "layers");
        Dictionary<string, object> hidden = LuaData.Table(root, "drawings", "options", "hiddenOnF10Map", "Pilot");
        if (layers == null) return;
        foreach (object layer in layers.Values)
        {
            Dictionary<string, object> l = layer as Dictionary<string, object>, objects = LuaData.Table(layer, "objects");
            string name = LuaData.Str(l, "name");
            // The Author layer is for mission makers only.
            int side = name == "Red" ? 1 : name == "Blue" ? 2 : name == "Common" ? -1 : -2;
            if (side == -2 || objects == null || LuaData.Flag(hidden, name, false)) continue;
            foreach (object o in objects.Values)
            {
                Dictionary<string, object> d = o as Dictionary<string, object>;
                if (d == null || !LuaData.Flag(d, "visible", true)) continue;
                Mark mark = Drawing(d);
                if (mark == null) continue;
                mark.Side = side;
                if (mark.Label.StartsWith("DictKey_") && dictionary != null)
                {
                    if (words == null) words = LuaData.Read(Text(dictionary));
                    mark.Label = LuaData.Str(words, mark.Label);
                }
                marks.Add(mark);
            }
        }
    }

    static Mark Drawing(Dictionary<string, object> d)
    {
        Mark m = new Mark();
        double x = LuaData.Num(d, "mapX"), y = LuaData.Num(d, "mapY"), turn = LuaData.Num(d, "angle") * Math.PI / 180;
        m.Stroke = Colour(LuaData.Str(d, "colorString"));
        m.Fill = Colour(LuaData.Str(d, "fillColorString"));
        string style = LuaData.Str(d, "style");
        m.Style = style.StartsWith("dash") || style == "strippedline" ? 2 : style.StartsWith("dot") ? 3 : 1;
        string kind = LuaData.Str(d, "primitiveType"), mode = LuaData.Str(d, "polygonMode");
        Dictionary<string, object> points = LuaData.Table(d, "points");
        if (kind == "TextBox")
        {
            m.Type = Mark.Text;
            m.Label = LuaData.Str(d, "text");
            m.Points.AddRange(new[] { x, y });
        }
        else if (kind == "Polygon" && mode == "circle")
        {
            m.Type = Mark.Circle;
            m.Radius = LuaData.Num(d, "radius");
            m.Points.AddRange(new[] { x, y });
        }
        else if (kind == "Polygon" && (mode == "oval" || mode == "rect"))
        {
            m.Type = 7;
            bool oval = mode == "oval";
            double a = LuaData.Num(d, oval ? "r1" : "height"), b = LuaData.Num(d, oval ? "r2" : "width");
            int corners = oval ? 48 : 4;
            for (int i = 0; i < corners; i++)
            {
                double at = i * 2 * Math.PI / corners;
                double n = oval ? a * Math.Cos(at) : (i == 0 || i == 1 ? a : -a) / 2;
                double e = oval ? b * Math.Sin(at) : (i == 1 || i == 2 ? b : -b) / 2;
                m.Points.AddRange(new[] { x + n * Math.Cos(turn) - e * Math.Sin(turn), y + n * Math.Sin(turn) + e * Math.Cos(turn) });
            }
        }
        else if ((kind == "Polygon" || kind == "Line") && points != null)
        {
            m.Type = kind == "Line" ? Mark.Line : 7;
            object p;
            for (int i = 1; points.TryGetValue(i.ToString(CultureInfo.InvariantCulture), out p); i++)
            {
                Dictionary<string, object> at = p as Dictionary<string, object>;
                m.Points.AddRange(new[] { x + LuaData.Num(at, "x"), y + LuaData.Num(at, "y") });
            }
            if (kind == "Line" && LuaData.Flag(d, "closed", false) && m.Points.Count > 2) m.Points.AddRange(new[] { m.Points[0], m.Points[1] });
        }
        else return null;
        return m;
    }

    static float[] Colour(string hex) // 0xRRGGBBAA
    {
        uint v;
        if (hex.Length != 10 || !uint.TryParse(hex.Substring(2), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out v)) return new float[] { 1, 1, 1, 0 };
        return new[] { (v >> 24) / 255f, (v >> 16 & 255) / 255f, (v >> 8 & 255) / 255f, (v & 255) / 255f };
    }

    // ---- Shapes drawn by the server's scripts while you were connected

    const int AddMark = 0x2B3, ChangeMark = 0x2B5, RemoveMark = 0x2B6, UpdateMark = 0x13F;

    void ReadRecording(Stream s)
    {
        byte[] head = new byte[28], body = new byte[1 << 16];
        if (!Fill(s, head, 3) || head[0] != 'B' || head[1] != 'I' || head[2] != 'N') return;
        Dictionary<int, Mark> byId = new Dictionary<int, Mark>();
        List<int> order = new List<int>();
        // Each message: time (8), kind (4), number (4), length (4), check (4), then the message itself.
        while (Fill(s, head, 24))
        {
            int length = BitConverter.ToInt32(head, 16);
            if (length < 0 || length > 1 << 26) break; // not the format we know
            if (length > body.Length) body = new byte[length];
            if (!Fill(s, body, length)) break;
            if (length < 12) continue;
            int type = Int(body, 0);
            if (type != AddMark && type != ChangeMark && type != RemoveMark && type != UpdateMark) continue;
            try
            {
                Mark m;
                if (type == RemoveMark) byId.Remove(Int(body, 8));
                else if (type == UpdateMark)
                {
                    if (!byId.TryGetValue(Int(body, 10), out m)) continue;
                    int what = body[8] << 8 | body[9], at = 14;
                    if (what == 4) m.Label = Str(body, ref at, length);
                    else if (what == 2 || what == 3)
                    {
                        float[] c = new float[4];
                        for (int i = 0; i < 4; i++) c[i] = Float(Int(body, at + i * 4));
                        if (what == 2) m.Stroke = c; else m.Fill = c;
                    }
                }
                else
                {
                    int id = Int(body, 8);
                    m = Shape(body, length);
                    if (m == null) { byId.Remove(id); continue; }
                    if (!byId.ContainsKey(id)) order.Add(id);
                    byId[id] = m;
                }
            }
            catch (FormatException) { }           // skip a message we can't read
            catch (IndexOutOfRangeException) { }
        }
        Recorded = order.Count > 0;
        HashSet<int> done = new HashSet<int>(); // an id can be removed and added again
        foreach (int id in order)
        {
            Mark m;
            if (done.Add(id) && byId.TryGetValue(id, out m)) marks.Add(m);
        }
    }

    static Mark Shape(byte[] b, int length)
    {
        int c = 12;
        Mark m = new Mark();
        m.Label = Str(b, ref c, length);
        Str(b, ref c, length); // who drew it
        Str(b, ref c, length);
        double z = Double(b, c * 8), x = Double(b, c * 8 + 64);
        m.Side = (sbyte)b[c + 16];
        if ((b[c + 21] & 0x80) != 0) return null; // already removed; the server still lists it when you join
        int at = (c + 29) * 8 + 2; // from here on the fields are not byte-aligned
        m.Type = Bits(b, at);
        if (m.Type < 0 || m.Type > 7) throw new FormatException();
        if (m.Type == Mark.Pin) { m.Points.AddRange(new[] { x, z }); return m; }
        for (int i = 0; i < 4; i++) { m.Stroke[i] = Float(Bits(b, at + 32 + i * 32)); m.Fill[i] = Float(Bits(b, at + 224 + i * 32)); }
        m.Style = Bits(b, at + 160);
        m.Radius = Bits(b, at + 192);
        int count = Bits(b, at + 352);
        if (count < 1 || count > length / 16) throw new FormatException();
        for (int i = 0; i < count; i++)
        {
            m.Points.Add(Double(b, at + 384 + i * 128 + 64));
            m.Points.Add(Double(b, at + 384 + i * 128));
        }
        return m;
    }

    static bool Fill(Stream s, byte[] b, int n)
    {
        for (int got = 0; got < n;)
        {
            int r = s.Read(b, got, n - got);
            if (r <= 0) return false;
            got += r;
        }
        return true;
    }

    static int Int(byte[] b, int p) { return b[p] << 24 | b[p + 1] << 16 | b[p + 2] << 8 | b[p + 3]; }
    static float Float(int v) { return BitConverter.ToSingle(BitConverter.GetBytes(v), 0); }

    static int Bits(byte[] b, int bit)
    {
        int p = bit >> 3, shift = bit & 7, v = Int(b, p);
        return shift == 0 ? v : v << shift | b[p + 4] >> 8 - shift;
    }

    static double Double(byte[] b, int bit)
    {
        return BitConverter.Int64BitsToDouble((long)Bits(b, bit) << 32 | (uint)Bits(b, bit + 32));
    }

    static string Str(byte[] b, ref int p, int length)
    {
        int n = b[p] << 8 | b[p + 1];
        if (p + 2 + n > length) throw new FormatException();
        string s = Encoding.UTF8.GetString(b, p + 2, n);
        p += 2 + n;
        return s;
    }

    // ---- For the map page

    // Only what this side sees on its own F10 map: shapes for everyone, plus its own.
    public string Json(int side, int rev)
    {
        StringBuilder b = new StringBuilder("{\"rev\":" + rev + ",\"name\":");
        Quote(b, Name);
        b.Append(",\"asof\":").Append(Recorded ? ((long)(AsOf.ToUniversalTime() - new DateTime(1970, 1, 1)).TotalMilliseconds).ToString() : "null");
        b.Append(",\"bull\":");
        if (Grid != null && (side == 1 || side == 2) && bullseye[side] != null)
        {
            b.Append('[');
            Point(b, bullseye[side][0], bullseye[side][1]);
            b.Append(']');
        }
        else b.Append("null");
        b.Append(",\"known\":").Append(theatre.Length > 0 ? "true" : "false").Append(",\"fields\":[");
        bool more = false;
        if (Grid != null)
            foreach (string field in Airfields.For(theatre))
            {
                string[] part = field.Split(new[] { '|' }, 3);
                b.Append(more ? ",{\"p\":[" : "{\"p\":[");
                Point(b, double.Parse(part[0], CultureInfo.InvariantCulture), double.Parse(part[1], CultureInfo.InvariantCulture));
                b.Append("],").Append(part[2]).Append('}');
                more = true;
            }
        b.Append("],\"pages\":[");
        for (int i = 0; i < Pages.Count; i++)
        {
            b.Append(i > 0 ? ",{\"n\":" : "{\"n\":");
            Quote(b, Pages[i].Name);
            b.Append(",\"a\":");
            Quote(b, Pages[i].Aircraft);
            b.Append('}');
        }
        b.Append("],\"marks\":[");
        bool first = true;
        if (Grid != null)
            foreach (Mark m in marks)
            {
                if ((m.Side == 1 || m.Side == 2) && m.Side != side) continue;
                if (m.Type != Mark.Pin && m.Stroke[3] <= 0.01f && m.Fill[3] <= 0.01f) continue;
                if (!first) b.Append(',');
                first = false;
                b.Append("{\"k\":").Append(m.Type).Append(",\"s\":").Append(m.Style).Append(",\"c\":");
                Css(b, m.Stroke);
                b.Append(",\"f\":");
                Css(b, m.Fill);
                if (m.Type == Mark.Circle) b.Append(",\"r\":").Append(Number(m.Radius, "0"));
                if (m.Label.Length > 0) { b.Append(",\"t\":"); Quote(b, m.Label.Trim()); }
                b.Append(",\"p\":[");
                for (int i = 0; i + 1 < m.Points.Count; i += 2)
                {
                    if (i > 0) b.Append(',');
                    Point(b, m.Points[i], m.Points[i + 1]);
                }
                b.Append("]}");
            }
        return b.Append("]}").ToString();
    }

    void Point(StringBuilder b, double x, double z)
    {
        double lat, lon;
        Grid.Geo(x, z, out lat, out lon);
        b.Append(Number(lat, "0.#####")).Append(',').Append(Number(lon, "0.#####"));
    }

    static string Number(double v, string format)
    {
        return double.IsNaN(v) || double.IsInfinity(v) ? "0" : v.ToString(format, CultureInfo.InvariantCulture);
    }

    static void Css(StringBuilder b, float[] c)
    {
        b.Append("[");
        for (int i = 0; i < 4; i++)
        {
            double v = Math.Max(0, Math.Min(1, c[i]));
            b.Append(i == 0 ? "" : ",").Append(i < 3 ? Number(v * 255, "0") : Number(v, "0.##"));
        }
        b.Append("]");
    }

    static void Quote(StringBuilder b, string s)
    {
        b.Append('"');
        foreach (char ch in s)
        {
            if (ch == '"' || ch == '\\') b.Append('\\').Append(ch);
            else if (ch == '\n') b.Append("\\n");
            else if (ch < ' ') b.Append(' ');
            else b.Append(ch);
        }
        b.Append('"');
    }
}

// Follows the DCS log to see which mission is loaded and finds its drawings.
class ZoneWatcher
{
    static readonly Regex Loaded = new Regex(@"loadMission (.+\.(?:trk|miz))\s*$", RegexOptions.IgnoreCase);
    static readonly Regex Stamp = new Regex(@"-\d{8}-\d{6}\.trk$", RegexOptions.IgnoreCase);
    readonly Hub hub;
    readonly string log, tracks;
    long read;
    string rest = "", mission, shown;

    public ZoneWatcher(Hub hub, string saves)
    {
        this.hub = hub;
        tracks = Path.Combine(saves, "Tracks", "Multiplayer");
        log = Path.Combine(saves, "Logs", "dcs.log");
        Thread t = new Thread(Run);
        t.IsBackground = true;
        t.Priority = ThreadPriority.BelowNormal; // never compete with DCS
        t.Start();
    }

    void Run()
    {
        while (true)
        {
            try { ReadLog(); Look(); }
            catch (IOException) { }                 // busy or missing, try again
            catch (UnauthorizedAccessException) { }
            catch (InvalidDataException) { }        // DCS is still writing it
            catch (FormatException) { }
            Thread.Sleep(3000);
        }
    }

    void ReadLog()
    {
        if (!File.Exists(log)) return;
        using (FileStream f = new FileStream(log, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        {
            if (f.Length < read) { read = 0; rest = ""; } // DCS started a new log
            f.Seek(read, SeekOrigin.Begin);
            byte[] chunk = new byte[1 << 16];
            int n;
            while ((n = f.Read(chunk, 0, chunk.Length)) > 0)
            {
                read += n;
                string[] lines = (rest + Encoding.UTF8.GetString(chunk, 0, n)).Split('\n');
                rest = lines[lines.Length - 1];
                for (int i = 0; i < lines.Length - 1; i++)
                {
                    Match m = Loaded.Match(lines[i]);
                    if (m.Success) mission = m.Groups[1].Value;
                }
            }
        }
    }

    // Before you join a server, show the one you flew on last.
    string LastFlight()
    {
        string newest = null;
        if (Directory.Exists(tracks))
            foreach (string f in Directory.GetFiles(tracks, "*.trk"))
                if (Stamp.IsMatch(f) && (newest == null || File.GetLastWriteTimeUtc(f) > File.GetLastWriteTimeUtc(newest))) newest = f;
        return newest;
    }

    void Look()
    {
        string mission = this.mission ?? LastFlight();
        if (mission == null) return;
        List<string> files = new List<string>();
        Match stamp = Stamp.Match(mission);
        string name = Path.GetFileNameWithoutExtension(mission);
        if (stamp.Success)
        {
            string start = Path.GetFileName(mission).Substring(0, Path.GetFileName(mission).Length - stamp.Length);
            name = start;
            string folder = Path.GetDirectoryName(mission);
            if (Directory.Exists(folder))
                foreach (string f in Directory.GetFiles(folder, "*.trk"))
                {
                    string file = Path.GetFileName(f);
                    Match s = Stamp.Match(file);
                    if (s.Success && string.Equals(file.Substring(0, file.Length - s.Length), start, StringComparison.OrdinalIgnoreCase)) files.Add(f);
                }
            files.Sort(StringComparer.OrdinalIgnoreCase); // the name ends in the date and time
            files.Reverse();
        }
        else if (File.Exists(mission)) files.Add(mission);

        string key = mission + (files.Count > 0 ? files[0] + File.GetLastWriteTimeUtc(files[0]).Ticks : "");
        if (key == shown) return;
        MapMarks best = null;
        for (int i = 0; i < files.Count && i < 4; i++) // a very short visit may hold nothing, so look a little further back
        {
            MapMarks m;
            try { m = MapMarks.Load(files[i]); }
            catch (Exception e)
            {
                if (!(e is InvalidDataException || e is FormatException || e is IOException)) throw;
                if (DateTime.UtcNow - File.GetLastWriteTimeUtc(files[i]) < TimeSpan.FromMinutes(1)) throw; // still being written
                continue; // damaged, for example after a crash
            }
            if (best == null || m.Recorded) best = m;
            if (best.Recorded || !stamp.Success) break;
        }
        if (best == null) best = new MapMarks();
        best.Name = name.Replace('_', ' ');
        shown = key;
        hub.SetMarks(best);
    }
}
