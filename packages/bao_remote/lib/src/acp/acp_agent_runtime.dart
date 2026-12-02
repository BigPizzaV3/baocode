import 'dart:async';
import 'dart:io';

import '../claude/claude_environment.dart';
import 'acp_connection.dart';
import 'acp_process_transport.dart';
import 'agy_quota.dart';
import 'agy_runtime.dart';

/// An ACP agent of the user's own, not agy: any program that speaks the
/// Agent Client Protocol on its stdio (`ccdt acp`, `gemini --acp`,
/// `claude-code-acp`…), started by a command the user gave in Settings →
/// Models. Its conversations are driven as agy's are ([AgyTransportCore]),
/// without what is agy's alone: its installs, Google sign-in, quota, its
/// `brain/` folder and `_meta.antigravity`.
abstract interface class AcpAgentRuntime implements AgyRuntime {
  /// What the user calls it (the upstream's name): in its errors.
  String get name;

  /// Its own, stable (the upstream's id): what keeps its sessions apart
  /// from agy's and another agent's in a conversation's file.
  String get key;
}

/// An [AcpAgentRuntime] started by a shell command line, [command], run
/// with the login shell's environment and [environment] over it.
class CommandAcpRuntime implements AcpAgentRuntime {
  CommandAcpRuntime({
    required this.key,
    required this.name,
    required this.command,
    this.environment = const {},
    Future<Map<String, String>> Function()? baseEnvironment,
  }) : _baseEnvironment = baseEnvironment ?? ClaudeEnvironment.of;

  @override
  final String key;

  @override
  final String name;

  /// As the user typed it: `ccdt acp`, `npx @zed-industries/claude-code-acp`.
  final String command;

  /// More environment of the user's, over the login shell's.
  final Map<String, String> environment;

  final Future<Map<String, String>> Function() _baseEnvironment;

  /// Those started and not yet gone, by all runtimes: ended on [stopAll].
  static final Set<AcpProcessTransport> _live = {};

  /// Models listed so far, by [key]: the agent is not started again for
  /// them on every picker opened.
  static final Map<String, List<AgyModel>> _models = {};

  /// How long a model list may take: the agent's boot and its session.
  static const listTimeout = Duration(seconds: 60);

  @override
  Future<String?> version() async => command.trim().isEmpty ? null : 'custom';

  @override
  Future<String> latestVersion() =>
      Future.error(AgyUnavailable('$name is not installed by BaoCode'));

  @override
  Future<void> install({void Function(double progress)? onProgress}) =>
      Future.error(AgyUnavailable('$name is not installed by BaoCode'));

  @override
  Future<AcpTransport> start(String cwd) async {
    if (!Directory(cwd).existsSync()) {
      throw AgyUnavailable('The folder $cwd is gone');
    }
    final line = command.trim();
    if (line.isEmpty) {
      throw AgyUnavailable(
        '$name has no command',
        detail: 'Set its command in Settings → Models → $name.',
      );
    }
    final base = await _baseEnvironment();
    final env = {...base, ...environment};
    final Process process;
    try {
      process = Platform.isWindows
          ? await Process.start(
              'cmd.exe',
              ['/d', '/s', '/c', line],
              workingDirectory: cwd,
              environment: env,
            )
          : await Process.start(
              '/bin/sh',
              ['-c', 'exec $line'],
              workingDirectory: cwd,
              environment: env,
              includeParentEnvironment: false,
            );
    } on ProcessException catch (error) {
      throw AgyUnavailable(
        '$name could not start',
        detail: '$line\n${error.message}',
      );
    }
    late final AcpProcessTransport transport;
    transport = AcpProcessTransport(
      process,
      onExit: (_) => _live.remove(transport),
    );
    _live.add(transport);
    return transport;
  }

  /// Nothing booted ahead: an agent of the user's may cost to keep up.
  @override
  void warm() {}

  @override
  List<AgyModel>? get cachedModels => _models[key];

  /// The models the agent offers, as its session's `model` option lists
  /// them (its `configOptions`, category `model`), each with the thinking
  /// levels of its `thought_level` option; one, `default`, when it has no
  /// such option. Asked of a session started for it in the home folder,
  /// closed after.
  @override
  Future<List<AgyModel>> models({bool refresh = false}) async {
    final cached = _models[key];
    if (!refresh && cached != null) return cached;
    final base = await _baseEnvironment();
    final home = base['HOME'] ?? base['USERPROFILE'] ?? Directory.current.path;
    final transport = await start(
      Directory(home).existsSync() ? home : Directory.current.path,
    );
    final connection = AcpConnection(
      transport,
      onRequest: (method, params) async =>
          throw const AcpError(-32601, 'Not supported'),
      onNotification: (_, _) {},
    );
    try {
      final hello = await connection
          .request('initialize', agyHello)
          .timeout(listTimeout);
      final started = await connection
          .request('session/new', {
            'cwd': Directory(home).existsSync() ? home : Directory.current.path,
            'mcpServers': const <Object?>[],
          })
          .timeout(listTimeout);
      final listed = acpAgentModels(started);
      if (started['sessionId'] case final String session
          when acpSessionCapability(hello, 'close')) {
        try {
          await connection
              .request('session/close', {'sessionId': session})
              .timeout(const Duration(seconds: 5));
        } on Object {
          // Ended with the process all the same.
        }
      }
      return _models[key] = listed;
    } on TimeoutException {
      throw AgyUnavailable(
        '$name did not answer',
        detail: await _said(transport),
      );
    } on AcpError catch (error) {
      if (error.closed) {
        throw AgyUnavailable('$name stopped', detail: await _said(transport));
      }
      throw AgyUnavailable('$name: ${error.message}');
    } finally {
      transport.close();
      unawaited(connection.dispose());
    }
  }

