using System;
using System.Text;

// Makes one size of QR code: version 4 (33x33), medium error correction,
// which holds up to 62 characters. That is plenty for a local address.
public static class Qr
{
    const int Size = 33, DataWords = 64, Blocks = 2, EcWords = 18;

    public static bool[,] Encode(string text)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(text);
        if (bytes.Length > DataWords - 2) throw new ArgumentException("Text too long for the QR code");

        // Mode (4 bits: bytes), length (8 bits), data, terminator, padding.
        byte[] data = new byte[DataWords];
        int bit = 0;
        Append(data, ref bit, 4, 4);
        Append(data, ref bit, bytes.Length, 8);
        foreach (byte b in bytes) Append(data, ref bit, b, 8);
        int used = (Math.Min(bit + 4, DataWords * 8) + 7) / 8;
        for (int i = used; i < DataWords; i++) data[i] = (byte)((i - used) % 2 == 0 ? 0xEC : 0x11);

        // Split into blocks, add error correction, interleave.
        int per = DataWords / Blocks;
        byte[][] d = new byte[Blocks][], e = new byte[Blocks][];
        for (int b = 0; b < Blocks; b++)
        {
            d[b] = new byte[per];
            Array.Copy(data, b * per, d[b], 0, per);
            e[b] = ErrorCorrection(d[b]);
        }
        byte[] all = new byte[DataWords + Blocks * EcWords];
        int n = 0;
        for (int i = 0; i < per; i++) for (int b = 0; b < Blocks; b++) all[n++] = d[b][i];
        for (int i = 0; i < EcWords; i++) for (int b = 0; b < Blocks; b++) all[n++] = e[b][i];

        bool[,] dark = new bool[Size, Size], fixedCell = new bool[Size, Size]; // [row, column]
        Finder(dark, fixedCell, 0, 0);
        Finder(dark, fixedCell, 0, Size - 7);
        Finder(dark, fixedCell, Size - 7, 0);
        for (int i = 8; i < Size - 8; i++)
        {
            Set(dark, fixedCell, 6, i, i % 2 == 0);
            Set(dark, fixedCell, i, 6, i % 2 == 0);
        }
        for (int r = -2; r <= 2; r++)
            for (int c = -2; c <= 2; c++)
                Set(dark, fixedCell, 26 + r, 26 + c, Math.Max(Math.Abs(r), Math.Abs(c)) != 1);
        Format(dark, fixedCell);

        // Zigzag from the bottom right, two columns at a time, with mask 0.
        int k = 0;
        bool up = true;
        for (int right = Size - 1; right > 0; right -= 2)
        {
            if (right == 6) right = 5;
            for (int s = 0; s < Size; s++)
            {
                int row = up ? Size - 1 - s : s;
                for (int c = right; c > right - 2; c--)
                {
                    if (fixedCell[row, c]) continue;
                    bool value = k < all.Length * 8 && ((all[k / 8] >> (7 - k % 8)) & 1) == 1;
                    k++;
                    dark[row, c] = value ^ ((row + c) % 2 == 0);
                }
            }
            up = !up;
        }
        return dark;
    }

    static void Append(byte[] data, ref int bit, int value, int count)
    {
        for (int i = count - 1; i >= 0; i--, bit++)
            if (((value >> i) & 1) == 1) data[bit / 8] |= (byte)(0x80 >> (bit % 8));
    }

    static void Set(bool[,] dark, bool[,] fixedCell, int r, int c, bool v)
    {
        dark[r, c] = v;
        fixedCell[r, c] = true;
    }

    static void Finder(bool[,] dark, bool[,] fixedCell, int top, int left)
    {
        for (int r = -1; r <= 7; r++)
            for (int c = -1; c <= 7; c++)
            {
                if (top + r < 0 || top + r >= Size || left + c < 0 || left + c >= Size) continue;
                int ring = Math.Max(Math.Abs(r - 3), Math.Abs(c - 3));
                Set(dark, fixedCell, top + r, left + c, ring != 2 && ring != 4);
            }
    }

    static void Format(bool[,] dark, bool[,] fixedCell)
    {
        const int bits = 0x5412; // medium correction, mask 0
        for (int i = 0; i < 15; i++)
        {
            bool v = ((bits >> i) & 1) == 1;
            // Around the top-left finder.
            if (i < 6) Set(dark, fixedCell, i, 8, v);
            else if (i < 8) Set(dark, fixedCell, i + 1, 8, v);
            else if (i == 8) Set(dark, fixedCell, 8, 7, v);
            else Set(dark, fixedCell, 8, 14 - i, v);
            // Second copy, split between the other two finders.
            if (i < 8) Set(dark, fixedCell, 8, Size - 1 - i, v);
            else Set(dark, fixedCell, Size - 15 + i, 8, v);
        }
        Set(dark, fixedCell, Size - 8, 8, true);
    }

    static byte Multiply(int a, int b)
    {
        int p = 0;
        for (; b > 0; b >>= 1)
        {
            if ((b & 1) == 1) p ^= a;
            a <<= 1;
            if ((a & 0x100) != 0) a ^= 0x11D;
        }
        return (byte)p;
    }

    static byte[] ErrorCorrection(byte[] data)
    {
        byte[] gen = new byte[EcWords]; // leading 1 left out
        gen[EcWords - 1] = 1;
        byte root = 1;
        for (int i = 0; i < EcWords; i++)
        {
            for (int j = 0; j < EcWords; j++)
            {
                gen[j] = Multiply(gen[j], root);
                if (j + 1 < EcWords) gen[j] ^= gen[j + 1];
            }
            root = Multiply(root, 2);
        }
        byte[] rem = new byte[EcWords];
        foreach (byte b in data)
        {
            byte f = (byte)(b ^ rem[0]);
            Array.Copy(rem, 1, rem, 0, EcWords - 1);
            rem[EcWords - 1] = 0;
            for (int j = 0; j < EcWords; j++) rem[j] ^= Multiply(gen[j], f);
        }
        return rem;
    }
}
