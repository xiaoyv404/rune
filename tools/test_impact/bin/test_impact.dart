import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:test_impact/plan.dart';
import 'package:test_impact/repository.dart';
import 'package:test_impact/runner.dart';

void _summary(String name, Selection selection) {
  if (selection.full) {
    stdout.writeln('$name: ALL (${selection.fullReason})');
  } else {
    stdout.writeln('$name: ${selection.reasons.length}');
  }
  if (selection is FlutterSelection && selection.priority.isNotEmpty) {
    stdout.writeln('  First batch: ${selection.priority.length}');
    for (final file in selection.priority) {
      stdout.writeln('    $file <- ${selection.reasons[file]}');
    }
    stdout.writeln('  Remaining: ${selection.remaining.length}');
    if (!selection.full) {
      for (final file in selection.remaining) {
        stdout.writeln('    $file <- ${selection.reasons[file]}');
      }
    }
  } else if (!selection.full) {
    selection.reasons.forEach((target, why) {
      final tests = selection is RustSelection
          ? selection.testsFor(target)
          : const <String>[];
      final suffix = tests.isEmpty ? '' : ' --test ${tests.join(' --test ')}';
      stdout.writeln('  $target$suffix <- $why');
    });
  }
}

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption(
      'base',
      defaultsTo: 'origin/master',
      help: 'Compare the working tree to the merge base with this ref.',
    )
    ..addFlag(
      'all',
      negatable: false,
      help: 'Force both complete behavior suites.',
    )
    ..addFlag(
      'run',
      negatable: false,
      help: 'Execute Cargo and Flutter behavior tests after planning.',
    )
    ..addFlag('json', negatable: false, help: 'Print only JSON (plan mode).')
    ..addFlag('help', abbr: 'h', negatable: false);
  late final ArgResults args;
  try {
    args = parser.parse(arguments);
    if ((args.flag('json') && args.flag('run')) ||
        (args.flag('all') && args.wasParsed('base')) ||
        (args.rest.isNotEmpty &&
            (args.flag('all') || args.wasParsed('base')))) {
      throw FormatException(
        'Use --json without --run. Choose one of explicit paths, --base or --all.',
      );
    }
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    stderr.writeln(parser.usage);
    exitCode = 64;
    return;
  }
  if (args.flag('help')) {
    stdout.writeln(
      'test_impact [options] [repository-relative paths to simulate]',
    );
    stdout.writeln(parser.usage);
    return;
  }

  // Run from the standalone package, not the Flutter application package.
  final repo = Repository(p.normalize(p.absolute('../..')));
  if (!File('${repo.root}/tools/test_impact/pubspec.yaml').existsSync()) {
    stderr.writeln('Run from tools/test_impact or use just test-plan.');
    exitCode = 64;
    return;
  }
  final head = repo.head;
  Diff? diff;
  var changes = args.rest.toSet();
  late final Plan plan;
  if (args.flag('all')) {
    plan = Plan()..all('Explicit full run');
  } else {
    try {
      if (changes.isEmpty) {
        diff = repo.diff(args.option('base')!);
        changes = diff.paths;
      }
      plan = selectTests(changes, repo, diff: diff);
    } on Exception catch (error) {
      plan = Plan()..all('Analysis failed: $error');
    }
  }
  final mode = args.flag('all')
      ? 'all'
      : args.rest.isNotEmpty
      ? 'paths'
      : 'diff';
  if (args.flag('json')) {
    stdout.writeln(
      const JsonEncoder.withIndent('  ').convert({
        'version': 2,
        'mode': mode,
        'head': head,
        'base': diff?.base,
        'changes': changes.toList()..sort(),
        ...plan.toJson(),
      }),
    );
    return;
  }
  stdout.writeln(
    'Rune test impact ($mode): ${diff?.base ?? mode} -> $head + working tree',
  );
  stdout.writeln('Changed paths: ${changes.length}');
  _summary('Rust', plan.rust);
  _summary('Flutter', plan.flutter);
  _summary('E2E (manual, not run)', plan.e2e);
  for (final item in plan.manual) {
    stdout.writeln('Manual, not run: $item');
  }
  if (args.flag('run')) {
    if (!plan.rust.selected && !plan.flutter.selected) {
      stdout.writeln('No automated behavior tests selected.');
      if (plan.e2e.selected || plan.manual.isNotEmpty) exitCode = 2;
      return;
    }
    exitCode = await execute(plan, repo.root);
  }
}
