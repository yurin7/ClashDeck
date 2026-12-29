import '../core/edit/config_ops.dart';
import '../core/yaml/yaml_doc.dart';

/// 把用户配置改造成"内核可直接跑"的运行配置。
///
/// 用户的配置是要落到手机上给别人看的（保留注释、顺序、未知字段），
/// 而运行期内核需要额外的一些键（external-controller / tun.file-descriptor /
/// dns 等）。两者分开：用户文件不动，运行时写一份派生文件到缓存目录。
class RuntimeConfig {
  const RuntimeConfig._();

  /// 默认控制器地址：只监听回环，外部访问需要 secret。
  static const String defaultController = '127.0.0.1:9090';

  static const String defaultStack = 'gvisor';
  static const String defaultWindowsStack = 'mixed';
  static const List<String> tunStacks = [defaultStack, 'system', 'mixed'];

  static String tunStackFor(YamlDoc doc) {
    final raw = doc.plainAt(['tun', 'stack']);
    final stack = raw is String ? raw.trim().toLowerCase() : '';
    return stack.isEmpty ? defaultStack : stack;
  }

  /// TUN 网卡地址由**内核**决定，而不是配置里的 `inet4-address`。
  ///
  /// mihomo 的 `parseTun()`（`config/config.go`）完全忽略用户写的 `inet4-address`，
  /// 而是把 `dns.fake-ip-range` 的地址截成 `/30` 当 tun 地址（默认
  /// `198.18.0.1/16` → `198.18.0.1/30`）。`system` / `mixed` 栈要在网卡上 bind
  /// 这个地址，所以 `VpnService.Builder` 必须配同一个地址；`gVisor` 只读写 fd、
  /// 不看地址，因此以前地址不一致时只有它"能用"。
  ///
  /// 这里返回内核会算出来的那个地址，交给 Kotlin 侧建网卡，避免两边再对不上。
  static String tunAddressFor(YamlDoc doc) {
    final raw = doc.plainAt(['dns', 'fake-ip-range']);
    final text = raw is String ? raw.trim() : '';
    if (text.isEmpty) return '198.18.0.1/30';
    final addr = text.contains('/')
        ? text.substring(0, text.indexOf('/'))
        : text;
    if (addr.isEmpty) return '198.18.0.1/30';
    return '$addr/30';
  }

  static const String tunAddress6 = 'fdfe:dcba:9876::1/126';

  /// 本地 HTTP 代理端口：运行配置里的 `mixed-port`，缺省 7890。
  ///
  /// 下载测速要经这个端口把流量交给内核，所以必须和运行 YAML 用的是同一个值。
  static int proxyPortFor(YamlDoc doc) {
    final raw = doc.plainAt(['mixed-port']);
    if (raw is num) {
      final port = raw.toInt();
      if (port > 0 && port <= 65535) return port;
    }
    return 7890;
  }

  /// 默认用明文 UDP DNS：DoH 在内核里走 Go 自己的 TLS 栈，某些 ROM / 模拟器
  /// 上会匹配不到系统根证书（实测 `x509: certificate signed by unknown
  /// authority`），一旦 DNS 全废整条链路就废；UDP 53 由 mihomo 自己的
  /// outbound 直连发出，最稳。想用 DoH 的用户可以在配置里自己写 `dns` 段。
  static const List<Object?> _defaultNameserver = ['223.5.5.5', '119.29.29.29'];

  /// 解析 DNS 服务器域名本身用的引导 DNS（这里都是 IP，留作兜底说明）。
  static const List<Object?> _defaultDefaultNameserver = [
    '223.5.5.5',
    '119.29.29.29',
  ];

