using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Text.Json.Nodes;
using Newtonsoft.Json.Linq;

namespace ExpandedLib.Assets;

/// <summary>The shape of a <see cref="PositionedValue"/>.</summary>
public enum JsonKind {
  Object,
  Array,
  String,
  Number,
  Bool,
  Null,
}

/// <summary>One <c>key: value</c> pair of a <see cref="PositionedValue"/> object, with the key's own
/// span.</summary>
/// <param name="Key">The key with its quotes and escapes resolved.</param>
/// <param name="KeyStart">Offset of the key's first character, quote included.</param>
/// <param name="KeyEnd">Offset one past the key's last character.</param>
/// <param name="Value">The member's value.</param>
public sealed record JsonMember(
  string Key,
  int KeyStart,
  int KeyEnd,
  PositionedValue Value
);

/// <summary>
/// One value of a parsed document with the half-open span <c>[Start, End)</c> it occupies in the
/// source text, comments and whitespace around it excluded.
/// </summary>
public sealed class PositionedValue {
  /// <summary>What the value is.</summary>
  public JsonKind Kind { get; }

  /// <summary>Offset of the value's first character.</summary>
  public int Start { get; }

  /// <summary>Offset one past the value's last character.</summary>
  public int End { get; }

  /// <summary>The members of an object, in source order; empty for any other kind.</summary>
  public IReadOnlyList<JsonMember> Members { get; }

  /// <summary>The elements of an array, in source order; empty for any other kind.</summary>
  public IReadOnlyList<PositionedValue> Items { get; }

  /// <summary>The raw source text of a number or bool, or the decoded text of a string; null
  /// for the other kinds.</summary>
  public string? Text { get; }

  internal PositionedValue(
    JsonKind kind,
    int start,
    int end,
    IReadOnlyList<JsonMember>? members = null,
    IReadOnlyList<PositionedValue>? items = null,
    string? text = null
  ) {
    Kind = kind;
    Start = start;
    End = end;
    Members = members ?? [];
    Items = items ?? [];
    Text = text;
  }

  /// <summary>The value of the member named <paramref name="key"/> (the last one when a key
  /// repeats, as the game's reader does), or null when this is not an object or has no such
  /// member.</summary>
  public PositionedValue? Get(string key) =>
    Members.LastOrDefault(m => m.Key == key)?.Value;
}

/// <summary>
/// A JSON document kept as its source text together with the span of every value in it, read the
/// way the game reads its assets: <c>//</c> and <c>/* */</c> comments, trailing commas, unquoted
/// object keys and single-quoted strings are accepted. An edit replaces one value's span and
/// leaves every other character of the file as it was, so comments, key order and layout survive.
/// Instances are immutable; an edit returns a new document.
/// </summary>
public sealed class PositionedJson {
  /// <summary>The source text, byte-for-byte as given to <see cref="Parse"/>.</summary>
  public string Text { get; }

  /// <summary>The document's top-level value.</summary>
  public PositionedValue Root { get; }

  private PositionedJson(string text, PositionedValue root) {
    Text = text;
    Root = root;
  }

  /// <summary>Parses <paramref name="text"/> into a document.</summary>
  /// <exception cref="FormatException">The text is not a single JSON value; the message names
  /// the line and column.</exception>
  public static PositionedJson Parse(string text) {
    var reader = new Reader(text);
    reader.SkipTrivia();
    var root = reader.ReadValue();
    reader.SkipTrivia();
    if (!reader.AtEnd)
      throw reader.Fail("unexpected text after the top-level value");
    return new PositionedJson(text, root);
  }

  /// <summary>Resolves an RFC 6901 JSON pointer (<c>""</c> is the root, <c>/a/0</c> the first
  /// element of member <c>a</c>) to a value, or null when any step is missing.</summary>
  public PositionedValue? Find(string pointer) {
    var current = Root;
    foreach (string token in Tokens(pointer)) {
      if (current.Kind == JsonKind.Object) {
        var next = current.Get(token);
        if (next == null)
          return null;
        current = next;
      } else if (
          current.Kind == JsonKind.Array
          && int.TryParse(
            token,
            NumberStyles.None,
            CultureInfo.InvariantCulture,
            out int index
          )
          && index < current.Items.Count
        ) {
        current = current.Items[index];
      } else {
        return null;
      }
    }
    return current;
  }

