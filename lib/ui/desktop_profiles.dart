import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/model/config_summary.dart';
import '../data/profile_store.dart';
import 'desktop_controls.dart';
import 'fields.dart';
import 'theme.dart';
import 'widgets.dart';

typedef DesktopProfileInfo = ({ProfileOrigin origin, ConfigSummary summary});

enum _ProfileAction { edit, activate, rename, delete }

class DesktopProfiles extends StatefulWidget {
  const DesktopProfiles({
    super.key,
    required this.profiles,
    required this.info,
    required this.activeFile,
    required this.activeStatus,
    required this.switchingFile,
    required this.search,
    required this.searchFocus,
    this.onActivate,
    this.onEdit,
    this.onRename,
    this.onDelete,
    this.onCreate,
    this.onImport,
  });

  final List<StoredProfile> profiles;
  final Map<String, DesktopProfileInfo> info;
  final String? activeFile;
  final String activeStatus;
  final String? switchingFile;
  final TextEditingController search;
  final FocusNode searchFocus;
  final ValueChanged<String>? onActivate;
  final ValueChanged<StoredProfile>? onEdit;
  final ValueChanged<StoredProfile>? onRename;
  final ValueChanged<StoredProfile>? onDelete;
  final VoidCallback? onCreate;
  final VoidCallback? onImport;

  @override
  State<DesktopProfiles> createState() => _DesktopProfilesState();
}

class _DesktopProfilesState extends State<DesktopProfiles> {
  static const _rowHeight = 52.0;
  final _scroll = ScrollController();
  final _tableFocus = FocusNode(debugLabel: 'Profile table');
  String? _selectedFile;

  @override
  void dispose() {
    _scroll.dispose();
    _tableFocus.dispose();
    super.dispose();
  }

  void _select(StoredProfile profile) {
    setState(() => _selectedFile = profile.fileName);
    _tableFocus.requestFocus();
  }

