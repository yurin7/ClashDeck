import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/update/update_check.dart';
import '../data/app_prefs.dart';
import '../runtime/runtime_controller.dart';
import '../runtime/speed_test.dart';
import 'desktop_controls.dart';
import 'fields.dart';
import 'theme.dart';
import 'widgets.dart';

class DesktopTools extends StatefulWidget {
  const DesktopTools({
    super.key,
    required this.runtime,
    required this.prefs,
    required this.visible,
    required this.profileName,
    required this.nodes,
    required this.appVersion,
    required this.searchFocus,
    required this.onTesting,
    required this.canTest,
  });

  final RuntimeController runtime;
  final AppPrefs prefs;
  final bool visible;
  final String? profileName;
  final List<String> nodes;
  final String appVersion;
  final FocusNode searchFocus;
  final ValueChanged<bool> onTesting;
  final bool canTest;

  @override
  State<DesktopTools> createState() => _DesktopToolsState();
}

class _DesktopToolsState extends State<DesktopTools> {
  final _scroll = ScrollController();
  final _logScroll = ScrollController();
  final _logSearch = TextEditingController();
  late final TextEditingController _url;
  late SpeedSource _source;
  String? _node;
  List<String> _logs = const [];
  bool _follow = true;
  bool _checking = false;
  UpdateCheckResult? _update;
  SpeedTestCancelToken? _cancel;
  SpeedTestStage _stage = SpeedTestStage.idle;
  SpeedTestProgress? _progress;
  SpeedTestResult? _result;

  @override
  void initState() {
    super.initState();
    _node = widget.nodes.firstOrNull;
    _source = SpeedSource.values.firstWhere(
      (source) => source.name == widget.prefs.speedTestSourceName,
      orElse: () => SpeedSource.fast,
    );
    _url = TextEditingController(text: widget.prefs.speedTestCustomUrl);
    widget.runtime.addListener(_onRuntimeChanged);
    if (widget.visible) _refreshLogs();
  }

