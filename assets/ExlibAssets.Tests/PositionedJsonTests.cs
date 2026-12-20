using System;
using System.Collections.Generic;
using Newtonsoft.Json.Linq;
using Xunit;

namespace ExpandedLib.Assets.Tests;

public class PositionedJsonTests {
  private const string Lenient = """
    {
      // a note
      code: 'plate', /* inline */
      "list": [1, 2, 3,],
      "a/b": { "~k": true, },
    }
    """;

  [Fact]
  public void ReadsCommentsTrailingCommasUnquotedKeysAndSingleQuotes() {
    var doc = PositionedJson.Parse(Lenient);
    Assert.Equal("plate", doc.Find("/code")!.Text);
    Assert.Equal(3, doc.Find("/list")!.Items.Count);
    Assert.Equal("3", doc.Find("/list/2")!.Text);
    Assert.Equal("true", doc.Find("/a~1b/~0k")!.Text);
    Assert.Null(doc.Find("/list/3"));
    Assert.Null(doc.Find("/nope"));
  }

  [Fact]
  public void SpanOfAValueCoversExactlyItsText() {
    var doc = PositionedJson.Parse(Lenient);
    var v = doc.Find("/list/1")!;
    Assert.Equal("2", doc.Text[v.Start..v.End]);
    var s = doc.Find("/code")!;
    Assert.Equal("'plate'", doc.Text[s.Start..s.End]);
  }

  // Mutation: SetValue resumes the text at End + 1 instead of End.
  [Fact]
  public void SetValueChangesOnlyTheValueSpan() {
    var doc = PositionedJson.Parse(Lenient);
    var edited = doc.SetValue("/list/1", new JValue(42))
      .SetValue("/code", new JValue("rod"));
    Assert.Equal(
      Lenient
        .Replace("[1, 2, 3,]", "[1, 42, 3,]")
        .Replace("'plate'", "\"rod\""),
      edited.Text
    );
    Assert.Equal(Lenient, doc.Text);
  }

  // Mutation: SetValue strips line comments from the text before the span.
  [Fact]
  public void SetValueKeepsCommentsKeyOrderAndTrailingCommas() {
    string text = Lenient.Replace("\n", "\r\n");
    var edited = PositionedJson
      .Parse(text)
      .SetValue("/a~1b/~0k", new JValue(false));
    Assert.Contains("// a note\r\n", edited.Text);
    Assert.Contains("/* inline */", edited.Text);
    Assert.Contains("[1, 2, 3,]", edited.Text);
    Assert.True(edited.Text.IndexOf("code:") < edited.Text.IndexOf("\"list\""));
    Assert.Contains("{ \"~k\": false, }", edited.Text);
  }

  [Fact]
  public void SetValueOfAnObjectWritesItCompactly() {
    var edited = PositionedJson
      .Parse("""{ "a": 1 }""")
      .SetValue("/a", JObject.Parse("""{ "x": [1, 2] }"""));
    Assert.Equal("""{ "a": {"x":[1,2]} }""", edited.Text);
  }

  [Fact]
  public void SetValueAtAMissingPointerThrows() {
    var doc = PositionedJson.Parse("""{ "a": 1 }""");
    Assert.Throws<KeyNotFoundException>(() =>
      doc.SetValue("/b", new JValue(1))
    );
  }

  [Fact]
  public void ParseErrorNamesLineAndColumn() {
    var e = Assert.Throws<FormatException>(() =>
      PositionedJson.Parse("{\n  \"a\": ,\n}")
    );
    Assert.Contains("line 2, column 8", e.Message);
  }

  [Fact]
  public void TextAfterTheValueIsRejected() {
    Assert.Throws<FormatException>(() => PositionedJson.Parse("{} {}"));
  }

  [Fact]
  public void StrictNodeDropsCommentsAndTakesTheLastRepeatedKey() {
    var node = PositionedJson
      .Parse("{ \"a\": 1, // x\n \"a\": 2, \"b\": [true, null,], }")
      .ToJsonNode()!;
    Assert.Equal("""{"a":2,"b":[true,null]}""", node.ToJsonString());
  }
}
