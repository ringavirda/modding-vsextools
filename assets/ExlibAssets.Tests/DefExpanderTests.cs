using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Xunit;

namespace ExpandedLib.Assets.Tests;

public class DefExpanderTests {
  private static readonly string Fixtures = Path.Combine(
    AppContext.BaseDirectory,
    "fixtures",
    "defs"
  );

  private static string Defs => Path.Combine(Fixtures, "defs");

  // exlib's build/schemas/def.1.json: under ExlibRoot, else under exlib in the nearest ancestor of
  // the test binary that holds it, else null.
  private static string? ExlibSchema() {
    string relative = Path.Combine("build", "schemas", "def.1.json");
    string? root = Environment.GetEnvironmentVariable("ExlibRoot");
    if (!string.IsNullOrEmpty(root)) {
      string named = Path.Combine(root, relative);
      return File.Exists(named) ? named : null;
    }
    for (
      var d = new DirectoryInfo(AppContext.BaseDirectory);
      d != null;
      d = d.Parent
    ) {
      string candidate = Path.Combine(d.FullName, "exlib", relative);
      if (File.Exists(candidate))
        return candidate;
    }
    return null;
  }

  // Mutation: the fixture copy differs from exlib's file by one byte.
  [SkippableFact]
  public void TheFixtureSchemaIsExlibsByteForByte() {
    string? file = ExlibSchema();
    Skip.If(file == null, "no exlib checkout with build/schemas/def.1.json");
    Assert.Equal(
      File.ReadAllBytes(file!),
      File.ReadAllBytes(Path.Combine(Fixtures, "schemas", "def.1.json"))
    );
  }

  private static readonly SchemaCheck Schema = SchemaCheck.FromText(
    File.ReadAllText(Path.Combine(Fixtures, "schemas", "def.1.json"))
  );

  private static DefExpander Expander(string domain = "iiex") =>
    new(domain, Schema, DefGenerators.Standard());

  private static DefExpander WithHeap(string domain = "iiex") {
    var expander = Expander(domain);
    string file = Path.Combine(Defs, "archetypes", "looseheap.json");
    expander.AddArchetype("iiex:looseheap", file, File.ReadAllText(file));
    return expander;
  }

  private static string Golden(string relative) =>
    File.ReadAllText(Path.Combine(Fixtures, "goldens", relative));

  public static IEnumerable<object[]> Cases() =>
    new[]
    {
      "itemtypes/ore/crushed-limestone.json",
      "itemtypes/ore/crushed-ironstone.json",
      "itemtypes/ore/hematite-massive-crushed.json",
      "itemtypes/ore/roasted-ironstone.json",
      "itemtypes/ore/kilncharge.json",
      "itemtypes/ore/oreclinker.json",
      "itemtypes/ore/burden.json",
      "blocktypes/forming/shaper.json",
      "recipes/grid/shaper.json",
    }.Select(c => new object[] { c });

  // Mutations: an archetype row dropped from the splice; a key's order changed.
  [Theory]
  [MemberData(nameof(Cases))]
  public void AFixtureDefExpandsToItsGoldenByteEqual(string golden) {
    var expander = WithHeap();
    string relative = golden[(golden.IndexOf('/') + 1)..];
    string file = Path.Combine(Defs, relative);
    var expanded = expander.Expand(file, relative, File.ReadAllText(file));
    Assert.Equal(golden, expanded.RelativePath);
    Assert.Equal(Golden(golden), expanded.Text);
  }

  // Mutation: ExpandTree orders the files by something other than the path.
  [Fact]
  public void ATreeExpandsInPathOrderAndAgainToTheSameBytes() {
    var first = Expander().ExpandTree(Defs);
    var second = Expander().ExpandTree(Defs);
    Assert.Equal(
      first.Select(e => e.RelativePath),
      [
        "blocktypes/forming/shaper.json",
        "recipes/grid/shaper.json",
        "itemtypes/ore/burden.json",
        "itemtypes/ore/crushed-ironstone.json",
        "itemtypes/ore/crushed-limestone.json",
        "itemtypes/ore/hematite-massive-crushed.json",
        "itemtypes/ore/kilncharge.json",
        "itemtypes/ore/oreclinker.json",
        "itemtypes/ore/roasted-ironstone.json",
      ]
    );
    Assert.Equal(first, second);
    foreach (var e in first)
      Assert.Equal(Golden(e.RelativePath), e.Text);
  }