  @override
  void didUpdateWidget(covariant DesktopTools oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.nodes.contains(_node)) _node = widget.nodes.firstOrNull;
    if (oldWidget.profileName != widget.profileName ||
        !listEquals(oldWidget.nodes, widget.nodes)) {
      _result = null;
    }
    if (widget.visible && !oldWidget.visible) _refreshLogs();
  }

  @override
  void dispose() {
    widget.runtime.removeListener(_onRuntimeChanged);
    _cancel?.cancel();
    _scroll.dispose();
    _logScroll.dispose();
    _logSearch.dispose();
    _url.dispose();
    super.dispose();
  }

  void _onRuntimeChanged() {
    if (widget.visible && _follow) _refreshLogs();
  }

  Future<void> _refreshLogs() async {
    final logs = await widget.runtime.loadLogs();
    if (!mounted || listEquals(_logs, logs)) return;
    final atEnd =
        !_logScroll.hasClients || _logScroll.position.extentAfter < 32;
    setState(() => _logs = logs);
    if (atEnd && _logSearch.text.isEmpty) {
      _scrollToLastLog();
    }
  }

  void _scrollToLastLog() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && _logScroll.hasClients) {
      _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
    }
  });

  Future<void> _test() async {
    final node = _node;
    final choice = SpeedSourceChoice(_source, _url.text);
    if (node == null ||
        choice.url == null ||
        _cancel != null ||
        !widget.canTest) {
      return;
    }
    final cancel = SpeedTestCancelToken();
    setState(() {
      _cancel = cancel;
      _result = null;
      _progress = null;
      _stage = SpeedTestStage.starting;
    });
    widget.onTesting(true);
    SpeedTestResult result;
    try {
      result = await widget.runtime.runSpeedTest(
        node,
        source: choice,
        cancelToken: cancel,
        onProgress: (progress) {
          if (mounted) setState(() => _progress = progress);
        },
        onStage: (stage) {
          if (mounted) setState(() => _stage = stage);
        },
      );
    } catch (error) {
      result = SpeedTestResult.failed(describeSpeedTestError(error));
    }
    if (!mounted) return;
    setState(() {
      _cancel = null;
      _stage = SpeedTestStage.idle;
      _result = result;
    });
    widget.onTesting(false);
  }

  Future<void> _checkVersion() async {
    if (_checking || widget.appVersion.isEmpty) return;
    setState(() => _checking = true);
    final result = await checkForUpdate(currentVersion: widget.appVersion);
    if (!mounted) return;
    setState(() {
      _update = result;
      _checking = false;
    });
  }

  Future<void> _openLink(String url) async {
    try {
      if (await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } catch (_) {
      // The shell may be unavailable.
    }
    if (mounted) showToast(context, '无法打开浏览器');
  }

  @override
  Widget build(BuildContext context) => Scrollbar(
    controller: _scroll,
    child: ListView(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(26, 23, 26, 24),
      children: [
        DesktopPageTitle(
          '诊断与测速',
          actions: [
            OutlinedButton.icon(
              onPressed: () => _openLink(clashDeckProjectUrl),
              icon: const Icon(Icons.open_in_new, size: 15),
              label: const Text('项目主页'),
            ),
          ],
        ),
        const SizedBox(height: 18),
        ListenableBuilder(
          listenable: widget.runtime,
          builder: (context, _) => _runtimeStatus(context),
        ),
        const SizedBox(height: 14),
        LayoutBuilder(
          builder: (context, bounds) {
            final diagnostics = Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 14,
              children: [_speedPanel(context), _versionPanel(context)],
            );
            return bounds.maxWidth >= 650
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 14,
                    children: [
                      Expanded(
                        child: _logPanel(bounds.maxWidth < 780 ? 218 : 346),
                      ),
                      SizedBox(
                        width: (bounds.maxWidth * 0.34).clamp(260.0, 326.0),
                        child: diagnostics,
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 14,
                    children: [_logPanel(223), diagnostics],
                  );
          },
        ),
      ],
    ),
  );

  Widget _runtimeStatus(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final runtime = widget.runtime;
    final elapsed = runtime.startedAt == null
        ? '—'
        : DateTime.now()
              .difference(runtime.startedAt!)
              .toString()
              .split('.')
              .first;
    return DesktopPanel(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Wrap(
        spacing: 22,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('内核进程', style: hintStyle(context)),
          Text(
            'PID ${runtime.pid ?? '—'}',
            style: mono(12, color: colors.onSurface),
          ),
          Text('运行时长  $elapsed', style: mono(12, color: colors.onSurface)),
          if (runtime.workDir case final directory?)
            SelectableText(
              directory,
              style: mono(11, color: colors.onSurfaceVariant),
            ),
        ],
      ),
    );
  }

  Widget _logPanel(double height) {
    final colors = Theme.of(context).colorScheme;
    final keyword = _logSearch.text.trim().toLowerCase();
    final lines = keyword.isEmpty
        ? _logs
        : _logs.where((line) => line.toLowerCase().contains(keyword)).toList();
    return DesktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 9, 8, 8),
            child: Row(
              children: [
                Expanded(child: Text('内核日志', style: display(17, weight: 650))),
                IconButton(
                  tooltip: _follow ? '暂停更新' : '继续更新',
                  onPressed: () {
                    setState(() => _follow = !_follow);
                    if (_follow) {
                      _refreshLogs();
                      _scrollToLastLog();
                    }
                  },
                  icon: Icon(
                    _follow ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 18,
                  ),
                ),
                IconButton(
                  tooltip: '刷新日志',
                  onPressed: _refreshLogs,
                  icon: const Icon(Icons.refresh, size: 17),
                ),
                IconButton(
                  tooltip: '复制显示的日志',
                  onPressed: lines.isEmpty
                      ? null
                      : () async {
                          await Clipboard.setData(
                            ClipboardData(text: lines.join('\n')),
                          );
                          if (mounted) showToast(context, '已复制日志');
                        },
                  icon: const Icon(Icons.content_copy, size: 16),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: AppTextField(
              controller: _logSearch,
              focusNode: widget.searchFocus,
              hint: '筛选日志',
              prefixIcon: const Icon(Icons.search, size: 17),
              onChanged: (_) => setState(() {}),
            ),
          ),
          const Hairline(),
          SizedBox(
            height: height,
            child: ColoredBox(
              color: colors.surfaceContainerLowest,
              child: lines.isEmpty
                  ? Center(
                      child: Text(
                        keyword.isEmpty ? '暂无内核日志' : '没有匹配的日志',
                        style: hintStyle(context),
                      ),
                    )
                  : Scrollbar(
                      controller: _logScroll,
                      child: SingleChildScrollView(
                        controller: _logScroll,
                        padding: const EdgeInsets.all(14),
                        child: SelectableText(
                          lines.join('\n'),
                          style: mono(11, color: colors.onSurfaceVariant),
                        ),
                      ),
                    ),
            ),
          ),
          const Hairline(),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 7, 14, 8),
            child: Text(
              _follow ? '${lines.length} 行' : '${lines.length} 行 · 已暂停更新',
              style: hintStyle(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _speedPanel(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final choice = SpeedSourceChoice(_source, _url.text);
    final running = _cancel != null;
    final result = _result;
    final progress = _progress;
    return DesktopPanel(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Text('节点测速', style: display(17, weight: 650)),
          if (widget.nodes.isEmpty)
            Text('当前配置还没有可测速的节点。', style: hintStyle(context))
          else ...[
            DropdownMenu<String>(
              key: ValueKey(widget.profileName),
              label: const Text('节点'),
              initialSelection: _node,
              enableFilter: true,
              requestFocusOnTap: true,
              enabled: !running,
              menuHeight: 290,
              expandedInsets: EdgeInsets.zero,
              dropdownMenuEntries: [
                for (final node in widget.nodes)
                  DropdownMenuEntry(value: node, label: node),
              ],
              onSelected: (node) => setState(() {
                _node = node;
                _result = null;
              }),
            ),
            DropdownMenu<SpeedSource>(
              label: const Text('下载来源'),
              initialSelection: _source,
              requestFocusOnTap: false,
              enabled: !running,
              expandedInsets: EdgeInsets.zero,
              dropdownMenuEntries: [
                for (final source in SpeedSource.values)
                  DropdownMenuEntry(
                    value: source,
                    label: SpeedSourceChoice(source).label,
                  ),
              ],
              onSelected: (source) {
                if (source == null) return;
                setState(() {
                  _source = source;
                  _result = null;
                });
                widget.prefs.setSpeedTestSourceName(source.name);
              },
            ),
            if (_source == SpeedSource.custom)
              AppTextField(
                controller: _url,
                hint: 'https://…',
                error: _url.text.isNotEmpty && choice.url == null
                    ? '请输入有效的 HTTP 或 HTTPS 地址'
                    : null,
                enabled: !running,
                onChanged: (value) {
                  setState(() => _result = null);
                  widget.prefs.setSpeedTestCustomUrl(value.trim());
                },
              ),
            if (running) ...[
              const LinearProgressIndicator(minHeight: 2),
              Text(switch (_stage) {
                SpeedTestStage.idle || SpeedTestStage.starting => '正在准备测速内核…',
                SpeedTestStage.waiting => '等待内核就绪…',
                SpeedTestStage.restoring => '正在恢复连接…',
                SpeedTestStage.downloading =>
                  progress == null
                      ? '正在下载…'
                      : '${progress.megabytesPerSecond.toStringAsFixed(1)} MB/s',
              }, style: hintStyle(context)),
              OutlinedButton(
                onPressed: _cancel?.cancel,
                child: const Text('取消测速'),
              ),
            ] else
              FilledButton.icon(
                onPressed: widget.canTest && _node != null && choice.url != null
                    ? _test
                    : null,
                icon: const Icon(Icons.speed_outlined, size: 17),
                label: const Text('开始测速'),
              ),
            if (result != null)
              Text(
                result.ok
                    ? result.summary
                    : result.cancelled
                    ? '测速已取消'
                    : result.failure ?? '测速失败',
                style: TextStyle(
                  color: result.ok
                      ? context.semantic.ok
                      : result.cancelled
                      ? colors.onSurfaceVariant
                      : colors.error,
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _versionPanel(BuildContext context) {
    final update = _update;
    return DesktopPanel(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Row(
            children: [
              Expanded(child: Text('应用版本', style: display(15, weight: 650))),
              Text(
                widget.appVersion.isEmpty ? '—' : 'v${widget.appVersion}',
                style: monoStyle(context, size: 11),
              ),
            ],
          ),
          if (update != null)
            Text(switch (update) {
              UpdateAvailable(:final info) => '可查看 ${info.version} 的发布内容',
              UpToDate() => '已是最新版本',
              UpdateFailed(:final failure) => failure.message,
            }, style: hintStyle(context)),
          OutlinedButton(
            onPressed: _checking || widget.appVersion.isEmpty
                ? null
                : update is UpdateAvailable
                ? () => _openLink(update.info.url)
                : _checkVersion,
            child: Text(
              _checking
                  ? '检查中…'
                  : update is UpdateAvailable
                  ? '打开发布页'
                  : '检查更新',
            ),
          ),
        ],
      ),
    );
  }
}