  /// 避免 QQ/腾讯系客户端、内网发现、NTP 与系统联网检测在 TUN 下拿到 fake-ip 后异常断网或卡握手。
  static const List<Object?> _defaultFakeIpFilter = [
    '*.lan',
    '*.local',
    '*.arpa',
    'localhost.ptlogin2.qq.com',
    'localhost.sec.qq.com',
    '+.qq.com',
    '+.tencent.com',
    '+.weixin.qq.com',
    '+.wechat.com',
    '+.qpic.cn',
    '+.qlogo.cn',
    '+.gtimg.cn',
    '+.tenpay.com',
    'time.*.com',
    'time.*.gov',
    'time.*.edu.cn',
    'time.*.apple.com',
    'ntp.*.com',
    '+.ntp.org.cn',
    '+.pool.ntp.org',
    'dns.msftncsi.com',
    'www.msftncsi.com',
    'www.msftconnecttest.com',
    '+.msftconnecttest.com',
    '+.msftncsi.com',
    'connectivitycheck.gstatic.com',
    'connectivitycheck.android.com',
    'connect.rom.miui.com',
    '+.miwifi.com',
    '+.market.xiaomi.com',
    'stun.*.*',
    'stun.*.*.*',
    '+.stun.*.*',
    '+.stun.*.*.*',
    '+.stun.*.*.*.*',
  ];

  static const Set<String> _udpHopProtocols = <String>{
    'hysteria2',
    'hy2',
    'hysteria',
    'tuic',
    'wireguard',
    'shadowquic',
    'masque',
  };

  /// 生成运行配置文本。
  ///
  /// [tunFileDescriptor] > 0 时写入 `tun.file-descriptor`（Android VpnService
  /// 拿到的 TUN fd）。Windows 用 [windowsTunStack] 请求内核创建网卡。
  static String buildRuntimeYaml(
    YamlDoc doc, {
    required int tunFileDescriptor,
    String controller = defaultController,
    String? secret,
    bool allowLan = false,
    bool ensureDns = true,
    String? tunStack,
    int? mixedPort,
    bool windows = false,
    String? windowsTunStack,
  }) {
    var next = doc;

    // mihomo 1.10 起不再支持 `type: relay`，链式代理要在运行配置里展开成
    // dialer-proxy 链。只改派生文件：用户配置与 sidecar 保持原样。
    next = _expandRelayGroups(next);
    next = _hardenRuntimeProxies(next);

    next = _set(next, ['external-controller'], controller);
    if (secret != null && secret.isNotEmpty) {
      next = _set(next, ['secret'], secret);
    }
    next = _set(next, ['allow-lan'], allowLan);
    next = mixedPort == null
        ? _setIfAbsent(next, ['mixed-port'], 7890)
        : _set(next, ['mixed-port'], mixedPort);
    next = _setIfAbsent(next, ['log-level'], 'info');
    next = _setIfAbsent(next, ['mode'], 'rule');
    // 定期保活：防止移动网络 / 运营商 NAT 悄无声息丢弃半开 TCP 隧道导致链式代理卡死。
    next = _setIfAbsent(next, ['keep-alive-idle'], 15);
    next = _setIfAbsent(next, ['keep-alive-interval'], 10);
    // 多 IP 域名并发竞速拨号，避免单一失效 IP 拖满 5s TCP 超时。
    next = _setIfAbsent(next, ['tcp-concurrent'], true);
    // 让热重载保持各 select 策略组（包括链式展开组）当前选中状态。
    next = _setIfAbsent(next, ['profile', 'store-selected'], true);
    // mihomo 默认 ipv6: true；只有显式开启时才允许 v6，避免无 v6 路由的 TUN 丢包。
    next = _setIfAbsent(next, ['ipv6'], false);
    // Android / Linux 环境下部分 Wi-Fi 与蜂窝驱动开启 GSO/ECN 会导致 QUIC UDP 静默丢包。
    next = _setIfAbsent(next, ['experimental', 'quic-go-disable-gso'], true);
    next = _setIfAbsent(next, ['experimental', 'quic-go-disable-ecn'], true);
    // Android 通过 CoreProcessResolver 解析包名，Windows 通过本地内核查询进程名。
    next = _setIfAbsent(next, ['find-process-mode'], 'always');

    if (tunFileDescriptor > 0) {
      // fd 由系统 VpnService 提供：v4 地址由内核从 fake-ip-range 推导（写
      // inet4-address 也没用，见 tunAddressFor 的注释），所以这里不写；v6 地址
      // 内核是认的，得和 VpnService 配的一致。
      final existing = doc.plainAt(['tun']);
      final tunOptions = existing is Map
          ? YamlDoc.toPlainMap(existing)
          : <String, Object?>{};
      final configuredMtu = doc.plainAt(['tun', 'mtu']);
      final effectiveMtu = configuredMtu is num ? configuredMtu.toInt() : null;
      final ipv6 = doc.plainAt(['ipv6']);
      tunOptions
        ..remove('inet4-address')
        ..addAll(<String, Object?>{
          'enable': true,
          'stack': tunStack ?? tunStackFor(doc),
          'file-descriptor': tunFileDescriptor,
          'auto-route': false,
          'auto-detect-interface': false,
        })
        ..putIfAbsent('dns-hijack', () => <Object?>['any:53', 'tcp://any:53']);
      if (ipv6 == true) {
        tunOptions['inet6-address'] = <Object?>[tunAddress6];
      } else {
        tunOptions.remove('inet6-address');
      }
      // 用户没写 mtu 就交给内核默认值，不要强行塞一个数进去。
      if (effectiveMtu != null) {
        tunOptions['mtu'] = effectiveMtu;
      } else {
        tunOptions.remove('mtu');
      }
      next = _set(next, ['tun'], tunOptions);
      if (ensureDns) {
        next = _ensureDns(next);
        // 不覆盖用户显式写的 `dns.enable`：TUN 下关掉 DNS 是用户的选择，
        // 只在完全没写 dns 段时补默认值（见 `_ensureDns`）。
      }
    } else if (windows && windowsTunStack != null) {
      final existing = doc.plainAt(['tun']);
      final options = existing is Map
          ? YamlDoc.toPlainMap(existing)
          : <String, Object?>{};
      options
        ..remove('file-descriptor')
        ..addAll({
          'enable': true,
          'stack': windowsTunStack,
          'device': 'ClashDeck',
          'auto-route': true,
          'auto-detect-interface': true,
        })
        ..putIfAbsent('dns-hijack', () => ['any:53', 'tcp://any:53']);
      next = _set(next, ['tun'], options);
      if (ensureDns) next = _ensureDns(next);
    } else {
      // 仅代理端口模式：显式关掉 TUN，避免内核去读一个不存在的 fd。
      next = _set(next, ['tun', 'enable'], false);
    }

    return next.text;
  }

