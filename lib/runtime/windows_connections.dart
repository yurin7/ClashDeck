import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'mihomo_api.dart';
import 'runtime_controller.dart';

enum ConnectionSearchScope { all, process, rule, host }

class WindowsConnection {
  WindowsConnection._(
    Map<dynamic, dynamic> data,
    WindowsConnection? previous,
    Duration elapsed,
    Set<String> groupNames,
    this.lastSeenAt,
  ) : id = data['id'] as String,
      downloaded = _bytes(data['download']),
      uploaded = _bytes(data['upload']),
      startedAt = DateTime.tryParse(_text(data['start'])) {
    final chain = data['chains'];
    chains = chain is List
        ? List.unmodifiable(chain.whereType<String>().toList().reversed)
        : const [];
    final metadata = data['metadata'];
    final meta = metadata is Map ? metadata : const {};
    host = _firstText([meta['host'], meta['sniffHost']]);
    destinationIp = _text(meta['destinationIP']);
    final targetHost = host.isNotEmpty ? host : destinationIp;
    destination = _endpoint(targetHost, _text(meta['destinationPort']));
    source = _endpoint(_text(meta['sourceIP']), _text(meta['sourcePort']));
    transport = _text(meta['network']).toUpperCase();
    inboundType = _text(meta['type']).toUpperCase();
    final rawUid = meta['uid'];
    uid = rawUid is num && rawUid.toInt() > 0 ? rawUid.toInt() : null;
    processPath = _text(meta['processPath']);
    final executable = _firstText([processPath, meta['process']]);
    process = executable.split(RegExp(r'[/\\]')).last;
    ruleType = _text(data['rule']);
    rulePayload = _text(data['rulePayload']);
    rule = [ruleType, rulePayload].where((part) => part.isNotEmpty).join(' · ');
    groups = Set.unmodifiable(chains.where(groupNames.contains));
    downRate = _rate(downloaded, previous?.downloaded, elapsed);
    upRate = _rate(uploaded, previous?.uploaded, elapsed);
    searchText = [
      destination,
      destinationIp,
      source,
      transport,
      inboundType,
      process,
      processPath,
      rule,
      ...chains,
    ].join(' ').toLowerCase();
  }

  final String id;
  final int downloaded;
  final int uploaded;
  final DateTime? startedAt;
  final DateTime? lastSeenAt;
  late final List<String> chains;
  late final Set<String> groups;
  late final String host;
  late final String destinationIp;
  late final String destination;
  late final String source;
  late final String transport;
  late final String inboundType;
  late final int? uid;
  late final String process;
  late final String processPath;
  late final String ruleType;
  late final String rulePayload;
  late final String rule;
  late final int? downRate;
  late final int? upRate;
  late final String searchText;

  String get processKey => process.toLowerCase();

  bool get isInner => inboundType == 'INNER';

  bool get isDirect =>
      chains.isNotEmpty && chains.last.toUpperCase() == 'DIRECT';

  bool get isReject =>
      chains.isNotEmpty && chains.last.toUpperCase().startsWith('REJECT');

  String get networkBadge =>
      [transport, inboundType].where((part) => part.isNotEmpty).join(' · ');

  String get displayProcess {
    if (process.isNotEmpty) return process;
    if (isInner) return '内核内部 (Mihomo)';
    if (uid != null) return 'UID $uid';
    return '未知进程';
  }

  String get processFilterKey {
    if (process.isNotEmpty) return processKey;
    if (isInner) return '__inner__';
    if (uid != null) return '__uid_$uid';
    return '';
  }

  String get displayRule {
    if (rule.isNotEmpty) return rule;
    if (isInner) return '内部连接 (INNER)';
    return '无匹配规则';
  }

  String get ruleFilterKey {
    if (rule.isNotEmpty) return rule;
    if (isInner) return '__inner__';
    return '';
  }

  String? get extraDestinationIp =>
      destinationIp.isNotEmpty && host.isNotEmpty && destinationIp != host
      ? destinationIp
      : null;

  Duration? durationAt(DateTime now) {
    final started = startedAt;
    if (started == null) return null;
    final diff = now.difference(started);
    return diff.isNegative ? Duration.zero : diff;
  }

  String textForScope(ConnectionSearchScope scope, {String? processLabel}) {
    final parts = switch (scope) {
      ConnectionSearchScope.all => [
        destination,
        host,
        destinationIp,
        source,
        transport,
        inboundType,
        process,
        displayProcess,
        if (processLabel != null && processLabel.isNotEmpty) processLabel,
        processPath,
        if (uid != null) 'uid $uid',
        rule,
        displayRule,
        ...chains,
      ],
      ConnectionSearchScope.process => [
        process,
        displayProcess,
        if (processLabel != null && processLabel.isNotEmpty) processLabel,
        processPath,
        if (uid != null) 'uid $uid',
      ],
      ConnectionSearchScope.rule => [
        rule,
        displayRule,
        ruleType,
        rulePayload,
        ...chains,
      ],
      ConnectionSearchScope.host => [host, destination, destinationIp, source],
    };
    return parts.where((part) => part.isNotEmpty).join(' ');
  }

