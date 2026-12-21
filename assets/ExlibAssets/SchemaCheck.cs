using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using Json.Schema;

namespace ExpandedLib.Assets;

/// <summary>One place a document breaks its schema.</summary>
/// <param name="Pointer">JSON pointer to the offending value in the document.</param>
/// <param name="Message">What is wrong there.</param>
/// <param name="Line">1-based line of the value in the source text, 0 when the pointer resolves
/// to nothing.</param>
/// <param name="Column">1-based column, 0 as for <paramref name="Line"/>.</param>
public sealed record SchemaFinding(
  string Pointer,
  string Message,
  int Line,
  int Column
);

/// <summary>A JSON Schema, draft 2020-12, to check asset documents against.</summary>
public sealed class SchemaCheck {
  // Keywords whose error only says that a subschema below failed; the subschema reports the cause.
  private static readonly HashSet<string> Aggregators =
  [
    "properties",
    "patternProperties",
    "items",
    "prefixItems",
    "allOf",
    "$ref",
    "$dynamicRef",
    "dependentSchemas",
    "then",
    "else",
  ];

  private readonly JsonSchema _schema;

  private SchemaCheck(JsonSchema schema) {
    _schema = schema;
  }

  /// <summary>Compiles <paramref name="schemaText"/>. A schema without <c>$schema</c> is read as
  /// draft 2020-12. Nothing is registered for the process, so one <c>$id</c> compiles any number
  /// of times.</summary>
  /// <exception cref="FormatException">The text is not JSON, or names another draft.</exception>
  public static SchemaCheck FromText(string schemaText) {
    var doc = PositionedJson.Parse(schemaText);
    string? declared = doc.Root.Get("$schema")?.Text;
    if (
      declared != null
      && declared.TrimEnd('#') != "https://json-schema.org/draft/2020-12/schema"
    )
      throw new FormatException($"'{declared}' is not draft 2020-12");
    return new SchemaCheck(
      JsonSchema.FromText(
        doc.ToJsonNode()!.ToJsonString(),
        new BuildOptions {
          Dialect = Dialect.Draft202012,
          SchemaRegistry = new SchemaRegistry(),
        }
      )
    );
  }

  /// <summary>Checks <paramref name="document"/>; every failing keyword comes back, none when the
  /// document is valid. A keyword that only passes on a subschema's failure (<c>properties</c>,
  /// <c>items</c>) is not reported beside the subschema's own.</summary>
  public IReadOnlyList<SchemaFinding> Check(PositionedJson document) {
    var options = new EvaluationOptions { OutputFormat = OutputFormat.List };
    var result = _schema.Evaluate(
      JsonSerializer.SerializeToElement(document.ToJsonNode()),
      options
    );
    if (result.IsValid)
      return [];
    var findings = new List<SchemaFinding>();
    foreach (
      var detail in (result.Details ?? []).Where(d =>
        d.Errors is { Count: > 0 } && !InCondition(d)
      )
    ) {
      string pointer = detail.InstanceLocation.ToString();
      pointer = pointer.StartsWith('#') ? pointer[1..] : pointer;
      var at = document.Find(pointer);
      var (line, col) = at == null ? (0, 0) : document.LineColumn(at.Start);
      foreach (
        var error in detail.Errors!.Where(e => !Aggregators.Contains(e.Key))
      )
        findings.Add(
          new SchemaFinding(pointer, $"{error.Key}: {error.Value}", line, col)
        );
    }
    return findings;
  }

  // An if keyword's subschema fails whenever its branch is not taken, which is no error of the document.
  private static bool InCondition(EvaluationResults detail) {
    string[] path = detail.EvaluationPath.ToString().Split('/');
    for (int i = 1; i < path.Length; i++)
      if (path[i] == "if" && path[i - 1] != "properties")
        return true;
    return false;
  }
}