  /// 把 `proxy-groups` 里的 `type: relay` 展开成 dialer-proxy 链。
  ///
  /// mihomo 1.10 移除了 relay 类型（fatal `unsupported type: ... relay type
  /// was removed, please using dialer-proxy instead`）。这里只在运行配置里
  /// 改写：成员 A→B→C 生成隐藏代理 `__chain_<组>_1..3`，后者用
  /// `dialer-proxy` 指向前者；原组名改成 `select` 且只保留最后一级，
  /// 选中即整条链。用户文件与 sidecar 完全不动。
  static YamlDoc _expandRelayGroups(YamlDoc doc) {
    final rawGroups = doc.plainAt(['proxy-groups']);
    if (rawGroups is! List || rawGroups.isEmpty) return doc;
    final rawProxies = doc.plainAt(['proxies']);
    final proxies = <Object?>[
      if (rawProxies is List)
        for (final item in rawProxies)
          item is Map ? YamlDoc.toPlainMap(item) : item,
    ];
    final byName = <String, Map<String, Object?>>{};
    for (final item in proxies) {
      if (item is Map) {
        final name = item['name'];
        if (name is String) byName[name] = YamlDoc.toPlainMap(item);
      }
    }
    var changed = false;
    final hidden = <Object?>[];
    final groups = <Object?>[];
    for (final raw in rawGroups) {
      if (raw is! Map) {
        groups.add(raw);
        continue;
      }
      final group = YamlDoc.toPlainMap(raw);
      if ('${group['type'] ?? ''}'.trim().toLowerCase() != 'relay') {
        groups.add(group);
        continue;
      }
      changed = true;
      final rawMembers = group['proxies'];
      final members = <String>[
        if (rawMembers is List)
          for (final member in rawMembers)
            if ('$member'.isNotEmpty && byName.containsKey('$member'))
              '$member',
      ];
      final groupName = '${group['name'] ?? 'relay'}';
      if (members.isEmpty) {
        // 空 relay 组没有任何可跑的东西，收敛成 DIRECT，至少不 fatal。
        groups.add(<String, Object?>{
          'name': groupName,
          'type': 'select',
          'proxies': <Object?>['DIRECT'],
        });
        continue;
      }
      if (members.length == 1) {
        // 单节点不需要链：直接 select 该节点，少一层隐藏代理。
        groups.add(<String, Object?>{
          'name': groupName,
          'type': 'select',
          'proxies': <Object?>[members.first],
        });
        continue;
      }
      final chain = <String>[];
      for (var i = 0; i < members.length; i++) {
        var chainName = '__chain_${groupName}_${i + 1}';
        while (byName.containsKey(chainName)) {
          chainName = '${chainName}_';
        }
        final proxy = <String, Object?>{
          ...byName[members[i]]!,
          'name': chainName,
        };
        if (i > 0) proxy['dialer-proxy'] = chain[i - 1];
        // 下一跳是 UDP/QUIC 协议时，当前跳必须打开 UDP 转发，否则 dialer-proxy 转发 UDP 必挂。
        if (i + 1 < members.length) {
          final nextType = '${byName[members[i + 1]]?['type'] ?? ''}'
              .trim()
              .toLowerCase();
          if (_udpHopProtocols.contains(nextType)) {
            proxy['udp'] = true;
          }
        }
        // 链式嵌套多路复用（smux）与闲置长连接池在网络波动后极易整链卡死，对链路节点做稳态加固。
        if (i > 0 || i + 1 < members.length) {
          proxy.remove('smux');
          final hopType = '${proxy['type'] ?? ''}'.trim().toLowerCase();
          if (hopType == 'anytls' && !proxy.containsKey('disable-reuse')) {
            proxy['disable-reuse'] = true;
          }
          _applyProxyStabilityDefaults(proxy);
        }
        hidden.add(proxy);
        byName[chainName] = proxy;
        chain.add(chainName);
      }
      // 单节点 relay 也走 select，只是没有 dialer-proxy 前缀链。
      groups.add(<String, Object?>{
        'name': groupName,
        'type': 'select',
        'proxies': <Object?>[chain.last],
      });
    }
    if (!changed) return doc;
    var next = doc;
    next = ConfigOps.setAt(next, ['proxies'], <Object?>[...proxies, ...hidden]);
    next = ConfigOps.setAt(next, ['proxy-groups'], groups);
    return next;
  }

