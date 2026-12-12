using System;
using System.Collections.Generic;
using System.Text;

namespace HpcTech.Support
{
    /// <summary>
    /// Minimal QR code encoder (byte mode, error correction level M, versions 1-10),
    /// enough for the short "scan to connect" link. Based on the structure of
    /// Project Nayuki's reference implementation (MIT). No external dependency,
    /// so the agent stays a single exe.
    /// </summary>
    public static class QrCode
    {
        static readonly int[] EccPerBlock = { 0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26 };
        static readonly int[] NumBlocks = { 0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5 };

        /// <summary>Returns modules[y, x] (true = dark), without quiet zone.</summary>
        public static bool[,] Encode(string text)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(text);
            int ver = 1;
            for (; ver <= 10; ver++)
            {
                int cap = DataCodewords(ver) * 8;
                int need = 4 + (ver < 10 ? 8 : 16) + bytes.Length * 8;
                if (need <= cap) break;
            }
            if (ver > 10) throw new ArgumentException("QR payload too long");

            // ---- data bits
            var bits = new List<bool>();
            AppendBits(bits, 0x4, 4);
            AppendBits(bits, bytes.Length, ver < 10 ? 8 : 16);
            foreach (byte b in bytes) AppendBits(bits, b, 8);
            int capBits = DataCodewords(ver) * 8;
            AppendBits(bits, 0, Math.Min(4, capBits - bits.Count));
            AppendBits(bits, 0, (8 - bits.Count % 8) % 8);
            var data = new List<byte>();
            for (int i = 0; i < bits.Count; i += 8)
            {
                int v = 0;
                for (int j = 0; j < 8; j++) v = (v << 1) | (bits[i + j] ? 1 : 0);
                data.Add((byte)v);
            }
            for (byte pad = 0xEC; data.Count < DataCodewords(ver); pad ^= 0xEC ^ 0x11) data.Add(pad);

            byte[] all = AddEccAndInterleave(data.ToArray(), ver);

            // ---- matrix
            int size = ver * 4 + 17;
            var m = new bool[size, size];
            var fn = new bool[size, size];
            DrawFunctionPatterns(m, fn, ver, size);
            DrawCodewords(m, fn, all, size);

            int bestMask = 0;
            long best = long.MaxValue;
            for (int mask = 0; mask < 8; mask++)
            {
                ApplyMask(m, fn, mask, size);
                DrawFormatBits(m, fn, mask, size);
                long p = Penalty(m, size);
                if (p < best) { best = p; bestMask = mask; }
                ApplyMask(m, fn, mask, size);   // undo (XOR)
            }
            ApplyMask(m, fn, bestMask, size);
            DrawFormatBits(m, fn, bestMask, size);
            return m;
        }

        static void AppendBits(List<bool> bits, int val, int len)
        {
            for (int i = len - 1; i >= 0; i--) bits.Add(((val >> i) & 1) != 0);
        }

        static int RawDataModules(int ver)
        {
            int result = (16 * ver + 128) * ver + 64;
            if (ver >= 2)
            {
                int numAlign = ver / 7 + 2;
                result -= (25 * numAlign - 10) * numAlign - 55;
                if (ver >= 7) result -= 36;
            }
            return result;
        }

        static int DataCodewords(int ver) => RawDataModules(ver) / 8 - EccPerBlock[ver] * NumBlocks[ver];

        static byte[] AddEccAndInterleave(byte[] data, int ver)
        {
            int numBlocks = NumBlocks[ver], eccLen = EccPerBlock[ver];
            int raw = RawDataModules(ver) / 8;
            int numShort = numBlocks - raw % numBlocks;
            int shortLen = raw / numBlocks;
            byte[] div = RsDivisor(eccLen);
            var blocks = new List<byte[]>();
            for (int i = 0, k = 0; i < numBlocks; i++)
            {
                int datLen = shortLen - eccLen + (i < numShort ? 0 : 1);
                var dat = new byte[datLen];
                Array.Copy(data, k, dat, 0, datLen);
                k += datLen;
                byte[] ecc = RsRemainder(dat, div);
                var block = new byte[shortLen + 1];
                Array.Copy(dat, 0, block, 0, datLen);
                Array.Copy(ecc, 0, block, shortLen + 1 - eccLen, eccLen);
                blocks.Add(block);
            }
            var result = new List<byte>();
            for (int i = 0; i <= shortLen; i++)
                for (int j = 0; j < blocks.Count; j++)
                    if (i != shortLen - eccLen || j >= numShort) result.Add(blocks[j][i]);
            return result.ToArray();
        }

