using System;
using System.Collections.Generic;
using System.Linq;

namespace ExpandedLib.Assets;

/// <summary>A compact definition that cannot be expanded: not JSON, off its schema, or naming
/// an archetype, generator or row that does not exist.</summary>
public sealed class DefException : FormatException {
  /// <summary>The path of the definition file, as given to the expander.</summary>
  public string File { get; }

  /// <summary>Every place the definition breaks, in document order; one for a failure other
  /// than the schema.</summary>
  public IReadOnlyList<SchemaFinding> Findings { get; }

  /// <summary>Builds the exception; the message has one line per finding, as
  /// <c>file:line:column: /json/pointer: what is wrong</c>.</summary>
  public DefException(string file, IReadOnlyList<SchemaFinding> findings)
    : base(
      string.Join(
        "\n",
        findings.Select(f =>
          $"{file}:{f.Line}:{f.Column}: {f.Pointer}: {f.Message}"
        )
      )
    ) {
    File = file;
    Findings = findings;
  }
}