  bool matches({
    required String keyword,
    String? group,
    String? executable,
    String? matchedRule,
  }) =>
      (group == null || groups.contains(group)) &&
      (executable == null || processKey == executable) &&
      (matchedRule == null || rule == matchedRule) &&
      searchText.contains(keyword);

  bool matchesAdvanced({
    required String query,
    ConnectionSearchScope scope = ConnectionSearchScope.all,
    bool caseSensitive = false,
    bool wholeWord = false,
    bool useRegex = false,
    RegExp? compiledPattern,
    String? group,
    String? processFilter,
    String? ruleFilter,
    String? processLabel,
  }) {
    if (group != null && !groups.contains(group)) return false;
    if (processFilter != null && processFilterKey != processFilter) {
      return false;
    }
    if (ruleFilter != null && ruleFilterKey != ruleFilter) return false;
    if (query.isEmpty) return true;
    final haystack = textForScope(scope, processLabel: processLabel);
    if (useRegex || wholeWord) {
      final regex =
          compiledPattern ??
          compileQueryPattern(
            query,
            caseSensitive: caseSensitive,
            wholeWord: wholeWord,
            useRegex: useRegex,
          );
      if (regex == null) return false;
      return regex.hasMatch(haystack);
    }
    if (caseSensitive) return haystack.contains(query);
    return haystack.toLowerCase().contains(query.toLowerCase());
  }

  static RegExp? compileQueryPattern(
    String query, {
    required bool caseSensitive,
    required bool wholeWord,
    required bool useRegex,
  }) {
    if (query.isEmpty) return null;
    if (!useRegex && !wholeWord) return null;
    final body = useRegex ? query : RegExp.escape(query);
    final pattern = wholeWord
        ? '(?<![A-Za-z0-9_])(?:$body)(?![A-Za-z0-9_])'
        : body;
    try {
      return RegExp(pattern, caseSensitive: caseSensitive);
    } on FormatException {
      return null;
    }
  }

  static String? validateRegex(String query) {
    if (query.isEmpty) return null;
    try {
      RegExp(query);
      return null;
    } on FormatException {
      return '正则表达式语法无效';
    }
  }

  static int _bytes(Object? value) => value is num ? value.toInt() : 0;
  static String _text(Object? value) => value?.toString().trim() ?? '';
  static String _firstText(List<Object?> values) => values
      .map(_text)
      .firstWhere((value) => value.isNotEmpty, orElse: () => '');

  static String _endpoint(String host, String port) {
    if (host.isEmpty) return '—';
    if (port.isEmpty || port == '0') return host;
    return host.contains(':') ? '[$host]:$port' : '$host:$port';
  }

  static int? _rate(int current, int? last, Duration elapsed) {
    if (last == null || elapsed.inMicroseconds <= 0) return null;
    return (math.max(0, current - last) * 1000000 / elapsed.inMicroseconds)
        .round();
  }
}

/// The controller reports only open sockets. Remember recently observed ones
/// when they disappear, with the last sampled byte counts.
class WindowsConnectionHistory {
  static const closedLimit = 500;
  Map<String, WindowsConnection> _open = {};
  final _closed = ListQueue<WindowsConnection>();
  Duration? _sampledAt;

  int downloaded = 0;
  int uploaded = 0;

  Iterable<WindowsConnection> get open => _open.values;
  Iterable<WindowsConnection> get closed => _closed;

  void apply(
    Map<String, Object?> snapshot, {
    required Duration at,
    required Set<String> groupNames,
    DateTime? now,
  }) {
    final sampledAtWall = now ?? DateTime.now();
    final samples = snapshot['connections'];
    final elapsed = at - (_sampledAt ?? at);
    final next = <String, WindowsConnection>{};
    if (samples is List) {
      for (final data in samples.whereType<Map>()) {
        final id = data['id'];
        if (id is! String || id.isEmpty) continue;
        next[id] = WindowsConnection._(
          data,
          _open[id],
          elapsed,
          groupNames,
          sampledAtWall,
        );
      }
    }
    _archive(_open.values.where((old) => !next.containsKey(old.id)));
    _open = next;
    _sampledAt = at;
    downloaded = WindowsConnection._bytes(snapshot['downloadTotal']);
    uploaded = WindowsConnection._bytes(snapshot['uploadTotal']);
  }

