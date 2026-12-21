using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;

namespace ExpandedLib.Assets;

/// <summary>An expanded file that does not stand as its definition expands.</summary>
/// <param name="RelativePath">The file's path below <c>assets/&lt;domain&gt;</c>, with <c>/</c>
/// separators.</param>
/// <param name="Problem">What is wrong with it.</param>
public sealed record DefDrift(string RelativePath, string Problem);

/// <summary>A mod's <c>defs</c> folder and the vanilla JSON files its definitions expand to below
/// the mod's <c>assets/&lt;domain&gt;</c> folder.</summary>
public sealed class DefTree {
  private static readonly string[] Folders =
  [
    "blocktypes",
    "itemtypes",
    "recipes",
  ];

  private readonly string _domainRoot;
  private readonly IReadOnlyList<ExpandedDef> _expanded;

  private DefTree(string domainRoot, IReadOnlyList<ExpandedDef> expanded) {
    _domainRoot = domainRoot;
    _expanded = expanded;
  }

  /// <summary>Expands every definition below <paramref name="defsRoot"/> with the
  /// <see cref="DefGenerators.Standard"/> generators; writes nothing.</summary>
  /// <param name="domain">The mod's domain.</param>
  /// <param name="defsRoot">The mod's <c>defs</c> folder.</param>
  /// <param name="assetsRoot">The mod's <c>assets</c> folder, the parent of the domain's.</param>
  /// <param name="schemaFile">The path of <c>def.1.json</c>.</param>
  /// <exception cref="DefException">A definition does not expand.</exception>
  /// <exception cref="IOException">A folder or file cannot be read.</exception>
  public static DefTree Read(
    string domain,
    string defsRoot,
    string assetsRoot,
    string schemaFile
  ) =>
    new(
      Path.Combine(assetsRoot, domain),
      new DefExpander(
        domain,
        SchemaCheck.FromText(File.ReadAllText(schemaFile)),
        DefGenerators.Standard()
      ).ExpandTree(defsRoot)
    );

  /// <summary>Writes every expanded file that is absent or differs from its expansion, and leaves
  /// the others untouched.</summary>
  /// <returns>The files written, in path order: the full path, and whether the file was absent
  /// before.</returns>
  public IReadOnlyList<(string Path, bool Created)> Write() {
    var written = new List<(string Path, bool Created)>();
    foreach (var def in _expanded) {
      string file = FullPath(def);
      bool exists = File.Exists(file);
      if (exists && Stands(file, def))
        continue;
      Directory.CreateDirectory(Path.GetDirectoryName(file)!);
      File.WriteAllText(file, def.Text, new UTF8Encoding(false));
      written.Add((file, !exists));
    }
    return written;
  }

  /// <summary>Every expanded file that is absent or differs from its expansion, then every JSON file
  /// below the domain's <c>blocktypes</c>, <c>itemtypes</c> and <c>recipes</c> folders that no
  /// definition expands to; empty when the tree stands.</summary>
  /// <remarks>Line ends are compared as <c>\n</c>, so a checkout that converts them stands.</remarks>
  public IReadOnlyList<DefDrift> Drift() {
    var drift = new List<DefDrift>();
    foreach (var def in _expanded) {
      string file = FullPath(def);
      if (!File.Exists(file))
        drift.Add(new(def.RelativePath, "is missing"));
      else if (!Stands(file, def))
        drift.Add(
          new(def.RelativePath, "differs from its definition's expansion")
        );
    }
    var expected = _expanded.Select(d => d.RelativePath).ToHashSet();
    foreach (
      string folder in Folders
        .Select(f => Path.Combine(_domainRoot, f))
        .Where(Directory.Exists)
    )
      drift.AddRange(
        Directory
          .EnumerateFiles(folder, "*.json", SearchOption.AllDirectories)
          .Select(f => Path.GetRelativePath(_domainRoot, f).Replace('\\', '/'))
          .Where(f => !expected.Contains(f))
          .Order(StringComparer.Ordinal)
          .Select(f => new DefDrift(f, "has no definition"))
      );
    return drift;
  }

  private string FullPath(ExpandedDef def) =>
    Path.Combine(
      _domainRoot,
      def.RelativePath.Replace('/', Path.DirectorySeparatorChar)
    );

  private static bool Stands(string file, ExpandedDef def) =>
    File.ReadAllText(file).Replace("\r\n", "\n") == def.Text;
}
