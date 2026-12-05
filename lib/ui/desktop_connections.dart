import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../runtime/windows_connections.dart';
import 'desktop_controls.dart';
import 'desktop_traffic.dart' show desktopBytes;
import 'dropdown.dart';
import 'fields.dart';
import 'overview_page.dart' show rateParts;
import 'theme.dart';
import 'widgets.dart';
import 'widgets/app_ink.dart';
import 'widgets/edit_dialog.dart';

enum _ConnectionOrder { time, download, upload }

enum _ConnectionAction { details, copy, filterProcess, disconnect }

class DesktopConnections extends StatefulWidget {
  const DesktopConnections({
    super.key,
    required this.monitor,
    required this.visible,
    required this.searchFocus,
    required this.onOpenOverview,
    this.inspectProcess,
  });

  final WindowsConnectionMonitor monitor;
  final bool visible;
  final FocusNode searchFocus;
  final String? inspectProcess;
  final VoidCallback onOpenOverview;

  @override
  State<DesktopConnections> createState() => _DesktopConnectionsState();
}

class _DesktopConnectionsState extends State<DesktopConnections> {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  bool _closed = false;
  String? _group;
  String? _process;
  String? _rule;
  String? _selectedId;
  bool _showDetails = false;
  var _order = _ConnectionOrder.time;

  WindowsConnectionMonitor get _monitor => widget.monitor;

  @override
  void initState() {
    super.initState();
    _monitor.addListener(_refresh);
    _monitor.setVisible(widget.visible);
  }