  /// 对运行配置中的所有代理节点补充移动网络保活与握手超时默认值（不覆盖用户显式配置）。
  static YamlDoc _hardenRuntimeProxies(YamlDoc doc) {
    final rawProxies = doc.plainAt(['proxies']);
    if (rawProxies is! List || rawProxies.isEmpty) return doc;
    var changed = false;
    final updated = <Object?>[];
    for (final raw in rawProxies) {
      if (raw is! Map) {
        updated.add(raw);
        continue;
      }
      final proxy = YamlDoc.toPlainMap(raw);
      if (_applyProxyStabilityDefaults(proxy)) changed = true;
      updated.add(proxy);
    }
    if (!changed) return doc;
    return ConfigOps.setAt(doc, ['proxies'], updated);
  }

  static bool _applyProxyStabilityDefaults(Map<String, Object?> proxy) {
    var changed = false;
    final type = '${proxy['type'] ?? ''}'.trim().toLowerCase();
    final network = '${proxy['network'] ?? ''}'.trim().toLowerCase();
    if (network == 'grpc') {
      final rawGrpcOpts = proxy['grpc-opts'];
      final grpcOpts = rawGrpcOpts is Map
          ? YamlDoc.toPlainMap(rawGrpcOpts)
          : <String, Object?>{};
      final ping = grpcOpts['ping-interval'];
      if (ping is! num || ping <= 0) {
        grpcOpts['ping-interval'] = 15;
        proxy['grpc-opts'] = grpcOpts;
        changed = true;
      }
    }
    if ((type == 'hysteria2' || type == 'hy2') &&
        !proxy.containsKey('handshake-timeout')) {
      proxy['handshake-timeout'] = 5;
      changed = true;
    }
    if (type == 'tuic') {
      if (!proxy.containsKey('heartbeat-interval')) {
        proxy['heartbeat-interval'] = 10000;
        changed = true;
      }
      if (!proxy.containsKey('request-timeout')) {
        proxy['request-timeout'] = 5000;
        changed = true;
      }
      if (!proxy.containsKey('disable-mtu-discovery')) {
        proxy['disable-mtu-discovery'] = true;
        changed = true;
      }
    }
    if (type == 'anytls' && proxy['disable-reuse'] != true) {
      // mihomo treats <= 5s as invalid and falls back to 30s.
      if (!proxy.containsKey('idle-session-check-interval')) {
        proxy['idle-session-check-interval'] = 10;
        changed = true;
      }
      if (!proxy.containsKey('idle-session-timeout')) {
        proxy['idle-session-timeout'] = 15;
        changed = true;
      }
    }
    if (type == 'wireguard') {
      final keepalive = proxy['persistent-keepalive'];
      if (keepalive is! num || keepalive <= 0) {
        proxy['persistent-keepalive'] = 25;
        changed = true;
      }
    }
    return changed;
  }