  KeyEventResult _handleKey(
    KeyEvent event,
    List<StoredProfile> visible,
    StoredProfile? selected,
  ) {
    if ((event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        selected == null) {
      return KeyEventResult.ignored;
    }
    final index = visible.indexOf(selected);
    final next = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => index - 1,
      LogicalKeyboardKey.arrowDown => index + 1,
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => visible.length - 1,
      _ => null,
    };
    if (next != null) {
      final target = next.clamp(0, visible.length - 1);
      _select(visible[target]);
      if (_scroll.hasClients) {
        final position = _scroll.position;
        final top = target * _rowHeight;
        _scroll.jumpTo(
          position.pixels
              .clamp(top + _rowHeight - position.viewportDimension, top)
              .clamp(0.0, position.maxScrollExtent),
        );
      }
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent) {
      if (event.logicalKey == LogicalKeyboardKey.enter) {
        widget.onEdit?.call(selected);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.f2) {
        widget.onRename?.call(selected);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.delete) {
        widget.onDelete?.call(selected);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  String get _activateLabel => widget.activeStatus == '运行中' ? '选用并重启' : '选用配置';

  VoidCallback? _activate(StoredProfile profile) =>
      profile.fileName == widget.activeFile || widget.onActivate == null
      ? null
      : () => widget.onActivate!(profile.fileName);

  List<PopupMenuEntry<_ProfileAction>> _actions(StoredProfile profile) => [
    PopupMenuItem(
      value: _ProfileAction.edit,
      enabled: widget.onEdit != null,
      child: const Text('编辑配置'),
    ),
    PopupMenuItem(
      value: _ProfileAction.activate,
      enabled: _activate(profile) != null,
      child: Text(_activateLabel),
    ),
    const PopupMenuDivider(),
    PopupMenuItem(
      value: _ProfileAction.rename,
      enabled: widget.onRename != null,
      child: const Text('重命名'),
    ),
    PopupMenuItem(
      value: _ProfileAction.delete,
      enabled: widget.onDelete != null,
      child: const Text('删除'),
    ),
  ];

  void _runAction(_ProfileAction action, StoredProfile profile) {
    switch (action) {
      case _ProfileAction.edit:
        widget.onEdit?.call(profile);
      case _ProfileAction.activate:
        _activate(profile)?.call();
      case _ProfileAction.rename:
        widget.onRename?.call(profile);
      case _ProfileAction.delete:
        widget.onDelete?.call(profile);
    }
  }

  Future<void> _contextMenu(StoredProfile profile, Offset point) async {
    _select(profile);
    final action = await showDesktopContextMenu(
      context,
      point,
      _actions(profile),
    );
    if (mounted && action != null) _runAction(action, profile);
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(26, 23, 26, 22),
    child: ListenableBuilder(
      listenable: widget.search,
      builder: (context, _) {
        final query = widget.search.text.trim().toLowerCase();
        final visible = [
          for (final profile in widget.profiles)
            if (profile.fileName.toLowerCase().contains(query)) profile,
        ];
        final selected =
            visible
                .where((profile) => profile.fileName == _selectedFile)
                .firstOrNull ??
            visible
                .where((profile) => profile.fileName == widget.activeFile)
                .firstOrNull ??
            visible.firstOrNull;
        return LayoutBuilder(
          builder: (context, bounds) {
            final split = bounds.maxWidth >= 858;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DesktopPageTitle(
                  '配置库',
                  actions: [
                    OutlinedButton.icon(
                      onPressed: widget.onImport,
                      icon: const Icon(Icons.file_download_outlined, size: 17),
                      label: const Text('导入'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: widget.onCreate,
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('新建配置'),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: _table(context, visible, selected, split),
                      ),
                      if (split) ...[
                        const SizedBox(width: 14),
                        SizedBox(
                          width: 268,
                          child: _inspector(context, selected),
                        ),
                      ],
                    ],
                  ),
                ),
                if (!split && selected != null) ...[
                  const SizedBox(height: 10),
                  DesktopPanel(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            selected.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        _buttons(selected),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        );
      },
    ),
  );

  Widget _table(
    BuildContext context,
    List<StoredProfile> visible,
    StoredProfile? selected,
    bool split,
  ) {
    final colors = Theme.of(context).colorScheme;
    return DesktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Row(
              children: [
                Flexible(
                  child: SizedBox(
                    width: 285,
                    child: AppTextField(
                      controller: widget.search,
                      focusNode: widget.searchFocus,
                      hint: '搜索配置',
                      prefixIcon: const Icon(Icons.search, size: 17),
                      onSubmitted: (_) {
                        if (selected != null) _select(selected);
                      },
                      suffixIcon: widget.search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清除搜索',
                              onPressed: widget.search.clear,
                              icon: const Icon(Icons.close, size: 17),
                            ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Text('${visible.length} 份配置', style: hintStyle(context)),
              ],
            ),
          ),
          const Hairline(),
          ColoredBox(
            color: colors.surfaceContainerLow,
            child: SizedBox(
              height: 33,
              child: DefaultTextStyle(
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                child: const _ProfileColumns(
                  name: Text('名称'),
                  stats: Text('节点 / 策略组 / 规则'),
                  status: Text('状态'),
                ),
              ),
            ),
          ),
          const Hairline(),
          Expanded(
            child: visible.isEmpty
                ? Center(
                    child: EmptyHint(
                      icon: Icons.folder_open_outlined,
                      title: widget.search.text.trim().isEmpty
                          ? '暂无配置'
                          : '未找到匹配的配置',
                    ),
                  )
                : Focus(
                    focusNode: _tableFocus,
                    onKeyEvent: (_, event) =>
                        _handleKey(event, visible, selected),
                    child: Scrollbar(
                      controller: _scroll,
                      child: ListView.builder(
                        controller: _scroll,
                        itemCount: visible.length,
                        itemExtent: _rowHeight,
                        itemBuilder: (context, index) {
                          final profile = visible[index];
                          final info = widget.info[profile.fileName];
                          final summary = info?.summary;
                          final active = profile.fileName == widget.activeFile;
                          final switching =
                              profile.fileName == widget.switchingFile;
                          return DesktopTableRow(
                            key: ValueKey(profile.fileName),
                            selected: profile == selected,
                            onTap: () => _select(profile),
                            onDoubleTap: widget.onEdit == null
                                ? null
                                : () {
                                    _select(profile);
                                    widget.onEdit!(profile);
                                  },
                            onMenu: (point) => _contextMenu(profile, point),
                            child: _ProfileColumns(
                              name: Row(
                                children: [
                                  Icon(
                                    _originIcon(
                                      info?.origin ?? ProfileOrigin.local,
                                    ),
                                    size: 17,
                                    color: active
                                        ? colors.primary
                                        : colors.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 9),
                                  Expanded(
                                    child: Text(
                                      profile.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: active
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              stats: Text(
                                summary != null && summary.valid
                                    ? '${summary.proxies}  /  ${summary.groups}  /  ${summary.rules}'
                                    : '—',
                                style: monoStyle(context, size: 11),
                              ),
                              status:
                                  switching || active || summary?.valid == false
                                  ? Text(
                                      switching
                                          ? '切换中'
                                          : active
                                          ? widget.activeStatus
                                          : 'YAML 异常',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: summary?.valid == false
                                            ? colors.error
                                            : colors.primary,
                                      ),
                                    )
                                  : const SizedBox.shrink(),
                              action: PopupMenuButton<_ProfileAction>(
                                tooltip: '配置操作',
                                icon: const Icon(Icons.more_horiz, size: 18),
                                onSelected: (action) {
                                  _select(profile);
                                  _runAction(action, profile);
                                },
                                itemBuilder: (_) => _actions(profile),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
          ),
          if (split) ...[
            const Hairline(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Text('双击或 Enter 编辑 · F2 重命名', style: hintStyle(context)),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buttons(StoredProfile profile) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      OutlinedButton(
        onPressed: widget.onEdit == null ? null : () => widget.onEdit!(profile),
        child: const Text('编辑配置'),
      ),
      const SizedBox(width: 8),
      FilledButton(
        onPressed: _activate(profile),
        child: Text(
          profile.fileName == widget.activeFile ? '已选用' : _activateLabel,
        ),
      ),
    ],
  );

  Widget _inspector(BuildContext context, StoredProfile? profile) {
    final colors = Theme.of(context).colorScheme;
    final info = widget.info[profile?.fileName];
    final summary = info?.summary;
    final origin = info?.origin ?? ProfileOrigin.local;
    if (profile == null) {
      return const DesktopPanel(
        child: Center(
          child: EmptyHint(icon: Icons.description_outlined, title: '选择一份配置'),
        ),
      );
    }
    final modified = profile.modified.toLocal();
    final localizations = MaterialLocalizations.of(context);
    return DesktopPanel(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            '配置详情',
            style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
          ),
          const SizedBox(height: 17),
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(9),
                color: colors.primaryContainer,
              ),
              child: Icon(_originIcon(origin), size: 20, color: colors.primary),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            profile.name,
            style: display(20, weight: 650),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 6),
          Text(
            profile.fileName,
            style: mono(10.5, color: colors.onSurfaceVariant),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 17),
          _buttons(profile),
          const SizedBox(height: 16),
          const Hairline(),
          const SizedBox(height: 10),
          _property(context, '来源', _originLabel(origin)),
          _property(context, '模式', summary?.mode ?? '—'),
          _property(context, '修改日期', localizations.formatShortDate(modified)),
          _property(
            context,
            'YAML',
            summary == null
                ? '读取中'
                : summary.valid
                ? '可解析'
                : '解析失败',
          ),
          if (summary?.error case final error?) ...[
            const SizedBox(height: 8),
            SelectableText(
              error,
              style: TextStyle(color: colors.error, fontSize: 11),
            ),
          ],
        ],
      ),
    );
  }

  Widget _property(BuildContext context, String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 7),
    child: Row(
      children: [
        SizedBox(width: 70, child: Text(label, style: hintStyle(context))),
        Expanded(child: Text(value, style: const TextStyle(fontSize: 12.5))),
      ],
    ),
  );
}

class _ProfileColumns extends StatelessWidget {
  const _ProfileColumns({
    required this.name,
    required this.stats,
    required this.status,
    this.action,
  });

  final Widget name;
  final Widget stats;
  final Widget status;
  final Widget? action;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) => Padding(
      padding: const EdgeInsets.only(left: 16, right: 6),
      child: Row(
        children: [
          Expanded(child: name),
          if (bounds.maxWidth >= 470) SizedBox(width: 144, child: stats),
          SizedBox(width: 76, child: status),
          SizedBox(width: 35, child: action),
        ],
      ),
    ),
  );
}

IconData _originIcon(ProfileOrigin origin) => switch (origin) {
  ProfileOrigin.local => Icons.description_outlined,
  ProfileOrigin.imported => Icons.file_download_outlined,
  ProfileOrigin.subscription => Icons.rss_feed_rounded,
};

String _originLabel(ProfileOrigin origin) => switch (origin) {
  ProfileOrigin.local => '本地配置',
  ProfileOrigin.imported => '文件导入',
  ProfileOrigin.subscription => '订阅',
};