  // Mutation: the expander skips the schema check.
  [Fact]
  public void ASchemaBreakNamesTheFileTheLineAndThePointer() {
    var e = Assert.Throws<DefException>(() =>
      Expander()
        .Expand(
          "defs/a.json",
          "a.json",
          "{\n  \"schema\": 1,\n  \"kind\": \"item\",\n  \"code\": \"a\",\n  \"stages\": [{ \"bill\": [{ \"rod\": 2, \"plate\": 1 }] }]\n}"
        )
    );
    Assert.Equal("defs/a.json", e.File);
    var finding = Assert.Single(e.Findings);
    Assert.Equal("/stages/0/bill/0", finding.Pointer);
    Assert.Equal(5, finding.Line);
    Assert.StartsWith("defs/a.json:5:", e.Message);
    Assert.Contains("/stages/0/bill/0", e.Message);
  }

  [Fact]
  public void AFileThatIsNotJsonIsRefusedWithItsName() {
    var e = Assert.Throws<DefException>(() =>
      Expander().Expand("defs/b.json", "b.json", "{ \"schema\": ")
    );
    Assert.Equal("defs/b.json", e.File);
    Assert.StartsWith("defs/b.json:0:0: : ", e.Message);
  }

  [Theory]
  [InlineData("""{ "schema": 1, "kind": "item" }""")]
  [InlineData(
    """{ "schema": 1, "kind": "recipe", "code": "a", "recipes": [{}] }"""
  )]
  [InlineData(
    """{ "schema": 1, "kind": "item", "code": "a", "rows": { "x": 1 } }"""
  )]
  [InlineData("""{ "schema": 1, "kind": "recipe" }""")]
  [InlineData("""{ "schema": 2, "kind": "item", "code": "a" }""")]
  public void ADefinitionOffItsSchemaIsRefused(string text) {
    Assert.Throws<DefException>(() =>
      Expander().Expand("f.json", "f.json", text)
    );
  }

  // Mutation: an unknown generator key falls through as no payment.
  [Fact]
  public void AnUnknownGeneratorKeyIsRefusedAtItsPointer() {
    var e = Assert.Throws<DefException>(() =>
      Expander()
        .Expand(
          "defs/c.json",
          "c.json",
          "{ \"schema\": 1, \"kind\": \"block\", \"code\": \"c\",\n  \"stages\": [{}, { \"bill\": [{ \"rodd\": 2 }] }] }"
        )
    );
    var finding = Assert.Single(e.Findings);
    Assert.Equal("/stages/1/bill/0/rodd", finding.Pointer);
    Assert.Equal(2, finding.Line);
    Assert.StartsWith("defs/c.json:2:", e.Message);
    Assert.Contains("no generator 'rodd'", finding.Message);
    Assert.Equal("defs/c.json", e.File);
  }

  [Theory]
  [InlineData(
    """{ "rod": 0 }""",
    "/stages/0/bill/0/rod",
    "rod takes a quantity"
  )]
  [InlineData(
    """{ "plate": "2" }""",
    "/stages/0/bill/0/plate",
    "plate takes a quantity"
  )]
  [InlineData("""{ "bolt": 4 }""", "/stages/0/bill/0/bolt", "bolt takes")]
  public void AGeneratorRefusesAnArgumentItDoesNotTake(
    string entry,
    string pointer,
    string message
  ) {
    var e = Assert.Throws<DefException>(() =>
      Expander()
        .Expand(
          "defs/d.json",
          "d.json",
          $$"""{ "schema": 1, "kind": "block", "code": "d", "stages": [{ "bill": [{{entry}}] }] }"""
        )
    );
    var finding = Assert.Single(e.Findings);
    Assert.Equal(pointer, finding.Pointer);
    Assert.Contains(message, finding.Message);
  }

  [Fact]
  public void AGeneratorKeyRegisteredTwiceIsRefused() {
    Assert.Throws<ArgumentException>(() =>
      DefGenerators.Standard().Add("rod", (_, a) => a)
    );
  }

  [Fact]
  public void ACustomGeneratorIsCalledWithTheDomainAndItsArgument() {
    var generators = DefGenerators.Standard();
    generators.Add(
      "pair",
      (c, a) =>
        new Newtonsoft.Json.Linq.JObject { ["code"] = c.Domain + ":" + a }
    );
    string text = new DefExpander("siex", Schema, generators)
      .Expand(
        "e.json",
        "e.json",
        """{ "schema": 1, "kind": "block", "code": "e", "stages": [{ "bill": [{ "pair": "x" }, { "bolt": { "drawn": 9 } }] }] }"""
      )
      .Text;
    Assert.Contains("\"code\": \"siex:x\"", text);
    Assert.Contains("\"code\": \"siex:bolt\",\n", text);
    Assert.Contains("\"quantity\": 2,", text);
    Assert.Contains("\"name\": \"siex:rcc-ingredient-bolt\"", text);
  }