        static byte[] RsDivisor(int degree)
        {
            var r = new byte[degree];
            r[degree - 1] = 1;
            int root = 1;
            for (int i = 0; i < degree; i++)
            {
                for (int j = 0; j < degree; j++)
                {
                    r[j] = (byte)Mul(r[j], root);
                    if (j + 1 < degree) r[j] ^= r[j + 1];
                }
                root = Mul(root, 0x02);
            }
            return r;
        }

        static byte[] RsRemainder(byte[] data, byte[] div)
        {
            var r = new byte[div.Length];
            foreach (byte b in data)
            {
                int factor = b ^ r[0];
                Array.Copy(r, 1, r, 0, r.Length - 1);
                r[r.Length - 1] = 0;
                for (int i = 0; i < r.Length; i++) r[i] ^= (byte)Mul(div[i], factor);
            }
            return r;
        }

        static int Mul(int x, int y)
        {
            int z = 0;
            for (int i = 7; i >= 0; i--)
            {
                z = (z << 1) ^ ((z >> 7) * 0x11D);
                z ^= ((y >> i) & 1) * x;
            }
            return z & 0xFF;
        }

        static void Set(bool[,] m, bool[,] fn, int x, int y, bool dark) { m[y, x] = dark; fn[y, x] = true; }

        static int[] AlignmentPositions(int ver)
        {
            switch (ver)
            {
                case 1: return new int[0];
                case 2: return new[] { 6, 18 };
                case 3: return new[] { 6, 22 };
                case 4: return new[] { 6, 26 };
                case 5: return new[] { 6, 30 };
                case 6: return new[] { 6, 34 };
                case 7: return new[] { 6, 22, 38 };
                case 8: return new[] { 6, 24, 42 };
                case 9: return new[] { 6, 26, 46 };
                default: return new[] { 6, 28, 50 };
            }
        }

