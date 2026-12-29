import 'dart:convert';
import 'dart:typed_data';

/// Result of checking actual original content against an explicit rule.
final class WorkRuleResult {
  const WorkRuleResult({required this.passed, required this.basis});
  final bool passed;
  final String basis;
}

/// A trusted verification rule. It is supplied by the authenticated work
/// adapter, never by a report, model message or the original's producer.
abstract class WorkOriginalRule {
  const WorkOriginalRule();
  String get method;
  WorkRuleResult evaluate(Uint8List bytes);
}

/// Verifies a delimited table by its real header, data row count, optional
/// unique column and optional amount sum. All values come from the rule,
/// which is derived from the current requirement rather than a sample case.
final class TableEvidenceRule extends WorkOriginalRule {
  const TableEvidenceRule({
    required this.expectedRows,
    required this.requiredColumns,
    this.delimiter = ',',
    this.amountColumn,
    this.expectedTotal,
    this.uniqueColumn,
    this.expectedUniqueValues,
  });

  final int expectedRows;
  final List<String> requiredColumns;
  final String delimiter;
  final String? amountColumn;
  final String? expectedTotal;
  final String? uniqueColumn;

  /// Authorized roster values, supplied by the trusted work adapter. They are
  /// never included in [method] or the result basis.
  final Set<String>? expectedUniqueValues;

  @override
  String get method => [
    'table',
    'rows=$expectedRows',
    'columns=${requiredColumns.join('|')}',
    if (amountColumn != null) 'sum=$amountColumn:${expectedTotal ?? ''}',
    if (uniqueColumn != null) 'unique=$uniqueColumn',
  ].join(';');

  @override
  WorkRuleResult evaluate(Uint8List bytes) {
    final text = _decodeText(bytes);
    if (text == null) {
      return const WorkRuleResult(passed: false, basis: 'utf8=invalid');
    }
    final parsed = _parseDelimited(text, delimiter);
    if (parsed == null) {
      return const WorkRuleResult(passed: false, basis: 'table=invalid');
    }
    final rows = parsed
        .where((row) => row.any((cell) => cell.trim().isNotEmpty))
        .toList();
    if (rows.isEmpty) {
      return WorkRuleResult(
        passed: false,
        basis: 'rows=0/$expectedRows;header=missing',
      );
    }
    final header = rows.first.map((cell) => cell.trim()).toList();
    final data = rows.skip(1).toList();
    final problems = <String>[];
    final normalizedHeader = header.map((cell) => cell.toLowerCase()).toList();
    final headerAmbiguous =
        requiredColumns.isEmpty ||
        requiredColumns.toSet().length != requiredColumns.length ||
        requiredColumns.any((column) => column.trim().isEmpty) ||
        normalizedHeader.any((column) => column.isEmpty) ||
        normalizedHeader.toSet().length != normalizedHeader.length;
    if (headerAmbiguous) {
      problems.add('header=ambiguous');
    } else {
      final missingColumns = [
        for (final column in requiredColumns)
          if (!header.contains(column.trim())) column,
      ];
      if (missingColumns.isNotEmpty) {
        problems.add('missingColumns=${missingColumns.join('|')}');
      }
    }
    if (data.length != expectedRows) {
      problems.add('rows=${data.length}/$expectedRows');
    }
    var widthValid = true;
    for (var i = 0; i < data.length; i++) {
      if (data[i].length != header.length) {
        widthValid = false;
        problems.add('badRow=${i + 1}');
        break;
      }
    }

    String? sumBasis;
    final amountColumnConfigured =
        amountColumn != null || expectedTotal != null;
    if (amountColumnConfigured &&
        (amountColumn == null || amountColumn!.trim().isEmpty)) {
      problems.add('sum=invalidRule');
    } else if (!headerAmbiguous && amountColumn != null) {
      final index = header.indexOf(amountColumn!.trim());
      if (index < 0) {
        problems.add('sumColumn=missing');
      } else if (widthValid) {
        var sum = 0;
        var valid = true;
        var overflow = false;
        for (final row in data) {
          final amount = _parseMoneyMinorUnits(row[index]);
          if (amount == null) {
            valid = false;
            break;
          }
          if (amount > _maxMoneyMinorUnits - sum) {
            overflow = true;
            break;
          }
          sum += amount;
        }
        final expected = expectedTotal == null
            ? null
            : _parseMoneyMinorUnits(expectedTotal!);
        if (!valid) {
          problems.add('amount=invalid');
        } else if (overflow) {
          problems.add('amount=overflow');
        } else if (expected == null) {
          problems.add('expectedTotal=invalid');
        } else {
          sumBasis = 'sum=${_formatMinorUnits(sum)}';
          if (sum != expected) {
            problems.add(
              'sum=${_formatMinorUnits(sum)}/${_formatMinorUnits(expected)}',
            );
          }
        }
      }
    }

    String? uniqueBasis;
    if (!headerAmbiguous && uniqueColumn != null) {
      final index = header.indexOf(uniqueColumn!);
      if (index < 0) {
        problems.add('uniqueColumn=missing');
      } else if (widthValid) {
        final values = <String>{};
        var invalid = false;
        for (final row in data) {
          final value = row[index].trim();
          if (value.isEmpty || !values.add(value)) {
            invalid = true;
            break;
          }
        }
        if (invalid) {
          problems.add('unique=duplicate');
        } else if (expectedUniqueValues != null) {
          final expected = expectedUniqueValues!
              .map((value) => value.trim())
              .toSet();
          if (expected.isEmpty || expected.any((value) => value.isEmpty)) {
            problems.add('roster=invalidExpected');
          } else {
            uniqueBasis = 'unique=${values.length}/${expected.length}';
            if (values.length != expected.length ||
                !values.containsAll(expected)) {
              problems.add('roster=mismatch');
            } else {
              uniqueBasis = '$uniqueBasis;roster=matched';
            }
          }
        } else {
          uniqueBasis = 'unique=${values.length}';
        }
      }
    } else if (!headerAmbiguous &&
        expectedUniqueValues != null &&
        uniqueColumn == null) {
      problems.add('roster=noColumn');
    }

    final basis = [
      'rows=${data.length}',
      ?sumBasis,
      ?uniqueBasis,
      ...problems,
    ].join(';');
    return WorkRuleResult(passed: problems.isEmpty, basis: basis);
  }
}

