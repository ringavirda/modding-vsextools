using System.IO;
using System.Linq;
using System.Text;
using Newtonsoft.Json.Linq;
using Xunit;

namespace ExpandedLib.Assets.Tests;

public class AssetWriterTests {
  private static string Scratch(byte[] bytes) {
    string path = Path.Combine(
      Path.GetTempPath(),
      "exlib-writer-" + Path.GetRandomFileName()
    );
    File.WriteAllBytes(path, bytes);
    return path;
  }

  // Mutation: Write serialises the document's tree with indentation instead of its text.
  [Fact]
  public void WritingAnUntouchedDocumentIsByteEqualIncludingBomAndCrLf() {
    byte[] original =
    [
      0xEF,
      0xBB,
      0xBF,
      .. Encoding.UTF8.GetBytes(
        "{\r\n\t// c\r\n\tcode:'x',  \"n\" : [1,2,],\r\n}\r\n"
      ),
    ];
    string path = Scratch(original);
    try {
      var file = AssetWriter.Read(path);
      AssetWriter.Write(file, file.Document);
      Assert.Equal(original, File.ReadAllBytes(path));
    } finally {
      File.Delete(path);
    }
  }

  // Mutation: the hash comparison in Write is skipped (|| false && ...).
  [Fact]
  public void RefusesToWriteAFileChangedSinceRead() {
    string path = Scratch(Encoding.UTF8.GetBytes("""{ "a": 1 }"""));
    try {
      var file = AssetWriter.Read(path);
      File.WriteAllText(path, """{ "a": 2 }""");
      Assert.Throws<AssetChangedException>(() =>
        AssetWriter.Write(file, file.Document.SetValue("/a", new JValue(3)))
      );
      Assert.Equal("""{ "a": 2 }""", File.ReadAllText(path));
    } finally {
      File.Delete(path);
    }
  }

  // Mutation: the File.Exists check in Write is replaced by false.
  [Fact]
  public void RefusesToWriteAFileThatIsGone() {
    string path = Scratch(Encoding.UTF8.GetBytes("{}"));
    var file = AssetWriter.Read(path);
    File.Delete(path);
    Assert.Throws<AssetChangedException>(() =>
      AssetWriter.Write(file, file.Document)
    );
    Assert.False(File.Exists(path));
  }

  // Mutation: Write leaves the file's hash at the value it was read with.
  [Fact]
  public void ASecondWriteChecksAgainstTheFirst() {
    string path = Scratch(Encoding.UTF8.GetBytes("""{ "a": 1 }"""));
    try {
      var file = AssetWriter.Read(path);
      AssetWriter.Write(file, file.Document.SetValue("/a", new JValue(2)));
      AssetWriter.Write(file, file.Document.SetValue("/a", new JValue(3)));
      Assert.Equal("""{ "a": 3 }""", File.ReadAllText(path));
      File.WriteAllText(path, "{}");
      Assert.Throws<AssetChangedException>(() =>
        AssetWriter.Write(file, file.Document)
      );
    } finally {
      File.Delete(path);
    }
  }

  [Fact]
  public void ReadingNonJsonThrowsFormatException() {
    string path = Scratch(Encoding.UTF8.GetBytes("not json"));
    try {
      Assert.Throws<System.FormatException>(() => AssetWriter.Read(path));
    } finally {
      File.Delete(path);
    }
  }
}
