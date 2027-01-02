import 'dart:io';

import 'package:test/test.dart';
import 'package:test_impact/plan.dart';
import 'package:test_impact/repository.dart';
import 'package:test_impact/runner.dart';

void main() {
  group('actual Git snapshots', () {
    late Directory root;
    late Repository repo;

    void git(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: root.path);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }

    void write(String path, String source) {
      File('${root.path}/$path')
        ..createSync(recursive: true)
        ..writeAsStringSync(source);
    }

    setUp(() {
      root = Directory.systemTemp.createTempSync('rune-impact-');
      addTearDown(() => root.deleteSync(recursive: true));
      repo = Repository(root.path);
      git(['init', '-q']);
      for (var i = 0; i < 4; i++) {
        write('test/unrelated_${i}_test.dart', '');
      }
      write('lib/old.dart', 'class A {}');
      write('lib/api.dart', "export 'old.dart';");
      write('lib/test/api_test.dart', "import '../api.dart';");
      write('test/other_test.dart', "import 'package:rune/api.dart';");
      write(
        'integration_test/app_test.dart',
        "import 'package:rune/test/api_test.dart';",
      );
      git(['add', '.']);
      git([
        '-c',
        'user.name=Tester',
        '-c',
        'user.email=test@example.org',
        'commit',
        '--no-gpg-sign',
        '-qm',
        'base',
      ]);
    });

    test('rename, staged, unstaged and new files; base graph preserves old consumers', () {
      git(['mv', 'lib/old.dart', 'lib/new name.dart']);
      write('lib/api.dart', '');
      write('test/added_test.dart', "import 'package:rune/new name.dart';");
      final diff = repo.diff('HEAD');
      expect(diff.paths, {
        'lib/old.dart',
        'lib/new name.dart',
        'lib/api.dart',
        'test/added_test.dart',
      });
      final plan = selectTests(diff.paths, repo, diff: diff);
      expect(plan.flutter.full, isFalse);
      expect(plan.flutter.reasons.keys.toSet(), {
        'lib/test/api_test.dart',
        'test/other_test.dart',
        'test/added_test.dart',
      });
      expect(plan.e2e.reasons.keys, ['integration_test/app_test.dart']);
      expect(plan.rust.selected, isFalse);
      final graphs = repo.graphs(repo.dartFiles(), diff);
      expect(graphs.first.affected(['lib/old.dart']), {'lib/old.dart'});
      expect(
        graphs.last.affected(['lib/old.dart']),
        contains('test/other_test.dart'),
      );
    });

    test('an untracked replacement still has a base version', () {
      git(['update-index', '--force-remove', 'lib/api.dart']);
      write('lib/api.dart', '');
      final diff = repo.diff('HEAD');
      expect(diff.paths, {'lib/api.dart'});
      expect(diff.added, isEmpty);
      expect(
        repo.graphs(repo.dartFiles(), diff).last.affected(['lib/old.dart']),
        contains('test/other_test.dart'),
      );
    });

    test('changed and direct tests precede transitive tests exactly once', () {
      write('test/direct_test.dart', "import 'package:rune/old.dart';");
      final plan = selectTests({'lib/old.dart', 'test/other_test.dart'}, repo);
      expect(plan.flutter.toJson()['priority'], {
        'changed': ['test/other_test.dart'],
        'direct': ['test/direct_test.dart'],
      });
      expect(
        plan.flutter.reasons['lib/test/api_test.dart'],
        startsWith('Transitive'),
      );
      expect(commands(plan).where((c) => c[1] == 'test'), [
        [
          'flutter',
          'test',
          '--no-pub',
          'test/other_test.dart',
          'test/direct_test.dart',
        ],
        ['flutter', 'test', '--no-pub', 'lib/test/api_test.dart'],
      ]);
    });

    test(
      'a direct match promotes a weaker reason and an edit wins over both',
      () {
        write('lib/a.dart', '');
        write('lib/api.dart', "export 'a.dart';");
        final plan = selectTests({
          'lib/a.dart',
          'lib/api.dart',
          'test/other_test.dart',
        }, repo);
        expect(plan.flutter.priority, [
          'test/other_test.dart',
          'lib/test/api_test.dart',
        ]);
        expect(plan.flutter.remaining, isEmpty);
        expect(
          plan.flutter.reasons['lib/test/api_test.dart'],
          'Direct Dart dependency: lib/api.dart',
        );
        expect(
          plan.flutter.reasons['test/other_test.dart'],
          startsWith('Changed test'),
        );
        expect(commands(plan).where((c) => c[1] == 'test'), hasLength(1));
      },
    );

    test('direct relationships in the base graph survive a removed import', () {
      write('test/other_test.dart', '');
      final diff = repo.diff('HEAD');
      final plan = selectTests({'lib/api.dart'}, repo, diff: diff);
      expect(plan.flutter.priority, [
        'lib/test/api_test.dart',
        'test/other_test.dart',
      ]);
    });

    test(
      'broad fan-out retains the priority batch and runs every other file',
      () {
        final plan = selectTests({
          'lib/api.dart',
          'test/unrelated_0_test.dart',
          'test/unrelated_1_test.dart',
        }, repo);
        expect(plan.flutter.full, isTrue);
        expect(plan.flutter.toJson()['priority'], {
          'changed': [
            'test/unrelated_0_test.dart',
            'test/unrelated_1_test.dart',
          ],
          'direct': ['lib/test/api_test.dart', 'test/other_test.dart'],
        });
        final batches = commands(plan).where((c) => c[1] == 'test').toList();
        expect(batches, hasLength(2));
        expect(batches.first.skip(3), plan.flutter.priority);
        expect(batches.last.skip(3), [
          'test/unrelated_2_test.dart',
          'test/unrelated_3_test.dart',
        ]);
      },
    );

    test(
      'when every Flutter file is edited there is no empty second batch',
      () {
        final plan = selectTests(
          repo.dartFiles().where((p) => p.endsWith('_test.dart')).toSet(),
          repo,
        );
        expect(plan.flutter.fullReason, contains('60%'));
        expect(
          commands(plan).where((c) => c[1] == 'test').single.skip(3),
          hasLength(6),
        );
        expect(plan.rust.selected, isFalse);
      },
    );

    test('a second unmapped source widens an otherwise precise selection', () {
      write('lib/unrelated.dart', '');
      final plan = selectTests({'lib/api.dart', 'lib/unrelated.dart'}, repo);
      expect(plan.flutter.priority, isEmpty);
      expect(commands(plan).last, [
        'flutter',
        'test',
        '--no-pub',
        'lib/test',
        'test',
      ]);
      expect(plan.flutter.fullReason, contains('unrelated.dart'));
      expect(plan.rust.selected, isFalse);
    });

    test('changed test and its E2E caller stay separate', () {
      final plan = selectTests({'lib/test/api_test.dart'}, repo);
      expect(plan.flutter.reasons.keys, ['lib/test/api_test.dart']);
      expect(plan.e2e.reasons.keys, ['integration_test/app_test.dart']);
      expect(commands(plan).last, [
        'flutter',
        'test',
        '--no-pub',
        'lib/test/api_test.dart',
      ]);
      final manual = selectTests({'integration_test/app_test.dart'}, repo);
      expect(manual.e2e.selected, isTrue);
      expect(commands(manual), isEmpty);
    });

    test('docs and an empty diff do not trigger executable suites', () {
      expect(repo.diff('HEAD').paths, isEmpty);
      expect(commands(selectTests({'documents/example.md'}, repo)), isEmpty);
      expect(commands(selectTests({}, repo)), isEmpty);
      expect(
        () => repo.diff('unknown-revision'),
        throwsA(isA<ProcessException>()),
      );
    });
  });

  test('unknown and selector changes never narrow the baseline', () {
    for (final change in [
      'Cargo.lock',
      'new/file.ext',
      'tools/test_impact/lib/plan.dart',
    ]) {
      final plan = selectTests({change}, Repository('.'));
      expect(plan.flutter.full, isTrue);
      expect(plan.rust.full, isTrue);
      expect(plan.e2e.full, isTrue);
      final suites = commands(plan).where((c) => c[1] == 'test').toList();
      expect(suites[0], containsAll(['lib/test', 'test']));
      expect(
        suites[1],
        containsAllInOrder(['--workspace', '--exclude', 'hub']),
      );
      expect(suites[2], containsAllInOrder(['-p', 'hub', '--test-threads=2']));
    }
  });

  test('Cargo is batched by package, Hub runs separately', () {
    final plan = Plan();
    for (final name in ['database', 'hub', 'rune-cli']) {
      plan.rust.add(name, 'crate');
    }
    final cargo = commands(plan).where((c) => c.first == 'cargo').toList();
    expect(cargo, hasLength(2));
    expect(
      cargo.first,
      containsAllInOrder(['-p', 'database', '-p', 'rune-cli']),
    );
    expect(cargo.first, isNot(contains('hub')));
    expect(cargo.last, contains('hub'));
  });

  test('Cargo target filters stay local to one package, including Hub', () {
    final plan = selectTests({
      'hand-puppet/tests/rhythm.rs',
      'hand-puppet/tests/acts.rs',
      'database/tests/scan_transactions_test.rs',
      'native/hub/tests/sync_scale_test.rs',
    }, Repository('../..'));
    expect(plan.flutter.selected, isFalse);
    expect(plan.rust.toJson()['tests'], {
      'database': ['scan_transactions_test'],
      'hand-puppet': ['acts', 'rhythm'],
      'hub': ['sync_scale_test'],
    });
    plan.rust.add('rune-cli', 'independent source change');
    expect(commands(plan).where((c) => c.first == 'cargo'), [
      [
        'cargo',
        'test',
        '-p',
        'database',
        '--no-fail-fast',
        '--test',
        'scan_transactions_test',
      ],
      [
        'cargo',
        'test',
        '-p',
        'hand-puppet',
        '--no-fail-fast',
        '--test',
        'acts',
        '--test',
        'rhythm',
      ],
      ['cargo', 'test', '--no-fail-fast', '-p', 'rune-cli'],
      [
        'cargo',
        'test',
        '-p',
        'hub',
        '--no-fail-fast',
        '--test',
        'sync_scale_test',
        '--',
        '--test-threads=2',
      ],
    ]);
  });

  test(
    'package and workspace selections override test filters in either order',
    () {
      for (final first in [true, false]) {
        final plan = Plan();
        void narrow() => plan.rust.addTest('hub', 'scale', 'tests/scale.rs');
        if (first) narrow();
        plan.rust.add('hub', 'source');
        if (!first) narrow();
        expect(plan.rust.reasons['hub'], 'source');
        expect(commands(plan).last, isNot(contains('--test')));
        plan.rust.addTest('database', 'scan', 'tests/scan.rs');
        plan.rust.all('global');
        narrow();
        expect(plan.rust.toJson(), {'all': true, 'reason': 'global'});
        expect(commands(plan).expand((c) => c), isNot(contains('--test')));
      }
    },
  );

  test('shared and removed Rust tests widen to downstream packages', () {
    for (final path in [
      'sync-orm/tests/support/note_transactions.rs',
      'sync-orm/tests/removed.rs',
    ]) {
      final plan = selectTests({
        path,
        'database/tests/scan_transactions_test.rs',
      }, Repository('../..'));
      expect(
        plan.rust.reasons.keys,
        containsAll(['sync-orm', 'database', 'hub']),
      );
      expect(plan.rust.testsFor('database'), isEmpty);
      expect(plan.flutter.selected, isFalse);
    }
  });

  if (Platform.environment['RUNE_VERIFY_DART_GRAPH'] == '1') {
    test('real Flutter commands cover the plan without duplicates or E2E', () {
      final repo = Repository('../..');
      final inventory = repo
          .dartFiles()
          .where(
            (file) =>
                file.endsWith('_test.dart') &&
                (file.startsWith('lib/test/') || file.startsWith('test/')),
          )
          .toSet();
      final plan = selectTests({'lib/providers/status.dart'}, repo);
      expect(
        plan.flutter.priority,
        contains('lib/test/providers/playback_status_frame_test.dart'),
      );
      final batches = commands(plan).where((c) => c[1] == 'test').toList();
      final files = batches.expand((c) => c.skip(3)).toList();
      // Refactoring the provider may reduce fan-out below the threshold.
      final expected = plan.flutter.full
          ? inventory
          : plan.flutter.reasons.keys;
      expect(files, unorderedEquals(expected));
      expect(files.take(plan.flutter.priority.length), plan.flutter.priority);
      expect(files.every(inventory.contains), isTrue);
    });
  }

  test('real Cargo metadata, message boundaries and shader resources', () {
    final repo = Repository('../..');
    final plan = selectTests({'database/src/connection.rs'}, repo);
    expect(
      plan.rust.reasons.keys,
      containsAll(['database', 'hub', 'rune-cli']),
    );
    expect(
      plan.flutter.reasons.keys,
      contains('lib/test/history_collection_test.dart'),
    );
    final contract = selectTests({'native/hub/src/messages/playback.rs'}, repo);
    expect(contract.rust.reasons.keys, contains('hub'));
    expect(contract.flutter.full, isTrue);
    final shader = selectTests({'lib/shaders/gradient.frag'}, repo);
    expect(
      shader.flutter.reasons.keys,
      contains('lib/test/shader_runtime_stages_test.dart'),
    );
    expect(
      shader.rust.reasons.keys,
      containsAll(['visualizer', 'visualizer-gl', 'hub']),
    );
    expect(selectTests({'assets/startup_0.ogg'}, repo).rust.full, isTrue);
    final manifest = selectTests({'pubspec.yaml'}, repo);
    expect(manifest.rust.reasons.keys, ['hub']);
    expect(manifest.flutter.full, isTrue);
  });
}
