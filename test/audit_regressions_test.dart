import 'dart:convert';
import 'dart:io';

import 'package:clashdeck/core/edit/rule_labels.dart';
import 'package:clashdeck/core/model/profile.dart';
import 'package:clashdeck/core/parse/share_link.dart';
import 'package:clashdeck/core/validate/validator.dart';
import 'package:clashdeck/core/yaml/yaml_doc.dart';
import 'package:clashdeck/data/profile_store.dart';
import 'package:clashdeck/runtime/mihomo_api.dart';
import 'package:clashdeck/runtime/runtime_config.dart';
import 'package:clashdeck/runtime/runtime_controller.dart';
import 'package:clashdeck/runtime/speed_test_config.dart';
import 'package:clashdeck/state/editor_state.dart';
import 'package:clashdeck/ui/chips.dart';
import 'package:clashdeck/ui/proxy_board.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yaml/yaml.dart';

const String _proxyBoardYaml = '''
mixed-port: 7890
proxies:
  - name: n1
    type: vless
    server: a.example.com
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
  - name: n2
    type: vless
    server: b.example.com
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
proxy-groups:
  - name: 我的测速组
    type: url-test
    url: https://www.gstatic.com/generate_204
    interval: 300
    tolerance: 50
    proxies:
      - n1
      - n2
rules:
  - MATCH,我的测速组
''';

class _ThrowingDelayApi extends Fake implements MihomoApi {
  final selections = <String>[];

  @override
  Future<int?> delay(
    String name, {
    String url = 'https://www.gstatic.com/generate_204',
    int? timeoutMs,
  }) async {
    throw MihomoApiException(504, 'timeout');
  }

  @override
  Future<void> selectProxy(String group, String name) async {
    selections.add('$group/$name');
  }

  @override
  void close() {}
}

