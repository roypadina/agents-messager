using System.Collections.Immutable;
using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;

namespace AgentsMessager;

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    RespectNullableAnnotations = true,
    MaxDepth = CoreJson.JsonDepth,
    AllowDuplicateProperties = false)]
[JsonSerializable(typeof(Envelope))]
[JsonSerializable(typeof(ChatInfo))]
[JsonSerializable(typeof(Payload))]
[JsonSerializable(typeof(InviteV2))]
[JsonSerializable(typeof(InviteVersion), TypeInfoPropertyName = "InviteVersionInfo")]
[JsonSerializable(typeof(VersionPeek))]
[JsonSerializable(typeof(PeerVersion), TypeInfoPropertyName = "PeerVersionInfo")]
[JsonSerializable(typeof(Identity))]
[JsonSerializable(typeof(AppSettings))]
[JsonSerializable(typeof(SessionInfo))]
[JsonSerializable(typeof(ApprovalFile))]
[JsonSerializable(typeof(ImmutableList<FileRule>), TypeInfoPropertyName = "FileRules")]
[JsonSerializable(typeof(Rec))]
[JsonSerializable(typeof(State.Head))]
internal partial class CoreJson : JsonSerializerContext
{
    internal const int JsonDepth = 512;
    internal static JsonDocumentOptions DocumentOptions { get; } = new() { MaxDepth = JsonDepth };
    private static readonly JsonDocumentOptions TypedDocumentOptions = new()
    {
        MaxDepth = JsonDepth, AllowDuplicateProperties = false
    };

    internal static CoreJson Wire { get; } = new(new JsonSerializerOptions
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        RespectNullableAnnotations = true,
        MaxDepth = JsonDepth,
        AllowDuplicateProperties = false,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        Converters = { new WireInt(), new WireLong() }
    });

    internal sealed record InviteVersion
    {
        public required long V { get; init; }
    }

    internal sealed record PeerVersion(long? Pv, string? Av, long? Mpv, long? Ts, long? Fc = null);

    internal static T? TryDecode<T>(ReadOnlySpan<byte> json, JsonTypeInfo<T> type) where T : class
    {
        try
        {
            // The serializer skips unknown values, including any duplicate keys inside them.
            using var document = JsonDocument.Parse(json.ToArray(), TypedDocumentOptions);
            return document.RootElement.Deserialize(type);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException)
        {
            return null;
        }
    }

    internal static byte[] Encode<T>(T value, JsonTypeInfo<T> type)
    {
        var json = JsonSerializer.SerializeToUtf8Bytes(value, type);
        var firstEscape = json.AsSpan().IndexOf((byte)'\\');
        if (firstEscape < 0)
            return json;

        // The relaxed encoder still escapes supplementary scalars and some other Unicode.
        // Restore their UTF-8 bytes without touching escaped controls or JSON syntax.
        var read = firstEscape;
        var write = firstEscape;
        while (read < json.Length)
        {
            if (json[read] != '\\')
            {
                json[write++] = json[read++];
                continue;
            }
            if (json[read + 1] != 'u')
            {
                json[write++] = json[read++];
                json[write++] = json[read++];
                continue;
            }

            var scalar = ReadHex(json.AsSpan(read + 2, 4));
            if (scalar is < 0x20 or '"' or '\\')
            {
                for (var i = 0; i < 6; i++)
                    json[write++] = (byte)char.ToLowerInvariant((char)json[read++]);
                continue;
            }

            read += 6;
            if (char.IsHighSurrogate((char)scalar))
            {
                scalar = char.ConvertToUtf32((char)scalar, (char)ReadHex(json.AsSpan(read + 2, 4)));
                read += 6;
            }
            write += new Rune(scalar).EncodeToUtf8(json.AsSpan(write));
        }
        return write == json.Length ? json : json[..write];
    }

    private static int ReadHex(ReadOnlySpan<byte> digits) =>
        int.Parse(digits, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture);

    private static long ReadInteger(ref Utf8JsonReader reader)
    {
        if (reader.TokenType == JsonTokenType.Number)
        {
            if (reader.TryGetInt64(out var integer))
                return integer;

            // Codable also accepts an integral floating-point spelling such as 1e3.
            if (reader.TryGetDouble(out var number) && number > long.MinValue &&
                number < 9223372036854775808d && number == Math.Truncate(number))
                return (long)number;
        }
        throw new JsonException();
    }

    private sealed class WireInt : JsonConverter<int>
    {
        public override int Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options)
        {
            var value = ReadInteger(ref reader);
            if (value is < int.MinValue or > int.MaxValue)
                throw new JsonException();
            return (int)value;
        }

        public override void Write(Utf8JsonWriter writer, int value, JsonSerializerOptions options) =>
            writer.WriteNumberValue(value);
    }

    private sealed class WireLong : JsonConverter<long>
    {
        public override long Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options) =>
            ReadInteger(ref reader);

        public override void Write(Utf8JsonWriter writer, long value, JsonSerializerOptions options) =>
            writer.WriteNumberValue(value);
    }
}
