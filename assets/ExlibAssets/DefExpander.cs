using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;

namespace ExpandedLib.Assets;

/// <summary>A definition expanded to vanilla JSON.</summary>
/// <param name="RelativePath">Where the file goes below the mod's <c>assets/&lt;domain&gt;</c>
/// folder, with <c>/</c> separators: <c>blocktypes/forming/shaper.json</c>.</param>
/// <param name="Text">The file's text: two-space indent, <c>\n</c> line ends, no final
/// newline.</param>
public sealed record ExpandedDef(string RelativePath, string Text);

/// <summary>
/// Expands compact definitions (schema <c>def.1.json</c>) to vanilla blocktype, itemtype and
/// recipe JSON. The output follows the source's key order, so one source always gives the same
/// bytes and a changed source changes only the lines it names.
/// </summary>
/// <remarks>
/// An archetype is a file of shared rows. A definition naming one gets its rows as follows: the
/// definition's keys keep their order; a key whose value is null takes the row of that name at
/// its own place; the <c>archetype</c> key marks the place of every row the definition does not
/// name; a non-null key of a row's name replaces that row.
/// </remarks>
public sealed class DefExpander {
  private static readonly string[] SideStates = ["n", "e", "s", "w"];
  private static readonly int[] SideRotations = [0, 270, 180, 90];

  private readonly string _domain;
  private readonly SchemaCheck _schema;
  private readonly DefGenerators _generators;
  private readonly Dictionary<string, (string Kind, JObject Rows)> _archetypes =
    new();

  /// <summary>An expander for the mod <paramref name="domain"/>.</summary>
  /// <param name="domain">The mod's domain: the creative tab of a tab pattern, the domain of
  /// a generated code or ingredient name.</param>
  /// <param name="schema">The compiled <c>def.1.json</c>.</param>
  /// <param name="generators">The generators definitions may call.</param>
  public DefExpander(
    string domain,
    SchemaCheck schema,
    DefGenerators generators
  ) {
    _domain = domain;
    _schema = schema;
    _generators = generators;
  }

  /// <summary>Registers an archetype file under <paramref name="name"/>.</summary>
  /// <param name="name">The archetype's name as definitions write it, <c>domain:name</c>.</param>
  /// <param name="file">The file's path, for messages.</param>
  /// <param name="text">The file's text.</param>
  /// <exception cref="DefException">The text is not an archetype file of schema 1.</exception>
  public void AddArchetype(string name, string file, string text) {
    var doc = Parse(file, text);
    if (doc.Root.Get("rows") == null)
      throw Fail(file, doc, "", "an archetype file has a rows object");
    var root = (JObject)ToToken(doc.Root);
    _archetypes[name] = ((string)root["kind"]!, (JObject)root["rows"]!);
  }

  /// <summary>Expands every definition below <paramref name="defsRoot"/>, in path order.
  /// Files of <c>archetypes/</c> are the archetypes of this domain, named after the file.</summary>
  /// <param name="defsRoot">A mod's <c>defs</c> folder.</param>
  /// <exception cref="DefException">A file does not expand.</exception>
  public IReadOnlyList<ExpandedDef> ExpandTree(string defsRoot) {
    var files = Directory
      .EnumerateFiles(defsRoot, "*.json", SearchOption.AllDirectories)
      .Select(f => (Path: f, Relative: RelativeTo(defsRoot, f)))
      .OrderBy(f => f.Relative, StringComparer.Ordinal)
      .ToList();
    foreach (var f in files.Where(f => f.Relative.StartsWith("archetypes/")))
      AddArchetype(
        $"{_domain}:{Path.GetFileNameWithoutExtension(f.Path)}",
        f.Path,
        File.ReadAllText(f.Path)
      );
    return
    [
      .. files
        .Where(f => !f.Relative.StartsWith("archetypes/"))
        .Select(f => Expand(f.Path, f.Relative, File.ReadAllText(f.Path))),
    ];
  }

  /// <summary>Expands one definition.</summary>
  /// <param name="file">The file's path, for messages.</param>
  /// <param name="relativePath">The file's path below the <c>defs</c> folder, <c>/</c>
  /// separators; it decides where the output goes.</param>
  /// <param name="text">The file's text.</param>
  /// <exception cref="DefException">The text is not JSON, breaks the schema, is an archetype
  /// file, or names an archetype, generator or row that does not exist.</exception>
  public ExpandedDef Expand(string file, string relativePath, string text) {
    var doc = Parse(file, text);
    var source = (JObject)ToToken(doc.Root);
    string kind = (string)source["kind"]!;
    if (source.ContainsKey("rows"))
      throw Fail(file, doc, "/rows", "an archetype file is not expanded");
    JToken output =
      kind == "recipe" ? Recipes(source) : Definition(file, doc, source, kind);
    string folder = kind switch {
      "block" => "blocktypes",
      "item" => "itemtypes",
      _ => "recipes",
    };
    return new ExpandedDef($"{folder}/{relativePath}", Write(output));
  }

