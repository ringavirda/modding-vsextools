using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;

namespace ExpandedLib.Assets;

/// <summary>What an asset file is, decided by where it sits under <c>assets/&lt;domain&gt;/</c>.</summary>
public enum AssetKind {
  Layout,
  Surface,
  Job,
  JobMachine,
  Catalogue,
  BlockType,
  ItemType,
  Recipe,
  Handbook,
  Lang,
  Shape,
  Texture,
  Patch,
  CompactDefinition,
  Other,
}

/// <summary>One file of a mod.</summary>
/// <param name="Kind">The file's kind.</param>
/// <param name="Domain">The first folder under <c>assets/</c>, or the mod's own id for a compact
/// definition.</param>
/// <param name="Path">Forward-slash path below the kind's folder, extension included
/// (<c>shaper/shaper.json</c> for a layout); for <see cref="AssetKind.Other"/>, below the
/// domain.</param>
/// <param name="FullPath">The file's path on disk.</param>
public sealed record AssetEntry(
  AssetKind Kind,
  string Domain,
  string Path,
  string FullPath
) {
  /// <summary>The game's <c>domain:path</c> address without the extension.</summary>
  public string Location =>
    Domain
    + ":"
    + (
      System.IO.Path.GetExtension(Path).Length > 0
        ? Path[..^System.IO.Path.GetExtension(Path).Length]
        : Path
    );
}

/// <summary>What a <see cref="AssetReference"/> points at.</summary>
public enum ReferenceKind {
  /// <summary>A <c>attributes.layout</c> address, naming a layout file.</summary>
  Layout,

  /// <summary>A block or item code in a recipe, naming a block type or item type.</summary>
  Code,

  /// <summary>A job id in a <c>job</c> or <c>jobs</c> member, naming a job or one of its
  /// aliases.</summary>
  Job,

  /// <summary>An element name in a layout or surface, written as <c>shape#element</c>, naming an
  /// element of that shape.</summary>
  Element,
}

/// <summary>How far a reference could be followed inside the mod.</summary>
public enum Resolution {
  /// <summary>The target exists in this mod.</summary>
  Resolved,

  /// <summary>The target names a domain this mod has no assets in, or a code from another
  /// mod; not checked.</summary>
  External,

  /// <summary>The target is in this mod's domain and does not exist.</summary>
  Missing,
}

/// <summary>One reference from a file to another asset, a code, a job or a shape element.</summary>
/// <param name="From">The file holding the reference.</param>
/// <param name="Kind">What the reference points at.</param>
/// <param name="Target">The reference as written (<c>shape#element</c> for an element).</param>
/// <param name="Pointer">JSON pointer to the referring value in <paramref name="From"/>.</param>
/// <param name="Resolution">Whether the target was found.</param>
public sealed record AssetReference(
  AssetEntry From,
  ReferenceKind Kind,
  string Target,
  string Pointer,
  Resolution Resolution
);

/// <summary>A file that could not be parsed.</summary>
public sealed record AssetProblem(AssetEntry Entry, string Message);

/// <summary>
/// Every asset of one mod folder, by kind, and the references between them. The folder rules are
/// those of the asset formats: below <c>assets/&lt;domain&gt;/</c>, <c>layouts/</c>,
/// <c>surfaces/</c>, <c>config/jobs/</c>, <c>config/jobmachines/</c>, any other
/// <c>config/&lt;catalogue&gt;/</c>, <c>blocktypes/</c>, <c>itemtypes/</c>, <c>recipes/</c>,
/// <c>handbook/</c>, <c>lang/</c>, <c>shapes/</c>, <c>textures/</c> and <c>patches/</c>; and
/// <c>defs/</c> beside <c>assets/</c> for compact definitions.
/// <para>
/// A code reference matches a definition whose code equals it or is a hyphen-separated prefix of
/// it (<c>ingot</c> serves <c>ingot-copper</c>); variants are not expanded. A reference to an
/// address in a domain the mod has no assets in is <see cref="Resolution.External"/>.
/// </para>
/// </summary>
public sealed class AssetIndex {
  private readonly List<AssetEntry> _entries = [];
  private readonly List<AssetReference> _references = [];
  private readonly List<AssetProblem> _problems = [];
  private readonly Dictionary<string, PositionedJson> _documents = new(
    StringComparer.Ordinal
  );

