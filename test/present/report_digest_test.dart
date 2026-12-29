import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dshpartner/present/report_digest.dart';
import 'package:flutter_test/flutter_test.dart';

/// 社区回归仅使用合成样例及对应的内容校验记录。
void main() {
  final Directory fixtures = Directory('test/fixtures/report_digest');

  List<DigestFact> loadFacts(String name, {bool withState = false}) {
    final File file = File('${fixtures.path}/$name');
    expect(file.existsSync(), isTrue, reason: '缺少固定语料 ${file.path}');
    final Map<String, Object?> payload =
        jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    final List<Object?> items = payload['items'] as List<Object?>;
    return <DigestFact>[
      for (int i = 0; i < items.length; i++)
        () {
          final Map<String, Object?> item = items[i] as Map<String, Object?>;
          return DigestFact(
            summary: item['summary'] as String? ?? '',
            state: withState ? (item['state'] as String? ?? 'completed') : 'completed',
            originKey: '${item['id'] ?? 'row-$i'}@$i',
          );
        }(),
    ];
  }

  group('固定语料门槛（发布门槛，不许放宽）', () {
    test('语料 sha256 与记录一致', () {
      final File manifest = File('${fixtures.path}/FIXTURES.sha256');
      expect(manifest.existsSync(), isTrue);
      final List<String> lines = manifest
          .readAsLinesSync()
          .where((String l) => l.trim().isNotEmpty)
          .toList();
      expect(lines, isNotEmpty);
      for (final String line in lines) {
        final List<String> parts = line.trim().split(RegExp(r'\s+'));
        expect(parts.length, 2, reason: '格式应为 <sha256>  <文件名>');
        final File target = File('${fixtures.path}/${parts[1]}');
        expect(target.existsSync(), isTrue, reason: parts[1]);
        final String actual =
            sha256.convert(target.readAsBytesSync()).toString();
        expect(actual, parts[0], reason: '${parts[1]} 内容已变，先确认是有意更新语料');
      }
    });

    test('待拍板召回 ≥ 11/12', () {
      final List<DigestFact> asks = loadFacts('asks_labeled.json', withState: true);
      expect(asks.length, 12);
      int recalled = 0;
      final List<String> missed = <String>[];
      for (final DigestFact fact in asks) {
        final ReportDigest digest = buildDigest(<DigestFact>[fact]);
        if (digest.verdict == DigestVerdict.needsRuling) {
          recalled++;
        } else {
          missed.add(fact.originKey);
        }
      }
      expect(missed, isEmpty, reason: '召回 $recalled/12，漏报：$missed');
      expect(recalled, greaterThanOrEqualTo(11));
    });

    test('纯完成误判「要你定」= 0/156', () {
      final List<DigestFact> pure = loadFacts('pure_completed.json');
      expect(pure.length, 156);
      final List<String> falsePositives = <String>[];
      for (final DigestFact fact in pure) {
        final ReportDigest digest = buildDigest(<DigestFact>[fact]);
        if (digest.verdict == DigestVerdict.needsRuling) {
          falsePositives.add(fact.originKey);
        }
      }
      expect(falsePositives, isEmpty, reason: '误判：$falsePositives');
    });

    test('纯完成误判「出问题」≤ 15%（156 份里 ≤23）', () {
      final List<DigestFact> pure = loadFacts('pure_completed.json');
      int flagged = 0;
      for (final DigestFact fact in pure) {
        final ReportDigest digest = buildDigest(<DigestFact>[fact]);
        if (digest.verdict == DigestVerdict.hasProblem) flagged++;
      }
      expect(flagged / pure.length, lessThanOrEqualTo(0.15));
      expect(flagged, lessThanOrEqualTo(23));
    });

    test('整条成品 runes ≤ 700，纯完成 ≤ 120', () {
      final List<DigestFact> all = <DigestFact>[
        ...loadFacts('asks_labeled.json', withState: true),
        ...loadFacts('pure_completed.json'),
      ];
      for (final DigestFact fact in all) {
        final ReportDigest digest = buildDigest(<DigestFact>[fact]);
        expect(
          digest.text.runes.length,
          lessThanOrEqualTo(700),
          reason: fact.originKey,
        );
        if (digest.verdict == DigestVerdict.plainDone) {
          expect(
            digest.text.runes.length,
            lessThanOrEqualTo(120),
            reason: fact.originKey,
          );
        }
      }
    });
  });

  group('判定口径', () {
    DigestFact fact(String summary, {String state = 'completed', String key = 's1@1'}) =>
        DigestFact(summary: summary, state: state, originKey: key);

    test('A 组独立成句即可判：等裁定 / 待你发话 / 二选一', () {
      for (final String text in <String>[
        '已按红线向主控报三个选项并等裁定。',
        '发版脚本 dry-run 通过，实际发布待你发话。',
        '若「覆盖到 11:45」是硬性验收条件，建议二选一：放开授权或开启命令执行开关。',
        '这条测试文件需要父会话裁定：等 UIF 落库后由任一方补提交。',
      ]) {
        final ReportDigest digest = buildDigest(<DigestFact>[fact(text)]);
        expect(digest.verdict, DigestVerdict.needsRuling, reason: text);
        expect(digest.askCount, greaterThanOrEqualTo(1), reason: text);
      }
    });

    test('B 组必须同句三元合取：疑问从句不算待拍板', () {
      for (final String text in <String>[
        '下一步查 eu.org 申请是否还活着。',
        '正在单独复跑确认是否 P4 引入。',
        '已把闸门判据从退出码改为回读事实：三路径是否已干净。',
      ]) {
        final ReportDigest digest = buildDigest(<DigestFact>[fact(text)]);
        expect(digest.verdict, isNot(DigestVerdict.needsRuling), reason: text);
      }
    });

    test('C 组分句级否定抑制：同句有「全绿」不吞掉另一个分句的真失败', () {
      final ReportDigest digest = buildDigest(<DigestFact>[
        fact('analyze 0 error 零 warning，run_gates 51 通过 2 失败（两条均来自他人未提交产出）。'),
      ]);
      expect(digest.verdict, DigestVerdict.hasProblem);
      expect(digest.problemCount, greaterThanOrEqualTo(1));
    });

    test('否定完成态不判「出问题」：0 失败 / 全绿 / 物理阻塞项', () {
      for (final String text in <String>[
        'v1.7 W3 完成并提交：门禁 35 通过/0 失败、测试 645 条全过、analyze 0 error。',
        '仅剩真机与外部凭据类物理阻塞项。',
        '门禁 37 通过 / 0 失败 / 0 已知红，lint 零新增。',
      ]) {
        final ReportDigest digest = buildDigest(<DigestFact>[fact(text)]);
        expect(digest.verdict, DigestVerdict.plainDone, reason: text);
      }
    });

    test('needsReview 不作「要你定」信号，仅在 waiting-human 时并入', () {
      final ReportDigest reviewOnly = buildDigest(<DigestFact>[
        DigestFact(
          summary: '全应用 UI 审美审查完成：9 个域 152 页、303 帧全部判完并落盘。',
          state: 'completed',
          originKey: 's1@1',
          needsReview: true,
        ),
      ]);
      expect(reviewOnly.verdict, DigestVerdict.plainDone);

      final ReportDigest waiting = buildDigest(<DigestFact>[
        DigestFact(
          summary: '全应用 UI 审美审查完成。',
          state: 'waiting-human',
          originKey: 's1@2',
          needsReview: true,
        ),
      ]);
      expect(waiting.verdict, DigestVerdict.needsRuling);
    });

    test('expects_reply 与 askCreated 直接判「要你定」', () {
      final ReportDigest byExpects = buildDigest(<DigestFact>[
        DigestFact(
          summary: '活干完了。',
          state: 'progress',
          originKey: 's1@1',
          expectsReply: true,
        ),
      ]);
      expect(byExpects.verdict, DigestVerdict.needsRuling);
      final ReportDigest byAsk = buildDigest(<DigestFact>[
        DigestFact(
          summary: '活干完了。',
          state: 'progress',
          originKey: 's1@2',
          askCreated: true,
        ),
      ]);
      expect(byAsk.verdict, DigestVerdict.needsRuling);
    });

    test('句内二次切分计条：一句两件事算 2 件', () {
      final ReportDigest digest = buildDigest(<DigestFact>[
        fact('剩余需用户拍板：是否现在开一个日本出口号实测，以及是否清理 12 个旧临时文件。'),
      ]);
      expect(digest.verdict, DigestVerdict.needsRuling);
      expect(digest.askCount, 2);
    });

    test('高风险词面标 [必须拍板]，其余标 [可代答]', () {
      final ReportDigest risky = buildDigest(<DigestFact>[
        fact('这批改动要不要现在发版，待你发话。'),
      ]);
      expect(risky.text, contains('[必须拍板]'));

      final ReportDigest plain = buildDigest(<DigestFact>[
        fact('文档口径要不要改，请你定。'),
      ]);
      expect(plain.text, contains('[可代答]'));
    });

    test('路线有变：忽略 status 的计划结构差异', () {
      final DigestFact first = DigestFact(
        summary: '推进中。',
        state: 'progress',
        originKey: 's1@1',
        planJson: jsonEncode(<Map<String, Object?>>[
          <String, Object?>{'id': 'a', 'text': '写摘要器', 'status': 'pending'},
          <String, Object?>{'id': 'b', 'text': '接线', 'status': 'pending'},
        ]),
      );
      final DigestFact statusOnly = DigestFact(
        summary: '推进中。',
        state: 'progress',
        originKey: 's1@2',
        planJson: jsonEncode(<Map<String, Object?>>[
          <String, Object?>{'id': 'a', 'text': '写摘要器', 'status': 'done'},
          <String, Object?>{'id': 'b', 'text': '接线', 'status': 'active'},
        ]),
      );
      final DigestFact structureChanged = DigestFact(
        summary: '推进中。',
        state: 'progress',
        originKey: 's1@3',
        planJson: jsonEncode(<Map<String, Object?>>[
          <String, Object?>{'id': 'a', 'text': '写摘要器', 'status': 'done'},
          <String, Object?>{'id': 'c', 'text': '改词表', 'status': 'active'},
        ]),
      );
      expect(buildDigest(<DigestFact>[first, statusOnly]).routeChange, isFalse);
      expect(
        buildDigest(<DigestFact>[first, structureChanged]).routeChange,
        isTrue,
      );
    });

    test('planStructureOf：项序无关、保留重复、坏 JSON 当没报计划', () {
      final String a = jsonEncode(<Map<String, Object?>>[
        <String, Object?>{'id': '1', 'text': '甲', 'status': 'pending'},
        <String, Object?>{'id': '2', 'text': '乙', 'status': 'done'},
      ]);
      final String b = jsonEncode(<Map<String, Object?>>[
        <String, Object?>{'id': '2', 'text': '乙', 'status': 'pending'},
        <String, Object?>{'id': '1', 'text': '甲', 'status': 'active'},
      ]);
      expect(planStructureOf(a), planStructureOf(b));
      expect(planStructureOf(null), isNull);
      expect(planStructureOf('null'), isNull);
      expect(planStructureOf('{'), isNull);
      expect(planStructureOf('[]'), '');
    });

    test('纯完成两档措辞：有弱信号时不说「无待你定的事」并降置信', () {
      final ReportDigest clean = buildDigest(<DigestFact>[
        fact('门禁 37 通过 / 0 失败，证据已入库。'),
      ]);
      expect(clean.verdict, DigestVerdict.plainDone);
      expect(clean.confidence, DigestConfidence.high);
      expect(clean.text, contains('无待你定的事'));

      final ReportDigest weak = buildDigest(<DigestFact>[
        fact('本轮只做只读核对，未涉及裁定与授权。'),
      ]);
      expect(weak.verdict, DigestVerdict.plainDone);
      expect(weak.confidence, DigestConfidence.low);
      expect(weak.text, isNot(contains('无待你定的事')));
      expect(weak.text, contains('未见明确待你定的事项'));
    });
  });

  group('预算与合并', () {
    test('三条合并：originKeys 齐全、不重、事项不少', () {
      final List<DigestFact> facts = <DigestFact>[
        const DigestFact(
          summary: '日志已重新打包上传成功，实际发布待你发话。',
          state: 'completed',
          originKey: 'asg-1@11',
        ),
        const DigestFact(
          summary: '三条真正未决，另有复核一项。',
          state: 'progress',
          originKey: 'asg-1@12',
        ),
        const DigestFact(
          summary: '门禁 37 通过 / 0 失败。',
          state: 'completed',
          originKey: 'asg-1@13',
        ),
      ];
      final ReportDigest digest = buildDigest(facts);
      expect(digest.originKeys.length, 3);
      expect(digest.originKeys.toSet().length, 3);
      expect(digest.originKeys.first, 'asg-1@11');
      expect(digest.originKeys.last, 'asg-1@13');
      expect(digest.askCount, greaterThanOrEqualTo(2));
      expect(digest.verdict, DigestVerdict.needsRuling);
      expect(digest.text.runes.length, lessThanOrEqualTo(700));
    });

    test('originKeys 去重后按原序', () {
      final ReportDigest digest = buildDigest(<DigestFact>[
        const DigestFact(summary: '甲。', state: 'completed', originKey: 'a@1'),
        const DigestFact(summary: '乙。', state: 'completed', originKey: 'b@2'),
        const DigestFact(summary: '甲重复。', state: 'completed', originKey: 'a@1'),
      ]);
      expect(digest.originKeys, <String>['a@1', 'b@2']);
    });

    test('塞不下的如实写「另有 N 件」，不静默丢', () {
      final List<DigestFact> facts = <DigestFact>[
        for (int i = 0; i < 12; i++)
          DigestFact(
            summary: '第 $i 件事需要你拍板：是否现在开一个日本出口号实测日语回填修复，'
                '以及是否清理 12 个下划线开头旧临时文件（已确认仍在）。',
            state: 'completed',
            originKey: 's@$i',
          ),
      ];
      final ReportDigest digest = buildDigest(facts);
      expect(digest.askCount, greaterThan(3));
      expect(digest.text.runes.length, lessThanOrEqualTo(700));
      expect(digest.text, contains('另有 '));
      expect(digest.text, contains('件未展开'));
    });

    test('空列表不抛，给出确定的纯完成句', () {
      final ReportDigest digest = buildDigest(const <DigestFact>[]);
      expect(digest.verdict, DigestVerdict.plainDone);
      expect(digest.text, '无待你定的事');
      expect(digest.originKeys, isEmpty);
    });

    test('极端预算（maxChars 很小）不超限、不留空段标题', () {
      final ReportDigest digest = buildDigest(
        <DigestFact>[
          const DigestFact(
            summary: '实际发布待你发话，另有一条问题：门禁 1 失败。',
            state: 'completed',
            originKey: 's@1',
          ),
        ],
        maxChars: 60,
      );
      expect(digest.text.runes.length, lessThanOrEqualTo(60));
      expect(digest.text, isNot(contains('要你定：\n问题')));
      expect(digest.text, isNot(endsWith('要你定：')));
    });
  });
}