  void endSession() {
    _archive(_open.values);
    _open = {};
    _sampledAt = null;
  }

  void clearClosed() => _closed.clear();

  void _archive(Iterable<WindowsConnection> entries) {
    for (final entry in entries) {
      _closed.addFirst(entry);
      if (_closed.length > closedLimit) _closed.removeLast();
    }
  }
}

class WindowsConnectionMonitor extends ChangeNotifier {
  WindowsConnectionMonitor(
    this.runtime,
    this.groupNames, {
    this.pollInBackground = true,
  }) {
    runtime.addListener(_syncSession);
    _syncSession();
  }

  final RuntimeController runtime;
  final Set<String> Function() groupNames;
  final bool pollInBackground;
  final history = WindowsConnectionHistory();
  final _clock = Stopwatch()..start();
  Timer? _timer;
  MihomoApi? _request;
  bool _running = false;
  int? _pid;
  bool _visible = false;
  bool _appActive = true;
  bool _paused = false;
  bool _disposed = false;
  bool stale = false;
  bool closing = false;

  bool get running => _running;
  bool get paused => _paused;
  int? get count => running && !stale ? history.open.length : null;

  bool get _shouldPoll =>
      !_disposed &&
      _running &&
      _appActive &&
      !_paused &&
      (_visible || pollInBackground);

  void _syncSession() {
    final isRunning = runtime.phase == RuntimePhase.running;
    final nextPid = isRunning ? runtime.pid : null;
    if (!isRunning) {
      if (!_running) return;
      _cancelPoll();
      history.endSession();
      stale = false;
      _running = false;
      _pid = null;
      _paused = false;
      notifyListeners();
      return;
    }

    final pidChanged = _pid != null && nextPid != null && _pid != nextPid;
    if (!_running || pidChanged) {
      _cancelPoll();
      history.endSession();
      stale = false;
      _running = true;
      _pid = nextPid;
      history.downloaded = 0;
      history.uploaded = 0;
      if (_shouldPoll) unawaited(_poll());
      notifyListeners();
      return;
    }
    if (_pid == null && nextPid != null) {
      _pid = nextPid;
    }
  }

  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    _timer?.cancel();
    if (!_shouldPoll) return;
    if (visible) {
      unawaited(_poll());
    } else if (_request == null) {
      _timer = Timer(const Duration(seconds: 3), _poll);
    }
  }

  void setAppActive(bool active) {
    if (_appActive == active) return;
    _appActive = active;
    if (!active) {
      _cancelPoll();
      return;
    }
    if (_shouldPoll && _request == null) {
      if (_visible) {
        unawaited(_poll());
      } else {
        _timer = Timer(const Duration(seconds: 3), _poll);
      }
    }
  }

  void setPaused(bool paused) {
    if (_paused == paused) return;
    _paused = paused;
    if (paused) {
      _cancelPoll();
    } else if (_shouldPoll) {
      unawaited(_poll());
    }
    notifyListeners();
  }

  void togglePaused() => setPaused(!_paused);

  Future<void> refresh() => _poll(force: true);

  Future<void> _poll({bool force = false}) async {
    if (_disposed || !_running || _request != null) return;
    if (!force && !_shouldPoll) return;
    _timer?.cancel();
    final client = runtime.api;
    _request = client;
    try {
      final snapshot = await client.connections();
      if (_request != client) return;
      if (!snapshot.containsKey('connections')) throw const FormatException();
      history.apply(snapshot, at: _clock.elapsed, groupNames: groupNames());
      stale = false;
    } catch (_) {
      if (_request != client) return;
      stale = true;
    } finally {
      if (_request == client) {
        client.close();
        _request = null;
        if (_shouldPoll) {
          _timer = Timer(Duration(seconds: _visible ? 1 : 3), _poll);
        }
        notifyListeners();
      }
    }
  }

  Future<void> close({String? id}) async {
    if (!running || closing) return;
    final pid = _pid;
    final client = runtime.api;
    closing = true;
    notifyListeners();
    try {
      if (id == null) {
        await client.closeAllConnections();
      } else {
        await client.closeConnection(id);
      }
    } finally {
      client.close();
      closing = false;
      if (!_disposed) {
        if (_running && _pid == pid) {
          _cancelPoll();
          unawaited(_poll(force: true));
        }
        notifyListeners();
      }
    }
  }

  void clearClosed() {
    history.clearClosed();
    notifyListeners();
  }

  void _cancelPoll() {
    _timer?.cancel();
    _timer = null;
    _request?.close();
    _request = null;
  }

  @override
  void dispose() {
    _disposed = true;
    runtime.removeListener(_syncSession);
    _cancelPoll();
    super.dispose();
  }
}