/// One required explanation section. Content after the label must meet the
/// character floor and include any requirement-derived tokens.
final class RequiredTextSection {
  const RequiredTextSection(
    this.label, {
    this.minimumCharacters = 1,
    this.requiredTokens = const [],
  });
  final String label;
  final int minimumCharacters;
  final List<String> requiredTokens;
}

/// Verifies explanation completeness from real sections and their bodies.
final class TextEvidenceRule extends WorkOriginalRule {
  const TextEvidenceRule({required this.sections});
  final List<RequiredTextSection> sections;

  @override
  String get method => [
    'text',
    for (final section in sections)
      '${section.label}:${section.minimumCharacters}:'
          '${section.requiredTokens.join(',')}',
  ].join(';');

  @override
  WorkRuleResult evaluate(Uint8List bytes) {
    final text = _decodeText(bytes);
    if (text == null) {
      return const WorkRuleResult(passed: false, basis: 'utf8=invalid');
    }
    if (sections.isEmpty) {
      return const WorkRuleResult(passed: false, basis: 'sections=empty');
    }
    final labels = {for (final section in sections) section.label};
    final bodies = <String, List<String>>{};
    String? current;
    for (final line in text.split('\n')) {
      final start = _sectionStart(line, labels);
      if (start != null) {
        current = start.label;
        (bodies[current] ??= <String>[]).add(start.remainder);
      } else if (current != null) {
        bodies[current]!.add(line);
      }
    }

    final problems = <String>[];
    var found = 0;
    var totalCharacters = 0;
    for (final section in sections) {
      final body = (bodies[section.label] ?? const <String>[])
          .join('\n')
          .trim();
      if (body.isEmpty) {
        problems.add('missing=${section.label}');
        continue;
      }
      found++;
      final characters = body.replaceAll(RegExp(r'\s+'), '').length;
      totalCharacters += characters;
      if (characters < section.minimumCharacters) {
        problems.add(
          'short=${section.label}:$characters/${section.minimumCharacters}',
        );
      }
      for (final token in section.requiredTokens) {
        if (!_containsToken(body, token)) {
          problems.add('token=${section.label}:$token');
        }
      }
    }
    final basis = [
      'sections=$found/${sections.length}',
      'chars=$totalCharacters',
      ...problems,
    ].join(';');
    return WorkRuleResult(passed: problems.isEmpty, basis: basis);
  }
}

