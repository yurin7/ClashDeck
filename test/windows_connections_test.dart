import 'package:clashdeck/core/yaml/yaml_doc.dart';
import 'package:clashdeck/runtime/mihomo_api.dart';
import 'package:clashdeck/runtime/runtime_controller.dart';
import 'package:clashdeck/runtime/windows_connections.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('连接按策略组、进程、规则筛选，速率按实际采样间隔计算', () {
    final history = WindowsConnectionHistory();
    Map<String, Object?> snapshot(int bytes, {bool closed = false}) => {
      'downloadTotal': bytes,
      'connections': [
        if (!closed)
          {
            'id': 'demo',
            'download': bytes,
            'metadata': {
              'destinationIP': '2001:db8::1',
              'destinationPort': '443',
              'processPath': r'C:\Apps\Example.EXE',
            },
            'chains': ['东京', '默认出口', '外层策略'],
            'rule': 'DomainSuffix',
            'rulePayload': 'example.org',
          },
      ],
    };

    const groups = {'默认出口', '外层策略'};
    history.apply(snapshot(100), at: Duration.zero, groupNames: groups);
    expect(history.open.single.downRate, isNull);
    history.apply(
      snapshot(700),
      at: const Duration(milliseconds: 1500),
      groupNames: groups,
    );
    final entry = history.open.single;
    expect(entry.destination, '[2001:db8::1]:443');
    expect(entry.chains, ['外层策略', '默认出口', '东京']);
    expect(entry.downRate, 400);
    expect(
      entry.matches(
        keyword: '2001:db8',
        group: '默认出口',
        executable: 'example.exe',
        matchedRule: 'DomainSuffix · example.org',
      ),
      isTrue,
    );
    expect(entry.matches(keyword: '', group: '东京'), isFalse);

    history.apply(
      snapshot(700, closed: true),
      at: const Duration(seconds: 2),
      groupNames: groups,
    );
    expect(history.open, isEmpty);
    expect(history.closed.single.downloaded, 700);
  });

  test('连接元数据：域名、目标 IP、入站类型、徽章与显示名', () {
    final entries = _entries([
      _connection(
        id: 'tun',
        host: 'chatgpt.com',
        destinationIp: '104.18.32.47',
        destinationPort: '443',
        type: 'TUN',
        network: 'tcp',
        uid: 10245,
      ),
      _connection(
        id: 'direct',
        host: 'business-ad.cdn-go.cn',
        destinationPort: '443',
        type: 'HTTPS',
        network: 'tcp',
        process: 'com.tencent.mobileqq',
        rule: 'RuleSet',
        rulePayload: 'meta-cn',
        chains: ['DIRECT'],
      ),
      _connection(
        id: 'inner',
        destinationIp: '45.192.242.44',
        destinationPort: '54211',
        type: 'Inner',
        network: 'tcp',
        chains: ['__chain_jp-jp_1'],
      ),
      _connection(
        id: 'unknown',
        destinationIp: '10.0.0.1',
        destinationPort: '53',
        type: 'TUN',
        network: 'udp',
      ),
      _connection(
        id: 'reject',
        destinationIp: '1.1.1.1',
        destinationPort: '443',
        type: 'TUN',
        network: 'tcp',
        chains: ['REJECT-DROP'],
      ),
      _connection(
        id: 'same',
        host: 'example.com',
        destinationIp: 'example.com',
        destinationPort: '443',
        type: 'TUN',
        network: 'tcp',
      ),
      _connection(
        id: 'sniff',
        sniffHost: 'sniff.example.com',
        destinationIp: '93.184.216.34',
        destinationPort: '443',
        type: 'TUN',
        network: 'tcp',
      ),
      _connection(
        id: 'zero-uid',
        destinationIp: '10.0.0.2',
        destinationPort: '443',
        type: 'TUN',
        network: 'tcp',
        uid: 0,
      ),
    ]);

    final tun = entries['tun']!;
    expect(tun.host, 'chatgpt.com');
    expect(tun.destinationIp, '104.18.32.47');
    expect(tun.extraDestinationIp, '104.18.32.47');
    expect(tun.destination, 'chatgpt.com:443');
    expect(tun.inboundType, 'TUN');
    expect(tun.networkBadge, 'TCP · TUN');
    expect(tun.uid, 10245);
    expect(tun.displayProcess, 'UID 10245');
    expect(tun.isInner, isFalse);
    expect(tun.displayRule, '无匹配规则');

    final direct = entries['direct']!;
    expect(direct.inboundType, 'HTTPS');
    expect(direct.networkBadge, 'TCP · HTTPS');
    expect(direct.isDirect, isTrue);
    expect(direct.isReject, isFalse);
    expect(direct.displayRule, 'RuleSet · meta-cn');
    expect(direct.displayProcess, 'com.tencent.mobileqq');
    expect(direct.extraDestinationIp, isNull);

    final inner = entries['inner']!;
    expect(inner.isInner, isTrue);
    expect(inner.inboundType, 'INNER');
    expect(inner.networkBadge, 'TCP · INNER');
    expect(inner.displayProcess, '内核内部 (Mihomo)');
    expect(inner.displayRule, '内部连接 (INNER)');
    expect(inner.destination, '45.192.242.44:54211');

    expect(entries['unknown']!.displayProcess, '未知进程');
    expect(entries['unknown']!.uid, isNull);
    expect(entries['reject']!.isReject, isTrue);
    expect(entries['reject']!.isDirect, isFalse);

    expect(entries['same']!.extraDestinationIp, isNull);
    expect(entries['same']!.destination, 'example.com:443');

    expect(entries['sniff']!.host, 'sniff.example.com');
    expect(entries['sniff']!.extraDestinationIp, '93.184.216.34');

    expect(entries['zero-uid']!.uid, isNull);
    expect(entries['zero-uid']!.displayProcess, '未知进程');
  });

  test('matchesAdvanced 按范围搜索，大小写与范围互不干扰', () {
    final entries = _entries(_sampleConnections);
    final proxied = entries['proxied']!;
    final direct = entries['direct']!;

    expect(proxied.matchesAdvanced(query: 'meta-ai'), isTrue);
    expect(
      proxied.matchesAdvanced(
        query: 'meta-ai',
        scope: ConnectionSearchScope.all,
      ),
      isTrue,
    );
    expect(
      proxied.matchesAdvanced(
        query: 'meta-ai',
        scope: ConnectionSearchScope.process,
      ),
      isFalse,
    );
    expect(
      proxied.matchesAdvanced(
        query: 'meta-ai',
        scope: ConnectionSearchScope.rule,
      ),
      isTrue,
    );

    expect(
      proxied.matchesAdvanced(
        query: '104.18.32.47',
        scope: ConnectionSearchScope.host,
      ),
      isTrue,
    );
    expect(
      proxied.matchesAdvanced(
        query: '104.18.32.47',
        scope: ConnectionSearchScope.process,
      ),
      isFalse,
    );
    expect(
      direct.matchesAdvanced(
        query: 'business-ad.cdn-go.cn',
        scope: ConnectionSearchScope.host,
      ),
      isTrue,
    );
    expect(
      direct.matchesAdvanced(
        query: 'com.tencent.mobileqq',
        scope: ConnectionSearchScope.process,
      ),
      isTrue,
    );
    expect(
      direct.matchesAdvanced(
        query: 'com.tencent.mobileqq',
        scope: ConnectionSearchScope.host,
      ),
      isFalse,
    );
    expect(
      direct.matchesAdvanced(
        query: 'meta-cn',
        scope: ConnectionSearchScope.rule,
      ),
      isTrue,
    );

    expect(proxied.matchesAdvanced(query: 'CHATGPT'), isTrue);
    expect(
      proxied.matchesAdvanced(query: 'CHATGPT', caseSensitive: true),
      isFalse,
    );
    expect(
      proxied.matchesAdvanced(query: 'RuleSet', caseSensitive: true),
      isTrue,
    );
    expect(
      proxied.matchesAdvanced(query: 'ruleset', caseSensitive: true),
      isFalse,
    );
  });

  test('matchesAdvanced 整词匹配：QQ 命中 QQ.exe，不命中 QQMusic.exe', () {
    final entries = _entries([
      _connection(id: 'qq', process: 'QQ.exe', destinationIp: '10.0.0.1'),
      _connection(
        id: 'music',
        process: 'QQMusic.exe',
        destinationIp: '10.0.0.2',
      ),
    ]);

    expect(
      entries['qq']!.matchesAdvanced(query: 'QQ', wholeWord: true),
      isTrue,
    );
    expect(
      entries['music']!.matchesAdvanced(query: 'QQ', wholeWord: true),
      isFalse,
    );
    expect(entries['music']!.matchesAdvanced(query: 'QQ'), isTrue);
  });

  test('matchesAdvanced 正则模式与 validateRegex', () {
    final entries = _entries(_sampleConnections);
    final proxied = entries['proxied']!;

    expect(proxied.matchesAdvanced(query: '.*', useRegex: true), isTrue);
    expect(
      proxied.matchesAdvanced(query: r'^chatgpt\.com', useRegex: true),
      isTrue,
    );
    expect(
      proxied.matchesAdvanced(query: '[unclosed', useRegex: true),
      isFalse,
    );

    expect(WindowsConnection.validateRegex('[unclosed'), isNotNull);
    expect(WindowsConnection.validateRegex('chatgpt.*'), isNull);
    expect(WindowsConnection.validateRegex(''), isNull);
  });

  test('matchesAdvanced 进程/规则筛选键与进程标签', () {
    final entries = _entries(_sampleConnections);
    final proxied = entries['proxied']!;
    final direct = entries['direct']!;
    final inner = entries['inner']!;

    expect(proxied.processFilterKey, 'com.openai.chatgpt');
    expect(
      proxied.matchesAdvanced(query: '', processFilter: 'com.openai.chatgpt'),
      isTrue,
    );
    expect(
      proxied.matchesAdvanced(query: '', processFilter: 'com.tencent.mobileqq'),
      isFalse,
    );
    expect(proxied.ruleFilterKey, 'RuleSet · meta-ai');
    expect(
      proxied.matchesAdvanced(query: '', ruleFilter: 'RuleSet · meta-ai'),
      isTrue,
    );
    expect(
      proxied.matchesAdvanced(query: '', ruleFilter: 'RuleSet · meta-cn'),
      isFalse,
    );
    expect(inner.processFilterKey, '__inner__');
    expect(inner.ruleFilterKey, '__inner__');

    expect(
      direct.matchesAdvanced(
        query: '腾讯',
        scope: ConnectionSearchScope.process,
        processLabel: '腾讯QQ',
      ),
      isTrue,
    );
    expect(
      direct.matchesAdvanced(query: '腾讯', scope: ConnectionSearchScope.process),
      isFalse,
    );
    expect(
      proxied.matchesAdvanced(
        query: '腾讯元宝',
        scope: ConnectionSearchScope.process,
        processLabel: '腾讯元宝',
      ),
      isTrue,
    );

    expect(
      proxied.matchesAdvanced(
        query: 'chatgpt',
        processFilter: 'com.openai.chatgpt',
      ),
      isTrue,
    );
    expect(
      proxied.matchesAdvanced(
        query: 'chatgpt',
        processFilter: 'com.tencent.mobileqq',
      ),
      isFalse,
    );
  });

  testWidgets('WindowsConnectionMonitor：暂停停止轮询并通知，继续后恢复轮询', (tester) async {
    final api = _FakeConnectionsApi();
    final runtime = _testRuntime(api);
    runtime.debugSetPhase(RuntimePhase.running);
    final monitor = WindowsConnectionMonitor(runtime, () => const {});
    var notifications = 0;
    monitor.addListener(() => notifications += 1);

    expect(monitor.running, isTrue);
    await tester.pump();
    expect(api.connectionsCalls, 1);

    await tester.pump(const Duration(seconds: 3));
    expect(api.connectionsCalls, 2);

    final beforePause = notifications;
    monitor.togglePaused();
    expect(monitor.paused, isTrue);
    expect(notifications, beforePause + 1);

    await tester.pump(const Duration(seconds: 5));
    expect(api.connectionsCalls, 2);

    final beforeResume = notifications;
    monitor.setPaused(false);
    expect(monitor.paused, isFalse);
    expect(notifications, beforeResume + 1);
    await tester.pump();
    expect(api.connectionsCalls, 3);

    monitor.dispose();
    runtime.dispose();
  });

  testWidgets('WindowsConnectionMonitor：Android running（pid 为空）同步为运行态', (
    tester,
  ) async {
    final api = _FakeConnectionsApi();
    final runtime = _testRuntime(api);
    runtime.debugSetPhase(RuntimePhase.running);
    expect(runtime.pid, isNull);

    final monitor = WindowsConnectionMonitor(runtime, () => const {});
    expect(monitor.running, isTrue);
    await tester.pump();

    await runtime.applyStatus({'running': false});
    expect(monitor.running, isFalse);

    monitor.dispose();
    runtime.dispose();
  });
}