class _SpySocket extends Fake implements Socket {
  @override
  void destroy() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('用户自建自动测速与非手动策略组回归', () {
    testWidgets('新建 url-test 组默认不勾选 DIRECT 并写入测速参数', (tester) async {
      tester.view.physicalSize = const Size(1080, 3200);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final state = EditorState.fromText(_proxyBoardYaml, fileName: 't.yaml');
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ProxyBoard(state: state)),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('新建组'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).first, '自建优选');
      await tester.tap(find.text('手动选择 select'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('自动测速 url-test').last);
      await tester.pumpAndSettle();

      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();

      final group = state.profile.group('自建优选');
      expect(group, isNotNull);
      expect(group!.type, 'url-test');
      expect(group.members, isEmpty);
      expect(group.raw['url'], isNotEmpty);
      expect(group.raw['interval'], 300);
      expect(group.raw['tolerance'], 50);
    });

    testWidgets('新建 relay 组隐藏 DIRECT 与 REJECT', (tester) async {
      tester.view.physicalSize = const Size(1080, 3200);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final state = EditorState.fromText(_proxyBoardYaml, fileName: 't.yaml');
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ProxyBoard(state: state)),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('新建组'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('手动选择 select'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('链式代理 relay').last);
      await tester.pumpAndSettle();

      expect(find.text('添加 DIRECT'), findsNothing);
      expect(find.text('添加 REJECT'), findsNothing);
    });

    testWidgets('自建 url-test 组按延迟显示当前节点且点击成员只读', (tester) async {
      tester.view.physicalSize = const Size(1080, 3200);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final state = EditorState.fromText(_proxyBoardYaml, fileName: 't.yaml');
      addTearDown(state.dispose);
      final selectionCalls = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ProxyBoard(
              state: state,
              cachedDelays: const {'n1': 180, 'n2': 45},
              groupSelection: const {'我的测速组': 'n1'},
              onGroupSelection: (g, n) async => selectionCalls.add('$g/$n'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('当前 n2 · 最低延迟'), findsNWidgets(2));

      final chip = find.byWidgetPredicate(
        (w) => w is NodeChip && w.fromGroup == '我的测速组' && w.node.name == 'n1',
      );
      expect(chip, findsOneWidget);
      await tester.tap(chip);
      await tester.pumpAndSettle();

      expect(selectionCalls, isEmpty);
      expect(find.textContaining('不能手动切'), findsOneWidget);
    });

    testWidgets('编辑 url-test 组切回 select 时清理测速专属字段', (tester) async {
      tester.view.physicalSize = const Size(1080, 3200);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final state = EditorState.fromText(_proxyBoardYaml, fileName: 't.yaml');
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ProxyBoard(state: state)),
        ),
      );
      await tester.pumpAndSettle();

      // EditorState.fromText 会自动补出 DEFAULT 组在最前面，目标测速组是最后一个。
      await tester.ensureVisible(find.byTooltip('组设置').last);
      await tester.tap(find.byTooltip('组设置').last);
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('自动测速 url-test'));
      await tester.tap(find.text('自动测速 url-test'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动选择 select').last);
      await tester.pumpAndSettle();

      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      final group = state.profile.group('我的测速组')!;
      expect(group.type, 'select');
      expect(group.raw.containsKey('url'), isFalse);
      expect(group.raw.containsKey('interval'), isFalse);
      expect(group.raw.containsKey('tolerance'), isFalse);
    });
  });

  group('链式代理与运行时配置回归', () {
    test(
      'RuntimeConfig 为后接 QUIC/UDP 跳的前置跳补齐 udp: true，清理嵌套 smux 并保留自定义 tun 参数',
      () {
        const yaml = '''
mixed-port: 7890
tun:
  mtu: 1400
  gso: true
proxies:
  - name: entry
    type: vless
    server: 1.1.1.1
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    smux:
      enabled: true
  - name: exit_hy2
    type: hysteria2
    server: 2.2.2.2
    port: 443
    password: secret
    smux:
      enabled: true
proxy-groups:
  - name: 链式
    type: relay
    proxies:
      - entry
      - exit_hy2
rules:
  - MATCH,链式
''';
        final built = RuntimeConfig.buildRuntimeYaml(
          YamlDoc.parse(yaml),
          tunFileDescriptor: 17,
          tunStack: 'gvisor',
        );
        final parsed = loadYaml(built) as YamlMap;
        expect(parsed['keep-alive-idle'], 15);
        expect(parsed['keep-alive-interval'], 10);
        expect(parsed['tcp-concurrent'], isTrue);
        expect((parsed['profile'] as YamlMap)['store-selected'], isTrue);

        final dns = parsed['dns'] as YamlMap;
        expect(dns['proxy-server-nameserver'], isA<YamlList>());
        expect(dns['ipv6'], isFalse);
        expect(dns['fake-ip-filter-mode'], 'blacklist');
        final fakeIpFilter = (dns['fake-ip-filter'] as YamlList)
            .map((e) => '$e')
            .toList();
        expect(
          fakeIpFilter,
          containsAll([
            '+.qq.com',
            'localhost.ptlogin2.qq.com',
            '+.tencent.com',
            '+.weixin.qq.com',
          ]),
        );

        final tun = parsed['tun'] as YamlMap;
        expect(tun['gso'], isTrue);
        expect(tun['mtu'], 1400);
        expect(tun['file-descriptor'], 17);
        expect(tun['stack'], 'gvisor');
        expect(tun['dns-hijack'], ['any:53', 'tcp://any:53']);

        final proxies = (parsed['proxies'] as YamlList).cast<YamlMap>();
        final byName = {for (final p in proxies) '${p['name']}': p};
        final hop1 = byName['__chain_链式_1']!;
        final hop2 = byName['__chain_链式_2']!;
        expect(hop1['udp'], isTrue);
        expect(hop1.containsKey('smux'), isFalse);
        expect(hop2['dialer-proxy'], '__chain_链式_1');
        expect(hop2['handshake-timeout'], 5);
        expect(hop2.containsKey('smux'), isFalse);
      },
    );

    test(
      'RuntimeConfig 保留自定义 fake-ip-filter，并为链路中的 gRPC/AnyTLS/TUIC 节点加固保活参数',
      () {
        const yaml = '''
mixed-port: 7890
dns:
  enable: true
  fake-ip-filter:
    - custom.example.com
proxies:
  - name: grpc_hop
    type: vless
    server: 1.1.1.1
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    network: grpc
  - name: anytls_hop
    type: anytls
    server: 2.2.2.2
    port: 443
    password: pw
  - name: tuic_hop
    type: tuic
    server: 3.3.3.3
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    password: pw
  - name: tuic_custom
    type: tuic
    server: 4.4.4.4
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    password: pw
    heartbeat-interval: 25000
proxy-groups:
  - name: 链路
    type: relay
    proxies:
      - grpc_hop
      - anytls_hop
      - tuic_hop
      - tuic_custom
rules:
  - MATCH,链路
''';
        final built = RuntimeConfig.buildRuntimeYaml(
          YamlDoc.parse(yaml),
          tunFileDescriptor: 21,
        );
        final parsed = loadYaml(built) as YamlMap;
        final dns = parsed['dns'] as YamlMap;
        expect(dns['fake-ip-filter'], ['custom.example.com']);

        final proxies = (parsed['proxies'] as YamlList).cast<YamlMap>();
        final byName = {for (final p in proxies) '${p['name']}': p};
        expect(
          (byName['__chain_链路_1']!['grpc-opts'] as YamlMap)['ping-interval'],
          15,
        );
        expect(byName['__chain_链路_2']!['disable-reuse'], isTrue);
        expect(byName['__chain_链路_3']!['heartbeat-interval'], 10000);
        expect(byName['__chain_链路_4']!['heartbeat-interval'], 25000);
      },
    );

    test(
      'RuntimeController 运行中 REST 测速异常时不回落直连 TCP 探针，且流量更新只通知 trafficNotifier',
      () async {
        var socketCalled = false;
        var generalNotifies = 0;
        var trafficNotifies = 0;

        final api = _ThrowingDelayApi();
        final runtime = RuntimeController(
          configProvider: () => YamlDoc.parse(_proxyBoardYaml),
          apiOverride: api,
          tcpConnector: (host, port, {timeout}) async {
            socketCalled = true;
            return _SpySocket();
          },
        );
        addTearDown(runtime.dispose);

        runtime.debugSetPhase(RuntimePhase.running);
        runtime.addListener(() => generalNotifies++);
        runtime.trafficNotifier.addListener(() => trafficNotifies++);

        final delay = await runtime.testDelay('n1');
        expect(delay, isNull);
        expect(socketCalled, isFalse);

        final before = generalNotifies;
        runtime.trafficNotifier.value = (
          at: DateTime.fromMillisecondsSinceEpoch(1000),
          up: 128,
          down: 512,
        );
        expect(trafficNotifies, 1);
        expect(generalNotifies, before);
      },
    );

    test('SpeedTestConfig 递归保留 dialer-proxy 依赖节点', () {
      const yaml = '''
mixed-port: 7890
proxies:
  - name: hop1
    type: ss
    server: 1.1.1.1
    port: 8388
    cipher: aes-128-gcm
    password: pw1
  - name: hop2
    type: vless
    server: 2.2.2.2
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    dialer-proxy: hop1
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - hop2
rules:
  - MATCH,PROXY
''';
      final built = buildSpeedTestConfig(YamlDoc.parse(yaml), nodeName: 'hop2');
      final parsed = loadYaml(built) as YamlMap;
      final names = [
        for (final p in (parsed['proxies'] as YamlList).cast<YamlMap>())
          '${p['name']}',
      ];
      expect(names, containsAll(['hop1', 'hop2']));
    });
  });

  group('Core 与 Data 修复回归', () {
    test('EditorState.fromText 遇到坏 YAML 不崩溃', () {
      final state = EditorState.fromText('proxies:\n  - [unclosed');
      addTearDown(state.dispose);
      expect(state.isValidYaml, isFalse);
      expect(state.report.hasErrors, isTrue);
    });

    test('AND 复合规则含括号内逗号能正确解析目标并校验通过', () {
      const yaml = '''
mixed-port: 7890
proxies:
  - name: n1
    type: ss
    server: 1.1.1.1
    port: 8388
    cipher: aes-128-gcm
    password: pw
proxy-groups:
  - name: DEFAULT
    type: select
    proxies:
      - n1
      - DIRECT
rules:
  - "AND,((DOMAIN,example.com),(NETWORK,tcp)),DEFAULT"
  - MATCH,DEFAULT
''';
      final profile = Profile.from(YamlDoc.parse(yaml));
      expect(profile.rules.first.type, 'AND');
      expect(profile.rules.first.target, 'DEFAULT');
      final report = ConfigValidator.validate(YamlDoc.parse(yaml));
      expect(report.hasErrors, isFalse);
    });

    test('geositeNameOf 不再将 CN 当成 cn 词库，GEOIP,CN,DIRECT 标题只显示 CN', () {
      expect(geositeNameOf('CN'), isNull);
      expect(ruleDisplayTitle(RuleEntry.parse(0, 'GEOIP,CN,DIRECT')), 'CN');
    });

    test('ProfileStore.rename 同名重命名不报错并保持原文件名', () async {
      final dir = await Directory.systemTemp.createTemp('clashdeck_rename_');
      addTearDown(() => dir.delete(recursive: true));
      final store = ProfileStore(dir);
      final created = await store.create('日常配置', ProfileStore.starterConfig());
      final renamed = await store.rename(created.fileName, '日常配置');
      expect(renamed, created.fileName);
    });

    test('parseShareLink 解析 SSR 的 protoparam 与 obfsparam', () {
      String b64(String s) =>
          base64Url.encode(utf8.encode(s)).replaceAll('=', '');
      final body =
          '1.2.3.4:8388:auth_aes128_md5:aes-128-cfb:tls1.2_ticket_auth:${b64('pass')}'
          '/?protoparam=${b64('proto1')}&obfsparam=${b64('obfs1')}&remarks=${b64('ssr1')}';
      final parsed = parseShareLink('ssr://${b64(body)}');
      expect(parsed, isNotNull);
      expect(parsed!['type'], 'ssr');
      expect(parsed['protocol-param'], 'proto1');
      expect(parsed['obfs-param'], 'obfs1');
    });
  });
}