  [Fact]
  public void ABillNameWithADomainIsKeptAndABlockPaymentKeepsItsType() {
    string text = Expander()
      .Expand(
        "e.json",
        "e.json",
        """{ "schema": 1, "kind": "block", "code": "e", "stages": [{ "bill": [{ "code": "iiex:shaft", "type": "block", "quantity": 2, "name": "game:own", "storeAs": "m" }] }] }"""
      )
      .Text;
    Assert.Contains(
      "\"type\": \"block\",\n                \"code\": \"iiex:shaft\",\n                \"quantity\": 2,\n                \"name\": \"game:own\",\n                \"storeAs\": \"m\"",
      text
    );
  }

  // Mutation: the archetype lookup returns an empty row set for an unknown name.
  [Fact]
  public void AnUnknownArchetypeIsRefused() {
    var e = Assert.Throws<DefException>(() =>
      Expander()
        .Expand(
          "defs/f.json",
          "f.json",
          """{ "schema": 1, "kind": "item", "code": "f", "archetype": "iiex:nothing" }"""
        )
    );
    var finding = Assert.Single(e.Findings);
    Assert.Equal("/archetype", finding.Pointer);
    Assert.Contains("no archetype 'iiex:nothing'", finding.Message);
  }

  [Fact]
  public void AnArchetypeOfAnotherKindIsRefused() {
    var e = Assert.Throws<DefException>(() =>
      WithHeap()
        .Expand(
          "defs/g.json",
          "g.json",
          """{ "schema": 1, "kind": "block", "code": "g", "archetype": "iiex:looseheap" }"""
        )
    );
    Assert.Contains(
      "of kind item, not block",
      Assert.Single(e.Findings).Message
    );
  }

  [Fact]
  public void ANullNeedsAnArchetypeWithThatRow() {
    var none = Assert.Throws<DefException>(() =>
      Expander()
        .Expand(
          "defs/h.json",
          "h.json",
          """{ "schema": 1, "kind": "item", "code": "h", "shape": null }"""
        )
    );
    Assert.Equal("/shape", Assert.Single(none.Findings).Pointer);
    Assert.Contains("names none", none.Findings[0].Message);
    var missing = Assert.Throws<DefException>(() =>
      WithHeap()
        .Expand(
          "defs/h.json",
          "h.json",
          """{ "schema": 1, "kind": "item", "code": "h", "archetype": "iiex:looseheap", "class": null }"""
        )
    );
    Assert.Equal("/class", Assert.Single(missing.Findings).Pointer);
    Assert.Contains("no row 'class'", missing.Findings[0].Message);
  }

  [Fact]
  public void ADefinitionKeyThatNamesARowReplacesItWhereItStands() {
    string text = WithHeap()
      .Expand(
        "i.json",
        "i.json",
        """{ "schema": 1, "kind": "item", "code": "i", "maxstacksize": 64, "archetype": "iiex:looseheap", "tab": { "iiex": "a" } }"""
      )
      .Text;
    Assert.StartsWith(
      "{\n  \"code\": \"i\",\n  \"maxstacksize\": 64,\n  \"shape\": {\n    \"base\": \"game:item/resource/crushed/normal\"\n  },\n  \"materialDensity\": 500,",
      text
    );
    Assert.Contains(
      "\"creativeinventory\": {\n    \"iiex\": [\n      \"a\"\n    ]\n  }",
      text
    );
    Assert.DoesNotContain("general", text);
  }

  [Fact]
  public void AnArchetypeFileIsNotExpandedAndOneWithoutRowsIsNotAnArchetype() {
    string file = Path.Combine(Defs, "archetypes", "looseheap.json");
    var expandedAsDef = Assert.Throws<DefException>(() =>
      Expander()
        .Expand(file, "archetypes/looseheap.json", File.ReadAllText(file))
    );
    Assert.Equal("/rows", Assert.Single(expandedAsDef.Findings).Pointer);
    var noRows = Assert.Throws<DefException>(() =>
      Expander()
        .AddArchetype(
          "iiex:x",
          "x.json",
          """{ "schema": 1, "kind": "item", "code": "x" }"""
        )
    );
    Assert.Equal("x.json", noRows.File);
  }