  /// <summary>Returns a document in which the value at <paramref name="pointer"/> is replaced
  /// by <paramref name="value"/> written compactly; every character outside that value's span is
  /// unchanged.</summary>
  /// <exception cref="KeyNotFoundException">The pointer resolves to nothing.</exception>
  public PositionedJson SetValue(string pointer, JToken value) {
    var target =
      Find(pointer)
      ?? throw new KeyNotFoundException($"No value at '{pointer}'");
    string replacement = value.ToString(Newtonsoft.Json.Formatting.None);
    return Parse(
      string.Concat(
        Text.AsSpan(0, target.Start),
        replacement,
        Text.AsSpan(target.End)
      )
    );
  }

  /// <summary>The 1-based line and column of <paramref name="offset"/> in <see cref="Text"/>;
  /// an offset past the end reports the end.</summary>
  public (int Line, int Column) LineColumn(int offset) =>
    Reader.LineColumn(Text, offset);

  /// <summary>The document as strict JSON for a validator: comments and trailing commas gone,
  /// a repeated key resolved to its last value.</summary>
  public JsonNode? ToJsonNode() => ToNode(Root);

  private JsonNode? ToNode(PositionedValue value) {
    switch (value.Kind) {
      case JsonKind.Object:
        var obj = new JsonObject();
        foreach (var m in value.Members)
          obj[m.Key] = ToNode(m.Value);
        return obj;
      case JsonKind.Array:
        var arr = new JsonArray();
        foreach (var item in value.Items)
          arr.Add(ToNode(item));
        return arr;
      case JsonKind.String:
        return System.Text.Json.Nodes.JsonValue.Create(value.Text!);
      case JsonKind.Bool:
        return JsonNode.Parse(value.Text!);
      case JsonKind.Number:
        return JsonNode.Parse(value.Text!.TrimStart('+'));
      default:
        return null;
    }
  }

  private static IEnumerable<string> Tokens(string pointer) {
    if (pointer.Length == 0)
      yield break;
    if (pointer[0] != '/')
      throw new ArgumentException(
        $"'{pointer}' is not a JSON pointer",
        nameof(pointer)
      );
    foreach (string raw in pointer[1..].Split('/'))
      yield return raw.Replace("~1", "/").Replace("~0", "~");
  }

  private sealed class Reader(string text) {
    private int _pos;

    public bool AtEnd => _pos >= text.Length;

    public static (int, int) LineColumn(string text, int offset) {
      int line = 1,
        col = 1;
      for (int i = 0; i < Math.Min(offset, text.Length); i++) {
        if (text[i] == '\n') {
          line++;
          col = 1;
        } else {
          col++;
        }
      }
      return (line, col);
    }

    public FormatException Fail(string message) {
      var (line, col) = LineColumn(text, _pos);
      return new FormatException($"{message} (line {line}, column {col})");
    }

    public void SkipTrivia() {
      while (_pos < text.Length) {
        char c = text[_pos];
        if (char.IsWhiteSpace(c) || c == '\uFEFF') {
          _pos++;
        } else if (c == '/' && Peek(1) == '/') {
          while (_pos < text.Length && text[_pos] != '\n')
            _pos++;
        } else if (c == '/' && Peek(1) == '*') {
          int close = text.IndexOf("*/", _pos + 2, StringComparison.Ordinal);
          if (close < 0)
            throw Fail("unterminated comment");
          _pos = close + 2;
        } else {
          return;
        }
      }
    }

    private char Peek(int ahead) =>
      _pos + ahead < text.Length ? text[_pos + ahead] : '\0';

