using System.IO;
using System.Linq;
using Xunit;

namespace ExpandedLib.Assets.Tests;

public class AssetIndexTests {
  private static TempMod Fixture() {
    var mod = new TempMod("demo");
    mod.Add(
      "assets/demo/layouts/lathe/lathe.json",
      """{ "shape": "demo:block/lathe", "element": "bed" }"""
    );
    mod.Add(
      "assets/demo/surfaces/block/lathe.json",
      """{ "shape": "demo:block/lathe", "elements": ["bed", "ghost"] }"""
    );
    mod.Add(
      "assets/demo/config/jobs/vice/flatten.json",
      """{ "id": "demo:flatten", "aliases": ["demo:old-flatten"] }"""
    );
    mod.Add(
      "assets/demo/config/jobmachines/vice.json",
      """{ "jobs": "demo:flatten" }"""
    );
    mod.Add("assets/demo/config/metals/iron.json", "{}");
    mod.Add(
      "assets/demo/blocktypes/lathe.json",
      """{ "code": "lathe", attributes: { layout: "demo:lathe/lathe" } }"""
    );
    mod.Add(
      "assets/demo/blocktypes/ghost.json",
      """{ "code": "ghost", "attributesByType": { "*": { "layout": "demo:nope/nope" } } }"""
    );
    mod.Add(
      "assets/demo/blocktypes/foreign.json",
      """{ "code": "foreign", "attributes": { "layout": "other:x/y" } }"""
    );
    mod.Add(
      "assets/demo/itemtypes/ingot.json",
      """{ "code": "ingot", "variantgroups": [] }"""
    );
    mod.Add(
      "assets/demo/recipes/grid/a.json",
      """{ "ingredients": { "A": { "code": "ingot-copper" }, "B": { "code": "game:plank-*" }, "C": { "code": "demo:missing" }, "D": { "code": "ingotx" } }, "output": { "code": "lathe" } }"""
    );
    mod.Add("assets/demo/handbook/en/page.vtml", "text");
    mod.Add("assets/demo/lang/en.json", "{}");
    mod.Add(
      "assets/demo/shapes/block/lathe.json",
      """{ "elements": [{ "name": "bed", "children": [{ "name": "rail" }] }] }"""
    );
    mod.Add("assets/demo/textures/block/x.png", "png");
    mod.Add("assets/demo/patches/p.json", "[]");
    mod.Add("assets/demo/entities/e.json", "{}");
    mod.Add("assets/demo/layouts/readme.txt", "not json");
    mod.Add("assets/demo/blocktypes/broken.json", "{ \"code\": ");
    mod.Add("defs/machines/lathe.json", "{}");
    return mod;
  }

  private static AssetKind KindOf(AssetIndex index, string suffix) =>
    index
      .Entries.Single(e => e.FullPath.Replace('\\', '/').EndsWith(suffix))
      .Kind;

  // Mutation: config/jobmachines falls through to the catalogue rule.
  [Fact]
  public void KindFollowsTheFolderRules() {
    using var mod = Fixture();
    var index = AssetIndex.Open(mod.Root);
    Assert.Equal("demo", index.ModId);
    Assert.Equal(AssetKind.Layout, KindOf(index, "layouts/lathe/lathe.json"));
    Assert.Equal(AssetKind.Surface, KindOf(index, "surfaces/block/lathe.json"));
    Assert.Equal(AssetKind.Job, KindOf(index, "config/jobs/vice/flatten.json"));
    Assert.Equal(
      AssetKind.JobMachine,
      KindOf(index, "config/jobmachines/vice.json")
    );
    Assert.Equal(AssetKind.Catalogue, KindOf(index, "config/metals/iron.json"));
    Assert.Equal(AssetKind.BlockType, KindOf(index, "blocktypes/lathe.json"));
    Assert.Equal(AssetKind.ItemType, KindOf(index, "itemtypes/ingot.json"));
    Assert.Equal(AssetKind.Recipe, KindOf(index, "recipes/grid/a.json"));
    Assert.Equal(AssetKind.Handbook, KindOf(index, "handbook/en/page.vtml"));
    Assert.Equal(AssetKind.Lang, KindOf(index, "lang/en.json"));
    Assert.Equal(AssetKind.Shape, KindOf(index, "shapes/block/lathe.json"));
    Assert.Equal(AssetKind.Texture, KindOf(index, "textures/block/x.png"));
    Assert.Equal(AssetKind.Patch, KindOf(index, "patches/p.json"));
    Assert.Equal(AssetKind.Other, KindOf(index, "entities/e.json"));
    Assert.Equal(
      AssetKind.CompactDefinition,
      KindOf(index, "defs/machines/lathe.json")
    );
  }

  // Mutation: a non-json file keeps its folder's kind.
  [Fact]
  public void NonJsonUnderAJsonKindIsOther() {
    using var mod = Fixture();
    Assert.Equal(
      AssetKind.Other,
      KindOf(AssetIndex.Open(mod.Root), "layouts/readme.txt")
    );
  }

  [Fact]
  public void EntryPathIsBelowItsKindFolderAndLocationDropsTheExtension() {
    using var mod = Fixture();
    var entry = AssetIndex
      .Open(mod.Root)
      .Find(AssetKind.Layout, "demo", "lathe/lathe.json")!;
    Assert.Equal("demo:lathe/lathe", entry.Location);
    Assert.Equal(
      "flatten.json",
      AssetIndex
        .Open(mod.Root)
        .OfKind(AssetKind.Job)
        .Single()
        .Path.Split('/')
        .Last()
    );
  }