  @override
  void didUpdateWidget(covariant DesktopConnections oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible) {
      _monitor.setVisible(widget.visible);
    }
    if (widget.inspectProcess != null &&
        oldWidget.inspectProcess != widget.inspectProcess) {
      _search.clear();
      _closed = false;
      _group = null;
      _rule = null;
      _process = widget.inspectProcess;
      _order = _ConnectionOrder.download;
      _selectedId = null;
      _showDetails = false;
    }
  }

  @override
  void dispose() {
    _monitor.removeListener(_refresh);
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _refresh() {
    if (widget.visible) setState(() {});
  }

  void _resetFilters() => setState(() {
    _search.clear();
    _group = null;
    _process = null;
    _rule = null;
    _showDetails = false;
  });

  void _select(WindowsConnection entry, {bool show = true}) => setState(() {
    _selectedId = entry.id;
    _showDetails = show;
  });

  void _closeDetails() => setState(() {
    _selectedId = null;
    _showDetails = false;
  });

  void _filterProcess(WindowsConnection entry) => setState(() {
    _process = entry.processKey;
    _showDetails = false;
  });

  Future<void> _copyDestination(WindowsConnection entry) async {
    await Clipboard.setData(ClipboardData(text: entry.destination));
    if (mounted) showToast(context, '已复制目标地址');
  }

  Future<void> _connectionMenu(WindowsConnection entry, Offset point) async {
    _select(entry, show: false);
    final choice = await showDesktopContextMenu<_ConnectionAction>(
      context,
      point,
      [
        const PopupMenuItem(
          value: _ConnectionAction.details,
          child: Text('查看详情'),
        ),
        const PopupMenuItem(
          value: _ConnectionAction.copy,
          child: Text('复制目标地址'),
        ),
        const PopupMenuItem(
          value: _ConnectionAction.filterProcess,
          child: Text('按此进程筛选'),
        ),
        if (!_closed) ...[
          const PopupMenuDivider(),
          PopupMenuItem(
            value: _ConnectionAction.disconnect,
            enabled: !_monitor.closing,
            child: const Text('断开连接'),
          ),
        ],
      ],
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case _ConnectionAction.details:
        _select(entry);
      case _ConnectionAction.copy:
        await _copyDestination(entry);
      case _ConnectionAction.filterProcess:
        _filterProcess(entry);
      case _ConnectionAction.disconnect:
        await _disconnect(id: entry.id);
    }
  }

  int _sortScore(WindowsConnection entry) => switch (_order) {
    _ConnectionOrder.time => entry.startedAt?.microsecondsSinceEpoch ?? 0,
    _ConnectionOrder.download =>
      _closed ? entry.downloaded : entry.downRate ?? -1,
    _ConnectionOrder.upload => _closed ? entry.uploaded : entry.upRate ?? -1,
  };

  Widget _sortHeader(String label, _ConnectionOrder order) {
    final selected = _order == order;
    final colors = Theme.of(context).colorScheme;
    final unit = _closed ? '流量' : '速率';
    return Tooltip(
      message: selected ? '恢复默认顺序' : '按$label$unit排序',
      child: Semantics(
        selected: selected,
        button: true,
        child: AppInkWell(
          borderRadius: BorderRadius.circular(Radiuses.xs),
          onTap: () => setState(() {
            _order = selected ? _ConnectionOrder.time : order;
          }),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: Insets.sm),
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    label,
                    style: selected ? TextStyle(color: colors.primary) : null,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (selected) ...[
                  const SizedBox(width: Insets.xs),
                  Icon(Icons.arrow_downward, size: 12, color: colors.primary),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _disconnect({String? id}) async {
    if (id == null) {
      final confirm = await showAppDialog<bool>(
        context,
        width: confirmDialogWidth(context),
        builder: (context) => EditDialog(
          title: '断开全部活动连接？',
          content: const Text('当前内核的连接会立即断开。'),
          confirmLabel: '断开全部',
          danger: true,
          onConfirm: () => Navigator.pop(context, true),
        ),
      );
      if (!mounted || confirm != true) return;
    }
    try {
      await _monitor.close(id: id);
    } catch (error) {
      if (mounted) showToast(context, '断开连接失败：$error');
    }
  }

  Widget _inspector(
    WindowsConnection? entry, {
    required bool split,
  }) => DesktopPanel(
    child: entry == null
        ? const Center(
            child: EmptyHint(
              compact: true,
              icon: Icons.travel_explore_outlined,
              title: '选择一条连接',
              message: '查看进程、流量和匹配规则',
            ),
          )
        : ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Row(
                children: [
                  Expanded(child: Text('连接详情', style: hintStyle(context))),
                  IconButton(
                    tooltip: split ? '关闭连接详情' : '返回连接列表',
                    onPressed: _closeDetails,
                    icon: Icon(
                      split ? Icons.close : Icons.arrow_back,
                      size: 17,
                    ),
                  ),
                ],
              ),
              SelectableText(
                entry.destination,
                style: monoStyle(context, size: 14),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => _copyDestination(entry),
                    icon: const Icon(Icons.content_copy, size: 15),
                    label: const Text('复制地址'),
                  ),
                  TextButton(
                    onPressed: () => _filterProcess(entry),
                    child: const Text('筛选进程'),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              const Hairline(),
              const SizedBox(height: 13),
              _detail('源地址', entry.source),
              _detail('协议', entry.transport),
              _detail(
                '进程',
                entry.processPath.isEmpty ? entry.process : entry.processPath,
              ),
              _detail('匹配规则', entry.rule),
              _detail('链路', entry.chains.join(' → ')),
              _detail('已下载', desktopBytes(entry.downloaded)),
              _detail('已上传', desktopBytes(entry.uploaded)),
              _detail(
                '建立时间',
                entry.startedAt?.toLocal().toString().split('.').first ?? '',
              ),
              if (!_closed)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _monitor.closing
                        ? null
                        : () => _disconnect(id: entry.id),
                    style: TextButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.error,
                    ),
                    icon: const Icon(Icons.link_off, size: 17),
                    label: const Text('断开连接'),
                  ),
                ),
            ],
          ),
  );

  Widget _detail(String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: hintStyle(context)),
        const SizedBox(height: 3),
        SelectableText(
          value.isEmpty ? '—' : value,
          style: const TextStyle(fontSize: 12),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final history = _monitor.history;
    final all = _closed ? history.closed : history.open;
    final keyword = _search.text.trim().toLowerCase();
    final filtered =
        keyword.isNotEmpty ||
        _group != null ||
        _process != null ||
        _rule != null;
    final groups = <String, String>{};
    final processes = <String, String>{};
    final rules = <String, String>{};
    final entries = <WindowsConnection>[];
    for (final entry in all) {
      for (final group in entry.groups) {
        groups[group] = group;
      }
      processes[entry.processKey] = entry.process.isEmpty
          ? '未识别'
          : entry.process;
      rules[entry.rule] = entry.rule.isEmpty ? '无匹配规则' : entry.rule;
      if (entry.matches(
        keyword: keyword,
        group: _group,
        executable: _process,
        matchedRule: _rule,
      )) {
        entries.add(entry);
      }
    }
    if (!_closed || _order != _ConnectionOrder.time) {
      entries.sort((a, b) {
        final byScore = _sortScore(b).compareTo(_sortScore(a));
        return byScore != 0 ? byScore : a.id.compareTo(b.id);
      });
    }
    final emptyTitle = filtered
        ? '没有匹配的连接'
        : _closed
        ? '暂无关闭记录'
        : _monitor.running
        ? '暂无活动连接'
        : '内核未运行';
    final selected = entries
        .where((entry) => entry.id == _selectedId)
        .firstOrNull;
    final colors = Theme.of(context).colorScheme;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _closeDetails,
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(26, 23, 26, 22),
        child: LayoutBuilder(
          builder: (context, bounds) {
            final split = bounds.maxWidth >= 930;
            final compactDetails = !split && _showDetails && selected != null;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DesktopPageTitle(
                  '连接监视',
                  actions: [
                    _total(
                      '下载',
                      Icons.south,
                      history.downloaded,
                      context.semantic.ok,
                    ),
                    const SizedBox(width: 16),
                    _total('上传', Icons.north, history.uploaded, colors.primary),
                  ],
                ),
                const SizedBox(height: 18),
                DesktopPanel(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          SegmentedButton<bool>(
                            showSelectedIcon: false,
                            segments: [
                              ButtonSegment(
                                value: false,
                                label: Text('活动 ${history.open.length}'),
                              ),
                              ButtonSegment(
                                value: true,
                                label: Text('已关闭 ${history.closed.length}'),
                              ),
                            ],
                            selected: {_closed},
                            onSelectionChanged: (selection) => setState(() {
                              _closed = selection.single;
                              _selectedId = null;
                              _showDetails = false;
                            }),
                          ),
                          const Spacer(),
                          if (_closed)
                            TextButton.icon(
                              onPressed: all.isEmpty
                                  ? null
                                  : _monitor.clearClosed,
                              icon: const Icon(
                                Icons.delete_sweep_outlined,
                                size: 16,
                              ),
                              label: const Text('清空记录'),
                            )
                          else
                            TextButton.icon(
                              onPressed: all.isEmpty || _monitor.closing
                                  ? null
                                  : _disconnect,
                              style: TextButton.styleFrom(
                                foregroundColor: colors.error,
                              ),
                              icon: const Icon(Icons.link_off, size: 16),
                              label: const Text('断开全部'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      _filters(
                        inline: bounds.maxWidth >= 820,
                        filtered: filtered,
                        groups: groups,
                        processes: processes,
                        rules: rules,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: compactDetails
                      ? _inspector(selected, split: false)
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: _table(
                                entries,
                                selected,
                                emptyTitle,
                                filtered,
                              ),
                            ),
                            if (split) ...[
                              const SizedBox(width: 14),
                              SizedBox(
                                width: 264,
                                child: _inspector(selected, split: true),
                              ),
                            ],
                          ],
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _filters({
    required bool inline,
    required bool filtered,
    required Map<String, String> groups,
    required Map<String, String> processes,
    required Map<String, String> rules,
  }) {
    final search = AppTextField(
      controller: _search,
      focusNode: widget.searchFocus,
      hint: '搜索主机、进程或链路',
      prefixIcon: const Icon(Icons.search, size: 17),
      onChanged: (_) => setState(() => _showDetails = false),
      suffixIcon: filtered
          ? IconButton(
              tooltip: '清除筛选',
              icon: const Icon(Icons.filter_alt_off_outlined, size: 17),
              onPressed: _resetFilters,
            )
          : null,
    );
    final selects = Row(
      spacing: 8,
      children: [
        _filter(
          label: '策略组',
          icon: Icons.account_tree_outlined,
          items: groups,
          value: _group,
          onChanged: (value) => setState(() => _group = value),
        ),
        _filter(
          label: '进程',
          icon: Icons.apps,
          items: processes,
          value: _process,
          onChanged: (value) => setState(() => _process = value),
        ),
        _filter(
          label: '匹配规则',
          icon: Icons.rule,
          items: rules,
          value: _rule,
          onChanged: (value) => setState(() => _rule = value),
        ),
      ],
    );
    return inline
        ? Row(
            spacing: 8,
            children: [
              Expanded(flex: 5, child: search),
              Expanded(flex: 7, child: selects),
            ],
          )
        : Column(
            spacing: 8,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [search, selects],
          );
  }

  Widget _table(
    List<WindowsConnection> entries,
    WindowsConnection? selected,
    String emptyTitle,
    bool filtered,
  ) {
    final colors = Theme.of(context).colorScheme;
    return DesktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ColoredBox(
            color: colors.surfaceContainerLow,
            child: SizedBox(
              height: 34,
              child: DefaultTextStyle(
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                child: _ConnectionColumns(
                  destination: const Text('目标地址'),
                  process: const Text('进程'),
                  route: const Text('链路 / 规则'),
                  download: _sortHeader('下载', _ConnectionOrder.download),
                  upload: _sortHeader('上传', _ConnectionOrder.upload),
                ),
              ),
            ),
          ),
          const Hairline(),
          Expanded(
            child: entries.isEmpty
                ? Center(
                    child: EmptyHint(
                      compact: true,
                      icon: Icons.link,
                      title: emptyTitle,
                      action: filtered
                          ? TextButton(
                              onPressed: _resetFilters,
                              child: const Text('清除筛选'),
                            )
                          : !_closed && !_monitor.running
                          ? TextButton(
                              onPressed: widget.onOpenOverview,
                              child: const Text('返回概览'),
                            )
                          : null,
                    ),
                  )
                : Scrollbar(
                    controller: _scroll,
                    child: ListView.builder(
                      controller: _scroll,
                      key: PageStorageKey(
                        _closed ? 'closed-connections' : 'active-connections',
                      ),
                      itemCount: entries.length,
                      itemExtent: 50,
                      itemBuilder: (context, index) {
                        final entry = entries[index];
                        return DesktopTableRow(
                          key: ValueKey(entry.id),
                          selected: entry.id == selected?.id,
                          onTap: () => _select(entry),
                          onMenu: (point) => _connectionMenu(entry, point),
                          child: _ConnectionRow(
                            entry: entry,
                            live: !_closed,
                            onClose: _closed || _monitor.closing
                                ? null
                                : () => _disconnect(id: entry.id),
                          ),
                        );
                      },
                    ),
                  ),
          ),
          const Hairline(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            child: Text(
              _monitor.stale && !_closed
                  ? '${entries.length} 条连接  ·  采样暂未更新'
                  : '${entries.length} 条连接',
              style: hintStyle(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _filter({
    required String label,
    required IconData icon,
    required Map<String, String> items,
    required String? value,
    required ValueChanged<String?> onChanged,
  }) {
    if (value != null) {
      items.putIfAbsent(value, () => value.isEmpty ? '未识别' : value);
    }
    final sorted = items.entries.toList()
      ..sort((a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()));
    return Expanded(
      child: AppDropdown<String?>(
        value: value,
        label: label,
        icon: icon,
        expand: true,
        compact: true,
        options: [
          DropdownOption(null, '全部$label'),
          for (final item in sorted) DropdownOption(item.key, item.value),
        ],
        onChanged: onChanged,
      ),
    );
  }

  Widget _total(String label, IconData icon, int bytes, Color color) => Row(
    children: [
      Icon(icon, size: 16, color: color),
      const SizedBox(width: Insets.xs),
      Text(label, style: hintStyle(context)),
      const SizedBox(width: Insets.sm),
      Text(desktopBytes(bytes), style: mono(12, weight: 600)),
    ],
  );
}

class _ConnectionColumns extends StatelessWidget {
  const _ConnectionColumns({
    required this.destination,
    required this.process,
    required this.route,
    required this.download,
    required this.upload,
    this.action,
  });

  final Widget destination;
  final Widget process;
  final Widget route;
  final Widget download;
  final Widget upload;
  final Widget? action;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) => Padding(
      padding: const EdgeInsets.only(left: 14, right: 6),
      child: Row(
        spacing: 8,
        children: [
          Expanded(flex: 4, child: destination),
          Expanded(flex: 2, child: process),
          if (bounds.maxWidth >= 520) Expanded(flex: 3, child: route),
          SizedBox(width: 72, child: download),
          SizedBox(width: 72, child: upload),
          SizedBox(width: 32, child: action),
        ],
      ),
    ),
  );
}

class _ConnectionRow extends StatelessWidget {
  const _ConnectionRow({required this.entry, required this.live, this.onClose});

  final WindowsConnection entry;
  final bool live;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return _ConnectionColumns(
      destination: _lines(
        _line(entry.destination, monoStyle(context, size: 12)),
        _line('${entry.transport} · ${entry.source}', hintStyle(context)),
      ),
      process: _line(
        entry.process.isEmpty ? '未识别' : entry.process,
        monoStyle(context, size: 11.5),
      ),
      route: _lines(
        _line(entry.chains.join(' → '), display(12, color: colors.primary)),
        _line(entry.rule, hintStyle(context)),
      ),
      download: _traffic(
        context,
        entry.downloaded,
        entry.downRate,
        context.semantic.ok,
      ),
      upload: _traffic(context, entry.uploaded, entry.upRate, colors.primary),
      action: live
          ? IconButton(
              tooltip: '断开连接',
              onPressed: onClose,
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.link_off, size: 17),
            )
          : null,
    );
  }

  Widget _traffic(BuildContext context, int bytes, int? rate, Color color) {
    final parts = rate == null ? null : rateParts(rate);
    return _lines(
      _line(desktopBytes(bytes), monoStyle(context, size: 11.5)),
      live
          ? _line(
              parts == null ? '—' : '${parts.value} ${parts.unit}',
              mono(10, color: color),
            )
          : null,
    );
  }

  Widget _lines(Widget first, Widget? second) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisAlignment: MainAxisAlignment.center,
    children: [first, ?second],
  );

  Widget _line(String value, TextStyle? style) => Text(
    value.isEmpty ? '—' : value,
    style: style,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
  );
}
