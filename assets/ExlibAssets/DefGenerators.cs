using System;
using System.Collections.Generic;
using Newtonsoft.Json.Linq;

namespace ExpandedLib.Assets;

/// <summary>What a generator is called for.</summary>
/// <param name="Domain">The mod domain the definition expands under.</param>
public sealed record DefGeneratorContext(string Domain);

/// <summary>A named generator: turns its argument, the value written beside its key, into the
/// ingredient it stands for.</summary>
/// <exception cref="ArgumentException">The argument is not what the generator takes; the
/// message says what it takes.</exception>
public delegate JToken DefGenerator(
  DefGeneratorContext context,
  JToken argument
);

/// <summary>The generators a compact definition can call by key, as <c>{ "rod": 2 }</c> in a
/// stage's bill.</summary>
public sealed class DefGenerators {
  private readonly Dictionary<string, DefGenerator> _byKey = new();

  /// <summary>The generators every mod has: <c>rod</c> and <c>plate</c> (a quantity of iron
  /// rods or plates) and <c>bolt</c> (<c>{ "drawn": n }</c>, the bolts a stage draws, paid as
  /// one <c>&lt;domain&gt;:bolt</c> per eight, rounded up).</summary>
  public static DefGenerators Standard() {
    var generators = new DefGenerators();
    generators.Add("rod", (c, a) => Iron(c, a, "game:rod-iron", "rod"));
    generators.Add(
      "plate",
      (c, a) => Iron(c, a, "game:metalplate-iron", "metalplate")
    );
    generators.Add(
      "bolt",
      (c, a) => {
        int drawn =
          a is JObject { Count: 1 } o
          && o["drawn"] is { Type: JTokenType.Integer } d
            ? d.Value<int>()
            : throw new ArgumentException(
              "bolt takes { \"drawn\": <integer> }"
            );
        return Payment(
          $"{c.Domain}:bolt",
          (drawn + 7) / 8,
          $"{c.Domain}:rcc-ingredient-bolt"
        );
      }
    );
    return generators;
  }

  /// <summary>Registers <paramref name="generator"/> under <paramref name="key"/>.</summary>
  /// <exception cref="ArgumentException">The key is already registered.</exception>
  public void Add(string key, DefGenerator generator) {
    if (!_byKey.TryAdd(key, generator))
      throw new ArgumentException($"generator '{key}' is already registered");
  }

  /// <summary>The generator under <paramref name="key"/>, or null when there is none.</summary>
  public DefGenerator? Find(string key) => _byKey.GetValueOrDefault(key);

  private static JObject Payment(string code, int quantity, string name) =>
    new() {
      ["type"] = "item",
      ["code"] = code,
      ["quantity"] = quantity,
      ["name"] = name,
    };

  private static JToken Iron(
    DefGeneratorContext context,
    JToken argument,
    string code,
    string kind
  ) =>
    argument is { Type: JTokenType.Integer } q && q.Value<int>() >= 1
      ? Payment(code, q.Value<int>(), $"{context.Domain}:rcc-ingredient-{kind}")
      : throw new ArgumentException($"{kind} takes a quantity of 1 or more");
}