  [Fact]
  public void ALayoutNamesTheFileAsTheFirstAttributeInEitherOrder() {
    string before = Expander()
      .Expand(
        "j.json",
        "j.json",
        """{ "schema": 1, "kind": "block", "code": "j", "layout": "shaper", "attributes": { "a": 1 } }"""
      )
      .Text;
    string after = Expander()
      .Expand(
        "j.json",
        "j.json",
        """{ "schema": 1, "kind": "block", "code": "j", "attributes": { "a": 1 }, "layout": "shaper" }"""
      )
      .Text;
    string expected =
      "{\n  \"code\": \"j\",\n  \"attributes\": {\n    \"layout\": \"shaper\",\n    \"a\": 1\n  }\n}";
    Assert.Equal(expected, before);
    Assert.Equal(expected, after);
  }

  [Fact]
  public void VariantsStatesAndPropertiesAndBehaviorsBeforeStagesKeepTheirOrder() {
    string text = Expander()
      .Expand(
        "k.json",
        "k.json",
        """
        {
          // a stage-only def
          "schema": 1, "kind": "block", "code": "k",
          "variants": { "metal": "metal", "side": ["n", "s",], },
          "stages": [{ "elements": ["A"], "optional": true, "hide": ["B"] }],
          "entityBehaviors": [{ "name": "X", "properties": { "y": 1.0 } }],
          "shape": { "base": "iiex:k", "selective": { "stage": 0 } },
        }
        """
      )
      .Text;
    string expected = """
      {
        "code": "k",
        "variantgroups": [
          {
            "code": "metal",
            "loadFromProperties": "metal"
          },
          {
            "code": "side",
            "states": [
              "n",
              "s"
            ]
          }
        ],
        "entityBehaviors": [
          {
            "name": "ExRightClickConstructable",
            "properties": {
              "stages": [
                {
                  "addElements": [
                    "A"
                  ],
                  "optional": true,
                  "removeElements": [
                    "B"
                  ]
                }
              ]
            }
          },
          {
            "name": "X",
            "properties": {
              "y": 1.0
            }
          }
        ],
        "shape": {
          "base": "iiex:k",
          "selectiveElements": [
            "A/*"
          ]
        }
      }
      """;
    Assert.Equal(expected.ReplaceLineEndings("\n"), text);
  }

  // Mutation: the stage index is not range-checked.
  [Fact]
  public void ASelectiveShapeNamesAStageTheDefinitionHas() {
    foreach (
      string stages in new[] { "", ", \"stages\": [{ \"elements\": [\"A\"] }]" }
    ) {
      var e = Assert.Throws<DefException>(() =>
        Expander()
          .Expand(
            "l.json",
            "l.json",
            "{ \"schema\": 1, \"kind\": \"block\", \"code\": \"l\", \"shape\": { \"base\": \"a\", \"selective\": { \"stage\": 1 } }"
              + stages
              + " }"
          )
      );
      Assert.Equal("/shape/selective/stage", Assert.Single(e.Findings).Pointer);
    }
  }

  [Fact]
  public void AStageWithoutElementsSelectsNothing() {
    string text = Expander()
      .Expand(
        "m.json",
        "m.json",
        """{ "schema": 1, "kind": "block", "code": "m", "shape": { "base": "a", "selective": { "stage": 0 } }, "stages": [{}] }"""
      )
      .Text;
    Assert.Contains("\"selectiveElements\": []", text);
  }

  [Fact]
  public void ASpunShapeWritesTheFourSidesAndAStringShapeIsABase() {
    var spun = Expander()
      .Expand(
        "n.json",
        "n.json",
        """{ "schema": 1, "kind": "block", "code": "n", "shape": { "base": "a", "spun": "sides" } }"""
      )
      .Text;
    Assert.Contains(
      "\"rotateYByType\": {\n      \"*-n\": 0,\n      \"*-e\": 270,\n      \"*-s\": 180,\n      \"*-w\": 90\n    }",
      spun
    );
    Assert.Contains(
      "\"shape\": {\n    \"base\": \"a\"\n  }",
      Expander()
        .Expand(
          "n.json",
          "n.json",
          """{ "schema": 1, "kind": "block", "code": "n", "shape": "a" }"""
        )
        .Text
    );
  }
}