/// 构造一个最小可用的 [RuntimeController]，通过 [apiOverride] 绕开真实网络。
RuntimeController _testRuntime(MihomoApi api) => RuntimeController(
  configProvider: () => YamlDoc.parse('mixed-port: 7890\n'),
  channel: const MethodChannel('test/windows_connections'),
  apiOverride: api,
  pollInterval: const Duration(hours: 1),
);

final List<Map<String, Object?>> _sampleConnections = [
  _connection(
    id: 'direct',
    host: 'business-ad.cdn-go.cn',
    destinationPort: '443',
    type: 'HTTPS',
    network: 'tcp',
    process: 'com.tencent.mobileqq',
    rule: 'RuleSet',
    rulePayload: 'meta-cn',
    chains: ['DIRECT'],
    download: 774,
    upload: 2880,
  ),
  _connection(
    id: 'proxied',
    host: 'chatgpt.com',
    destinationIp: '104.18.32.47',
    destinationPort: '443',
    type: 'TUN',
    network: 'tcp',
    process: 'com.openai.chatgpt',
    rule: 'RuleSet',
    rulePayload: 'meta-ai',
    chains: ['HK-38723', 'HK', 'DEFAULT'],
    download: 9584,
    upload: 5755,
  ),
  _connection(
    id: 'inner',
    destinationIp: '45.192.242.44',
    destinationPort: '54211',
    type: 'Inner',
    network: 'tcp',
    chains: ['__chain_jp-jp_1'],
  ),
];