  /// What the agent said as it went, on stderr.
  static Future<String?> _said(AcpTransport transport) async {
    try {
      final exit = await transport.exited.timeout(const Duration(seconds: 2));
      return exit.stderr.trim().isEmpty ? null : exit.stderr.trim();
    } on TimeoutException {
      return null;
    }
  }

  @override
  String? get signedInAccount => null;

  @override
  AgyQuota? get cachedQuota => null;

  @override
  Future<AgyQuota> quota({bool refresh = false}) =>
      Future.error(AgyUnavailable('$name reports no quota'));

  @override
  Future<void> signIn({Future<void>? cancel}) =>
      Future.error(AgyUnavailable('Sign in to $name where it runs'));

  @override
  Future<void> signOut() async {}

  /// Its sessions are its own to keep: nothing deleted of them from here.
  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  Future<void> stopAll() async {
    for (final transport in [..._live]) {
      transport.close();
    }
    _live.clear();
  }
}

/// Whether an agent's `initialize` result ([hello]) offers session
/// capability [name] (`close`, `resume`, `fork`, `list`).
bool acpSessionCapability(Map<String, Object?>? hello, String name) =>
    switch (hello) {
      {
        'agentCapabilities': {
          'sessionCapabilities': final Map<Object?, Object?> caps,
        },
      }
          when caps.containsKey(name) =>
        caps[name] != null && caps[name] != false,
      _ => false,
    };

/// Whether an agent's `initialize` result offers `session/load`.
bool acpLoadsSessions(Map<String, Object?>? hello) => switch (hello) {
  {'agentCapabilities': {'loadSession': true}} => true,
  _ => false,
};

/// Whether an agent's `initialize` result takes MCP servers over HTTP.
bool acpTakesHttpMcp(Map<String, Object?>? hello) => switch (hello) {
  {'agentCapabilities': {'mcpCapabilities': {'http': true}}} => true,
  _ => false,
};

/// The config options (`configOptions`) of a session's [info] (its
/// `session/new` or `session/load` result, or a `config_option_update`).
List<Map<String, Object?>> acpConfigOptions(Map<String, Object?>? info) => [
  for (final option in info?['configOptions'] as List? ?? const [])
    if (option is Map) option.cast<String, Object?>(),
];

/// The option of [options] that sets [what] (`model`, `thought_level`,
/// `mode`): the one of that category, else of that id.
Map<String, Object?>? acpConfigOption(
  List<Map<String, Object?>> options,
  String what,
) =>
    options.where((option) => option['category'] == what).firstOrNull ??
    options.where((option) => option['id'] == what).firstOrNull;

/// The values a `select` option takes, and what each is called: flat, or
/// in groups (`{group, name, options}`).
List<({String value, String name})> acpOptionValues(
  Map<String, Object?>? option,
) {
  final values = <({String value, String name})>[];
  void add(Object? list) {
    for (final entry in list as List? ?? const []) {
      if (entry case {'value': final String value} when value.isNotEmpty) {
        values.add((value: value, name: '${entry['name'] ?? value}'));
      } else if (entry case {'options': final List<Object?> grouped}) {
        add(grouped);
      }
    }
  }

  add(option?['options']);
  return values;
}

/// The models a session [info] offers to pick ([AcpAgentRuntime.models]).
List<AgyModel> acpAgentModels(Map<String, Object?> info) {
  final options = acpConfigOptions(info);
  final efforts = [
    for (final level in acpOptionValues(
      acpConfigOption(options, 'thought_level'),
    ))
      if (level.value != 'default') level.value,
  ];
  final models = [
    for (final model in acpOptionValues(acpConfigOption(options, 'model')))
      AgyModel(model.value, model.name, efforts: efforts),
  ];
  if (models.isNotEmpty) return models;
  // The older, unstable list of models (`models.availableModels`).
  if (info['models'] case {'availableModels': final List<Object?> listed}) {
    final unstable = [
      for (final model in listed)
        if (model case {'modelId': final String id} when id.isNotEmpty)
          AgyModel(id, '${model['name'] ?? id}', efforts: efforts),
    ];
    if (unstable.isNotEmpty) return unstable;
  }
  return [AgyModel('default', 'Default', efforts: efforts)];
}
