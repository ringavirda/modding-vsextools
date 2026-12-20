using System;
using System.IO;
using System.Linq;
using Xunit;

namespace ExpandedLib.Assets.Tests;

public class IiexRoundTripTests {
  /// <summary>The iiex mod folder: EXLIB_IIEX_DIR, else <c>exmods/mods/iiex</c> in the nearest
  /// ancestor of the test binary that has one, else null.</summary>
  internal static string? IiexDir() {
    string? env = Environment.GetEnvironmentVariable("EXLIB_IIEX_DIR");
    if (!string.IsNullOrEmpty(env))
      return env;
    for (
      var d = new DirectoryInfo(AppContext.BaseDirectory);
      d != null;
      d = d.Parent
    ) {
      string candidate = Path.Combine(d.FullName, "exmods", "mods", "iiex");
      if (Directory.Exists(candidate))
        return candidate;
    }
    return null;
  }

  // Mutation: Write serialises the document's tree with indentation instead of its text.
  [SkippableFact]
  public void EveryIiexJsonAssetSurvivesReadAndWriteByteEqual() {
    string? dir = IiexDir();
    Skip.If(dir == null, "no iiex mod folder");
    string scratch = Path.Combine(
      Path.GetTempPath(),
      "exlib-rt-" + Path.GetRandomFileName()
    );
    Directory.CreateDirectory(scratch);
    try {
      var files = Directory
        .EnumerateFiles(
          Path.Combine(dir!, "assets"),
          "*.json",
          SearchOption.AllDirectories
        )
        .ToList();
      Assert.NotEmpty(files);
      foreach (string src in files) {
        string copy = Path.Combine(scratch, "f.json");
        File.Copy(src, copy, true);
        var file = AssetWriter.Read(copy);
        AssetWriter.Write(file, file.Document);
        Assert.True(
          File.ReadAllBytes(src).SequenceEqual(File.ReadAllBytes(copy)),
          src
        );
      }
    } finally {
      Directory.Delete(scratch, true);
    }
  }

  [SkippableFact]
  public void IiexIndexesEveryFileWithoutProblems() {
    string? dir = IiexDir();
    Skip.If(dir == null, "no iiex mod folder");
    var index = AssetIndex.Open(dir!);
    int onDisk = Directory
      .EnumerateFiles(
        Path.Combine(dir!, "assets"),
        "*",
        SearchOption.AllDirectories
      )
      .Count();
    Assert.Equal("iiex", index.ModId);
    Assert.Equal(
      onDisk,
      index.Entries.Count(e => e.Kind != AssetKind.CompactDefinition)
    );
    Assert.Empty(index.Problems);
    Assert.NotEmpty(index.OfKind(AssetKind.Lang));
    Assert.NotEmpty(index.OfKind(AssetKind.Shape));
  }
}
