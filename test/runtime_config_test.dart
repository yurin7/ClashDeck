import 'package:clashdeck/core/yaml/yaml_doc.dart';
import 'package:clashdeck/runtime/runtime_config.dart';
import 'package:flutter_test/flutter_test.dart';

/// DNS 不做强制：用户显式写的 `dns.enable` 一律保留，TUN 下也一样。
/// 只有完全没写 dns 段时才补默认值（enable/fake-ip-range/nameserver）。
void main() {
  const base = '''
mixed-port: 7890
mode: rule
dns:
  enable: false
  enhanced-mode: redir-host
proxies: []
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - DIRECT
rules:
  - MATCH,PROXY
''';

  test('TUN 模式保留用户关闭的 dns.enable，并写入 fd', () {
    final out = RuntimeConfig.buildRuntimeYaml(
      YamlDoc.parse(base),
      tunFileDescriptor: 42,
    );
    final doc = YamlDoc.parse(out);
    expect(doc.plainAt(['dns', 'enable']), isFalse);
    expect((doc.plainAt(['tun']) as Map)['file-descriptor'], 42);
  });

  test('仅端口模式保留用户关闭的 dns.enable，并显式关掉 TUN', () {
    final out = RuntimeConfig.buildRuntimeYaml(
      YamlDoc.parse(base),
      tunFileDescriptor: 0,
    );
    final doc = YamlDoc.parse(out);
    expect(doc.plainAt(['dns', 'enable']), isFalse);
    expect(doc.plainAt(['tun', 'enable']), isFalse);
  });

  test('TUN 模式没有 dns 段时补默认段（enable 默认 true）', () {
    const minimal = '''
mixed-port: 7890
proxies: []
rules:
  - MATCH,DIRECT
''';
    final out = RuntimeConfig.buildRuntimeYaml(
      YamlDoc.parse(minimal),
      tunFileDescriptor: 7,
    );
    final doc = YamlDoc.parse(out);
    expect(doc.plainAt(['dns', 'enable']), isTrue);
    expect(doc.plainAt(['dns', 'fake-ip-range']), '198.18.0.1/16');
    expect(doc.plainAt(['tun', 'dns-hijack']), ['any:53', 'tcp://any:53']);
  });

  test('Windows TUN 由内核建网卡，禁用时即使 YAML 含 TUN 也只监听端口', () {
    final source = YamlDoc.parse('''
$base
tun:
  enable: true
  file-descriptor: 42
  mtu: 1500
''');
    final tun = YamlDoc.parse(
      RuntimeConfig.buildRuntimeYaml(
        source,
        tunFileDescriptor: 0,
        windows: true,
        windowsTunStack: RuntimeConfig.defaultWindowsStack,
      ),
    );
    expect(tun.plainAt(['tun', 'enable']), isTrue);
    expect(tun.plainAt(['tun', 'stack']), 'mixed');
    expect(tun.plainAt(['tun', 'auto-route']), isTrue);
    expect(tun.plainAt(['tun', 'auto-detect-interface']), isTrue);
    expect(tun.plainAt(['tun', 'mtu']), 1500);
    expect(tun.has(['tun', 'file-descriptor']), isFalse);
    expect(tun.plainAt(['dns', 'enable']), isFalse);
    expect(tun.plainAt(['find-process-mode']), 'always');

    final local = YamlDoc.parse(
      RuntimeConfig.buildRuntimeYaml(
        source,
        tunFileDescriptor: 0,
        windows: true,
      ),
    );
    expect(local.plainAt(['tun', 'enable']), isFalse);
    expect(source.plainAt(['tun', 'enable']), isTrue);
  });

  test('运行配置默认关闭 quic-go GSO/ECN 并保留用户显式设置', () {
    const plain = '''
mixed-port: 7890
proxies: []
rules:
  - MATCH,DIRECT
''';
    final defaulted = YamlDoc.parse(
      RuntimeConfig.buildRuntimeYaml(
        YamlDoc.parse(plain),
        tunFileDescriptor: 7,
      ),
    );
    expect(defaulted.plainAt(['experimental', 'quic-go-disable-gso']), isTrue);
    expect(defaulted.plainAt(['experimental', 'quic-go-disable-ecn']), isTrue);

    const custom = '''
mixed-port: 7890
experimental:
  quic-go-disable-gso: false
proxies: []
rules:
  - MATCH,DIRECT
''';
    final preserved = YamlDoc.parse(
      RuntimeConfig.buildRuntimeYaml(
        YamlDoc.parse(custom),
        tunFileDescriptor: 7,
      ),
    );
    expect(preserved.plainAt(['experimental', 'quic-go-disable-gso']), isFalse);
    expect(preserved.plainAt(['experimental', 'quic-go-disable-ecn']), isTrue);
  });

  test('非链式单节点运行配置补充保活与握手超时且不改动用户原文档', () {
    const raw = '''
mixed-port: 7890
proxies:
  - {name: hy, type: hysteria2, server: h.example, port: 443, password: p}
  - {name: hy-custom, type: hy2, server: h2.example, port: 443, password: p, handshake-timeout: 8}
  - {name: tuic-node, type: tuic, server: t.example, port: 443, uuid: u, password: p}
  - {name: any-node, type: anytls, server: a.example, port: 443, password: p}
  - {name: grpc-node, type: vless, server: g.example, port: 443, uuid: u, network: grpc}
  - {name: wg-node, type: wireguard, server: w.example, port: 51820, ip: 10.0.0.2, private-key: pk, public-key: pub}
proxy-groups:
  - {name: DEFAULT, type: select, proxies: [hy, tuic-node, any-node, grpc-node, wg-node]}
rules:
  - MATCH,DEFAULT
''';
    final source = YamlDoc.parse(raw);
    final out = RuntimeConfig.buildRuntimeYaml(source, tunFileDescriptor: 7);
    final runtime = YamlDoc.parse(out);
    final proxies = (runtime.plainAt(['proxies']) as List).cast<Map>();
    final byName = <String, Map>{for (final p in proxies) '${p['name']}': p};

    expect(byName['hy']!['handshake-timeout'], 5);
    expect(byName['hy-custom']!['handshake-timeout'], 8);

    expect(byName['tuic-node']!['heartbeat-interval'], 10000);
    expect(byName['tuic-node']!['request-timeout'], 5000);
    expect(byName['tuic-node']!['disable-mtu-discovery'], isTrue);

    expect(byName['any-node']!['idle-session-check-interval'], 10);
    expect(byName['any-node']!['idle-session-timeout'], 15);
    expect(byName['any-node']!.containsKey('disable-reuse'), isFalse);

    expect((byName['grpc-node']!['grpc-opts'] as Map)['ping-interval'], 15);
    expect(byName['wg-node']!['persistent-keepalive'], 25);

    // 原文档不被修改
    final srcProxies = (source.plainAt(['proxies']) as List).cast<Map>();
    expect(srcProxies.first.containsKey('handshake-timeout'), isFalse);
  });

  test('Android 运行配置默认开启 find-process-mode: always 并尊重用户显式配置', () {
    final defaulted = YamlDoc.parse(
      RuntimeConfig.buildRuntimeYaml(YamlDoc.parse(base), tunFileDescriptor: 7),
    );
    expect(defaulted.plainAt(['find-process-mode']), 'always');

    final explicitOff = YamlDoc.parse(
      RuntimeConfig.buildRuntimeYaml(
        YamlDoc.parse('$base\nfind-process-mode: off\n'),
        tunFileDescriptor: 7,
      ),
    );
    expect(explicitOff.plainAt(['find-process-mode']), 'off');
  });
}