  /// <summary>The mod folder's id from its <c>modinfo.json</c>.</summary>
  public string ModId { get; }

  /// <summary>Every file, in path order.</summary>
  public IReadOnlyList<AssetEntry> Entries => _entries;

  /// <summary>Every reference found, in file order.</summary>
  public IReadOnlyList<AssetReference> References => _references;

  /// <summary>JSON files that failed to parse; they hold no references.</summary>
  public IReadOnlyList<AssetProblem> Problems => _problems;

  /// <summary>Every block and item code the mod defines, as <c>domain:code</c>.</summary>
  public IReadOnlySet<string> Definitions { get; private set; } =
    new HashSet<string>();

  /// <summary>Every job id and alias the mod defines, as written.</summary>
  public IReadOnlySet<string> JobIds { get; private set; } =
    new HashSet<string>();

  private AssetIndex(string modId) {
    ModId = modId;
  }

  /// <summary>Opens the mod in <paramref name="modFolder"/> and indexes it. The folder is the
  /// mod's project folder, holding <c>modinfo.json</c> itself or in its <c>src/</c>, and
  /// <c>assets/</c> beside it.</summary>
  /// <exception cref="FileNotFoundException">The folder does not exist.</exception>
  /// <exception cref="InvalidDataException"><c>modinfo.json</c> is missing or has no
  /// <c>modid</c>.</exception>
  public static AssetIndex Open(string modFolder) {
    if (!Directory.Exists(modFolder))
      throw new FileNotFoundException($"No such mod folder: {modFolder}");
    string root = Path.GetFullPath(modFolder);
    string modinfo = Path.Combine(root, "modinfo.json");
    if (!File.Exists(modinfo))
      modinfo = Path.Combine(root, "src", "modinfo.json");
    if (!File.Exists(modinfo))
      throw new InvalidDataException($"{modFolder}: no modinfo.json found");
    string? modId = PositionedJson
      .Parse(File.ReadAllText(modinfo))
      .Root.Get("modid")
      ?.Text;
    if (string.IsNullOrEmpty(modId))
      throw new InvalidDataException($"{modinfo}: no 'modid' field");
    var index = new AssetIndex(modId);
    index.Scan(root);
    return index;
  }

  /// <summary>The files of one kind.</summary>
  public IEnumerable<AssetEntry> OfKind(AssetKind kind) =>
    _entries.Where(e => e.Kind == kind);

  /// <summary>The file of <paramref name="kind"/> at <paramref name="domain"/> and
  /// <paramref name="path"/> (extension included, forward slashes), or null.</summary>
  public AssetEntry? Find(AssetKind kind, string domain, string path) =>
    _entries.FirstOrDefault(e =>
      e.Kind == kind && e.Domain == domain && e.Path == path
    );

  /// <summary>The references that point at <paramref name="target"/>, as written.</summary>
  public IEnumerable<AssetReference> ReferencesTo(string target) =>
    _references.Where(r => r.Target == target);

  /// <summary>The names of the elements of a shape, nested ones included; empty when the
  /// shape is not in the mod or has none.</summary>
  public IReadOnlyList<string> ElementNames(string domain, string shapePath) {
    var entry = Find(AssetKind.Shape, domain, shapePath + ".json");
    if (entry == null || !_documents.TryGetValue(entry.FullPath, out var doc))
      return [];
    var names = new List<string>();
    CollectElements(doc.Root.Get("elements"), names);
    return names;
  }

  private static void CollectElements(PositionedValue? list, List<string> names) {
    if (list is not { Kind: JsonKind.Array })
      return;
    foreach (var el in list.Items) {
      if (el.Get("name")?.Text is { } name)
        names.Add(name);
      CollectElements(el.Get("children"), names);
    }
  }

