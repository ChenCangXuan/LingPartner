import 'dart:math' as math;

import 'lead_models.dart';

final class LeadPalette {
  const LeadPalette(this.key, this.name);

  final String key;
  final String name;
}

abstract final class LeadPaletteCatalog {
  static const List<LeadPalette> all = <LeadPalette>[
    LeadPalette('loquat', '枇杷'),
    LeadPalette('camellia', '山茶'),
    LeadPalette('lotus', '藕荷'),
    LeadPalette('mulberry', '桑葚'),
    LeadPalette('pine', '松针'),
    LeadPalette('celadon', '青瓷'),
    LeadPalette('moss', '苔绿'),
    LeadPalette('malt', '麦芽'),
    LeadPalette('glacier', '月白'),
    LeadPalette('indigo', '靛青'),
    LeadPalette('wisteria', '紫藤'),
    LeadPalette('dusk', '暮紫'),
  ];

  static const String fallbackKey = 'loquat';
  static const List<int> supportedSizes = <int>[32, 40, 80];

  static LeadPalette byKey(String? key) {
    return all.firstWhere(
      (LeadPalette palette) => palette.key == key,
      orElse: () => all.first,
    );
  }

  static bool contains(String? key) {
    return all.any((LeadPalette palette) => palette.key == key);
  }

  static String displayKey(String? key) {
    final String value = key?.trim() ?? '';
    if (contains(value)) return value;
    if (value.isEmpty) return fallbackKey;
    int hash = 0x811C9DC5;
    for (final int codeUnit in value.codeUnits) {
      hash ^= codeUnit;
      hash = (hash * 0x01000193) & 0x7FFFFFFF;
    }
    return all[hash % all.length].key;
  }

  static int assetSizeFor(double size) {
    if (size <= 32) return 32;
    if (size <= 40) return 40;
    return 80;
  }

  static String assetPath({
    required String? paletteKey,
    required bool dark,
    required double size,
  }) {
    final String key = displayKey(paletteKey);
    final int resolvedSize = assetSizeFor(size);
    final String theme = dark ? 'dark' : 'light';
    return 'assets/brand/leads/optical/$theme/$resolvedSize/$key.svg';
  }

  static String suggestKey({
    required Iterable<Lead> leads,
    String? excludeKey,
    required int Function(int max) nextInt,
  }) {
    final Map<String, int> counts = <String, int>{
      for (LeadPalette palette in all) palette.key: 0,
    };
    for (final Lead lead in leads) {
      if (lead.status == LeadStatus.retired) continue;
      if (counts.containsKey(lead.avatarKey)) {
        counts[lead.avatarKey] = counts[lead.avatarKey]! + 1;
      }
    }
    if (excludeKey != null && counts.containsKey(excludeKey)) {
      counts.remove(excludeKey);
    }
    final int minimum = counts.values.reduce(math.min);
    final List<String> candidates = <String>[
      for (final LeadPalette palette in all)
        if (counts[palette.key] == minimum) palette.key,
    ];
    if (candidates.isEmpty) return fallbackKey;
    return candidates[nextInt(candidates.length)];
  }
}