  // Mutation: only a member named exactly "attributes" counts as attributes.
  [Fact]
  public void LayoutReferencesResolveMissAndLeaveTheDomain() {
    using var mod = Fixture();
    var layouts = AssetIndex
      .Open(mod.Root)
      .References.Where(r => r.Kind == ReferenceKind.Layout)
      .ToList();
    Assert.Equal(
      Resolution.Resolved,
      layouts.Single(r => r.Target == "demo:lathe/lathe").Resolution
    );
    var miss = layouts.Single(r => r.Target == "demo:nope/nope");
    Assert.Equal(Resolution.Missing, miss.Resolution);
    Assert.Equal("/attributesByType/*/layout", miss.Pointer);
    Assert.Equal(
      Resolution.External,
      layouts.Single(r => r.Target == "other:x/y").Resolution
    );
  }

  // Mutation: the hyphen is dropped from the prefix match.
  [Fact]
  public void CodeReferencesMatchBaseCodesAndHyphenPrefixes() {
    using var mod = Fixture();
    var index = AssetIndex.Open(mod.Root);
    var codes = index
      .References.Where(r => r.Kind == ReferenceKind.Code)
      .ToDictionary(r => r.Target, r => r.Resolution);
    Assert.Equal(Resolution.Resolved, codes["ingot-copper"]);
    Assert.Equal(Resolution.Resolved, codes["lathe"]);
    Assert.Equal(Resolution.External, codes["game:plank-*"]);
    Assert.Equal(Resolution.Missing, codes["demo:missing"]);
    Assert.Equal(Resolution.Missing, codes["ingotx"]);
    Assert.Contains("demo:ingot", index.Definitions);
  }

  // Mutation: aliases are left out of JobIds.
  [Fact]
  public void JobReferencesResolveAgainstIdsAndAliases() {
    using var mod = Fixture();
    mod.Add(
      "assets/demo/config/jobmachines/lathe.json",
      """{ "jobs": ["demo:old-flatten", "demo:gone"] }"""
    );
    var index = AssetIndex.Open(mod.Root);
    var jobs = index
      .References.Where(r => r.Kind == ReferenceKind.Job)
      .ToList();
    Assert.Equal(
      Resolution.Resolved,
      jobs.Single(r => r.Target == "demo:old-flatten").Resolution
    );
    Assert.Equal(
      Resolution.Missing,
      jobs.Single(r => r.Target == "demo:gone").Resolution
    );
    Assert.Contains(
      jobs,
      r => r.Target == "demo:flatten" && r.Resolution == Resolution.Resolved
    );
    Assert.Equal(
      ["demo:old-flatten"],
      index.ReferencesTo("demo:old-flatten").Select(r => r.Target)
    );
  }

  // Mutation: nested shape elements are not collected.
  [Fact]
  public void ElementReferencesResolveAgainstTheShapesElements() {
    using var mod = Fixture();
    var index = AssetIndex.Open(mod.Root);
    Assert.Equal(["bed", "rail"], index.ElementNames("demo", "block/lathe"));
    Assert.Empty(index.ElementNames("demo", "block/none"));
    var els = index
      .References.Where(r => r.Kind == ReferenceKind.Element)
      .ToList();
    Assert.Equal(
      Resolution.Resolved,
      els.Single(r => r.Pointer == "/element").Resolution
    );
    Assert.Equal(
      Resolution.Resolved,
      els.Single(r =>
        r.Target == "demo:block/lathe#bed" && r.Pointer == "/elements/0"
      ).Resolution
    );
    Assert.Equal(
      Resolution.Missing,
      els.Single(r => r.Target.EndsWith("#ghost")).Resolution
    );
  }

  [Fact]
  public void UnparsableJsonIsAProblemAndHoldsNoReferences() {
    using var mod = Fixture();
    var index = AssetIndex.Open(mod.Root);
    var problem = Assert.Single(index.Problems);
    Assert.EndsWith("broken.json", problem.Entry.FullPath);
    Assert.DoesNotContain(index.References, r => r.From == problem.Entry);
  }

  [Fact]
  public void ModinfoMayLiveInSrcBesideAssets() {
    using var mod = new TempMod("demo");
    File.Move(
      Path.Combine(mod.Root, "modinfo.json"),
      Path.Combine(
        Directory.CreateDirectory(Path.Combine(mod.Root, "src")).FullName,
        "modinfo.json"
      )
    );
    mod.Add("assets/demo/lang/en.json", "{}");
    var index = AssetIndex.Open(mod.Root);
    Assert.Equal("demo", index.ModId);
    Assert.Equal(AssetKind.Lang, Assert.Single(index.Entries).Kind);
  }

  [Fact]
  public void OpeningWithoutModinfoThrows() {
    string dir = Path.Combine(
      Path.GetTempPath(),
      "exlib-empty-" + Path.GetRandomFileName()
    );
    Directory.CreateDirectory(dir);
    try {
      Assert.Throws<InvalidDataException>(() => AssetIndex.Open(dir));
      Assert.Throws<FileNotFoundException>(() =>
        AssetIndex.Open(dir + "-missing")
      );
    } finally {
      Directory.Delete(dir);
    }
  }
}