  private void Scan(string root) {
    string assets = Path.Combine(root, "assets");
    if (Directory.Exists(assets))
      foreach (string domainDir in Directory.GetDirectories(assets).Order())
        foreach (
          string file in Directory
            .EnumerateFiles(domainDir, "*", SearchOption.AllDirectories)
            .Order(StringComparer.Ordinal)
        )
          _entries.Add(Classify(Path.GetFileName(domainDir), domainDir, file));

    string defs = Path.Combine(root, "defs");
    if (Directory.Exists(defs))
      foreach (
        string file in Directory
          .EnumerateFiles(defs, "*.json", SearchOption.AllDirectories)
          .Order(StringComparer.Ordinal)
      )
        _entries.Add(
          new AssetEntry(
            AssetKind.CompactDefinition,
            ModId,
            Rel(defs, file),
            file
          )
        );

    foreach (var entry in _entries)
      if (entry.FullPath.EndsWith(".json", StringComparison.Ordinal))
        try {
          _documents[entry.FullPath] = PositionedJson.Parse(
            File.ReadAllText(entry.FullPath)
          );
        } catch (FormatException e) {
          _problems.Add(new AssetProblem(entry, e.Message));
        }

    var definitions = new HashSet<string>();
    var jobIds = new HashSet<string>();
    foreach (var entry in _entries) {
      if (!_documents.TryGetValue(entry.FullPath, out var doc))
        continue;
      if (
        entry.Kind is AssetKind.BlockType or AssetKind.ItemType
        && doc.Root.Get("code")?.Text is { } code
      )
        definitions.Add(entry.Domain + ":" + code);
      if (entry.Kind == AssetKind.Job) {
        if (doc.Root.Get("id")?.Text is { } id)
          jobIds.Add(id);
        foreach (var alias in doc.Root.Get("aliases")?.Items ?? [])
          if (alias.Text is { } a)
            jobIds.Add(a);
      }
    }
    Definitions = definitions;
    JobIds = jobIds;

    var domains = _entries
      .Where(e => e.Kind != AssetKind.CompactDefinition)
      .Select(e => e.Domain)
      .ToHashSet();
    foreach (var entry in _entries)
      if (_documents.TryGetValue(entry.FullPath, out var doc))
        Walk(entry, doc.Root, "", false, domains);
  }

  private static string Rel(string root, string file) =>
    Path.GetRelativePath(root, file).Replace('\\', '/');

  private static AssetEntry Classify(
    string domain,
    string domainDir,
    string file
  ) {
    string rel = Rel(domainDir, file);
    string[] parts = rel.Split('/');
    string below(int n) => string.Join('/', parts.Skip(n));
    bool json = rel.EndsWith(".json", StringComparison.Ordinal);
    AssetKind Pick(AssetKind kind) =>
      kind switch {
        AssetKind.Texture or AssetKind.Handbook => kind,
        _ => json ? kind : AssetKind.Other,
      };
    return parts[0] switch {
      "layouts" when parts.Length > 1 => new(
        Pick(AssetKind.Layout),
        domain,
        below(1),
        file
      ),
      "surfaces" when parts.Length > 1 => new(
        Pick(AssetKind.Surface),
        domain,
        below(1),
        file
      ),
      "config" when parts.Length > 2 && parts[1] == "jobs" => new(
        Pick(AssetKind.Job),
        domain,
        below(2),
        file
      ),
      "config" when parts.Length > 2 && parts[1] == "jobmachines" => new(
        Pick(AssetKind.JobMachine),
        domain,
        below(2),
        file
      ),
      "config" when parts.Length > 2 => new(
        Pick(AssetKind.Catalogue),
        domain,
        below(2),
        file
      ),
      "blocktypes" when parts.Length > 1 => new(
        Pick(AssetKind.BlockType),
        domain,
        below(1),
        file
      ),
      "itemtypes" when parts.Length > 1 => new(
        Pick(AssetKind.ItemType),
        domain,
        below(1),
        file
      ),
      "recipes" when parts.Length > 1 => new(
        Pick(AssetKind.Recipe),
        domain,
        below(1),
        file
      ),
      "handbook" when parts.Length > 1 => new(
        Pick(AssetKind.Handbook),
        domain,
        below(1),
        file
      ),
      "lang" when parts.Length > 1 => new(
        Pick(AssetKind.Lang),
        domain,
        below(1),
        file
      ),
      "shapes" when parts.Length > 1 => new(
        Pick(AssetKind.Shape),
        domain,
        below(1),
        file
      ),
      "textures" when parts.Length > 1 => new(
        AssetKind.Texture,
        domain,
        below(1),
        file
      ),
      "patches" when parts.Length > 1 => new(
        Pick(AssetKind.Patch),
        domain,
        below(1),
        file
      ),
      _ => new(AssetKind.Other, domain, rel, file),
    };
  }

