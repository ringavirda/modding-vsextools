using System;
using System.IO;
using System.Linq;
using Xunit;

namespace ExpandedLib.Assets.Tests;

public sealed class DefTreeTests : IDisposable {
  private static readonly string Fixtures = Path.Combine(
    AppContext.BaseDirectory,
    "fixtures",
    "defs"
  );

  private readonly string _assets = Directory
    .CreateTempSubdirectory("deftree")
    .FullName;

  public void Dispose() => Directory.Delete(_assets, true);

  private DefTree Tree() =>
    DefTree.Read(
      "iiex",
      Path.Combine(Fixtures, "defs"),
      _assets,
      Path.Combine(Fixtures, "schemas", "def.1.json")
    );

  private string File_(string relative) =>
    Path.Combine(_assets, "iiex", relative);

  // Mutations: Write skips an absent file; Write writes a file that stands.
  [Fact]
  public void AWriteFillsTheAssetsAndASecondWritesNothing() {
    var written = Tree().Write();
    Assert.Equal(9, written.Count);
    Assert.All(written, w => Assert.True(w.Created));
    Assert.Equal(
      File.ReadAllText(
        Path.Combine(Fixtures, "goldens", "itemtypes/ore/burden.json")
      ),
      File.ReadAllText(File_("itemtypes/ore/burden.json"))
    );
    Assert.Empty(Tree().Drift());
    Assert.Empty(Tree().Write());
  }

  // Mutations: Drift skips the comparison; Write leaves a differing file.
  [Fact]
  public void AHandEditedFileDriftsAndIsWrittenBack() {
    Tree().Write();
    string file = File_("itemtypes/ore/burden.json");
    File.WriteAllText(file, File.ReadAllText(file).Replace("300", "301"));
    Assert.Equal(
      new DefDrift(
        "itemtypes/ore/burden.json",
        "differs from its definition's expansion"
      ),
      Assert.Single(Tree().Drift())
    );
    Assert.Equal((file, false), Assert.Single(Tree().Write()));
    Assert.Empty(Tree().Drift());
  }

  // Mutations: Drift skips an absent file; Drift skips a file no definition expands to.
  [Fact]
  public void AMissingFileAndAFileWithoutADefinitionDrift() {
    Tree().Write();
    File.Move(
      File_("recipes/grid/shaper.json"),
      File_("recipes/grid/orphan.json")
    );
    Assert.Equal(
      [
        new DefDrift("recipes/grid/shaper.json", "is missing"),
        new DefDrift("recipes/grid/orphan.json", "has no definition"),
      ],
      Tree().Drift()
    );
  }

  // Mutation: Stands compares the raw text.
  [Fact]
  public void AConvertedLineEndIsNoDrift() {
    Tree().Write();
    string file = File_("itemtypes/ore/burden.json");
    File.WriteAllText(file, File.ReadAllText(file).Replace("\n", "\r\n"));
    Assert.Empty(Tree().Drift());
    Assert.Empty(Tree().Write());
  }
}
