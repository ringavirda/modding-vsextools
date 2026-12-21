using System;
using System.Linq;
using Xunit;

namespace ExpandedLib.Assets.Tests;

public class SchemaCheckTests {
  private const string Schema = """
    {
      "$schema": "https://json-schema.org/draft/2020-12/schema",
      "type": "object",
      "required": ["schema"],
      "properties": {
        "schema": { "const": 1 },
        "boxes": { "type": "array", "items": { "type": "number", "minimum": 0 } }
      }
    }
    """;

  // Mutation: FromText builds into the process-wide registry.
  [Fact]
  public void TheSameIdCompilesTwice() {
    const string identified = """
      { "$id": "https://example.org/twice.json", "type": "object" }
      """;
    foreach (int _ in new[] { 1, 2 })
      Assert.Single(
        SchemaCheck.FromText(identified).Check(PositionedJson.Parse("[]"))
      );
  }

  // Mutation: Check reports the document valid whatever the schema says.
  [Fact]
  public void ReportsEachBreakWithItsPointerAndPosition() {
    var check = SchemaCheck.FromText(Schema);
    var doc = PositionedJson.Parse(
      "{\n  // c\n  \"schema\": 2,\n  \"boxes\": [-1, \"x\",],\n}"
    );
    var findings = check.Check(doc);
    Assert.Contains(findings, f => f.Pointer == "/schema" && f.Line == 3);
    Assert.Contains(findings, f => f.Pointer == "/boxes/0" && f.Line == 4);
    Assert.Contains(
      findings,
      f => f.Pointer == "/boxes/1" && f.Line == 4 && f.Column == 17
    );
  }

  [Fact]
  public void AMissingRequiredMemberIsReportedAtItsObject() {
    var findings = SchemaCheck
      .FromText(Schema)
      .Check(PositionedJson.Parse("{ }"));
    var f = Assert.Single(findings);
    Assert.Equal("", f.Pointer);
    Assert.Equal(1, f.Line);
    Assert.Contains("schema", f.Message);
  }

  [Fact]
  public void AValidDocumentHasNoFindings() {
    var doc = PositionedJson.Parse("""{ "schema": 1, "boxes": [0, 2.5] }""");
    Assert.Empty(SchemaCheck.FromText(Schema).Check(doc));
  }

  // Mutation: FromText skips the $schema check.
  [Fact]
  public void AnotherDraftIsRefused() {
    Assert.Throws<FormatException>(() =>
      SchemaCheck.FromText(
        """{ "$schema": "http://json-schema.org/draft-07/schema#" }"""
      )
    );
  }

  // Mutation: the build dialect is draft 2019-09, where prefixItems is not a keyword.
  [Fact]
  public void ASchemaWithoutDeclarationIsReadAsDraft2020() {
    var check = SchemaCheck.FromText(
      """{ "prefixItems": [{ "type": "string" }] }"""
    );
    Assert.Single(check.Check(PositionedJson.Parse("[1]")));
    Assert.Empty(check.Check(PositionedJson.Parse("[\"a\"]")));
  }

  // Mutation: the subschema of an if keyword is reported when it fails.
  [Fact]
  public void AnIfConditionThatFailsIsNoFinding() {
    var check = SchemaCheck.FromText(
      """
      {
        "$id": "https://test/if.json",
        "properties": { "if": { "type": "integer" } },
        "if": { "required": ["a"] },
        "then": { "properties": { "a": { "type": "string" } } },
        "else": { "required": ["b"] }
      }
      """
    );
    var findings = check.Check(
      PositionedJson.Parse("""{ "if": "x", "c": 1 }""")
    );
    Assert.Equal(
      ["/if", ""],
      findings.Select(f => f.Pointer).OrderByDescending(p => p).ToArray()
    );
    var taken = check.Check(PositionedJson.Parse("""{ "a": 1 }"""));
    Assert.Equal("/a", Assert.Single(taken).Pointer);
  }

  // Mutation: the aggregate keywords are reported as well.
  [Fact]
  public void OnlyTheFailingLeafIsReported() {
    var findings = SchemaCheck
      .FromText(Schema)
      .Check(PositionedJson.Parse("""{ "schema": 3 }"""));
    Assert.Equal("/schema", findings.Single().Pointer);
  }
}