  private void Walk(
    AssetEntry from,
    PositionedValue value,
    string pointer,
    bool inAttributes,
    HashSet<string> domains
  ) {
    foreach (var m in value.Members) {
      string at = pointer + "/" + m.Key.Replace("~", "~0").Replace("/", "~1");
      bool attrs = inAttributes || m.Key.StartsWith("attributes");
      if (m.Value.Text is { } text && m.Value.Kind == JsonKind.String)
        Reference(from, m.Key, text, at, attrs, domains);
      else if (m.Value.Kind == JsonKind.Array)
        for (int i = 0; i < m.Value.Items.Count; i++) {
          var item = m.Value.Items[i];
          if (item.Kind == JsonKind.String && item.Text is { } t)
            Reference(from, m.Key, t, at + "/" + i, attrs, domains);
        }
      Walk(from, m.Value, at, attrs, domains);
    }
    for (int i = 0; i < value.Items.Count; i++)
      Walk(from, value.Items[i], pointer + "/" + i, inAttributes, domains);
  }

  private void Reference(
    AssetEntry from,
    string key,
    string text,
    string pointer,
    bool inAttributes,
    HashSet<string> domains
  ) {
    if (key == "layout" && inAttributes) {
      var (domain, path) = Split(text);
      var kind = domains.Contains(domain)
        ? Find(AssetKind.Layout, domain, path + ".json") != null
          ? Resolution.Resolved
          : Resolution.Missing
        : Resolution.External;
      _references.Add(new(from, ReferenceKind.Layout, text, pointer, kind));
    } else if (key == "code" && from.Kind == AssetKind.Recipe) {
      var (domain, code) = Split(text);
      var resolution =
        !domains.Contains(domain) || code.Contains('*') ? Resolution.External
        : Definitions.Any(d =>
          d.StartsWith(domain + ":")
          && (
            d[(domain.Length + 1)..] == code
            || code.StartsWith(d[(domain.Length + 1)..] + "-")
          )
        )
          ? Resolution.Resolved
        : Resolution.Missing;
      _references.Add(new(from, ReferenceKind.Code, text, pointer, resolution));
    } else if (
        key is "element" or "elements"
        && from.Kind is AssetKind.Layout or AssetKind.Surface
        && _documents[from.FullPath].Root.Get("shape")?.Text is { } shape
      ) {
      var (domain, path) = Split(shape);
      var resolution =
        !domains.Contains(domain) ? Resolution.External
        : ElementNames(domain, path).Contains(text) ? Resolution.Resolved
        : Resolution.Missing;
      _references.Add(
        new(
          from,
          ReferenceKind.Element,
          shape + "#" + text,
          pointer,
          resolution
        )
      );
    } else if (key is "job" or "jobs") {
      _references.Add(
        new(
          from,
          ReferenceKind.Job,
          text,
          pointer,
          JobIds.Contains(text) ? Resolution.Resolved : Resolution.Missing
        )
      );
    }
  }

  private (string Domain, string Path) Split(string address) {
    int colon = address.IndexOf(':');
    return colon < 0
      ? (ModId, address)
      : (address[..colon], address[(colon + 1)..]);
  }
}
