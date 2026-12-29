/// Pure Dart QR Code (Model 2) byte-mode encoder for pairing invitations.
///
/// No native or third-party runtime dependency: the matrix can be painted on
/// Windows and Android alike. Verified against a standard decoder in tests.
library;

import 'dart:math' as math;

final class QrMatrix {
  const QrMatrix._(this.size, this.modules, this.version);

  final int size;
  final int version;
  final List<bool> modules;

  bool isDark(int row, int col) => modules[row * size + col];

  List<List<bool>> toRows() => <List<bool>>[
    for (int r = 0; r < size; r++)
      List<bool>.unmodifiable(modules.sublist(r * size, (r + 1) * size)),
  ];
}

abstract final class QrCodeEncoder {
  static const List<int> _dataCodewords = <int>[
    0,
    19,
    34,
    55,
    80,
    108,
    136,
    156,
    194,
    232,
    274,
    324,
    370,
    428,
    461,
    523,
    589,
    647,
    721,
    795,
    861,
    932,
    1006,
    1094,
    1174,
    1276,
    1370,
    1468,
    1531,
    1631,
    1735,
    1843,
    1955,
    2071,
    2191,
    2306,
    2434,
    2566,
    2702,
    2812,
    2956,
  ];

  // EC codewords per block for level L (versions 1..40).
  static const List<int> _ecCodewordsPerBlockL = <int>[
    0,
    7,
    10,
    15,
    20,
    26,
    18,
    20,
    24,
    30,
    18,
    20,
    24,
    26,
    30,
    22,
    24,
    28,
    30,
    28,
    28,
    28,
    28,
    30,
    30,
    26,
    28,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
    30,
  ];

  static const List<int> _numBlocksL = <int>[
    0,
    1,
    1,
    1,
    1,
    1,
    2,
    2,
    2,
    2,
    4,
    4,
    4,
    4,
    4,
    6,
    6,
    6,
    6,
    7,
    8,
    8,
    9,
    9,
    10,
    12,
    12,
    12,
    13,
    14,
    15,
    16,
    17,
    18,
    19,
    19,
    20,
    21,
    22,
    24,
    25,
  ];

  static QrMatrix encode(
    String text, {
    int minVersion = 1,
    int maxVersion = 20,
  }) {
    final List<int> utf8Bytes = _utf8Encode(text);
    final int version = _chooseVersion(
      utf8Bytes.length,
      minVersion,
      maxVersion,
    );
    final List<int> data = _buildDataBitstream(utf8Bytes, version);
    final List<int> interleaved = _interleaveWithEc(data, version);
    return _placeModules(interleaved, version);
  }

  static int _chooseVersion(int byteLen, int minV, int maxV) {
    for (int v = math.max(1, minV); v <= math.min(40, maxV); v++) {
      final int capacityBits = _dataCodewords[v] * 8;
      final int countBits = v < 10 ? 8 : 16;
      final int neededBits = 4 + countBits + byteLen * 8;
      if (neededBits <= capacityBits) return v;
    }
    throw ArgumentError.value(byteLen, 'text', 'Payload too large for QR');
  }

  static List<int> _utf8Encode(String s) {
    final List<int> out = <int>[];
    for (final int rune in s.runes) {
      if (rune <= 0x7F) {
        out.add(rune);
      } else if (rune <= 0x7FF) {
        out.add(0xC0 | (rune >> 6));
        out.add(0x80 | (rune & 0x3F));
      } else if (rune <= 0xFFFF) {
        out.add(0xE0 | (rune >> 12));
        out.add(0x80 | ((rune >> 6) & 0x3F));
        out.add(0x80 | (rune & 0x3F));
      } else {
        out.add(0xF0 | (rune >> 18));
        out.add(0x80 | ((rune >> 12) & 0x3F));
        out.add(0x80 | ((rune >> 6) & 0x3F));
        out.add(0x80 | (rune & 0x3F));
      }
    }
    return out;
  }