String? _decodeText(Uint8List bytes) {
  try {
    var text = utf8.decode(bytes);
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    return text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  } on FormatException {
    return null;
  }
}

List<List<String>>? _parseDelimited(String text, String delimiter) {
  if (delimiter.length != 1) return null;
  final rows = <List<String>>[];
  var row = <String>[];
  var cell = StringBuffer();
  var quoted = false;
  var closedQuote = false;
  for (var i = 0; i < text.length; i++) {
    final character = text[i];
    if (quoted) {
      if (character == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          quoted = false;
          closedQuote = true;
        }
      } else {
        cell.write(character);
      }
    } else if (character == '"' && cell.isEmpty && !closedQuote) {
      quoted = true;
    } else if (character == delimiter) {
      row.add(cell.toString());
      cell.clear();
      closedQuote = false;
    } else if (character == '\n') {
      row.add(cell.toString());
      rows.add(row);
      row = <String>[];
      cell.clear();
      closedQuote = false;
    } else if (closedQuote) {
      return null;
    } else {
      if (character == '"') return null;
      cell.write(character);
    }
  }
  if (quoted) return null;
  if (cell.isNotEmpty || row.isNotEmpty) {
    row.add(cell.toString());
    rows.add(row);
  }
  return rows;
}

int? _parseMoneyMinorUnits(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return null;
  final prefix = RegExp(
    r'^(?:[¥￥]|CNY|RMB)\s*',
    caseSensitive: false,
  ).firstMatch(value);
  if (prefix != null) value = value.substring(prefix.end);
  final suffix = RegExp(
    r'\s*(?:元|CNY|RMB)$',
    caseSensitive: false,
  ).firstMatch(value);
  if (suffix != null) value = value.substring(0, suffix.start);
  value = value.trim();
  if (!RegExp(
    r'^(?:0|[1-9]\d{0,2}(?:,\d{3})*|[1-9]\d*)(?:\.\d{1,2})?$',
  ).hasMatch(value)) {
    return null;
  }
  value = value.replaceAll(',', '');
  final pieces = value.split('.');
  final whole = BigInt.tryParse(pieces.first);
  if (whole == null) return null;
  final fraction = pieces.length == 1
      ? 0
      : int.tryParse(pieces.last.padRight(2, '0'));
  if (fraction == null) return null;
  final minor = whole * BigInt.from(100) + BigInt.from(fraction);
  if (minor > BigInt.from(_maxMoneyMinorUnits)) return null;
  return minor.toInt();
}

const int _maxMoneyMinorUnits = 0x7fffffffffffffff;

String _formatMinorUnits(int minor) {
  final sign = minor < 0 ? '-' : '';
  final absolute = minor.abs();
  final fraction = (absolute % 100).toString().padLeft(2, '0');
  return '$sign${absolute ~/ 100}.$fraction';
}

({String label, String remainder})? _sectionStart(
  String raw,
  Set<String> labels,
) {
  var line = raw.trimLeft();
  while (line.startsWith('#')) {
    line = line.substring(1).trimLeft();
  }
  for (final label in labels) {
    if (!line.startsWith(label)) continue;
    var rest = line.substring(label.length);
    if (rest.isNotEmpty && !RegExp(r'^[\s:：]').hasMatch(rest)) continue;
    rest = rest.replaceFirst(RegExp(r'^[\s:：]+'), '');
    return (label: label, remainder: rest);
  }
  return null;
}

bool _containsToken(String body, String token) {
  final needle = token.trim();
  if (needle.isEmpty) return true;
  if (RegExp(r'^\d+(?:\.\d+)?$').hasMatch(needle)) {
    for (final match in RegExp(r'-?\d+(?:\.\d+)?').allMatches(body)) {
      if (match.group(0) != needle) continue;
      final start = match.start;
      if (start > 0 && body[start - 1] == '.') continue;
      return true;
    }
    return false;
  }
  return body.toLowerCase().contains(needle.toLowerCase());
}
