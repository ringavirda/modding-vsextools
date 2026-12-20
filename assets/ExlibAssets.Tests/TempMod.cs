using System;
using System.IO;

namespace ExpandedLib.Assets.Tests;

/// <summary>A scratch mod folder with a <c>modinfo.json</c>, deleted on dispose.</summary>
internal sealed class TempMod : IDisposable {
  public string Root { get; } =
    Path.Combine(
      Path.GetTempPath(),
      "exlib-assets-" + Guid.NewGuid().ToString("N")
    );

  public TempMod(string modId = "demo") {
    Directory.CreateDirectory(Root);
    File.WriteAllText(
      Path.Combine(Root, "modinfo.json"),
      $$"""{ "modid": "{{modId}}" }"""
    );
  }

  /// <summary>Writes <paramref name="content"/> to <paramref name="relative"/> below the mod
  /// folder and returns the full path.</summary>
  public string Add(string relative, string content) {
    string path = Path.Combine(Root, relative);
    Directory.CreateDirectory(Path.GetDirectoryName(path)!);
    File.WriteAllText(path, content);
    return path;
  }

  public void Dispose() => Directory.Delete(Root, true);
}
