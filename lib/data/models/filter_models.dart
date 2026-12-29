class NumberRange {
  final double? min;
  final double? max;

  const NumberRange({this.min, this.max});

  bool get isActive => min != null || max != null;

  Map<String, dynamic> toJson() => {
        if (min != null) 'min': min,
        if (max != null) 'max': max,
      };

  factory NumberRange.fromJson(Map<String, dynamic> json) => NumberRange(
        min: (json['min'] as num?)?.toDouble(),
        max: (json['max'] as num?)?.toDouble(),
      );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NumberRange && min == other.min && max == other.max;
  }

  @override
  int get hashCode => Object.hash(min, max);
}

enum SortDirection { asc, desc }

class SortOption {
  final String field;
  final String label;
  final SortDirection direction;

  const SortOption({
    required this.field,
    required this.label,
    this.direction = SortDirection.desc,
  });

  Map<String, dynamic> toJson() => {
        'field': field,
        'label': label,
        'direction': direction.name,
      };

  factory SortOption.fromJson(Map<String, dynamic> json) => SortOption(
        field: json['field'] as String,
        label: json['label'] as String,
        direction: SortDirection.values.firstWhere(
          (d) => d.name == json['direction'],
          orElse: () => SortDirection.desc,
        ),
      );
}