  static List<int> _buildDataBitstream(List<int> bytes, int version) {
    final List<int> bits = <int>[];
    void appendBits(int value, int count) {
      for (int i = count - 1; i >= 0; i--) {
        bits.add((value >> i) & 1);
      }
    }

    appendBits(0x4, 4); // Byte mode
    appendBits(bytes.length, version < 10 ? 8 : 16);
    for (final int b in bytes) {
      appendBits(b, 8);
    }
    final int capacity = _dataCodewords[version] * 8;
    final int terminator = math.min(4, capacity - bits.length);
    appendBits(0, terminator);
    while (bits.length % 8 != 0) {
      bits.add(0);
    }
    final List<int> data = <int>[];
    for (int i = 0; i < bits.length; i += 8) {
      int byte = 0;
      for (int j = 0; j < 8; j++) {
        byte = (byte << 1) | bits[i + j];
      }
      data.add(byte);
    }
    bool padToggle = true;
    while (data.length < _dataCodewords[version]) {
      data.add(padToggle ? 0xEC : 0x11);
      padToggle = !padToggle;
    }
    return data;
  }

  static List<int> _reedSolomonRemainder(List<int> data, int degree) {
    final List<int> generator = _rsGeneratorPoly(degree);
    final List<int> result = List<int>.filled(degree, 0);
    for (final int b in data) {
      final int factor = b ^ result[0];
      for (int i = 0; i < degree - 1; i++) {
        result[i] = result[i + 1];
      }
      result[degree - 1] = 0;
      for (int i = 0; i < degree; i++) {
        result[i] ^= _gfMultiply(generator[i], factor);
      }
    }
    return result;
  }

  static List<int> _rsGeneratorPoly(int degree) {
    final List<int> result = List<int>.filled(degree, 0);
    result[degree - 1] = 1;
    int root = 1;
    for (int i = 0; i < degree; i++) {
      for (int j = 0; j < degree; j++) {
        result[j] = _gfMultiply(result[j], root);
        if (j + 1 < degree) {
          result[j] ^= result[j + 1];
        }
      }
      root = _gfMultiply(root, 0x02);
    }
    return result;
  }

  static int _gfMultiply(int x, int y) {
    int z = 0;
    for (int i = 7; i >= 0; i--) {
      z = (z << 1) ^ ((z >> 7) * 0x11D);
      z ^= ((y >> i) & 1) * x;
    }
    return z;
  }

  static List<int> _interleaveWithEc(List<int> data, int version) {
    final int numBlocks = _numBlocksL[version];
    final int blockEccLen = _ecCodewordsPerBlockL[version];
    final int rawCodewords = _getNumRawDataModules(version) ~/ 8;
    final int numShortBlocks = numBlocks - rawCodewords % numBlocks;
    final int shortBlockLen = rawCodewords ~/ numBlocks;
    final List<List<int>> blocks = <List<int>>[];
    int k = 0;
    for (int i = 0; i < numBlocks; i++) {
      final int datLen =
          shortBlockLen - blockEccLen + (i < numShortBlocks ? 0 : 1);
      final List<int> dat = data.sublist(k, k + datLen);
      k += datLen;
      final List<int> ecc = _reedSolomonRemainder(dat, blockEccLen);
      final List<int> block = List<int>.from(dat)..addAll(ecc);
      if (i < numShortBlocks) block.insert(shortBlockLen - blockEccLen, -1);
      blocks.add(block);
    }
    final List<int> result = <int>[];
    for (int i = 0; i < blocks[0].length; i++) {
      for (int j = 0; j < blocks.length; j++) {
        final int value = blocks[j][i];
        if (value != -1) result.add(value);
      }
    }
    return result;
  }

  static int _getNumRawDataModules(int version) {
    int result = (16 * version + 128) * version + 64;
    if (version >= 2) {
      final int numAlign = version ~/ 7 + 2;
      result -= (25 * numAlign - 10) * numAlign - 55;
      if (version >= 7) result -= 36;
    }
    return result;
  }