        static void DrawFunctionPatterns(bool[,] m, bool[,] fn, int ver, int size)
        {
            for (int i = 0; i < size; i++) { Set(m, fn, 6, i, i % 2 == 0); Set(m, fn, i, 6, i % 2 == 0); }
            DrawFinder(m, fn, 3, 3, size);
            DrawFinder(m, fn, size - 4, 3, size);
            DrawFinder(m, fn, 3, size - 4, size);
            int[] pos = AlignmentPositions(ver);
            int n = pos.Length;
            for (int i = 0; i < n; i++)
                for (int j = 0; j < n; j++)
                {
                    if ((i == 0 && j == 0) || (i == 0 && j == n - 1) || (i == n - 1 && j == 0)) continue;
                    for (int dy = -2; dy <= 2; dy++)
                        for (int dx = -2; dx <= 2; dx++)
                            Set(m, fn, pos[i] + dx, pos[j] + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
                }
            DrawFormatBits(m, fn, 0, size);   // reserve
            if (ver >= 7)
            {
                int rem = ver;
                for (int i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
                long bits = ((long)ver << 12) | (long)rem;
                for (int i = 0; i < 18; i++)
                {
                    bool bit = ((bits >> i) & 1) != 0;
                    int a = size - 11 + i % 3, b = i / 3;
                    Set(m, fn, a, b, bit);
                    Set(m, fn, b, a, bit);
                }
            }
        }

        static void DrawFinder(bool[,] m, bool[,] fn, int x, int y, int size)
        {
            for (int dy = -4; dy <= 4; dy++)
                for (int dx = -4; dx <= 4; dx++)
                {
                    int dist = Math.Max(Math.Abs(dx), Math.Abs(dy));
                    int xx = x + dx, yy = y + dy;
                    if (xx >= 0 && xx < size && yy >= 0 && yy < size) Set(m, fn, xx, yy, dist != 2 && dist != 4);
                }
        }

        static void DrawFormatBits(bool[,] m, bool[,] fn, int mask, int size)
        {
            int data = (0 << 3) | mask;   // ECC level M = 00
            int rem = data;
            for (int i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >> 9) * 0x537);
            int bits = ((data << 10) | rem) ^ 0x5412;
            Func<int, bool> bit = i => ((bits >> i) & 1) != 0;
            for (int i = 0; i <= 5; i++) Set(m, fn, 8, i, bit(i));
            Set(m, fn, 8, 7, bit(6));
            Set(m, fn, 8, 8, bit(7));
            Set(m, fn, 7, 8, bit(8));
            for (int i = 9; i < 15; i++) Set(m, fn, 14 - i, 8, bit(i));
            for (int i = 0; i < 8; i++) Set(m, fn, size - 1 - i, 8, bit(i));
            for (int i = 8; i < 15; i++) Set(m, fn, 8, size - 15 + i, bit(i));
            Set(m, fn, 8, size - 8, true);
        }

        static void DrawCodewords(bool[,] m, bool[,] fn, byte[] data, int size)
        {
            int i = 0;
            for (int right = size - 1; right >= 1; right -= 2)
            {
                if (right == 6) right = 5;
                for (int vert = 0; vert < size; vert++)
                    for (int j = 0; j < 2; j++)
                    {
                        int x = right - j;
                        bool upward = ((right + 1) & 2) == 0;
                        int y = upward ? size - 1 - vert : vert;
                        if (!fn[y, x] && i < data.Length * 8)
                        {
                            m[y, x] = ((data[i >> 3] >> (7 - (i & 7))) & 1) != 0;
                            i++;
                        }
                    }
            }
        }

        static void ApplyMask(bool[,] m, bool[,] fn, int mask, int size)
        {
            for (int y = 0; y < size; y++)
                for (int x = 0; x < size; x++)
                {
                    if (fn[y, x]) continue;
                    bool inv;
                    switch (mask)
                    {
                        case 0: inv = (x + y) % 2 == 0; break;
                        case 1: inv = y % 2 == 0; break;
                        case 2: inv = x % 3 == 0; break;
                        case 3: inv = (x + y) % 3 == 0; break;
                        case 4: inv = (x / 3 + y / 2) % 2 == 0; break;
                        case 5: inv = x * y % 2 + x * y % 3 == 0; break;
                        case 6: inv = (x * y % 2 + x * y % 3) % 2 == 0; break;
                        default: inv = ((x + y) % 2 + x * y % 3) % 2 == 0; break;
                    }
                    if (inv) m[y, x] = !m[y, x];
                }
        }

        static bool G(bool[,] m, int pass, int a, int idx) => pass == 0 ? m[a, idx] : m[idx, a];

        static long Penalty(bool[,] m, int size)
        {
            long p = 0;
            for (int pass = 0; pass < 2; pass++)
                for (int a = 0; a < size; a++)
                {
                    int run = 1;
                    for (int b = 1; b < size; b++)
                    {
                        bool cur = pass == 0 ? m[a, b] : m[b, a], prev = pass == 0 ? m[a, b - 1] : m[b - 1, a];
                        if (cur == prev) { run++; if (run == 5) p += 3; else if (run > 5) p++; }
                        else run = 1;
                    }
                    for (int b = 0; b + 10 < size; b++)
                    {
                        Func<int, bool> Get = k => G(m, pass, a, b + k);
                        bool core = Get(0) && !Get(1) && Get(2) && Get(3) && Get(4) && !Get(5) && Get(6);
                        bool core2 = Get(4) && !Get(5) && Get(6) && Get(7) && Get(8) && !Get(9) && Get(10);
                        if (core && !Get(7) && !Get(8) && !Get(9) && !Get(10)) p += 40;
                        if (core2 && !Get(0) && !Get(1) && !Get(2) && !Get(3)) p += 40;
                    }
                }
            for (int y = 0; y + 1 < size; y++)
                for (int x = 0; x + 1 < size; x++)
                {
                    bool c = m[y, x];
                    if (c == m[y, x + 1] && c == m[y + 1, x] && c == m[y + 1, x + 1]) p += 3;
                }
            int dark = 0;
            foreach (bool v in m) if (v) dark++;
            int total = size * size;
            int k2 = (Math.Abs(dark * 20 - total * 10) + total - 1) / total - 1;
            p += Math.Max(0, k2) * 10;
            return p;
        }
    }
}
