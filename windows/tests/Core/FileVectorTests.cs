using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace AgentsMessager.Tests;

/// <summary>vectors/files.json, written by the Swift tests: names, kinds, secrets, places and sealed pieces of files.</summary>
public sealed partial class VectorTests
{
    [Fact]
    public void FileNames() => Each("files.json", "names", e =>
    {
        var name = FileName.Clean(Str(e, "in"));
        Assert.Equal(Str(e, "out"), name);
        Assert.Equal(name, FileName.Clean(name));
        Assert.Equal(Str(e, "second"), FileName.Numbered(name, 2));
    });

    [Fact]
    public void FileEndings()
    {
        Each("files.json", "endings", e =>
        {
            var kind = Enum.Parse<FileKind>(Str(e, "name"), ignoreCase: true);
            Assert.Equal(e["endings"]!.AsArray().Select(x => x!.GetValue<string>()), FileKinds.Endings.Single(x => x.Kind == kind).Endings);
            Assert.Equal((Bool(e, "runs"), Bool(e, "unusual")), (kind.Runs(), kind.Unusual()));
            Assert.Equal(Str(e, "name"), kind.Word());
        });
        Assert.Equal(Group("files.json", "endings").Count(), FileKinds.Endings.Length);
    }

    [Fact]
    public void FileKindsByBytes() => Each("files.json", "kinds", e =>
    {
        var (kind, lies) = AgentsMessager.FileKinds.Of(Str(e, "file"), Hex(e, "head"));
        Assert.Equal((Str(e, "kind"), Bool(e, "lies"), Bool(e, "preview")), (kind.Word(), lies, AgentsMessager.FileKinds.Previews(Hex(e, "head"))));
    });

    [Fact]
    public void FileSecretsFound() => Each("files.json", "secrets", e =>
        Assert.Equal(Opt(e, "found"), FileSecrets.Look(Str(e, "path"), Hex(e, "content"))?.ToString().ToLowerInvariant()));

    [Fact]
    public void FilePlacesFound() => Each("files.json", "places", e =>
        Assert.Equal(Str(e, "place"), FilePlaces.Of(Str(e, "path"), Str(e, "folder"), Str(e, "home")).ToString().ToLowerInvariant()));

    [Fact]
    public void FileSizes() => Each("files.json", "sizes", e =>
        Assert.Equal((Int(e, "pieces"), (long)Int(e, "sealed")), (FileSeal.Pieces(Int(e, "size")), FileSeal.SealedBytes(Int(e, "size")))));

    [Fact]
    public void FileSealed() => Each("files.json", "sealed", e =>
    {
        var (key, box, from, id, n, size) = (Hex(e, "key"), Str(e, "box"), Str(e, "from"), Str(e, "id"), Int(e, "n"), Int(e, "size"));
        var plain = Enumerable.Range(0, Int(e, "plain_bytes")).Select(i => unchecked((byte)(i * 31 + n))).ToArray();
        var c = FileSeal.Seal(plain, key, box, from, id, n, FileSeal.Pieces(size));
        Assert.Equal(Int(e, "sealed_bytes"), c.Length);
        Assert.Equal(Str(e, "sealed_sha256"), HexOf(SHA256.HashData(c)));
        Assert.Equal(plain, FileSeal.Open(c, key, box, from, id, n, size));
        foreach (var bad in new Func<byte[]>[]
        {
            () => FileSeal.Open(c, key, box, from, id, n + 1, size), () => FileSeal.Open(c, key, box, from, id, n, size + FileSeal.Piece), () => FileSeal.Open(c, key, box + "x", from, id, n, size),
            () => FileSeal.Open(c, key, box, from + "x", id, n, size), () => FileSeal.Open(c, key, box, from, id + "x", n, size), () => FileSeal.Open(c.AsSpan(1), key, box, from, id, n, size),
            () => FileSeal.Open(c, key[1..], box, from, id, n, size), () => FileSeal.Seal(plain.AsSpan(1), key, box, from, id, n, n + 2), () => FileSeal.Seal([], key, box, from, id, n, n + 1)
        })
            Assert.Throws<AMError>(() => { bad(); });
    });
}