  static QrMatrix _placeModules(List<int> data, int version) {
    final int size = version * 4 + 17;
    final List<bool> modules = List<bool>.filled(size * size, false);
    final List<bool> isFunction = List<bool>.filled(size * size, false);

    void setFunction(int x, int y, bool dark) {
      if (x >= 0 && x < size && y >= 0 && y < size) {
        modules[y * size + x] = dark;
        isFunction[y * size + x] = true;
      }
    }

    void drawFinder(int cx, int cy) {
      for (int dy = -4; dy <= 4; dy++) {
        for (int dx = -4; dx <= 4; dx++) {
          final int dist = math.max(dx.abs(), dy.abs());
          setFunction(cx + dx, cy + dy, dist != 2 && dist != 4);
        }
      }
    }

    void drawAlign(int cx, int cy) {
      for (int dy = -2; dy <= 2; dy++) {
        for (int dx = -2; dx <= 2; dx++) {
          final int dist = math.max(dx.abs(), dy.abs());
          setFunction(cx + dx, cy + dy, dist != 1);
        }
      }
    }

    for (int i = 0; i < size; i++) {
      setFunction(6, i, i % 2 == 0);
      setFunction(i, 6, i % 2 == 0);
    }
    drawFinder(3, 3);
    drawFinder(size - 4, 3);
    drawFinder(3, size - 4);
    final List<int> alignPos = _alignmentPositions(version);
    for (final int y in alignPos) {
      for (final int x in alignPos) {
        final bool skip =
            (x == 6 && y == 6) ||
            (x == 6 && y == size - 7) ||
            (x == size - 7 && y == 6);
        if (!skip) drawAlign(x, y);
      }
    }
    _drawFormatBits(size, modules, isFunction, 0); // placeholder mask 0
    if (version >= 7) {
      int rem = version;
      for (int i = 0; i < 12; i++) {
        rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
      }
      final int bits = (version << 12) | rem;
      for (int i = 0; i < 18; i++) {
        final bool bit = ((bits >> i) & 1) != 0;
        final int a = size - 11 + i % 3;
        final int b = i ~/ 3;
        setFunction(a, b, bit);
        setFunction(b, a, bit);
      }
    }

    int bitIndex = 0;
    for (int right = size - 1; right >= 1; right -= 2) {
      if (right == 6) right = 5;
      for (int vert = 0; vert < size; vert++) {
        for (int j = 0; j < 2; j++) {
          final int x = right - j;
          final bool upward = ((right + 1) & 2) == 0;
          final int y = upward ? size - 1 - vert : vert;
          if (!isFunction[y * size + x] && bitIndex < data.length * 8) {
            modules[y * size + x] =
                ((data[bitIndex >> 3] >> (7 - (bitIndex & 7))) & 1) != 0;
            bitIndex++;
          }
        }
      }
    }

    int bestMask = 0;
    int bestPenalty = 1 << 30;
    final List<bool> baseModules = List<bool>.from(modules);
    for (int mask = 0; mask < 8; mask++) {
      modules.setAll(0, baseModules);
      for (int y = 0; y < size; y++) {
        for (int x = 0; x < size; x++) {
          if (!isFunction[y * size + x] && _maskBit(mask, x, y)) {
            modules[y * size + x] = !modules[y * size + x];
          }
        }
      }
      _drawFormatBits(size, modules, isFunction, mask);
      final int penalty = _penaltyScore(size, modules);
      if (penalty < bestPenalty) {
        bestPenalty = penalty;
        bestMask = mask;
      }
    }
    modules.setAll(0, baseModules);
    for (int y = 0; y < size; y++) {
      for (int x = 0; x < size; x++) {
        if (!isFunction[y * size + x] && _maskBit(bestMask, x, y)) {
          modules[y * size + x] = !modules[y * size + x];
        }
      }
    }
    _drawFormatBits(size, modules, isFunction, bestMask);
    return QrMatrix._(size, List<bool>.unmodifiable(modules), version);
  }

  static void _drawFormatBits(
    int size,
    List<bool> modules,
    List<bool> isFunction,
    int mask,
  ) {
    final int data = (1 << 3) | mask; // ECC level L = 01
    int rem = data;
    for (int i = 0; i < 10; i++) {
      rem = (rem << 1) ^ ((rem >> 9) * 0x537);
    }
    final int bits = ((data << 10) | rem) ^ 0x5412;
    void setF(int x, int y, int bitIndex) {
      modules[y * size + x] = ((bits >> bitIndex) & 1) != 0;
      isFunction[y * size + x] = true;
    }

    for (int i = 0; i <= 5; i++) {
      setF(8, i, i);
    }
    setF(8, 7, 6);
    setF(8, 8, 7);
    setF(7, 8, 8);
    for (int i = 9; i < 15; i++) {
      setF(14 - i, 8, i);
    }

    for (int i = 0; i < 8; i++) {
      setF(size - 1 - i, 8, i);
    }
    for (int i = 8; i < 15; i++) {
      setF(8, size - 15 + i, i);
    }
    modules[(size - 8) * size + 8] = true;
    isFunction[(size - 8) * size + 8] = true;
  }

