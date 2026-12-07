// CS 4390 Group 17, Windows presentation implementation of p2p/tracker.c,
// peer.c and protocol.h from GitHub commit 9c4eb4c. Range stops are exclusive.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace ClassDemo {
    static class Wire {
        public const int Chunk = 1024;
        public const int Timeout = 2500;
        public const string List = "<REQ LIST>\n";
        public const string ListEnd = "<REP LIST END>\n";
        public const string GetBegin = "<REP GET BEGIN>\n";
        public const string Invalid = "<GET invalid>\n";
        public static readonly Encoding Text = Encoding.ASCII;

        public static bool Name(string name) {
            return Regex.IsMatch(name, @"^[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,199}$") &&
                !name.EndsWith(".") && !Regex.IsMatch(name, @"^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)", RegexOptions.IgnoreCase);
        }

        public static string Md5(byte[] bytes) {
            using (var hash = MD5.Create()) return Hex(hash.ComputeHash(bytes));
        }

        public static string FileMd5(string path) {
            using (var hash = MD5.Create())
            using (var file = OpenData(path)) return Hex(hash.ComputeHash(file));
        }

        public static FileStream OpenData(string path) {
            return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        }

        static string Hex(byte[] digest) {
            return BitConverter.ToString(digest).Replace("-", "").ToLowerInvariant();
        }

        public static TcpClient Connect(string address, int port) {
            var client = new TcpClient(AddressFamily.InterNetwork);
            try {
                var result = client.BeginConnect(IPAddress.Parse(address), port, null, null);
                using (var wait = result.AsyncWaitHandle)
                    if (!wait.WaitOne(1000)) throw new IOException("Connection timed out.");
                client.EndConnect(result);
                Configure(client);
                return client;
            } catch {
                client.Close();
                throw;
            }
        }

        public static void Configure(TcpClient client) {
            client.NoDelay = true;
            client.ReceiveTimeout = Timeout;
            client.SendTimeout = Timeout;
        }

        public static void Write(Stream stream, string text) {
            byte[] bytes = Text.GetBytes(text);
            stream.Write(bytes, 0, bytes.Length);
        }

        public static string ReadLine(Stream stream) {
            var message = new StringBuilder();
            for (int count = 0; count < 4096; count++) {
                int ch = stream.ReadByte();
                if (ch < 0) return null;
                if (ch == '\n') return message.ToString().Trim(' ', '\r', '<', '>');
                message.Append((char)ch);
            }
            return null;
        }

        public static bool ReadExact(Stream input, byte[] buffer, int offset, int size) {
            for (int used = 0; used < size;) {
                int n = input.Read(buffer, offset + used, size - used);
                if (n == 0) return false;
                used += n;
            }
            return true;
        }

        public static string[] Fields(string message) {
            return message.Split(new[] {' '}, StringSplitOptions.RemoveEmptyEntries);
        }

        public static bool Ipv4(string text) {
            IPAddress address;
            return IPAddress.TryParse(text, out address) &&
                address.AddressFamily == AddressFamily.InterNetwork && address.ToString() == text;
        }

        public static void Listen(string ip, int port, Action<TcpClient> request) {
            var server = new TcpListener(IPAddress.Parse(ip), port);
            server.ExclusiveAddressUse = true;
            server.Start();
            var accept = new Thread(() => {
                for (;;) {
                    var client = server.AcceptTcpClient();
                    ThreadPool.QueueUserWorkItem(_ => {
                        using (client) {
                            try { Configure(client); request(client); }
                            catch (IOException) { }
                            catch (SocketException) { }
                        }
                    });
                }
            });
            accept.IsBackground = true;
            accept.Start();
        }
    }

    sealed class Source {
        public string Ip;
        public int Port;
        public long Start, End, Time;

        public static Source Parse(string line) {
            var fields = line.Split(':');
            int port;
            long start, end, time;
            if (fields.Length != 5 || !Wire.Ipv4(fields[0]) || !int.TryParse(fields[1], out port) ||
                port < 1 || port > 65535 || !long.TryParse(fields[2], out start) ||
                !long.TryParse(fields[3], out end) || !long.TryParse(fields[4], out time) ||
                start < 0 || end <= start) return null;
            return new Source { Ip = fields[0], Port = port, Start = start, End = end, Time = time };
        }

        public override string ToString() { return String.Format("{0}:{1}:{2}:{3}:{4}", Ip, Port, Start, End, Time); }
    }

    sealed class Track {
        public string Name, Md5, Description;
        public long Size;
        public readonly List<Source> Sources = new List<Source>();

        public static Track Parse(string text) {
            var track = new Track();
            foreach (string line in text.Split('\n')) {
                if (line.StartsWith("Filename: ")) track.Name = line.Substring(10).Trim();
                else if (line.StartsWith("Filesize: ")) long.TryParse(line.Substring(10), out track.Size);
                else if (line.StartsWith("Description: ")) track.Description = line.Substring(13).Trim();
                else if (line.StartsWith("MD5: ")) track.Md5 = line.Substring(5).Trim();
                else if (!line.StartsWith("#")) {
                    var source = Source.Parse(line);
                    if (source != null) track.Sources.Add(source);
                }
            }
            return track.Name != null && Wire.Name(track.Name) && track.Size > 0 &&
                Regex.IsMatch(track.Md5 ?? "", @"^[0-9a-fA-F]{32}$") ? track : null;
        }

        public string Render() {
            return String.Format("Filename: {0}\nFilesize: {1}\nDescription: {2}\nMD5: {3}\n#list of peers follows next\n",
                Name, Size, Description, Md5) + String.Concat(Sources.Select(source => source + "\n"));
        }
    }

    public sealed class Tracker {
        readonly object fileLock = new object();
        readonly string folder;
        readonly int deadSeconds;

        public Tracker(string root) {
            var config = File.ReadAllLines(Path.Combine(root, "sconfig"));
            folder = Path.Combine(root, config[1]);
            deadSeconds = int.Parse(config[2]);
            int port = int.Parse(config[0]);
            Directory.CreateDirectory(folder);
            Wire.Listen(config[3], port, HandleRequest);
            Console.WriteLine("Tracker ready on {0}:{1}", config[3], port);
        }

        static long Now() { return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds; }
        string PathForTrack(string name) { return Path.Combine(folder, name + ".track"); }

        void HandleRequest(TcpClient client) {
            var stream = client.GetStream();
            string line = Wire.ReadLine(stream);
            if (String.IsNullOrWhiteSpace(line)) return;
            var fields = Wire.Fields(line);
            string reply;
            lock (fileLock) {
                switch (fields[0].ToLowerInvariant()) {
                    case "req": reply = line.Equals("REQ LIST", StringComparison.OrdinalIgnoreCase) ? HandleList() : ""; break;
                    case "get": reply = fields.Length == 2 ? HandleGet(fields[1]) : ""; break;
                    case "createtracker": reply = HandleCreate(fields); break;
                    case "updatetracker": reply = HandleUpdate(fields); break;
                    default: reply = ""; break;
                }
            }
            Wire.Write(stream, reply);
        }

        string HandleList() {
            var tracks = Directory.GetFiles(folder, "*.track").OrderBy(path => path)
                .Select(path => Track.Parse(File.ReadAllText(path))).Where(track => track != null).ToList();
            var response = new StringBuilder().AppendFormat("<REP LIST {0}>\n", tracks.Count);
            for (int i = 0; i < tracks.Count; i++) {
                var item = tracks[i];
                response.AppendFormat("<{0} {1} {2} {3}>\n", i + 1, item.Name, item.Size, item.Md5);
            }
            return response.Append(Wire.ListEnd).ToString();
        }

        string HandleGet(string name) {
            if (name.EndsWith(".track", StringComparison.OrdinalIgnoreCase)) name = name.Substring(0, name.Length - 6);
            if (!Wire.Name(name) || !File.Exists(PathForTrack(name))) return Wire.GetBegin + "<REP GET END none>\n";
            byte[] file = File.ReadAllBytes(PathForTrack(name));
            return Wire.GetBegin + Wire.Text.GetString(file) + "<REP GET END " + Wire.Md5(file) + ">\n";
        }

        string HandleCreate(string[] field) {
            int port;
            long size;
            if (field.Length != 7 || !Wire.Name(field[1]) || !long.TryParse(field[2], out size) ||
                size <= 0 || !Regex.IsMatch(field[4], @"^[0-9a-fA-F]{32}$") ||
                !Wire.Ipv4(field[5]) || !int.TryParse(field[6], out port) || port < 1 || port > 65535)
                return "<createtracker fail>\n";
            string path = PathForTrack(field[1]);
            if (File.Exists(path)) return "<createtracker ferr>\n";
            var item = new Track { Name = field[1], Size = size, Description = field[3], Md5 = field[4] };
            item.Sources.Add(new Source { Ip = field[5], Port = port, End = size, Time = Now() });
            try { File.WriteAllText(path, item.Render(), Wire.Text); }
            catch (IOException) { return "<createtracker fail>\n"; }
            return "<createtracker succ>\n";
        }

        string HandleUpdate(string[] field) {
            string name = field.Length > 1 && Wire.Name(field[1]) ? field[1] : "?";
            string reply = "<updatetracker " + name + " ";
            int port;
            long start, end;
            if (name == "?" || field.Length != 6 || !long.TryParse(field[2], out start) ||
                !long.TryParse(field[3], out end) || start < 0 || end <= start || !Wire.Ipv4(field[4]) ||
                !int.TryParse(field[5], out port) || port < 1 || port > 65535) return reply + "fail>\n";
            string path = PathForTrack(name);
            if (!File.Exists(path)) return reply + "ferr>\n";
            var item = Track.Parse(File.ReadAllText(path));
            if (item == null || end > item.Size) return reply + "fail>\n";
            long now = Now();
            item.Sources.RemoveAll(source => now - source.Time > deadSeconds);
            Predicate<Source> samePeer = source => source.Ip == field[4] && source.Port == port;
            item.Sources.RemoveAll(source => samePeer(source) && start <= source.Start && end >= source.End);
            var existing = item.Sources.Find(source => samePeer(source) && source.Start <= start && source.End >= end);
            if (existing != null) existing.Time = now;
            else item.Sources.Add(new Source { Ip = field[4], Port = port, Start = start, End = end, Time = now });
            string pending = path + ".tmp";
            try {
                File.WriteAllText(pending, item.Render(), Wire.Text);
                File.Replace(pending, path, null);
                return reply + "succ>\n";
            } catch (IOException) {
                return reply + "fail>\n";
            } finally {
                if (File.Exists(pending)) File.Delete(pending);
            }
        }
    }

    public sealed class Peer {
        readonly int id, port, trackerPort, refreshMs, segmentBytes, batchMs, rotationBase;
        readonly string ip, trackerIp, shared, cache;
        readonly object filesLock = new object();
        readonly Dictionary<string, Track> files = new Dictionary<string, Track>();

        public Peer(string root, int id) {
            this.id = id;
            var client = File.ReadAllLines(Path.Combine(root, "clientThreadConfig.cfg"));
            var server = File.ReadAllLines(Path.Combine(root, "serverThreadConfig.cfg"));
            trackerPort = int.Parse(client[0]);
            trackerIp = client[1];
            refreshMs = int.Parse(client[2]) * 1000;
            segmentBytes = int.Parse(client[3]);
            batchMs = int.Parse(client[4]);
            rotationBase = int.Parse(client[5]);
            cache = Path.Combine(root, client[6]);
            port = int.Parse(server[0]);
            shared = Path.Combine(root, server[1]);
            if (segmentBytes < Wire.Chunk || refreshMs < 1 || batchMs < 0) throw new IOException("Invalid peer timing or segment settings.");
            Directory.CreateDirectory(shared);
            Directory.CreateDirectory(cache);
            using (var probe = Wire.Connect(trackerIp, trackerPort))
                ip = ((IPEndPoint)probe.Client.LocalEndPoint).Address.ToString();
            Wire.Listen(ip, port, Serve);
        }

        public void Run(string mode) {
            if (mode == "seed" || mode == "manual") RegisterSeeds(mode == "manual");
            var heartbeat = new Thread(() => {
                for (;;) {
                    Thread.Sleep(refreshMs);
                    Track[] snapshot;
                    lock (filesLock) snapshot = files.Values.ToArray();
                    foreach (var file in snapshot) AnnounceFile(file);
                }
            });
            heartbeat.IsBackground = true;
            heartbeat.Start();
            if (mode == "download") {
                Console.WriteLine("Peer{0}: LIST", id);
                string reply = Request(Wire.List);
                if (reply == null || !reply.EndsWith(Wire.ListEnd)) throw new IOException("Tracker did not return a valid LIST.");
                string[] lines = reply.Split('\n');
                var match = Regex.Match(lines[0], @"^<REP LIST ([1-9]\d*)>$");
                if (!match.Success || int.Parse(match.Groups[1].Value) != lines.Length - 3)
                    throw new IOException("LIST did not contain the advertised tracker files.");
                var downloads = new List<Track>();
                foreach (string line in lines.Skip(1).Take(lines.Length - 3)) {
                    var fields = Wire.Fields(line.Trim('<', '>'));
                    if (fields.Length != 4 || !Wire.Name(fields[1])) throw new IOException("Invalid file in LIST.");
                    downloads.Add(AddDownload(fields[1]));
                }
                Parallel.ForEach(downloads, file => Download(file, true));
            }
            if (mode == "manual") {
                Manual();
                return;
            }
            Thread.Sleep(System.Threading.Timeout.Infinite);
        }

        void Manual() {
            Console.WriteLine("Peer{0}: enter REQ LIST, GET filename.track, createtracker, updatetracker or quit.", id);
            for (;;) {
                Console.Write("Peer{0}> ", id);
                string line = Console.ReadLine();
                if (line == null || line.Equals("quit", StringComparison.OrdinalIgnoreCase)) break;
                line = line.Trim(' ', '<', '>');
                if (line.StartsWith("GET ", StringComparison.OrdinalIgnoreCase)) {
                    string name = line.Substring(4).Trim();
                    if (name.EndsWith(".track")) name = name.Substring(0, name.Length - 6);
                    if (!Wire.Name(name)) Console.WriteLine("Invalid name.");
                    else {
                        try { Download(AddDownload(name), false); }
                        catch (IOException e) { Console.WriteLine(e.Message); }
                    }
                } else {
                    Console.Write(Request("<" + line + ">\n") ?? "Tracker unavailable.\n");
                }
            }
            Console.WriteLine("Peer{0} terminated", id);
        }

        string Request(string message) {
            try {
                using (var connection = Wire.Connect(trackerIp, trackerPort)) {
                    var stream = connection.GetStream();
                    Wire.Write(stream, message);
                    using (var reader = new StreamReader(stream, Wire.Text)) {
                        var buffer = new char[4096];
                        var reply = new StringBuilder();
                        int read;
                        while ((read = reader.Read(buffer, 0, buffer.Length)) > 0) {
                            reply.Append(buffer, 0, read);
                            if (reply.Length > 262144) return null;
                        }
                        return reply.ToString();
                    }
                }
            } catch (IOException) { return null; }
              catch (SocketException) { return null; }
        }

        void RegisterSeeds(bool manual) {
            int registered = 0;
            foreach (string path in Directory.GetFiles(shared)) {
                string name = Path.GetFileName(path);
                long size = new FileInfo(path).Length;
                if (size <= 0 || !Wire.Name(name)) continue;
                string md5 = Wire.FileMd5(path);
                string request = String.Format("createtracker {0} {1} Shared_by_Peer{2} {3} {4} {5}",
                    name, size, id, md5, ip, port);
                string reply = Request("<" + request + ">\n");
                if (reply != "<createtracker succ>\n" && !(manual && reply == "<createtracker ferr>\n"))
                    throw new IOException("Seed registration failed for " + name + ".");
                if (reply == "<createtracker succ>\n") Console.WriteLine("Peer{0}: {1}", id, request);
                lock (filesLock) files[name] = new Track { Name = name, Size = size, Md5 = md5 };
                registered++;
            }
            if (registered == 0 && !manual) throw new IOException("The seed folder is empty.");
        }

        Track Refresh(string name, bool save) {
            string reply = Request("<GET " + name + ".track>\n");
            if (reply == null || !reply.StartsWith(Wire.GetBegin)) return null;
            int stop = reply.LastIndexOf("<REP GET END ", StringComparison.Ordinal);
            if (stop < Wire.GetBegin.Length) return null;
            string text = reply.Substring(Wire.GetBegin.Length, stop - Wire.GetBegin.Length);
            string checksum = reply.Substring(stop + 13).TrimEnd('>', '\r', '\n');
            if (!Wire.Md5(Wire.Text.GetBytes(text)).Equals(checksum, StringComparison.OrdinalIgnoreCase)) return null;
            var file = Track.Parse(text);
            if (file == null || file.Name != name || file.Size > 4096L * segmentBytes) return null;
            if (save) File.WriteAllText(Path.Combine(cache, name + ".track"), text, Wire.Text);
            return file;
        }

        Track AddDownload(string name) {
            Console.WriteLine("Peer{0}: GET {1}.track", id, name);
            var file = Refresh(name, true);
            if (file == null) throw new IOException("Could not verify tracker metadata for " + name + ".");
            lock (filesLock) files[name] = file;
            return file;
        }

        string Complete(Track file) { return Path.Combine(shared, file.Name); }
        string Segment(Track file, int index) {
            return Path.Combine(cache, String.Format("{0}.{1}.{2:D4}.seg", file.Name, file.Md5, index));
        }
        long Start(int index) { return (long)index * segmentBytes; }
        long End(Track file, int index) { return Math.Min(file.Size, Start(index + 1)); }
        int Count(Track file) { return (int)((file.Size - 1) / segmentBytes + 1); }
        bool HasSegment(Track file, int index) {
            var info = new FileInfo(Segment(file, index));
            return info.Exists && info.Length == End(file, index) - Start(index);
        }

        void Announce(string name, long start, long end) {
            Request(String.Format("<updatetracker {0} {1} {2} {3} {4}>\n", name, start, end, ip, port));
        }

        void AnnounceFile(Track file) {
            if (File.Exists(Complete(file))) {
                Announce(file.Name, 0, file.Size);
                return;
            }
            int count = Count(file);
            for (int index = 0; index < count;) {
                if (!HasSegment(file, index)) { index++; continue; }
                int first = index++;
                while (index < count && HasSegment(file, index)) index++;
                Announce(file.Name, Start(first), End(file, index - 1));
            }
        }

        void Serve(TcpClient client) {
            var stream = client.GetStream();
            var buffer = new byte[Wire.Chunk];
            while (true) {
                string message = Wire.ReadLine(stream);
                if (message == null) return;
                var field = Wire.Fields(message);
                long start, end;
                if (field.Length != 4 || field[0] != "GET" || !Wire.Name(field[1]) ||
                    !long.TryParse(field[2], out start) || !long.TryParse(field[3], out end) ||
                    start < 0 || end <= start || end - start > Wire.Chunk) {
                    Wire.Write(stream, Wire.Invalid);
                    return;
                }
                if (!ReadRange(field[1], start, end, buffer)) return;
                stream.Write(buffer, 0, (int)(end - start));
            }
        }

        static bool ReadAt(string path, long start, byte[] buffer, int offset, int length) {
            try {
                using (var file = Wire.OpenData(path)) {
                    file.Position = start;
                    return Wire.ReadExact(file, buffer, offset, length);
                }
            } catch (IOException) { return false; }
        }

        bool ReadRange(string name, long start, long end, byte[] buffer) {
            string complete = Path.Combine(shared, name);
            if (ReadAt(complete, start, buffer, 0, (int)(end - start))) return true;
            Track file;
            lock (filesLock) files.TryGetValue(name, out file);
            if (file == null || end > file.Size) return false;
            for (long offset = start; offset < end;) {
                int index = (int)(offset / segmentBytes);
                int count = (int)(Math.Min(End(file, index), end) - offset);
                if (!ReadAt(Segment(file, index), offset - Start(index), buffer, (int)(offset - start), count))
                    return ReadAt(complete, start, buffer, 0, (int)(end - start));
                offset += count;
            }
            return true;
        }

        bool Transfer(Track file, int index, Source source) {
            string final = Segment(file, index);
            string pending = final + ".tmp";
            try {
                using (var connection = Wire.Connect(source.Ip, source.Port))
                using (var output = File.Create(pending)) {
                    var buffer = new byte[Wire.Chunk];
                    var stream = connection.GetStream();
                    long end = End(file, index);
                    for (long offset = Start(index); offset < end;) {
                        int count = (int)Math.Min(Wire.Chunk, end - offset);
                        Wire.Write(stream, String.Format("<GET {0} {1} {2}>\n", file.Name, offset, offset + count));
                        if (!Wire.ReadExact(stream, buffer, 0, count)) return false;
                        output.Write(buffer, 0, count);
                        offset += count;
                    }
                }
                if (File.Exists(final)) File.Replace(pending, final, null);
                else File.Move(pending, final);
                return true;
            } catch (IOException) { return false; }
              catch (SocketException) { return false; }
            finally { if (File.Exists(pending)) File.Delete(pending); }
        }

        void Fetch(Track file, int index) {
            long start = Start(index), end = End(file, index);
            while (!HasSegment(file, index)) {
                var fresh = Refresh(file.Name, false);
                if (fresh != null && fresh.Size == file.Size && fresh.Md5 == file.Md5) {
                    var choices = fresh.Sources.Where(source => source.Start <= start && source.End >= end &&
                        (source.Port != port || source.Ip != ip)).ToArray();
                    // For equal timestamps, offset each worker's preference to distribute its requests.
                    int rotate = choices.Length == 0 ? 0 : (id + index) % choices.Length;
                    foreach (var source in choices.Skip(rotate).Concat(choices.Take(rotate)).OrderByDescending(source => source.Time)) {
                        if (!Transfer(file, index, source)) continue;
                        Console.WriteLine("Peer{0} downloading {1} to {2} bytes of {3} from {4} {5}",
                            id, start, end, file.Name, source.Ip, source.Port);
                        Announce(file.Name, start, end);
                        return;
                    }
                }
                Thread.Sleep(400);
            }
        }

        void Download(Track file, bool demo) {
            string final = Complete(file);
            string metadata = Path.Combine(cache, file.Name + ".track");
            if (File.Exists(final) && Wire.FileMd5(final).Equals(file.Md5, StringComparison.OrdinalIgnoreCase)) {
                File.Delete(metadata);
                Announce(file.Name, 0, file.Size);
                return;
            }
            const int workers = 2;
            int count = Count(file);
            // Peers walk sequentially from different offsets so the swarm covers the file early.
            int start = demo ? ((id - rotationBase) * workers % count + count) % count : 0;
            var timer = Stopwatch.StartNew();
            for (int next = 0; next < count; next += workers) {
                if (demo && count > workers) {
                    long remaining = ((long)(next / workers) + 1) * batchMs - timer.ElapsedMilliseconds;
                    if (remaining > 0) Thread.Sleep((int)remaining);
                }
                int begin = next, end = Math.Min(count, begin + workers);
                Parallel.For(begin, end, i => Fetch(file, (start + i) % count));
            }

            string pending = Path.Combine(cache, file.Name + ".assembling");
            using (var output = File.Create(pending))
                for (int i = 0; i < count; i++)
                    using (var input = Wire.OpenData(Segment(file, i))) input.CopyTo(output);
            if (!Wire.FileMd5(pending).Equals(file.Md5, StringComparison.OrdinalIgnoreCase))
                throw new IOException("File checksum failed for " + file.Name + ".");
            if (File.Exists(final)) File.Replace(pending, final, null);
            else File.Move(pending, final);
            for (int i = 0; i < count; i++) File.Delete(Segment(file, i));
            File.Delete(metadata);
            Announce(file.Name, 0, file.Size);
            if (!demo) Console.WriteLine("Peer{0}: {1} download complete (MD5 verified)", id, file.Name);
        }
    }
}