  private PositionedJson Parse(string file, string text) {
    PositionedJson doc;
    try {
      doc = PositionedJson.Parse(text);
    } catch (FormatException e) {
      throw new DefException(file, [new SchemaFinding("", e.Message, 0, 0)]);
    }
    var findings = _schema.Check(doc);
    if (findings.Count > 0)
      throw new DefException(file, findings);
    return doc;
  }

  private static DefException Fail(
    string file,
    PositionedJson doc,
    string pointer,
    string message
  ) {
    var (line, column) = doc.Find(pointer) is { } at
      ? doc.LineColumn(at.Start)
      : (0, 0);
    return new DefException(
      file,
      [new SchemaFinding(pointer, message, line, column)]
    );
  }

  private static string RelativeTo(string root, string path) =>
    Path.GetRelativePath(root, path).Replace('\\', '/');

  private JObject Definition(
    string file,
    PositionedJson doc,
    JObject source,
    string kind
  ) {
    var merged = Resolve(file, doc, source, kind);
    var output = new JObject();
    foreach (var member in merged.Properties()) {
      string key = member.Name;
      JToken value = member.Value;
      switch (key) {
        case "schema" or "kind" or "archetype":
          break;
        case "material":
          output["blockmaterial"] = value;
          break;
        case "variants":
          output["variantgroups"] = Variants((JObject)value);
          break;
        case "shape":
          output["shape"] = Shape(file, doc, value, merged["stages"]);
          break;
        case "textures":
          output["textures"] = Textures((JObject)value);
          break;
        case "tab":
          output["creativeinventory"] = Tab(value);
          break;
        case "layout":
          if (output["attributes"] is JObject existing)
            existing.AddFirst(new JProperty("layout", value));
          else
            output["attributes"] = new JObject { ["layout"] = value };
          break;
        case "attributes":
          if (output["attributes"] is JObject layout)
            foreach (var p in ((JObject)value).Properties())
              layout[p.Name] = p.Value.DeepClone();
          else
            output["attributes"] = value.DeepClone();
          break;
        case "behaviors" or "entityBehaviors":
          Behaviors(output, key, (JArray)value);
          break;
        case "stages":
          Behaviors(
            output,
            "entityBehaviors",
            [Stages(file, doc, (JArray)value)]
          );
          break;
        default:
          output[key] = value.DeepClone();
          break;
      }
    }
    return output;
  }

  private JObject Resolve(
    string file,
    PositionedJson doc,
    JObject source,
    string kind
  ) {
    JObject? rows = null;
    if (source["archetype"] is { } named) {
      string name = (string)named!;
      if (!_archetypes.TryGetValue(name, out var archetype))
        throw Fail(file, doc, "/archetype", $"no archetype '{name}'");
      if (archetype.Kind != kind)
        throw Fail(
          file,
          doc,
          "/archetype",
          $"archetype '{name}' is of kind {archetype.Kind}, not {kind}"
        );
      rows = archetype.Rows;
    }
    var merged = new JObject();
    foreach (var member in source.Properties()) {
      if (member.Name == "archetype") {
        merged["archetype"] = member.Value;
        foreach (
          var row in rows!.Properties().Where(r => !source.ContainsKey(r.Name))
        )
          merged[row.Name] = row.Value.DeepClone();
      } else if (member.Value.Type == JTokenType.Null) {
        merged[member.Name] =
          rows?[member.Name]?.DeepClone()
          ?? throw Fail(
            file,
            doc,
            "/" + member.Name,
            rows == null
              ? "null takes a row of an archetype; the definition names none"
              : $"the archetype has no row '{member.Name}'"
          );
      } else {
        merged[member.Name] = member.Value;
      }
    }
    return merged;
  }

  private static JArray Variants(JObject variants) =>
    [
      .. variants
        .Properties()
        .Select(g =>
          g.Value is JArray states
            ? new JObject { ["code"] = g.Name, ["states"] = states.DeepClone() }
            : new JObject
            {
              ["code"] = g.Name,
              ["loadFromProperties"] = g.Value.DeepClone(),
            }
        ),
    ];

  private static JToken Shape(
    string file,
    PositionedJson doc,
    JToken value,
    JToken? stages
  ) {
    if (value is not JObject shape)
      return new JObject { ["base"] = value };
    var output = new JObject();
    foreach (var member in shape.Properties())
      switch (member.Name) {
        case "spun":
          output["rotateYByType"] = new JObject(
            SideStates.Select(
              (s, i) => new JProperty("*-" + s, SideRotations[i])
            )
          );
          break;
        case "selective":
          int at = (int)member.Value["stage"]!;
          if (stages is not JArray list || at >= list.Count)
            throw Fail(
              file,
              doc,
              "/shape/selective/stage",
              $"the definition has no stage {at}"
            );
          output["selectiveElements"] = new JArray(
            list[at]["elements"]?.Select(e => (JToken)((string)e! + "/*")) ?? []
          );
          break;
        default:
          output[member.Name] = member.Value.DeepClone();
          break;
      }
    return output;
  }

