using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace ExpandedLib.Assets;

/// <summary>The file on disk is not the one <see cref="AssetWriter.Read"/> returned: another
/// writer changed it, or removed it, since.</summary>
public sealed class AssetChangedException(string path)
  : IOException($"{path} changed on disk since it was read; not written");

/// <summary>An asset file as read: its decoded document and the hash of the bytes it came
/// from.</summary>
public sealed class AssetFile {
  /// <summary>The full path the file was read from.</summary>
  public string Path { get; }

  /// <summary>The document as it stands: the text read, or the last one written.</summary>
  public PositionedJson Document { get; internal set; }

  internal byte[] Hash { get; set; }
  internal bool HasBom { get; }

  internal AssetFile(
    string path,
    PositionedJson document,
    byte[] hash,
    bool hasBom
  ) {
    Path = path;
    Document = document;
    Hash = hash;
    HasBom = hasBom;
  }
}

/// <summary>
/// Reads and writes asset files without disturbing them. A read keeps the file's text exactly
/// (line endings and a leading byte-order mark included) and its hash; a write puts a document's
/// text back as the same encoding and refuses when the file on disk no longer hashes to what was
/// read, so an edit never overwrites a change made elsewhere.
/// </summary>
public static class AssetWriter {
  private static readonly byte[] Bom = [0xEF, 0xBB, 0xBF];

  /// <summary>Reads and parses <paramref name="path"/>.</summary>
  /// <exception cref="FileNotFoundException">The file does not exist.</exception>
  /// <exception cref="FormatException">The file is not JSON; the message names the line and
  /// column.</exception>
  public static AssetFile Read(string path) {
    byte[] bytes = File.ReadAllBytes(path);
    bool bom = bytes.AsSpan().StartsWith(Bom);
    string text = new UTF8Encoding(false).GetString(
      bytes,
      bom ? Bom.Length : 0,
      bytes.Length - (bom ? Bom.Length : 0)
    );
    return new AssetFile(
      path,
      PositionedJson.Parse(text),
      SHA256.HashData(bytes),
      bom
    );
  }

  /// <summary>Writes <paramref name="updated"/> over <paramref name="file"/>'s path and makes it
  /// the file's document, so a second write checks against what this one wrote.</summary>
  /// <exception cref="AssetChangedException">The file on disk differs from what was read, or is
  /// gone.</exception>
  public static void Write(AssetFile file, PositionedJson updated) {
    if (
      !File.Exists(file.Path)
      || !SHA256
        .HashData(File.ReadAllBytes(file.Path))
        .AsSpan()
        .SequenceEqual(file.Hash)
    )
      throw new AssetChangedException(file.Path);
    byte[] body = new UTF8Encoding(false).GetBytes(updated.Text);
    byte[] bytes = file.HasBom ? [.. Bom, .. body] : body;
    File.WriteAllBytes(file.Path, bytes);
    file.Document = updated;
    file.Hash = SHA256.HashData(bytes);
  }
}