  /// 保证 DNS 段存在且为 fake-ip（TUN 下最稳），但**不覆盖**用户已写的值。
  static YamlDoc _ensureDns(YamlDoc doc) {
    final allowIpv6 = doc.plainAt(['ipv6']) == true;
    final dns = doc.plainAt(['dns']);
    if (dns is Map) {
      var next = doc;
      next = _setIfAbsent(next, ['dns', 'enable'], true);
      if (!allowIpv6) {
        next = _setIfAbsent(next, ['dns', 'ipv6'], false);
      }
      next = _setIfAbsent(next, ['dns', 'enhanced-mode'], 'fake-ip');
      next = _setIfAbsent(next, ['dns', 'fake-ip-range'], '198.18.0.1/16');
      next = _setIfAbsent(next, [
        'dns',
        'fake-ip-filter',
      ], _defaultFakeIpFilter);
      next = _setIfAbsent(next, ['dns', 'fake-ip-filter-mode'], 'blacklist');
      next = _setIfAbsent(next, ['dns', 'nameserver'], _defaultNameserver);
      next = _setIfAbsent(next, [
        'dns',
        'default-nameserver',
      ], _defaultDefaultNameserver);
      next = _setIfAbsent(next, [
        'dns',
        'proxy-server-nameserver',
      ], _defaultNameserver);
      return next;
    }
    return _set(
      doc,
      ['dns'],
      <String, Object?>{
        'enable': true,
        'ipv6': allowIpv6,
        'enhanced-mode': 'fake-ip',
        'fake-ip-range': '198.18.0.1/16',
        'fake-ip-filter': _defaultFakeIpFilter,
        'fake-ip-filter-mode': 'blacklist',
        'nameserver': _defaultNameserver,
        'default-nameserver': _defaultDefaultNameserver,
        'proxy-server-nameserver': _defaultNameserver,
      },
    );
  }

  /// 值不同才写（保持用户文本零改动）。
  ///
  /// 中间层缺失时会把整段建出来：yaml_edit 的 update 要求父节点已存在，
  /// 而运行配置经常需要往一个还不存在的段里写键（例如没有 tun 段的配置）。
  static YamlDoc _set(YamlDoc doc, List<Object?> path, Object? value) {
    final current = doc.plainAt(path);
    if (_deepEquals(current, value)) return doc;
    return ConfigOps.setAtOrCreate(doc, path, value);
  }

  /// 路径不存在时才写。
  static YamlDoc _setIfAbsent(YamlDoc doc, List<Object?> path, Object? value) {
    if (doc.has(path)) return doc;
    return ConfigOps.setAtOrCreate(doc, path, value);
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in b.keys) {
        if (!_deepEquals(a[key], b[key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }
}
