import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../runtime/platform_apps.dart';
import '../runtime/windows_connections.dart';
import 'fields.dart';
import 'motion.dart';
import 'overview_page.dart' show rateParts;
import 'sheets.dart';
import 'theme.dart';
import 'widgets.dart';
import 'widgets/app_ink.dart';
import 'widgets/edit_dialog.dart';
import 'widgets/select_sheet.dart';

enum ConnectionSortOrder {
  time('按时间'),
  download('按下载'),
  upload('按上传'),
  rate('按速率');

  const ConnectionSortOrder(this.label);
  final String label;
}

String formatConnectionBytes(int bytes) {
  if (bytes < 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  final formatted = index == 0 ? '${bytes.toInt()}' : value.toStringAsFixed(2);
  return '$formatted ${units[index]}';
}

String formatConnectionDuration(Duration? duration) {
  if (duration == null) return '';
  final totalSeconds = duration.inSeconds;
  if (totalSeconds < 0) return '0s';
  if (totalSeconds < 60) return '${totalSeconds}s';
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  if (minutes < 60) {
    if (minutes >= 10 || seconds == 0) return '${minutes}m';
    return '${minutes}m${seconds}s';
  }
  final hours = minutes ~/ 60;
  final remMinutes = minutes % 60;
  return remMinutes == 0 ? '${hours}h' : '${hours}h${remMinutes}m';
}

/// 手机端「实时连接」页面：查看活跃与已关闭连接、筛选搜索、排序、暂停与断开。
class ConnectionsPage extends StatefulWidget {
  const ConnectionsPage({
    super.key,
    required this.monitor,
    required this.visible,
    required this.onOpenOverview,
    this.bottomInset = 0,
    this.appLabels,
  });

  final WindowsConnectionMonitor monitor;
  final bool visible;
  final VoidCallback onOpenOverview;
  final double bottomInset;

  /// 测试或外部可注入的包名 → 应用名映射；为空时在 Android 上自动拉取一次。
  final Map<String, String>? appLabels;

  @override
  State<ConnectionsPage> createState() => _ConnectionsPageState();
}

class _ConnectionsPageState extends State<ConnectionsPage> {
  final TextEditingController _search = TextEditingController();
  final ScrollController _scroll = ScrollController();

  bool _closed = false;
  var _scope = ConnectionSearchScope.all;
  bool _caseSensitive = false;
  bool _wholeWord = false;
  bool _useRegex = false;
  String? _processFilter;
  String? _ruleFilter;
  var _order = ConnectionSortOrder.time;
  Map<String, String> _appLabels = const {};

  WindowsConnectionMonitor get _monitor => widget.monitor;

  @override
  void initState() {
    super.initState();
    _appLabels = widget.appLabels ?? const {};
    _monitor.addListener(_onMonitorChanged);
    _monitor.setVisible(widget.visible);
    if (widget.appLabels == null) {
      unawaited(_loadAppLabels());
    }
  }

  @override
  void didUpdateWidget(covariant ConnectionsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.monitor != widget.monitor) {
      oldWidget.monitor.removeListener(_onMonitorChanged);
      widget.monitor.addListener(_onMonitorChanged);
      widget.monitor.setVisible(widget.visible);
    } else if (oldWidget.visible != widget.visible) {
      widget.monitor.setVisible(widget.visible);
    }
    if (widget.appLabels != null && widget.appLabels != oldWidget.appLabels) {
      _appLabels = widget.appLabels!;
    }
  }

  @override
  void dispose() {
    _monitor.removeListener(_onMonitorChanged);
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadAppLabels() async {
    final apps = await PlatformApps.list();
    if (!mounted || apps.isEmpty) return;
    final map = <String, String>{};
    for (final app in apps) {
      map[app.package.toLowerCase()] = app.label;
    }
    setState(() => _appLabels = map);
  }

  void _onMonitorChanged() {
    if (mounted && widget.visible) {
      setState(() {});
    }
  }

  String _displayProcessOf(WindowsConnection entry) {
    if (entry.process.isNotEmpty) {
      final label = _appLabels[entry.processKey];
      if (label != null && label.isNotEmpty) return label;
    }
    return entry.displayProcess;
  }

  bool get _hasActiveFilters =>
      _search.text.trim().isNotEmpty ||
      _scope != ConnectionSearchScope.all ||
      _processFilter != null ||
      _ruleFilter != null ||
      _caseSensitive ||
      _wholeWord ||
      _useRegex;

  void _resetFilters() => setState(() {
    _search.clear();
    _scope = ConnectionSearchScope.all;
    _caseSensitive = false;
    _wholeWord = false;
    _useRegex = false;
    _processFilter = null;
    _ruleFilter = null;
  });

  int _sortScore(WindowsConnection entry) => switch (_order) {
    ConnectionSortOrder.time => entry.startedAt?.microsecondsSinceEpoch ?? 0,
    ConnectionSortOrder.download => entry.downloaded,
    ConnectionSortOrder.upload => entry.uploaded,
    ConnectionSortOrder.rate =>
      _closed
          ? entry.downloaded + entry.uploaded
          : (entry.downRate ?? 0) + (entry.upRate ?? 0),
  };

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) showToast(context, '已复制$label');
  }

  Future<void> _disconnect({String? id}) async {
    if (id == null) {
      final confirm = await showAppDialog<bool>(
        context,
        width: confirmDialogWidth(context),
        builder: (ctx) => EditDialog(
          title: '关闭全部活跃连接？',
          content: const Text('当前内核中的所有活跃连接将立即断开，正在进行的传输会中断。'),
          confirmLabel: '关闭全部',
          danger: true,
          onConfirm: () => Navigator.pop(ctx, true),
        ),
      );
      if (!mounted || confirm != true) return;
    }
    try {
      await _monitor.close(id: id);
      if (mounted && id == null) {
        showToast(context, '已关闭全部连接');
      }
    } catch (error) {
      if (mounted) showToast(context, '关闭连接失败：$error');
    }
  }

  Future<void> _pickSortOrder() async {
    final picked = await showSelectSheet<ConnectionSortOrder>(
      context,
      title: '排序方式',
      body: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          for (final order in ConnectionSortOrder.values)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                order == _order
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: order == _order
                    ? Theme.of(ctx).colorScheme.primary
                    : null,
              ),
              title: Text(order.label),
              subtitle: Text(_sortSubtitle(order), style: hintStyle(ctx)),
              onTap: () => Navigator.pop(ctx, order),
            ),
        ],
      ),
    );
    if (picked != null && mounted) {
      setState(() => _order = picked);
    }
  }

  String _sortSubtitle(ConnectionSortOrder order) => switch (order) {
    ConnectionSortOrder.time => '最近建立的连接排在前面',
    ConnectionSortOrder.download => '按累计下载流量从大到小',
    ConnectionSortOrder.upload => '按累计上传流量从大到小',
    ConnectionSortOrder.rate => '按当前实时吞吐速率从高到低',
  };

  Future<void> _pickFilterOption({
    required String title,
    required String allLabel,
    required Map<String, ({String label, int count})> options,
    required String? current,
    required ValueChanged<String?> onSelected,
  }) async {
    final sorted = options.entries.toList()
      ..sort((a, b) {
        final byCount = b.value.count.compareTo(a.value.count);
        if (byCount != 0) return byCount;
        return a.value.label.toLowerCase().compareTo(
          b.value.label.toLowerCase(),
        );
      });
    final total = options.values.fold<int>(0, (sum, item) => sum + item.count);
    final result = await showSelectSheet<_FilterSelection>(
      context,
      title: title,
      body: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              current == null
                  ? Icons.radio_button_checked
                  : Icons.radio_button_off,
              color: current == null ? Theme.of(ctx).colorScheme.primary : null,
            ),
            title: Text(allLabel),
            trailing: Pill(label: '$total', dense: true),
            onTap: () => Navigator.pop(ctx, const _FilterSelection(null)),
          ),
          for (final entry in sorted)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                current == entry.key
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: current == entry.key
                    ? Theme.of(ctx).colorScheme.primary
                    : null,
              ),
              title: Text(
                entry.value.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Pill(label: '${entry.value.count}', dense: true),
              onTap: () => Navigator.pop(ctx, _FilterSelection(entry.key)),
            ),
        ],
      ),
    );
    if (result != null && mounted) {
      onSelected(result.value);
    }
  }

  Future<void> _showDetails(WindowsConnection entry) async {
    final now = _closed ? (entry.lastSeenAt ?? DateTime.now()) : DateTime.now();
    final duration = formatConnectionDuration(entry.durationAt(now));
    final processTitle = _displayProcessOf(entry);
    final processExtra =
        entry.process.isNotEmpty && processTitle != entry.process
        ? '$processTitle (${entry.process})'
        : processTitle;
    final downRate = entry.downRate;
    final upRate = entry.upRate;
    final downRateText = !_closed && downRate != null && downRate > 0
        ? '  ·  ${rateParts(downRate).value} ${rateParts(downRate).unit}'
        : '';
    final upRateText = !_closed && upRate != null && upRate > 0
        ? '  ·  ${rateParts(upRate).value} ${rateParts(upRate).unit}'
        : '';

    await showAppSheet<void>(
      context,
      title: entry.destination,
      subtitle: [
        if (entry.networkBadge.isNotEmpty) entry.networkBadge,
        if (duration.isNotEmpty) duration,
        _closed ? '已关闭连接' : '活跃连接',
      ].join(' · '),
      body: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final semantic = ctx.semantic;
        final outlineStyle = OutlinedButton.styleFrom(
          minimumSize: const Size(0, 40),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        );
        final dangerStyle = FilledButton.styleFrom(
          minimumSize: const Size(0, 40),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          backgroundColor: semantic.danger,
          foregroundColor: Colors.white,
        );
        final copyButton = OutlinedButton.icon(
          style: outlineStyle,
          onPressed: () {
            Navigator.pop(ctx);
            unawaited(_copyText(entry.destination, '目标地址'));
          },
          icon: const Icon(Icons.content_copy, size: 15),
          label: const Text(
            '复制地址',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        );
        final processButton = OutlinedButton.icon(
          style: outlineStyle,
          onPressed: () {
            Navigator.pop(ctx);
            setState(() => _processFilter = entry.processFilterKey);
          },
          icon: const Icon(Icons.apps_outlined, size: 15),
          label: const Text(
            '筛此进程',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        );
        final ruleButton = OutlinedButton.icon(
          style: outlineStyle,
          onPressed: () {
            Navigator.pop(ctx);
            setState(() => _ruleFilter = entry.ruleFilterKey);
          },
          icon: const Icon(Icons.alt_route, size: 15),
          label: const Text(
            '筛此规则',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        );
        return ListView(
          shrinkWrap: true,
          children: [
            if (!_closed)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(child: copyButton),
                      const SizedBox(width: Insets.sm),
                      Expanded(child: processButton),
                    ],
                  ),
                  const SizedBox(height: Insets.sm),
                  Row(
                    children: [
                      Expanded(child: ruleButton),
                      const SizedBox(width: Insets.sm),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: _monitor.closing
                              ? null
                              : () {
                                  Navigator.pop(ctx);
                                  unawaited(_disconnect(id: entry.id));
                                },
                          style: dangerStyle,
                          icon: const Icon(Icons.link_off, size: 15),
                          label: const Text(
                            '断开连接',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              )
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(child: processButton),
                      const SizedBox(width: Insets.sm),
                      Expanded(child: ruleButton),
                    ],
                  ),
                  const SizedBox(height: Insets.sm),
                  copyButton,
                ],
              ),
            const SizedBox(height: Insets.lg),
            _detailRow(ctx, '进程 / 应用', processExtra),
            if (entry.processPath.isNotEmpty &&
                entry.processPath != entry.process)
              _detailRow(ctx, '进程路径', entry.processPath, monospace: true),
            if (entry.uid != null)
              _detailRow(ctx, 'UID', '${entry.uid}', monospace: true),
            _detailRow(ctx, '匹配规则', entry.displayRule),
            _detailRow(
              ctx,
              '代理链路',
              entry.chains.isEmpty ? '—' : entry.chains.join(' → '),
              color: entry.isDirect ? semantic.ok : scheme.primary,
            ),
            if (entry.host.isNotEmpty)
              _detailRow(ctx, '目标域名', entry.host, monospace: true),
            if (entry.destinationIp.isNotEmpty)
              _detailRow(ctx, '目标 IP', entry.destinationIp, monospace: true),
            _detailRow(ctx, '来源地址', entry.source, monospace: true),
            _detailRow(
              ctx,
              '下载流量',
              '${formatConnectionBytes(entry.downloaded)}$downRateText',
              monospace: true,
              color: semantic.ok,
            ),
            _detailRow(
              ctx,
              '上传流量',
              '${formatConnectionBytes(entry.uploaded)}$upRateText',
              monospace: true,
              color: scheme.primary,
            ),
            _detailRow(
              ctx,
              '建立时间',
              entry.startedAt?.toLocal().toString().split('.').first ?? '—',
              monospace: true,
            ),
            _detailRow(ctx, '连接 ID', entry.id, monospace: true),
          ],
        );
      },
    );
  }

  Widget _detailRow(
    BuildContext context,
    String label,
    String value, {
    bool monospace = false,
    Color? color,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: Insets.md),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: hintStyle(context)),
        const SizedBox(height: 3),
        SelectableText(
          value.isEmpty ? '—' : value,
          style: monospace
              ? mono(12.5, color: color)
              : TextStyle(fontSize: 13, color: color),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final semantic = context.semantic;
    final history = _monitor.history;
    final all = _closed ? history.closed : history.open;
    final rawQuery = _search.text.trim();
    final regexError = _useRegex
        ? WindowsConnection.validateRegex(rawQuery)
        : null;
    final compiledPattern = regexError == null
        ? WindowsConnection.compileQueryPattern(
            rawQuery,
            caseSensitive: _caseSensitive,
            wholeWord: _wholeWord,
            useRegex: _useRegex,
          )
        : null;

    final processOptions = <String, ({String label, int count})>{};
    final ruleOptions = <String, ({String label, int count})>{};
    final entries = <WindowsConnection>[];

    for (final entry in all) {
      final pKey = entry.processFilterKey;
      final pLabel = _displayProcessOf(entry);
      final existingP = processOptions[pKey];
      processOptions[pKey] = (
        label: existingP?.label ?? pLabel,
        count: (existingP?.count ?? 0) + 1,
      );

      final rKey = entry.ruleFilterKey;
      final rLabel = entry.displayRule;
      final existingR = ruleOptions[rKey];
      ruleOptions[rKey] = (
        label: existingR?.label ?? rLabel,
        count: (existingR?.count ?? 0) + 1,
      );

      if (regexError != null) continue;
      if (entry.matchesAdvanced(
        query: rawQuery,
        scope: _scope,
        caseSensitive: _caseSensitive,
        wholeWord: _wholeWord,
        useRegex: _useRegex,
        compiledPattern: compiledPattern,
        processFilter: _processFilter,
        ruleFilter: _ruleFilter,
        processLabel: pLabel,
      )) {
        entries.add(entry);
      }
    }

    if (_processFilter != null && !processOptions.containsKey(_processFilter)) {
      processOptions[_processFilter!] = (
        label: _processFilter!.isEmpty ? '未知进程' : _processFilter!,
        count: 0,
      );
    }
    if (_ruleFilter != null && !ruleOptions.containsKey(_ruleFilter)) {
      ruleOptions[_ruleFilter!] = (
        label: _ruleFilter!.isEmpty ? '无匹配规则' : _ruleFilter!,
        count: 0,
      );
    }

    if (!_closed || _order != ConnectionSortOrder.time) {
      entries.sort((a, b) {
        final byScore = _sortScore(b).compareTo(_sortScore(a));
        return byScore != 0 ? byScore : a.id.compareTo(b.id);
      });
    }

    final now = DateTime.now();
    final currentProcessLabel = _processFilter == null
        ? '全部进程'
        : (processOptions[_processFilter!]?.label ?? '全部进程');
    final currentRuleLabel = _ruleFilter == null
        ? '全部规则'
        : (ruleOptions[_ruleFilter!]?.label ?? '全部规则');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Insets.lg,
            Insets.md,
            Insets.lg,
            Insets.sm,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _headerBar(context, scheme, semantic, history),
              const SizedBox(height: Insets.md),
              _controlStrip(context, scheme, semantic, history),
              const SizedBox(height: Insets.sm),
              _filterCard(
                context,
                scheme,
                regexError: regexError,
                processLabel: currentProcessLabel,
                ruleLabel: currentRuleLabel,
                processOptions: processOptions,
                ruleOptions: ruleOptions,
              ),
              if (_shouldShowListActionBar(all.isEmpty)) ...[
                const SizedBox(height: Insets.sm),
                _listActionBar(
                  context,
                  scheme,
                  matchedCount: entries.length,
                  totalCount: all.length,
                  empty: all.isEmpty,
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: _buildList(
            context,
            entries: entries,
            now: now,
            filtered: _hasActiveFilters,
            regexError: regexError,
          ),
        ),
      ],
    );
  }

  Widget _headerBar(
    BuildContext context,
    ColorScheme scheme,
    SemanticColors semantic,
    WindowsConnectionHistory history,
  ) {
    final dotColor = !_monitor.running
        ? scheme.onSurfaceVariant.withValues(alpha: 0.45)
        : _monitor.paused
        ? semantic.warn
        : semantic.ok;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MicroLabel('CONNECTIONS', color: scheme.onSurfaceVariant),
              const SizedBox(height: 2),
              Row(
                children: [
                  Text('实时连接', style: display(21, weight: 700)),
                  const SizedBox(width: Insets.sm),
                  StatusDot(
                    color: dotColor,
                    size: 7,
                    pulsing: _monitor.running && !_monitor.paused,
                  ),
                  if (_monitor.paused) ...[
                    const SizedBox(width: 6),
                    Text(
                      '已暂停',
                      style: mono(10.5, weight: 600, color: semantic.warn),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            _trafficTotal(
              '下载',
              '↓ ${formatConnectionBytes(history.downloaded)}',
              semantic.ok,
              scheme.onSurfaceVariant,
            ),
            const SizedBox(height: 2),
            _trafficTotal(
              '上传',
              '↑ ${formatConnectionBytes(history.uploaded)}',
              scheme.primary,
              scheme.onSurfaceVariant,
            ),
          ],
        ),
      ],
    );
  }

  Widget _trafficTotal(
    String label,
    String value,
    Color valueColor,
    Color labelColor,
  ) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(label, style: TextStyle(fontSize: 11, color: labelColor)),
      const SizedBox(width: 5),
      Text(
        value,
        style: mono(
          11.5,
          weight: 600,
          color: valueColor,
        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
    ],
  );

  bool _shouldShowListActionBar(bool empty) =>
      (!_closed && _monitor.running) ||
      (_closed && !empty) ||
      _hasActiveFilters ||
      (_monitor.stale && !_closed);

  Widget _controlStrip(
    BuildContext context,
    ColorScheme scheme,
    SemanticColors semantic,
    WindowsConnectionHistory history,
  ) {
    final motion = Motion.of(context);
    final showPause = _monitor.running && !_closed;
    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(Radiuses.sm),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: _tabPill(
                      label: '活跃 ${history.open.length}',
                      selected: !_closed,
                      motion: motion,
                      scheme: scheme,
                      onTap: () => setState(() => _closed = false),
                    ),
                  ),
                  const SizedBox(width: 3),
                  Flexible(
                    child: _tabPill(
                      label: '已关闭 ${history.closed.length}',
                      selected: _closed,
                      motion: motion,
                      scheme: scheme,
                      onTap: () => setState(() => _closed = true),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: Insets.sm),
        if (showPause) ...[
          _actionPill(
            context,
            icon: _monitor.paused
                ? Icons.play_arrow_rounded
                : Icons.pause_rounded,
            label: _monitor.paused ? '继续' : '暂停',
            highlighted: _monitor.paused,
            highlightColor: semantic.warn,
            onTap: _monitor.togglePaused,
          ),
          const SizedBox(width: 6),
        ],
        _actionPill(
          context,
          icon: Icons.sort_rounded,
          label: _order.label,
          highlighted: _order != ConnectionSortOrder.time,
          highlightColor: scheme.primary,
          onTap: _pickSortOrder,
        ),
      ],
    );
  }

  Widget _listActionBar(
    BuildContext context,
    ColorScheme scheme, {
    required int matchedCount,
    required int totalCount,
    required bool empty,
  }) {
    final staleSuffix = _monitor.stale && !_closed && !_monitor.paused
        ? ' · 采样暂未更新'
        : '';
    final summary = _hasActiveFilters
        ? '显示 $matchedCount / $totalCount 条连接$staleSuffix'
        : _monitor.stale && !_closed && !_monitor.paused
        ? '采样暂未更新'
        : _closed
        ? '已关闭 $totalCount 条连接'
        : '活跃连接 $totalCount 条';
    return Row(
      children: [
        Expanded(
          child: Text(
            summary,
            style: mono(11.5, color: scheme.onSurfaceVariant),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (_hasActiveFilters) ...[
          AppInkWell(
            borderRadius: BorderRadius.circular(Radiuses.xs),
            onTap: _resetFilters,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Text(
                '重置筛选',
                style: display(11.5, weight: 600, color: scheme.primary),
              ),
            ),
          ),
          const SizedBox(width: 6),
        ],
        if (_closed && !empty)
          _actionPill(
            context,
            icon: Icons.delete_sweep_outlined,
            label: '清空记录',
            compact: true,
            onTap: _monitor.clearClosed,
          )
        else if (!_closed && _monitor.running)
          _actionPill(
            context,
            icon: Icons.close_rounded,
            label: '关闭全部',
            filledDanger: true,
            compact: true,
            onTap: empty || _monitor.closing ? null : () => _disconnect(),
          ),
      ],
    );
  }

  Widget _tabPill({
    required String label,
    required bool selected,
    required Motion motion,
    required ColorScheme scheme,
    required VoidCallback onTap,
  }) => AnimatedContainer(
    duration: motion.chip,
    curve: motion.enter,
    decoration: BoxDecoration(
      color: selected ? scheme.surfaceContainerHigh : Colors.transparent,
      borderRadius: BorderRadius.circular(Radiuses.xs + 1),
      border: Border.all(
        color: selected
            ? scheme.primary.withValues(alpha: 0.55)
            : Colors.transparent,
      ),
    ),
    child: AppInkWell(
      borderRadius: BorderRadius.circular(Radiuses.xs + 1),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: display(
            12,
            weight: 600,
            color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
        ),
      ),
    ),
  );

  Widget _actionPill(
    BuildContext context, {
    required IconData icon,
    required String label,
    VoidCallback? onTap,
    bool highlighted = false,
    Color? highlightColor,
    bool filledDanger = false,
    bool compact = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    final accent = highlightColor ?? scheme.primary;
    final dangerBg = const Color(0xFFD9644A);
    final bg = filledDanger
        ? (enabled ? dangerBg : dangerBg.withValues(alpha: 0.35))
        : highlighted
        ? accent.withValues(alpha: 0.16)
        : scheme.surfaceContainerLow;
    final border = filledDanger
        ? Colors.transparent
        : highlighted
        ? accent.withValues(alpha: 0.65)
        : scheme.outlineVariant;
    final fg = filledDanger
        ? Colors.white.withValues(alpha: enabled ? 1 : 0.6)
        : !enabled
        ? scheme.onSurfaceVariant.withValues(alpha: 0.45)
        : highlighted
        ? accent
        : scheme.onSurface;

    return Container(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(Radiuses.sm),
        border: Border.all(color: border),
      ),
      child: AppInkWell(
        borderRadius: BorderRadius.circular(Radiuses.sm),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 8 : 9,
            vertical: compact ? 5 : 7,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: 4),
              Text(
                label,
                style: display(compact ? 11.5 : 12, weight: 600, color: fg),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _filterCard(
    BuildContext context,
    ColorScheme scheme, {
    required String? regexError,
    required String processLabel,
    required String ruleLabel,
    required Map<String, ({String label, int count})> processOptions,
    required Map<String, ({String label, int count})> ruleOptions,
  }) {
    return AppCard(
      padding: const EdgeInsets.all(Insets.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: AppTextField(
                  controller: _search,
                  hint: '过滤条件 (进程名 / 规则 / IP / 网址)',
                  error: regexError,
                  prefixIcon: const Icon(Icons.search, size: 17),
                  suffixIcon: _search.text.isNotEmpty
                      ? IconButton(
                          tooltip: '清空搜索',
                          onPressed: () => setState(() => _search.clear()),
                          icon: const Icon(Icons.close, size: 16),
                        )
                      : null,
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 6),
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _matchToggle(
                      context,
                      label: 'Aa',
                      tooltip: '区分大小写',
                      active: _caseSensitive,
                      onTap: () =>
                          setState(() => _caseSensitive = !_caseSensitive),
                    ),
                    const SizedBox(width: 4),
                    _matchToggle(
                      context,
                      label: 'ab',
                      tooltip: '整词匹配',
                      active: _wholeWord,
                      onTap: () => setState(() => _wholeWord = !_wholeWord),
                    ),
                    const SizedBox(width: 4),
                    _matchToggle(
                      context,
                      label: '.*',
                      tooltip: '正则表达式',
                      active: _useRegex,
                      onTap: () => setState(() => _useRegex = !_useRegex),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: Insets.sm),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('范围', style: hintStyle(context)),
              _scopeChip(context, ConnectionSearchScope.all, '全部'),
              _scopeChip(context, ConnectionSearchScope.process, '进程'),
              _scopeChip(context, ConnectionSearchScope.rule, '规则'),
              _scopeChip(context, ConnectionSearchScope.host, 'IP / 网址'),
            ],
          ),
          const SizedBox(height: Insets.sm),
          Row(
            children: [
              Expanded(
                child: _dropdownTrigger(
                  context,
                  icon: Icons.apps_outlined,
                  label: processLabel,
                  active: _processFilter != null,
                  onTap: () => _pickFilterOption(
                    title: '按进程筛选',
                    allLabel: '全部进程',
                    options: processOptions,
                    current: _processFilter,
                    onSelected: (value) =>
                        setState(() => _processFilter = value),
                  ),
                ),
              ),
              const SizedBox(width: Insets.sm),
              Expanded(
                child: _dropdownTrigger(
                  context,
                  icon: Icons.alt_route,
                  label: ruleLabel,
                  active: _ruleFilter != null,
                  onTap: () => _pickFilterOption(
                    title: '按规则筛选',
                    allLabel: '全部规则',
                    options: ruleOptions,
                    current: _ruleFilter,
                    onSelected: (value) => setState(() => _ruleFilter = value),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _matchToggle(
    BuildContext context, {
    required String label,
    required String tooltip,
    required bool active,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        selected: active,
        label: tooltip,
        child: Container(
          height: 36,
          constraints: const BoxConstraints(minWidth: 30),
          decoration: BoxDecoration(
            color: active
                ? scheme.primary.withValues(alpha: 0.18)
                : scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(Radiuses.xs + 2),
            border: Border.all(
              color: active ? scheme.primary : scheme.outlineVariant,
            ),
          ),
          child: AppInkWell(
            borderRadius: BorderRadius.circular(Radiuses.xs + 2),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Center(
                child: Text(
                  label,
                  style: mono(
                    11.5,
                    weight: 700,
                    color: active ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _scopeChip(
    BuildContext context,
    ConnectionSearchScope scope,
    String label,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _scope == scope;
    return Container(
      decoration: BoxDecoration(
        color: selected
            ? scheme.primary.withValues(alpha: 0.16)
            : scheme.surfaceContainerHigh.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(Radiuses.xs + 2),
        border: Border.all(
          color: selected ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      child: AppInkWell(
        borderRadius: BorderRadius.circular(Radiuses.xs + 2),
        onTap: () => setState(() => _scope = scope),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Text(
            label,
            style: display(
              11.5,
              weight: 600,
              color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }

  Widget _dropdownTrigger(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      height: 36,
      decoration: BoxDecoration(
        color: active
            ? scheme.primary.withValues(alpha: 0.12)
            : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(Radiuses.sm),
        border: Border.all(
          color: active
              ? scheme.primary.withValues(alpha: 0.7)
              : scheme.outlineVariant,
        ),
      ),
      child: AppInkWell(
        borderRadius: BorderRadius.circular(Radiuses.sm),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            children: [
              Icon(
                icon,
                size: 14,
                color: active ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: active ? scheme.onSurface : scheme.onSurfaceVariant,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
              Icon(
                Icons.keyboard_arrow_down_rounded,
                size: 16,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildList(
    BuildContext context, {
    required List<WindowsConnection> entries,
    required DateTime now,
    required bool filtered,
    required String? regexError,
  }) {
    if (entries.isEmpty) {
      final String title;
      final String? message;
      Widget? action;
      if (regexError != null) {
        title = '正则表达式无效';
        message = '请检查搜索框中的正则语法，或关闭 .* 开关';
        action = TextButton(
          onPressed: () => setState(() => _useRegex = false),
          child: const Text('关闭正则模式'),
        );
      } else if (filtered) {
        title = '没有匹配的连接';
        message = '尝试调整搜索关键词、范围或进程/规则筛选';
        action = TextButton(
          onPressed: _resetFilters,
          child: const Text('清除全部筛选'),
        );
      } else if (_closed) {
        title = '暂无已关闭连接';
        message =
            '活跃连接断开后会自动归档到这里，最多保留 ${WindowsConnectionHistory.closedLimit} 条';
      } else if (!_monitor.running) {
        title = '内核未运行';
        message = '启动代理内核后即可在这里实时查看连接、规则命中与流量';
        action = FilledButton(
          onPressed: widget.onOpenOverview,
          child: const Text('前往概览启动'),
        );
      } else {
        title = '暂无活跃连接';
        message = '有网络请求经过内核时会自动显示在这里';
      }
      return ListView(
        padding: EdgeInsets.fromLTRB(
          Insets.lg,
          Insets.xl,
          Insets.lg,
          widget.bottomInset + Insets.lg,
        ),
        children: [
          EmptyHint(
            icon: Icons.swap_vert_rounded,
            title: title,
            message: message,
            action: action,
          ),
        ],
      );
    }

    return RefreshIndicator(
      onRefresh: _monitor.refresh,
      child: ListView.separated(
        controller: _scroll,
        key: PageStorageKey(
          _closed ? 'mobile-closed-connections' : 'mobile-active-connections',
        ),
        padding: EdgeInsets.fromLTRB(
          Insets.lg,
          Insets.xs,
          Insets.lg,
          widget.bottomInset + Insets.lg,
        ),
        itemCount: entries.length,
        separatorBuilder: (_, _) => const SizedBox(height: Insets.sm),
        itemBuilder: (context, index) {
          final entry = entries[index];
          return _ConnectionCard(
            key: ValueKey(entry.id),
            entry: entry,
            processLabel: _displayProcessOf(entry),
            live: !_closed,
            now: _closed ? (entry.lastSeenAt ?? now) : now,
            closing: _monitor.closing,
            onTap: () => unawaited(_showDetails(entry)),
            onClose: _closed || _monitor.closing
                ? null
                : () => unawaited(_disconnect(id: entry.id)),
          );
        },
      ),
    );
  }
}

class _FilterSelection {
  const _FilterSelection(this.value);
  final String? value;
}

class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({
    super.key,
    required this.entry,
    required this.processLabel,
    required this.live,
    required this.now,
    required this.closing,
    required this.onTap,
    this.onClose,
  });

  final WindowsConnection entry;
  final String processLabel;
  final bool live;
  final DateTime now;
  final bool closing;
  final VoidCallback onTap;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final semantic = context.semantic;
    final dotColor = !live
        ? scheme.onSurfaceVariant.withValues(alpha: 0.5)
        : entry.isReject
        ? semantic.danger
        : entry.isDirect
        ? semantic.ok
        : const Color(0xFFFF6B4A);
    final duration = formatConnectionDuration(entry.durationAt(now));
    final chainText = entry.chains.isEmpty ? '—' : entry.chains.join(' → ');
    final extraIp = entry.extraDestinationIp;
    final routeSummary = extraIp == null ? chainText : '$chainText · $extraIp';

    final isDark = scheme.brightness == Brightness.dark;
    final processColor = entry.isInner
        ? (isDark ? const Color(0xFF9FB8FF) : scheme.primary)
        : (isDark ? const Color(0xFF7FD1D8) : const Color(0xFF0E7490));
    final processBg = processColor.withValues(alpha: isDark ? 0.13 : 0.10);
    final processBorder = processColor.withValues(alpha: isDark ? 0.26 : 0.24);

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radiuses.md),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: AppInkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Insets.md, 10, Insets.sm + 2, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: Insets.sm),
                  Expanded(
                    child: Text(
                      entry.destination,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono(13, weight: 600, color: scheme.onSurface),
                    ),
                  ),
                  if (duration.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      duration,
                      style: mono(11, color: scheme.onSurfaceVariant),
                    ),
                  ],
                  if (live) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: '断开连接',
                      child: AppInkWell(
                        borderRadius: BorderRadius.circular(Radiuses.xs),
                        onTap: onClose,
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(
                            Icons.close_rounded,
                            size: 16,
                            color: closing
                                ? scheme.onSurfaceVariant.withValues(
                                    alpha: 0.35,
                                  )
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _badge(
                    text: processLabel,
                    fg: processColor,
                    bg: processBg,
                    border: processBorder,
                    maxWidth: 148,
                  ),
                  if (entry.networkBadge.isNotEmpty)
                    _badge(
                      text: entry.networkBadge,
                      fg: scheme.onSurfaceVariant,
                      bg: scheme.surfaceContainerHigh,
                      border: scheme.outlineVariant,
                    ),
                  _badge(
                    text: entry.displayRule,
                    fg: scheme.onSurfaceVariant,
                    bg: scheme.surfaceContainerHigh.withValues(alpha: 0.7),
                    border: scheme.outlineVariant,
                    maxWidth: 168,
                  ),
                ],
              ),
              const SizedBox(height: 7),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      routeSummary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono(
                        11,
                        color: entry.isDirect
                            ? scheme.onSurfaceVariant
                            : scheme.onSurface.withValues(alpha: 0.85),
                      ),
                    ),
                  ),
                  const SizedBox(width: Insets.sm),
                  Text(
                    '↓ ${formatConnectionBytes(entry.downloaded)}',
                    style: mono(11, weight: 600, color: semantic.ok).copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(width: Insets.sm),
                  Text(
                    '↑ ${formatConnectionBytes(entry.uploaded)}',
                    style: mono(11, weight: 600, color: scheme.primary)
                        .copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _badge({
    required String text,
    required Color fg,
    required Color bg,
    required Color border,
    double? maxWidth,
  }) => ConstrainedBox(
    constraints: BoxConstraints(maxWidth: maxWidth ?? double.infinity),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(Radiuses.xs),
        border: Border.all(color: border),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: mono(10.5, weight: 500, color: fg),
      ),
    ),
  );
}
