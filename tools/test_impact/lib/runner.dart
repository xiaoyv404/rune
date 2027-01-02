import 'dart:io';

import 'plan.dart';

/// Build argument vectors only; Git paths are never evaluated by a shell.
Iterable<List<String>> commands(Plan plan) sync* {
  final hub = plan.rust.full || plan.rust.reasons.containsKey('hub');
  if (plan.flutter.selected || hub) {
    yield ['flutter', 'pub', 'get'];
    yield ['rinf', 'gen'];
  }
  if (plan.flutter.selected) {
    yield ['flutter', 'gen-l10n'];
    if (plan.flutter.full && plan.flutter.priority.isEmpty) {
      yield ['flutter', 'test', '--no-pub', 'lib/test', 'test'];
    } else {
      // Separate processes ensure the first batch finishes before the rest,
      // even when Flutter runs files concurrently within each batch.
      for (final files in [plan.flutter.priority, plan.flutter.remaining]) {
        // Keep each invocation below the Windows command line limit.
        var batch = <String>[];
        var length = 0;
        for (final file in files) {
          if (length + file.length > 24000 && batch.isNotEmpty) {
            yield ['flutter', 'test', '--no-pub', ...batch];
            batch = [];
            length = 0;
          }
          batch.add(file);
          length += file.length + 3;
        }
        if (batch.isNotEmpty) yield ['flutter', 'test', '--no-pub', ...batch];
      }
    }
  }
  // --test applies to the entire Cargo invocation. Never group a restricted
  // package with another package or it can suppress unrelated tests.
  final packages = <String>[];
  if (!plan.rust.full) {
    for (final name in plan.rust.reasons.keys) {
      if (name == 'hub') continue;
      final tests = plan.rust.testsFor(name);
      if (tests.isEmpty) {
        packages.add(name);
      } else {
        yield [
          'cargo',
          'test',
          '-p',
          name,
          '--no-fail-fast',
          for (final test in tests) ...['--test', test],
        ];
      }
    }
  }
  if (plan.rust.full || packages.isNotEmpty) {
    yield [
      'cargo',
      'test',
      '--no-fail-fast',
      if (plan.rust.full) ...[
        '--workspace',
        '--exclude',
        'hub',
      ] else
        for (final name in packages) ...['-p', name],
    ];
  }
  if (hub) {
    yield [
      'cargo',
      'test',
      '-p',
      'hub',
      '--no-fail-fast',
      for (final target in plan.rust.testsFor('hub')) ...['--test', target],
      '--',
      '--test-threads=2',
    ];
  }
}

/// Fail immediately on a failed prerequisite; otherwise finish all suites.
Future<int> execute(Plan plan, String root) async {
  var status = 0;
  for (final command in commands(plan)) {
    stdout.writeln('> ${command.join(' ')}');
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: root,
      mode: ProcessStartMode.inheritStdio,
    );
    final code = await process.exitCode;
    if (code != 0) {
      if (command[1] != 'test') return code;
      status = code;
    }
  }
  return status;
}