Map<String, WindowsConnection> _entries(List<Map<String, Object?>> items) {
  final history = WindowsConnectionHistory();
  history.apply(
    {'connections': items, 'downloadTotal': 0, 'uploadTotal': 0},
    at: Duration.zero,
    groupNames: const {},
  );
  return {for (final entry in history.open) entry.id: entry};
}

Map<String, Object?> _connection({
  required String id,
  String host = '',
  String sniffHost = '',
  String destinationIp = '',
  String destinationPort = '',
  String sourceIp = '',
  String sourcePort = '',
  String type = '',
  String network = '',
  String process = '',
  String processPath = '',
  int? uid,
  String rule = '',
  String rulePayload = '',
  List<String> chains = const [],
  int download = 0,
  int upload = 0,
}) => {
  'id': id,
  'download': download,
  'upload': upload,
  'chains': chains,
  'rule': rule,
  'rulePayload': rulePayload,
  'metadata': <String, Object?>{
    'host': host,
    'sniffHost': sniffHost,
    'destinationIP': destinationIp,
    'destinationPort': destinationPort,
    'sourceIP': sourceIp,
    'sourcePort': sourcePort,
    'type': type,
    'network': network,
    'process': process,
    'processPath': processPath,
    'uid': uid,
  },
};

class _FakeConnectionsApi extends MihomoApi {
  _FakeConnectionsApi() : super(port: 1);

  int connectionsCalls = 0;

  @override
  Future<Map<String, Object?>> connections() async {
    connectionsCalls += 1;
    return {
      'connections': _sampleConnections,
      'downloadTotal': 0,
      'uploadTotal': 0,
    };
  }

  @override
  Stream<({int up, int down})> traffic() =>
      const Stream<({int up, int down})>.empty();

  @override
  void close() {}
}