    public PositionedValue ReadValue() {
      if (AtEnd)
        throw Fail("unexpected end of text");
      char c = text[_pos];
      int start = _pos;
      if (c == '{')
        return ReadObject();
      if (c == '[')
        return ReadArray();
      if (c == '"' || c == '\'') {
        string s = ReadString();
        return new PositionedValue(JsonKind.String, start, _pos, text: s);
      }
      string word = ReadBare();
      if (word.Length == 0)
        throw Fail($"unexpected '{c}'");
      switch (word) {
        case "true":
        case "false":
          return new PositionedValue(JsonKind.Bool, start, _pos, text: word);
        case "null":
          return new PositionedValue(JsonKind.Null, start, _pos);
      }
      if (
        !double.TryParse(
          word,
          NumberStyles.Float,
          CultureInfo.InvariantCulture,
          out _
        )
      ) {
        _pos = start;
        throw Fail($"'{word}' is not a value");
      }
      return new PositionedValue(JsonKind.Number, start, _pos, text: word);
    }

    private string ReadBare() {
      int start = _pos;
      while (
        _pos < text.Length
        && (char.IsLetterOrDigit(text[_pos]) || "+-._$".Contains(text[_pos]))
      )
        _pos++;
      return text[start.._pos];
    }

    private PositionedValue ReadObject() {
      int start = _pos++;
      var members = new List<JsonMember>();
      while (true) {
        SkipTrivia();
        if (AtEnd)
          throw Fail("unterminated object");
        if (text[_pos] == '}') {
          _pos++;
          break;
        }
        int keyStart = _pos;
        string key =
          text[_pos] is '"' or '\'' ? ReadString()
          : ReadBare() is { Length: > 0 } bare ? bare
          : throw Fail("expected a key");
        int keyEnd = _pos;
        SkipTrivia();
        if (AtEnd || text[_pos] != ':')
          throw Fail($"expected ':' after key '{key}'");
        _pos++;
        SkipTrivia();
        members.Add(new JsonMember(key, keyStart, keyEnd, ReadValue()));
        SkipTrivia();
        if (!AtEnd && text[_pos] == ',')
          _pos++;
        else if (AtEnd || text[_pos] != '}')
          throw Fail("expected ',' or '}'");
      }
      return new PositionedValue(
        JsonKind.Object,
        start,
        _pos,
        members: members
      );
    }

    private PositionedValue ReadArray() {
      int start = _pos++;
      var items = new List<PositionedValue>();
      while (true) {
        SkipTrivia();
        if (AtEnd)
          throw Fail("unterminated array");
        if (text[_pos] == ']') {
          _pos++;
          break;
        }
        items.Add(ReadValue());
        SkipTrivia();
        if (!AtEnd && text[_pos] == ',')
          _pos++;
        else if (AtEnd || text[_pos] != ']')
          throw Fail("expected ',' or ']'");
      }
      return new PositionedValue(JsonKind.Array, start, _pos, items: items);
    }

    private string ReadString() {
      char quote = text[_pos++];
      var sb = new StringBuilder();
      while (true) {
        if (AtEnd)
          throw Fail("unterminated string");
        char c = text[_pos++];
        if (c == quote)
          return sb.ToString();
        if (c != '\\') {
          sb.Append(c);
          continue;
        }
        if (AtEnd)
          throw Fail("unterminated string");
        char e = text[_pos++];
        switch (e) {
          case 'n':
            sb.Append('\n');
            break;
          case 't':
            sb.Append('\t');
            break;
          case 'r':
            sb.Append('\r');
            break;
          case 'b':
            sb.Append('\b');
            break;
          case 'f':
            sb.Append('\f');
            break;
          case 'u':
            if (
              _pos + 4 > text.Length
              || !int.TryParse(
                text.AsSpan(_pos, 4),
                NumberStyles.HexNumber,
                CultureInfo.InvariantCulture,
                out int code
              )
            )
              throw Fail("bad \\u escape");
            sb.Append((char)code);
            _pos += 4;
            break;
          default:
            sb.Append(e);
            break;
        }
      }
    }
  }
}
