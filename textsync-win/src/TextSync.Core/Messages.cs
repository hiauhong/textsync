using System.Text.Json.Serialization;

namespace TextSync.Core
{
    public class DeviceInfo
    {
        [JsonPropertyName("identifier")]
        public string Identifier { get; set; } = string.Empty;

        [JsonPropertyName("name")]
        public string Name { get; set; } = string.Empty;

        [JsonPropertyName("model")]
        public string Model { get; set; } = string.Empty;

        [JsonPropertyName("platform")]
        public string Platform { get; set; } = string.Empty;

        [JsonPropertyName("version")]
        public string Version { get; set; } = string.Empty;
    }

    public class ClientMessage
    {
        [JsonPropertyName("type")]
        public string Type { get; set; } = string.Empty;

        [JsonPropertyName("deviceInfo")]
        public DeviceInfo? DeviceInfo { get; set; }

        [JsonPropertyName("text")]
        public string? Text { get; set; }
    }

    public class ServerMessage
    {
        [JsonPropertyName("type")]
        public string Type { get; set; } = string.Empty;

        [JsonPropertyName("serverName")]
        public string? ServerName { get; set; }

        [JsonPropertyName("message")]
        public string? Message { get; set; }

        public static ServerMessage Hello(string name) => new() { Type = "hello", ServerName = name };
        public static ServerMessage Ack() => new() { Type = "ack" };
        public static ServerMessage Error(string msg) => new() { Type = "error", Message = msg };
    }
}
