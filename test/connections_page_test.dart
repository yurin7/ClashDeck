import 'package:clashdeck/core/yaml/yaml_doc.dart';
import 'package:clashdeck/runtime/mihomo_api.dart';
import 'package:clashdeck/runtime/runtime_controller.dart';
import 'package:clashdeck/runtime/windows_connections.dart';
import 'package:clashdeck/ui/connections_page.dart';
import 'package:clashdeck/ui/theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const Map<String, String> _appLabels = {
  'com.tencent.mobileqq': 'QQ',
  'com.openai.chatgpt': 'ChatGPT',
};

void main() {
  testWidgets('活跃与已关闭渲染：徽章、应用标签与流量合计', (tester) async {
    final harness = await _pumpPage(tester);
    expect(tester.takeException(), isNull);

    expect(find.text('实时连接'), findsOneWidget);
    expect(find.text('活跃 3'), findsOneWidget);
    expect(find.text('已关闭 1'), findsOneWidget);

    expect(find.text('QQ'), findsOneWidget);
    expect(find.text('ChatGPT'), findsOneWidget);
    expect(find.text('内核内部 (Mihomo)'), findsOneWidget);

    expect(find.text('TCP · HTTPS'), findsOneWidget);
    expect(find.text('TCP · TUN'), findsOneWidget);
    expect(find.text('TCP · INNER'), findsOneWidget);
    expect(find.text('RuleSet · meta-cn'), findsOneWidget);
    expect(find.text('RuleSet · meta-ai'), findsOneWidget);
    expect(find.text('内部连接 (INNER)'), findsOneWidget);
    expect(find.textContaining('104.18.32.47'), findsOneWidget);

    expect(find.text('↓ 1.50 KB'), findsOneWidget);
    expect(find.text('↑ 2.50 KB'), findsOneWidget);
    expect(find.text('↓ 774 B'), findsOneWidget);
    expect(find.text('↑ 2.81 KB'), findsOneWidget);
    expect(find.text('↓ 9.36 KB'), findsOneWidget);
    expect(find.text('↑ 5.62 KB'), findsOneWidget);

    expect(tester.takeException(), isNull);
    await _disposePage(tester, harness);
  });

  testWidgets('搜索：Aa / ab / 正则 / 非法正则 / 范围 chip', (tester) async {
    final harness = await _pumpPage(tester);
    final search = find.byType(TextField);

    await tester.enterText(search, 'CHATGPT');
    await tester.pump();
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);
    expect(find.text('chatgpt.com:443'), findsOneWidget);

    await tester.tap(find.text('Aa'));
    await tester.pump();
    expect(find.text('没有匹配的连接'), findsOneWidget);

    await tester.tap(find.text('Aa'));
    await tester.pump();
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);

    await tester.enterText(search, 'mobile');
    await tester.pump();
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);

    await tester.tap(find.text('ab'));
    await tester.pump();
    expect(find.text('没有匹配的连接'), findsOneWidget);

    await tester.tap(find.text('ab'));
    await tester.pump();
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);

    await tester.enterText(search, 'chatgpt|business');
    await tester.pump();
    expect(find.text('没有匹配的连接'), findsOneWidget);

    await tester.tap(find.text('.*'));
    await tester.pump();
    expect(find.text('显示 2 / 3 条连接'), findsOneWidget);

    await tester.enterText(search, '[unclosed');
    await tester.pump();
    expect(find.text('正则表达式无效'), findsOneWidget);
    expect(find.text('关闭正则模式'), findsOneWidget);

    await tester.tap(find.text('关闭正则模式'));
    await tester.pump();
    expect(find.text('没有匹配的连接'), findsOneWidget);

    await tester.tap(find.text('清除全部筛选'));
    await tester.pump();
    expect(find.text('显示 1 / 3 条连接'), findsNothing);

    await tester.enterText(search, 'meta-ai');
    await tester.pump();
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);

    await tester.tap(find.text('进程'));
    await tester.pump();
    expect(find.text('没有匹配的连接'), findsOneWidget);

    await tester.tap(find.text('规则'));
    await tester.pump();
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);

    await tester.tap(find.text('IP / 网址'));
    await tester.pump();
    expect(find.text('没有匹配的连接'), findsOneWidget);

    await tester.tap(find.text('重置筛选'));
    await tester.pump();

    await tester.tap(find.text('全部进程'));
    await _settle(tester);
    expect(find.text('按进程筛选'), findsOneWidget);
    final processSheet = find.byType(BottomSheet);
    expect(
      find.descendant(of: processSheet, matching: find.text('QQ')),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(of: processSheet, matching: find.text('QQ')),
    );
    await _settle(tester);
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);
    expect(find.text('chatgpt.com:443'), findsNothing);

    await tester.tap(find.text('重置筛选'));
    await tester.pump();
    expect(find.text('chatgpt.com:443'), findsOneWidget);

    await tester.tap(find.text('全部规则'));
    await _settle(tester);
    expect(find.text('按规则筛选'), findsOneWidget);
    final ruleSheet = find.byType(BottomSheet);
    expect(
      find.descendant(of: ruleSheet, matching: find.text('RuleSet · meta-ai')),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(of: ruleSheet, matching: find.text('RuleSet · meta-ai')),
    );
    await _settle(tester);
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);
    expect(find.text('chatgpt.com:443'), findsOneWidget);
    expect(find.text('business-ad.cdn-go.cn:443'), findsNothing);

    await tester.tap(find.text('重置筛选'));
    await tester.pump();
    expect(find.text('business-ad.cdn-go.cn:443'), findsOneWidget);

    expect(tester.takeException(), isNull);
    await _disposePage(tester, harness);
  });

  testWidgets('排序 sheet、已关闭 tab 清空、暂停继续与空闲态', (tester) async {
    final harness = await _pumpPage(tester);

    await tester.ensureVisible(find.text('按时间'));
    await tester.pump();
    await tester.tap(find.text('按时间'));
    await _settle(tester);
    expect(find.text('排序方式'), findsOneWidget);
    await tester.tap(find.text('按下载'));
    await _settle(tester);
    expect(find.text('按下载'), findsOneWidget);

    final proxiedTop = tester.getTopLeft(find.text('chatgpt.com:443')).dy;
    final directTop = tester
        .getTopLeft(find.text('business-ad.cdn-go.cn:443'))
        .dy;
    expect(proxiedTop, lessThan(directTop));

    await tester.tap(find.text('已关闭 1'));
    await tester.pump();
    expect(find.text('closed.example.com:443'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(find.text('关闭全部'), findsNothing);

    await tester.tap(find.text('清空记录'));
    await tester.pump();
    expect(find.text('已关闭 0'), findsOneWidget);
    expect(find.text('暂无已关闭连接'), findsOneWidget);
    expect(find.text('清空记录'), findsNothing);

    await tester.tap(find.text('活跃 3'));
    await tester.pump();
    expect(find.text('business-ad.cdn-go.cn:443'), findsOneWidget);

    await tester.tap(find.text('暂停'));
    await tester.pump();
    expect(harness.monitor.paused, isTrue);
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);

    await tester.tap(find.text('继续'));
    await tester.pump();
    expect(harness.monitor.paused, isFalse);
    expect(find.text('已暂停'), findsNothing);
    expect(find.text('暂停'), findsOneWidget);

    expect(tester.takeException(), isNull);
    await _disposePage(tester, harness);
  });

  testWidgets('空闲态：内核未运行、隐藏关闭全部与暂停，且无横向滚动控制栏', (tester) async {
    var opened = 0;
    final harness = await _pumpPage(
      tester,
      running: false,
      seed: false,
      size: const Size(360, 800),
      onOpenOverview: () => opened += 1,
    );

    expect(find.text('内核未运行'), findsOneWidget);
    expect(find.text('前往概览启动'), findsOneWidget);
    expect(find.text('关闭全部'), findsNothing);
    expect(find.text('暂停'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
      ),
      findsNothing,
    );

    await tester.tap(find.text('前往概览启动'));
    await tester.pump();
    expect(opened, 1);

    expect(tester.takeException(), isNull);
    await _disposePage(tester, harness);
  });

  testWidgets('详情 sheet 2x2 对称按钮与关闭全部确认框（含 360px 窄屏）', (tester) async {
    final harness = await _pumpPage(tester, size: const Size(360, 800));

    expect(
      find.byWidgetPredicate(
        (w) =>
            w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
      ),
      findsNothing,
    );

    await tester.tap(find.text('chatgpt.com:443'));
    await _settle(tester);

    final copyBtn = find.widgetWithText(OutlinedButton, '复制地址');
    final procBtn = find.widgetWithText(OutlinedButton, '筛此进程');
    final ruleBtn = find.widgetWithText(OutlinedButton, '筛此规则');
    final closeBtn = find.widgetWithText(FilledButton, '断开连接');
    expect(copyBtn, findsOneWidget);
    expect(procBtn, findsOneWidget);
    expect(ruleBtn, findsOneWidget);
    expect(closeBtn, findsOneWidget);

    final copyRect = tester.getRect(copyBtn);
    final procRect = tester.getRect(procBtn);
    final ruleRect = tester.getRect(ruleBtn);
    final closeRect = tester.getRect(closeBtn);
    expect((copyRect.top - procRect.top).abs(), lessThan(1.0));
    expect((ruleRect.top - closeRect.top).abs(), lessThan(1.0));
    expect(ruleRect.top, greaterThan(copyRect.bottom));
    expect((copyRect.width - procRect.width).abs(), lessThan(1.0));
    expect((ruleRect.width - closeRect.width).abs(), lessThan(1.0));
    expect((copyRect.left - ruleRect.left).abs(), lessThan(1.0));
    expect((procRect.right - closeRect.right).abs(), lessThan(1.0));

    final detailScrollable = find
        .descendant(
          of: find.byType(ListView).last,
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.text('连接 ID'),
      200,
      scrollable: detailScrollable,
    );
    await tester.pump();
    expect(find.text('连接 ID'), findsOneWidget);
    expect(find.text('代理链路'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('筛此规则'),
      -200,
      scrollable: detailScrollable,
    );
    await tester.pump();
    await tester.tap(find.text('筛此规则'));
    await _settle(tester);
    expect(find.text('显示 1 / 3 条连接'), findsOneWidget);
    expect(find.text('business-ad.cdn-go.cn:443'), findsNothing);

    await tester.tap(find.text('重置筛选'));
    await tester.pump();
    expect(find.text('business-ad.cdn-go.cn:443'), findsOneWidget);

    await tester.tap(find.text('关闭全部'));
    await _settle(tester);
    expect(find.text('关闭全部活跃连接？'), findsOneWidget);

    final confirm = find.widgetWithText(FilledButton, '关闭全部');
    expect(confirm, findsOneWidget);
    await tester.tap(confirm);
    await tester.pump();
    await _settle(tester);

    expect(harness.api.closeAllCalls, 1);
    expect(tester.takeException(), isNull);
    await _disposePage(tester, harness);
  });
}

class _PageHarness {
  _PageHarness(this.api, this.runtime, this.monitor);

  final _FakeConnectionsApi api;
  final RuntimeController runtime;
  final WindowsConnectionMonitor monitor;
}

Future<_PageHarness> _pumpPage(
  WidgetTester tester, {
  bool running = true,
  bool seed = true,
  Size size = const Size(390, 844),
  VoidCallback? onOpenOverview,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final api = _FakeConnectionsApi();
  final runtime = RuntimeController(
    configProvider: () => YamlDoc.parse('mixed-port: 7890\n'),
    channel: const MethodChannel('test/connections_page'),
    apiOverride: api,
    pollInterval: const Duration(hours: 1),
  );
  if (running) runtime.debugSetPhase(RuntimePhase.running);
  final monitor = WindowsConnectionMonitor(runtime, () => const <String>{});
  if (seed) _seed(monitor);

  await tester.pumpWidget(
    MaterialApp(
      theme: ClashDeckTheme.light(),
      home: Scaffold(
        body: ConnectionsPage(
          monitor: monitor,
          visible: true,
          onOpenOverview: onOpenOverview ?? () {},
          appLabels: _appLabels,
        ),
      ),
    ),
  );
  await tester.pump();

  return _PageHarness(api, runtime, monitor);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pump();
}

Future<void> _disposePage(WidgetTester tester, _PageHarness harness) async {
  await tester.pumpWidget(const SizedBox.shrink());
  harness.monitor.dispose();
  harness.runtime.dispose();
}

void _seed(WindowsConnectionMonitor monitor) {
  monitor.history.apply(
    {
      'connections': [_closedConnection(), ..._activeConnections()],
      'downloadTotal': 1536,
      'uploadTotal': 2560,
    },
    at: Duration.zero,
    groupNames: const {},
  );
  monitor.history.apply(
    {
      'connections': _activeConnections(),
      'downloadTotal': 1536,
      'uploadTotal': 2560,
    },
    at: const Duration(seconds: 1),
    groupNames: const {},
  );
}

List<Map<String, Object?>> _activeConnections() => [
  _directConnection(),
  _proxiedConnection(),
  _innerConnection(),
];

Map<String, Object?> _directConnection() => {
  'id': 'direct-1',
  'download': 774,
  'upload': 2880,
  'chains': const ['DIRECT'],
  'rule': 'RuleSet',
  'rulePayload': 'meta-cn',
  'metadata': const {
    'host': 'business-ad.cdn-go.cn',
    'destinationPort': '443',
    'network': 'tcp',
    'type': 'HTTPS',
    'process': 'com.tencent.mobileqq',
  },
};

Map<String, Object?> _proxiedConnection() => {
  'id': 'proxied-1',
  'download': 9584,
  'upload': 5755,
  'chains': const ['HK-38723', 'HK', 'DEFAULT'],
  'rule': 'RuleSet',
  'rulePayload': 'meta-ai',
  'metadata': const {
    'host': 'chatgpt.com',
    'destinationIP': '104.18.32.47',
    'destinationPort': '443',
    'network': 'tcp',
    'type': 'TUN',
    'process': 'com.openai.chatgpt',
  },
};

Map<String, Object?> _innerConnection() => {
  'id': 'inner-1',
  'download': 0,
  'upload': 0,
  'chains': const ['__chain_jp-jp_1'],
  'metadata': const {
    'destinationIP': '45.192.242.44',
    'destinationPort': '54211',
    'network': 'tcp',
    'type': 'Inner',
  },
};

Map<String, Object?> _closedConnection() => {
  'id': 'closed-1',
  'download': 400,
  'upload': 500,
  'chains': const ['DIRECT'],
  'rule': 'RuleSet',
  'rulePayload': 'meta-cn',
  'metadata': const {
    'host': 'closed.example.com',
    'destinationPort': '443',
    'network': 'tcp',
    'type': 'HTTPS',
    'process': 'com.tencent.mobileqq',
  },
};

class _FakeConnectionsApi extends MihomoApi {
  _FakeConnectionsApi() : super(port: 1);

  int connectionsCalls = 0;
  int closeAllCalls = 0;
  final List<String> closedIds = [];

  @override
  Future<Map<String, Object?>> connections() async {
    connectionsCalls += 1;
    return {
      'connections': _activeConnections(),
      'downloadTotal': 1536,
      'uploadTotal': 2560,
    };
  }

  @override
  Future<void> closeAllConnections() async {
    closeAllCalls += 1;
  }

  @override
  Future<void> closeConnection(String id) async {
    closedIds.add(id);
  }

  @override
  Stream<({int up, int down})> traffic() =>
      const Stream<({int up, int down})>.empty();

  @override
  void close() {}
}