  static bool _maskBit(int mask, int x, int y) {
    return switch (mask) {
      0 => (x + y) % 2 == 0,
      1 => y % 2 == 0,
      2 => x % 3 == 0,
      3 => (x + y) % 3 == 0,
      4 => (x ~/ 3 + y ~/ 2) % 2 == 0,
      5 => (x * y) % 2 + (x * y) % 3 == 0,
      6 => ((x * y) % 2 + (x * y) % 3) % 2 == 0,
      7 => ((x + y) % 2 + (x * y) % 3) % 2 == 0,
      _ => throw ArgumentError.value(mask, 'mask'),
    };
  }

  static int _penaltyScore(int size, List<bool> modules) {
    int result = 0;
    for (int y = 0; y < size; y++) {
      bool runColor = false;
      int runX = 0;
      final List<int> history = List<int>.filled(7, 0, growable: true);
      for (int x = 0; x < size; x++) {
        final bool color = modules[y * size + x];
        if (color == runColor) {
          runX++;
          if (runX == 5) {
            result += 3;
          } else if (runX > 5) {
            result++;
          }
        } else {
          _finderPenaltyAddHistory(runX, history, size);
          if (!runColor) {
            result += _finderPenaltyCountPatterns(history) * 40;
          }
          runColor = color;
          runX = 1;
        }
      }
      result +=
          _finderPenaltyTerminateAndCount(runColor, runX, history, size) * 40;
    }
    for (int x = 0; x < size; x++) {
      bool runColor = false;
      int runY = 0;
      final List<int> history = List<int>.filled(7, 0, growable: true);
      for (int y = 0; y < size; y++) {
        final bool color = modules[y * size + x];
        if (color == runColor) {
          runY++;
          if (runY == 5) {
            result += 3;
          } else if (runY > 5) {
            result++;
          }
        } else {
          _finderPenaltyAddHistory(runY, history, size);
          if (!runColor) {
            result += _finderPenaltyCountPatterns(history) * 40;
          }
          runColor = color;
          runY = 1;
        }
      }
      result +=
          _finderPenaltyTerminateAndCount(runColor, runY, history, size) * 40;
    }
    for (int y = 0; y < size - 1; y++) {
      for (int x = 0; x < size - 1; x++) {
        final bool c = modules[y * size + x];
        if (c == modules[y * size + x + 1] &&
            c == modules[(y + 1) * size + x] &&
            c == modules[(y + 1) * size + x + 1]) {
          result += 3;
        }
      }
    }
    int dark = 0;
    for (final bool m in modules) {
      if (m) dark++;
    }
    final int total = size * size;
    final int k = ((dark * 20 - total * 10).abs() + total - 1) ~/ total - 1;
    result += math.max(0, k) * 10;
    return result;
  }

  static void _finderPenaltyAddHistory(
    int currentRunLength,
    List<int> history,
    int size,
  ) {
    if (history[0] == 0) currentRunLength += size;
    history.removeAt(history.length - 1);
    history.insert(0, currentRunLength);
  }

  static int _finderPenaltyCountPatterns(List<int> runHistory) {
    final int n = runHistory[1];
    final bool core =
        n > 0 &&
        runHistory[2] == n &&
        runHistory[3] == n * 3 &&
        runHistory[4] == n &&
        runHistory[5] == n;
    return (core && runHistory[0] >= n * 4 && runHistory[6] >= n ? 1 : 0) +
        (core && runHistory[6] >= n * 4 && runHistory[0] >= n ? 1 : 0);
  }

  static int _finderPenaltyTerminateAndCount(
    bool currentRunColor,
    int currentRunLength,
    List<int> runHistory,
    int size,
  ) {
    if (currentRunColor) {
      _finderPenaltyAddHistory(currentRunLength, runHistory, size);
      currentRunLength = 0;
    }
    currentRunLength += size;
    _finderPenaltyAddHistory(currentRunLength, runHistory, size);
    return _finderPenaltyCountPatterns(runHistory);
  }

  static List<int> _alignmentPositions(int version) {
    if (version == 1) return const <int>[];
    final int numAlign = version ~/ 7 + 2;
    final int step = (version == 32)
        ? 26
        : ((version * 4 + numAlign * 2 + 1) ~/ (numAlign * 2 - 2)) * 2;
    final List<int> result = <int>[6];
    for (int pos = version * 4 + 10; result.length < numAlign; pos -= step) {
      result.insert(1, pos);
    }
    return result;
  }
}