  private static JObject Textures(JObject textures) =>
    new(
      textures
        .Properties()
        .Select(t => new JProperty(
          t.Name,
          t.Value is JValue
            ? new JObject { ["base"] = t.Value }
            : t.Value.DeepClone()
        ))
    );

  private JObject Tab(JToken value) {
    if (value is JValue)
      return new JObject {
        ["general"] = new JArray(value),
        [_domain] = new JArray(value),
      };
    return new JObject(
      ((JObject)value)
        .Properties()
        .Select(t => new JProperty(
          t.Name,
          t.Value is JArray ? t.Value.DeepClone() : new JArray(t.Value)
        ))
    );
  }

  private static void Behaviors(JObject output, string key, JArray entries) {
    if (output[key] is not JArray list)
      output[key] = list = new JArray();
    foreach (var entry in entries)
      list.Add(
        entry is JValue ? new JObject { ["name"] = entry } : entry.DeepClone()
      );
  }

  private JObject Stages(string file, PositionedJson doc, JArray stages) {
    var list = new JArray();
    for (int i = 0; i < stages.Count; i++) {
      var stage = new JObject();
      foreach (var member in ((JObject)stages[i]).Properties())
        switch (member.Name) {
          case "bill":
            var bill = (JArray)member.Value;
            stage["requireStacks"] = new JArray(
              bill.Select(
                (b, n) =>
                  Payment(file, doc, $"/stages/{i}/bill/{n}", (JObject)b)
              )
            );
            break;
          case "elements":
            stage["addElements"] = member.Value.DeepClone();
            break;
          case "hide":
            stage["removeElements"] = member.Value.DeepClone();
            break;
          default:
            stage[member.Name] = member.Value.DeepClone();
            break;
        }
      list.Add(stage);
    }
    return new JObject {
      ["name"] = "ExRightClickConstructable",
      ["properties"] = new JObject { ["stages"] = list },
    };
  }

  private JToken Payment(
    string file,
    PositionedJson doc,
    string pointer,
    JObject entry
  ) {
    if (entry.ContainsKey("code"))
      return Ingredient(entry, true);
    var call = entry.Properties().First();
    string key = call.Name;
    var generator =
      _generators.Find(key)
      ?? throw Fail(file, doc, $"{pointer}/{key}", $"no generator '{key}'");
    try {
      return generator(new DefGeneratorContext(_domain), call.Value);
    } catch (ArgumentException e) {
      throw Fail(file, doc, $"{pointer}/{key}", e.Message);
    }
  }

  private JObject Ingredient(JToken value, bool named) {
    var entry = value is JObject o ? o : new JObject { ["code"] = value };
    var output = new JObject {
      ["type"] = entry["type"] ?? "item",
      ["code"] = entry["code"],
      ["quantity"] = entry["quantity"] ?? 1,
    };
    if (named && entry["name"] is { } name)
      output["name"] = ((string)name!).Contains(':')
        ? name
        : $"{_domain}:rcc-ingredient-{name}";
    foreach (
      var p in entry
        .Properties()
        .Where(p => p.Name is not ("type" or "code" or "quantity" or "name"))
    )
      output[p.Name] = p.Value.DeepClone();
    return output;
  }

  private JToken Recipes(JObject source) {
    var recipes = new JArray();
    foreach (JObject recipe in (JArray)source["recipes"]!) {
      var output = new JObject();
      foreach (var member in recipe.Properties())
        output[member.Name] = member.Name switch {
          "output" => Ingredient(member.Value, false),
          "ingredients" => new JObject(
            ((JObject)member.Value)
              .Properties()
              .Select(p => new JProperty(p.Name, Ingredient(p.Value, false)))
          ),
          _ => member.Value.DeepClone(),
        };
      recipes.Add(output);
    }
    return recipes;
  }

  private static string Write(JToken token) {
    var text = new StringWriter { NewLine = "\n" };
    using (
      var writer = new JsonTextWriter(text) {
        Formatting = Formatting.Indented,
        Indentation = 2,
      }
    )
      token.WriteTo(writer);
    return text.ToString();
  }

  private static JToken ToToken(PositionedValue value) =>
    value.Kind switch {
      JsonKind.Object => new JObject(
        value.Members.Select(m => new JProperty(m.Key, ToToken(m.Value)))
      ),
      JsonKind.Array => new JArray(value.Items.Select(ToToken)),
      JsonKind.String => new JValue(value.Text),
      JsonKind.Bool => new JValue(value.Text == "true"),
      JsonKind.Number => long.TryParse(
        value.Text,
        NumberStyles.AllowLeadingSign,
        CultureInfo.InvariantCulture,
        out long whole
      )
        ? new JValue(whole)
        : new JValue(double.Parse(value.Text!, CultureInfo.InvariantCulture)),
      _ => JValue.CreateNull(),
    };
}
