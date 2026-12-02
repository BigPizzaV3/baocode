@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// An ACP agent of the user's (a command, here a stand-in shaped as
/// `ccdt acp` answers) driven as agy is: its models listed, a turn run
/// with its tool approved, and the conversation loaded again in a new
/// process without its replay shown twice.
void main() {
  late Directory home;
  late String cwd;
  late String log;
  late Map<String, String> environment;
  final fixture = p.join(
    Directory.current.path,
    'test',
    'fixtures',
    'fake_acp_agent.py',
  );

  setUp(() {
    home = Directory.systemTemp.createTempSync('acp-agent-');
    cwd = p.join(home.path, 'project');
    Directory(cwd).createSync();
    log = p.join(home.path, 'agent.log');
    environment = {
      'HOME': home.path,
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      'CLAUDE_CONFIG_DIR': p.join(home.path, '.claude'),
    };
  });

  tearDown(() => home.deleteSync(recursive: true));

  CommandAcpRuntime runtime([String? command]) => CommandAcpRuntime(
    key: 'ccdt',
    name: 'CC Desk Tunnel',
    command: command ?? "python3 '$fixture' '$log'",
    baseEnvironment: () async => environment,
  );

  List<Map<String, Object?>> asked() => [
    for (final line in File(log).readAsLinesSync())
      (jsonDecode(line) as Map).cast<String, Object?>(),
  ];

  Future<
    ({List<Map<String, Object?>> seen, List<Map<Object?, Object?>> approvals})
  >
  turn(AgyTransportCore core, String text) async {
    final seen = <Map<String, Object?>>[];
    final approvals = <Map<Object?, Object?>>[];
    final done = Completer<void>();
    final listening = core.messages.listen((message) {
      seen.add(message);
      if (message['type'] == 'control_request') {
        final request = message['request'] as Map;
        if (request['subtype'] == 'can_use_tool') approvals.add(request);
        core.write({
          'type': 'control_response',
          'response': {
            'subtype': 'success',
            'request_id': message['request_id'],
            'response': request['subtype'] == 'can_use_tool'
                ? const {'behavior': 'allow'}
                : const <String, Object?>{},
          },
        });
      }
      if (message['type'] == 'result' && !done.isCompleted) done.complete();
    });
    core.write({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': text},
        ],
      },
    });
    await done.future.timeout(const Duration(seconds: 30));
    await listening.cancel();
    return (seen: seen, approvals: approvals);
  }

  test('lists the models its session offers, with their efforts', () async {
    final models = await runtime().models(refresh: true);
    expect(models.map((m) => m.id), ['default', 'haiku', 'opus']);
    expect(models.first.efforts, ['low', 'high']);
  });

  test('says why when its command cannot run', () async {
    await expectLater(
      runtime('definitely-not-a-command-xyz').models(refresh: true),
      throwsA(isA<AgyUnavailable>()),
    );
  });

  test('runs a turn: options by category, modes as they are, no '
      'antigravity meta, tools as Claude Code names them', () async {
    final core = await AgyTransportCore.start(
      AgyLaunchOptions(
        cwd: cwd,
        model: 'haiku',
        effort: 'high',
        permissionMode: 'default',
        baseEnvironment: environment,
      ),
      runtime: runtime(),
    );
    final first = await turn(core, 'where am I?');
    final said = jsonEncode(first.seen);
    expect(said, contains('FRESH-ANSWER'));
    expect(first.approvals, hasLength(1));
    expect(first.approvals.single['tool_name'], 'Bash');
    expect((first.approvals.single['input'] as Map)['command'], 'pwd');
    expect(said, isNot(contains('"is_error":true')));

    final requests = asked();
    final created =
        requests.firstWhere((r) => r['method'] == 'session/new')['params']!
            as Map;
    expect(created.containsKey('_meta'), isFalse);
    expect(created['mcpServers'], isEmpty);
    final options = [
      for (final r in requests)
        if (r['method'] == 'session/set_config_option')
          '${(r['params']! as Map)['configId']}=${(r['params']! as Map)['value']}',
    ];
    expect(options, containsAll(['model=haiku', 'effort=high']));
    final modes = [
      for (final r in requests)
        if (r['method'] == 'session/set_mode') (r['params']! as Map)['modeId'],
    ];
    expect(modes, ['default']);
    final session = core.sessionId;
    core.close();
    await core.exited.timeout(const Duration(seconds: 10));

    // Opened again later: its session loaded, what it replays not shown.
    File(log).writeAsStringSync('');
    final again = await AgyTransportCore.start(
      AgyLaunchOptions(
        cwd: cwd,
        resume: session,
        model: 'haiku',
        permissionMode: 'default',
        baseEnvironment: environment,
      ),
      runtime: runtime(),
    );
    final second = await turn(again, 'and now?');
    final saidAgain = jsonEncode(second.seen);
    expect(saidAgain, contains('FRESH-ANSWER'));
    expect(saidAgain, isNot(contains('REPLAYED-AGENT')));
    final methods = [for (final r in asked()) r['method']];
    expect(methods, contains('session/load'));
    expect(methods, isNot(contains('session/new')));
    expect(methods, isNot(contains('session/resume')));
    again.close();
  });
}
