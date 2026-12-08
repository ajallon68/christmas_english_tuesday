$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Web.Extensions

$serverSource = @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace ChristmasEnglishQuiz
{
    public sealed class LocalQuizServer
    {
        private const int FirstPort = 8000;
        private const int LastPort = 8010;
        private const int QuestionDurationMs = 20000;
        private static readonly int[] CorrectAnswers = { 2, 0, 1, 3, 0, 1, 0, 1, 1, 2, 1, 1, 0, 0, 0 };
        private readonly string _root;
        private readonly object _roomsLock = new object();
        private readonly Dictionary<string, Room> _rooms = new Dictionary<string, Room>(StringComparer.Ordinal);
        private readonly JavaScriptSerializer _serializer = new JavaScriptSerializer { MaxJsonLength = 16384 };
        private TcpListener _listener;
        private Thread _acceptThread;
        private volatile bool _running;

        public int Port { get; private set; }

        private sealed class Player
        {
            public string Name;
            public int Score;
        }

        private sealed class Answer
        {
            public int Choice;
        }

        private sealed class Room
        {
            public string Code;
            public string HostToken;
            public string Status = "lobby";
            public int QuestionIndex = -1;
            public long QuestionStartedAt;
            public readonly Dictionary<string, Player> Players = new Dictionary<string, Player>(StringComparer.Ordinal);
            public readonly Dictionary<string, Answer>[] Answers = CreateAnswerSets();

            private static Dictionary<string, Answer>[] CreateAnswerSets()
            {
                var result = new Dictionary<string, Answer>[CorrectAnswers.Length];
                for (int i = 0; i < result.Length; i++)
                {
                    result[i] = new Dictionary<string, Answer>(StringComparer.Ordinal);
                }
                return result;
            }
        }

        private sealed class ApiException : Exception
        {
            public int StatusCode { get; private set; }

            public ApiException(int statusCode, string message) : base(message)
            {
                StatusCode = statusCode;
            }
        }

        public LocalQuizServer(string root)
        {
            _root = Path.GetFullPath(root);
        }

        public void Start()
        {
            SocketException lastError = null;
            for (int port = FirstPort; port <= LastPort; port++)
            {
                var candidate = new TcpListener(IPAddress.Any, port);
                try
                {
                    candidate.Start();
                    _listener = candidate;
                    Port = port;
                    break;
                }
                catch (SocketException exception)
                {
                    candidate.Stop();
                    lastError = exception;
                }
            }
            if (_listener == null)
            {
                throw new InvalidOperationException("Ports 8000 through 8010 are unavailable.", lastError);
            }
            _running = true;
            _acceptThread = new Thread(AcceptLoop) { IsBackground = true };
            _acceptThread.Start();
        }

        public void Stop()
        {
            _running = false;
            if (_listener != null)
            {
                _listener.Stop();
            }
        }

        private void AcceptLoop()
        {
            while (_running)
            {
                try
                {
                    TcpClient client = _listener.AcceptTcpClient();
                    ThreadPool.QueueUserWorkItem(state => HandleClient((TcpClient)state), client);
                }
                catch (SocketException)
                {
                    if (_running) Console.Error.WriteLine("The local server stopped accepting connections.");
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
            }
        }

        private void HandleClient(TcpClient client)
        {
            using (client)
            using (NetworkStream stream = client.GetStream())
            {
                try
                {
                    string[] request = ReadRequest(stream);
                    if (request == null) return;
                    string[] requestLine = request[0].Split(' ');
                    if (requestLine.Length < 2)
                    {
                        WriteJson(stream, 400, Error("Invalid HTTP request."));
                        return;
                    }

                    var uri = new Uri("http://localhost" + requestLine[1]);
                    string[] segments = uri.AbsolutePath.Trim('/').Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
                    if (segments.Length > 0 && segments[0] == "api")
                    {
                        HandleApi(stream, requestLine[0], uri, segments, request[1]);
                    }
                    else
                    {
                        ServeFile(stream, uri.AbsolutePath);
                    }
                }
                catch (ApiException exception)
                {
                    TryWriteError(stream, exception.StatusCode, exception.Message);
                }
                catch (Exception exception)
                {
                    Console.Error.WriteLine(exception);
                    TryWriteError(stream, 500, "The local quiz server encountered an error.");
                }
            }
        }

        private static string[] ReadRequest(NetworkStream stream)
        {
            using (var headerBytes = new MemoryStream())
            {
                int matched = 0;
                while (headerBytes.Length < 32768)
                {
                    int next = stream.ReadByte();
                    if (next < 0) return null;
                    headerBytes.WriteByte((byte)next);
                    if ((matched == 0 && next == 13) || (matched == 2 && next == 13))
                    {
                        matched++;
                    }
                    else if ((matched == 1 && next == 10) || (matched == 3 && next == 10))
                    {
                        matched++;
                        if (matched == 4) break;
                    }
                    else
                    {
                        matched = next == 13 ? 1 : 0;
                    }
                }

                if (matched != 4) throw new ApiException(400, "Invalid or oversized request headers.");
                string headerText = Encoding.ASCII.GetString(headerBytes.ToArray());
                string[] lines = headerText.Split(new[] { "\r\n" }, StringSplitOptions.None);
                int contentLength = 0;
                foreach (string line in lines.Skip(1))
                {
                    int separator = line.IndexOf(':');
                    if (separator > 0 && line.Substring(0, separator).Trim().Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
                    {
                        int.TryParse(line.Substring(separator + 1).Trim(), out contentLength);
                    }
                }

                if (contentLength < 0 || contentLength > 16384) throw new ApiException(413, "Request body is too large.");
                byte[] body = new byte[contentLength];
                int offset = 0;
                while (offset < body.Length)
                {
                    int read = stream.Read(body, offset, body.Length - offset);
                    if (read <= 0) throw new ApiException(400, "Incomplete request body.");
                    offset += read;
                }

                return new[] { lines[0], Encoding.UTF8.GetString(body) };
            }
        }

        private void HandleApi(NetworkStream stream, string method, Uri uri, string[] segments, string body)
        {
            if (segments.Length == 2 && segments[1] == "rooms" && method == "POST")
            {
                WriteJson(stream, 200, CreateRoom());
                return;
            }
            if (segments.Length < 3 || segments[1] != "rooms")
            {
                throw new ApiException(404, "API route not found.");
            }

            string code = segments[2];
            if (segments.Length == 3 && method == "GET")
            {
                string viewer = QueryValue(uri.Query, "viewer");
                WriteJson(stream, 200, GetRoom(code, viewer));
                return;
            }
            if (segments.Length != 4 || method != "POST")
            {
                throw new ApiException(404, "API route not found.");
            }

            Dictionary<string, object> data = ParseJson(body);
            string action = segments[3];
            if (action == "join")
            {
                WriteJson(stream, 200, JoinRoom(code, data));
            }
            else if (action == "answer")
            {
                SubmitAnswer(code, data);
                WriteJson(stream, 200, new Dictionary<string, object> { { "ok", true } });
            }
            else if (action == "start")
            {
                HostAction(code, data, "start");
                WriteJson(stream, 200, new Dictionary<string, object> { { "ok", true } });
            }
            else if (action == "end")
            {
                HostAction(code, data, "end");
                WriteJson(stream, 200, new Dictionary<string, object> { { "ok", true } });
            }
            else if (action == "next")
            {
                HostAction(code, data, "next");
                WriteJson(stream, 200, new Dictionary<string, object> { { "ok", true } });
            }
            else
            {
                throw new ApiException(404, "API route not found.");
            }
        }

        private Dictionary<string, object> CreateRoom()
        {
            lock (_roomsLock)
            {
                if (_rooms.Count >= 500) throw new ApiException(503, "The local server is full. Restart it to clear old rooms.");
                for (int attempt = 0; attempt < 30; attempt++)
                {
                    string code = NewPin();
                    if (_rooms.ContainsKey(code)) continue;
                    string token = Guid.NewGuid().ToString("N") + Guid.NewGuid().ToString("N");
                    _rooms.Add(code, new Room { Code = code, HostToken = token });
                    return new Dictionary<string, object> { { "code", code }, { "hostToken", token } };
                }
            }
            throw new ApiException(503, "Could not create a unique PIN. Please try again.");
        }

        private Dictionary<string, object> JoinRoom(string code, Dictionary<string, object> data)
        {
            string name = Value(data, "name").Trim();
            if (name.Length > 24) name = name.Substring(0, 24);
            if (String.IsNullOrWhiteSpace(name)) throw new ApiException(400, "Enter your name.");
            lock (_roomsLock)
            {
                Room room = FindRoom(code);
                UpdateTimeout(room);
                if (room.Status != "lobby") throw new ApiException(409, "This quiz has already started.");
                if (room.Players.Count >= 100) throw new ApiException(409, "This room is full (100 players).");
                if (room.Players.Values.Any(player => player.Name.Equals(name, StringComparison.OrdinalIgnoreCase)))
                {
                    throw new ApiException(409, "That name is already in use. Choose another one.");
                }
                string playerId = Guid.NewGuid().ToString("N") + Guid.NewGuid().ToString("N");
                room.Players.Add(playerId, new Player { Name = name });
                return new Dictionary<string, object> { { "playerId", playerId }, { "name", name } };
            }
        }

        private object GetRoom(string code, string viewer)
        {
            lock (_roomsLock)
            {
                Room room = FindRoom(code);
                UpdateTimeout(room);
                var players = room.Players.Values
                    .OrderByDescending(player => player.Score)
                    .ThenBy(player => player.Name, StringComparer.OrdinalIgnoreCase)
                    .Select(player => (object)new Dictionary<string, object>
                    {
                        { "name", player.Name },
                        { "score", player.Score }
                    })
                    .ToArray();

                Answer answer = null;
                int answerCount = room.QuestionIndex >= 0 ? room.Answers[room.QuestionIndex].Count : 0;
                if (!String.IsNullOrEmpty(viewer) && room.QuestionIndex >= 0)
                {
                    room.Answers[room.QuestionIndex].TryGetValue(viewer, out answer);
                }

                var result = new Dictionary<string, object>
                {
                    { "status", room.Status },
                    { "questionIndex", room.QuestionIndex },
                    { "questionStartedAt", room.QuestionStartedAt },
                    { "serverNow", UtcNowMilliseconds() },
                    { "players", players },
                    { "playerCount", room.Players.Count },
                    { "answerCount", answerCount },
                    { "hasAnswered", answer != null },
                    { "selectedChoice", answer == null ? -1 : answer.Choice }
                };
                if (room.Status == "results" || room.Status == "finished")
                {
                    result.Add("correctAnswer", CorrectAnswers[room.QuestionIndex]);
                }
                return result;
            }
        }

        private void SubmitAnswer(string code, Dictionary<string, object> data)
        {
            string playerId = Value(data, "playerId");
            int questionIndex = IntegerValue(data, "questionIndex");
            int choice = IntegerValue(data, "choice");
            lock (_roomsLock)
            {
                Room room = FindRoom(code);
                UpdateTimeout(room);
                if (room.Status != "question" || room.QuestionIndex != questionIndex)
                {
                    throw new ApiException(409, "This question is no longer accepting answers.");
                }
                if (!room.Players.ContainsKey(playerId)) throw new ApiException(403, "Player session was not found.");
                if (choice < 0 || choice > 3) throw new ApiException(400, "Choose one of the four answers.");
                if (room.Answers[questionIndex].ContainsKey(playerId))
                {
                    throw new ApiException(409, "Your answer has already been submitted.");
                }

                int points = 0;
                if (choice == CorrectAnswers[questionIndex])
                {
                    double elapsed = Math.Max(0, Math.Min(QuestionDurationMs, UtcNowMilliseconds() - room.QuestionStartedAt));
                    points = 1000 + (int)Math.Round(1000 * (1 - elapsed / QuestionDurationMs));
                    room.Players[playerId].Score += points;
                }
                room.Answers[questionIndex].Add(playerId, new Answer { Choice = choice });
            }
        }

        private void HostAction(string code, Dictionary<string, object> data, string action)
        {
            string token = Value(data, "hostToken");
            lock (_roomsLock)
            {
                Room room = FindRoom(code);
                UpdateTimeout(room);
                if (!String.Equals(room.HostToken, token, StringComparison.Ordinal))
                {
                    throw new ApiException(403, "Host session was not found.");
                }
                if (action == "start")
                {
                    if (room.Status != "lobby") throw new ApiException(409, "The quiz has already started.");
                    if (room.Players.Count == 0) throw new ApiException(409, "Wait for at least one player to join.");
                    BeginQuestion(room, 0);
                }
                else if (action == "end")
                {
                    if (room.Status != "question") throw new ApiException(409, "There is no active question to end.");
                    room.Status = "results";
                }
                else if (action == "next")
                {
                    if (room.Status != "results") throw new ApiException(409, "Wait for the current question to finish.");
                    int nextQuestion = room.QuestionIndex + 1;
                    if (nextQuestion >= CorrectAnswers.Length)
                    {
                        room.Status = "finished";
                    }
                    else
                    {
                        BeginQuestion(room, nextQuestion);
                    }
                }
            }
        }

        private static void BeginQuestion(Room room, int questionIndex)
        {
            room.QuestionIndex = questionIndex;
            room.QuestionStartedAt = UtcNowMilliseconds();
            room.Status = "question";
        }

        private static void UpdateTimeout(Room room)
        {
            if (room.Status == "question" && UtcNowMilliseconds() >= room.QuestionStartedAt + QuestionDurationMs)
            {
                room.Status = "results";
            }
        }

        private Room FindRoom(string code)
        {
            Room room;
            if (!_rooms.TryGetValue(code, out room)) throw new ApiException(404, "Game PIN not found.");
            return room;
        }

        private void ServeFile(NetworkStream stream, string path)
        {
            string fileName = path == "/" ? "index.html" : Uri.UnescapeDataString(path.TrimStart('/'));
            if (fileName != "index.html" && fileName != "quiz.html")
            {
                WriteJson(stream, 404, Error("Page not found."));
                return;
            }

            string fullPath = Path.Combine(_root, fileName);
            if (!File.Exists(fullPath))
            {
                WriteJson(stream, 404, Error("Page not found."));
                return;
            }
            WriteResponse(stream, 200, "text/html; charset=utf-8", File.ReadAllBytes(fullPath));
        }

        private Dictionary<string, object> ParseJson(string body)
        {
            if (String.IsNullOrWhiteSpace(body)) return new Dictionary<string, object>();
            try
            {
                return _serializer.Deserialize<Dictionary<string, object>>(body)
                    ?? new Dictionary<string, object>();
            }
            catch (Exception)
            {
                throw new ApiException(400, "Invalid JSON request.");
            }
        }

        private static string Value(Dictionary<string, object> data, string key)
        {
            object value;
            return data.TryGetValue(key, out value) && value != null
                ? Convert.ToString(value, CultureInfo.InvariantCulture)
                : "";
        }

        private static int IntegerValue(Dictionary<string, object> data, string key)
        {
            int value;
            return Int32.TryParse(Value(data, key), NumberStyles.Integer, CultureInfo.InvariantCulture, out value)
                ? value
                : -1;
        }

        private static string QueryValue(string query, string key)
        {
            foreach (string pair in query.TrimStart('?').Split('&'))
            {
                string[] parts = pair.Split(new[] { '=' }, 2);
                if (parts.Length == 2 && Uri.UnescapeDataString(parts[0]).Equals(key, StringComparison.Ordinal))
                {
                    return Uri.UnescapeDataString(parts[1].Replace("+", " "));
                }
            }
            return "";
        }

        private static Dictionary<string, object> Error(string message)
        {
            return new Dictionary<string, object> { { "error", message } };
        }

        private void WriteJson(NetworkStream stream, int statusCode, object value)
        {
            WriteResponse(stream, statusCode, "application/json; charset=utf-8",
                Encoding.UTF8.GetBytes(_serializer.Serialize(value)));
        }

        private void TryWriteError(NetworkStream stream, int statusCode, string message)
        {
            try
            {
                WriteJson(stream, statusCode, Error(message));
            }
            catch (IOException exception)
            {
                Console.Error.WriteLine("Could not send an error response: " + exception.Message);
            }
        }

        private static void WriteResponse(NetworkStream stream, int statusCode, string contentType, byte[] body)
        {
            string reason = statusCode >= 200 && statusCode < 300 ? "OK"
                : statusCode == 400 ? "Bad Request"
                : statusCode == 403 ? "Forbidden"
                : statusCode == 404 ? "Not Found"
                : statusCode == 409 ? "Conflict"
                : statusCode == 413 ? "Payload Too Large"
                : statusCode == 503 ? "Service Unavailable"
                : "Internal Server Error";
            string headers = "HTTP/1.1 " + statusCode + " " + reason + "\r\n"
                + "Content-Type: " + contentType + "\r\n"
                + "Content-Length: " + body.Length + "\r\n"
                + "Connection: close\r\n"
                + "Cache-Control: no-store\r\n\r\n";
            byte[] headerBytes = Encoding.ASCII.GetBytes(headers);
            stream.Write(headerBytes, 0, headerBytes.Length);
            stream.Write(body, 0, body.Length);
            stream.Flush();
        }

        private static long UtcNowMilliseconds()
        {
            return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalMilliseconds;
        }

        private static string NewPin()
        {
            byte[] bytes = new byte[4];
            using (RandomNumberGenerator random = RandomNumberGenerator.Create()) random.GetBytes(bytes);
            int value = BitConverter.ToInt32(bytes, 0) & Int32.MaxValue;
            return (100000 + value % 900000).ToString(CultureInfo.InvariantCulture);
        }
    }
}
'@

$serializerAssembly = [System.Web.Script.Serialization.JavaScriptSerializer].Assembly.Location
Add-Type -TypeDefinition $serverSource -ReferencedAssemblies $serializerAssembly

$server = [ChristmasEnglishQuiz.LocalQuizServer]::new($PSScriptRoot)
$server.Start()

$lanAddress = "Find your computer's Wi-Fi IPv4 address"
$udp = New-Object System.Net.Sockets.UdpClient
try {
    $udp.Connect("192.0.2.1", 80)
    $lanAddress = $udp.Client.LocalEndPoint.Address.ToString()
} catch {
    Write-Host "Could not detect the local network address automatically."
} finally {
    $udp.Dispose()
}

Write-Host ""
Write-Host "Quiz server is running."
Write-Host "Host:   http://localhost:$($server.Port)/quiz.html"
Write-Host "Players on the same Wi-Fi: http://${lanAddress}:$($server.Port)/quiz.html"
Write-Host "Keep this window open until the game ends. Press Ctrl+C to stop the server."
Write-Host ""

Start-Process "http://localhost:$($server.Port)/quiz.html"

try {
    while ($true) {
        Start-Sleep -Seconds 1
    }
} finally {
    $server.Stop()
}
