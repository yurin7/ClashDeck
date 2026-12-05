import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../data/profile_store.dart';
import '../runtime/runtime_config.dart';
import '../runtime/runtime_controller.dart';
import '../runtime/windows_connections.dart';
import 'desktop_activity.dart';
import 'desktop_controls.dart';
import 'desktop_hover.dart';
import 'desktop_traffic.dart';
import 'dropdown.dart';
import 'theme.dart';
import 'widgets.dart';
import 'widgets/runtime_status.dart';

class DesktopOverview extends StatefulWidget {
  const DesktopOverview({
    super.key,
    required this.runtime,
    required this.active,
    required this.busy,
    required this.testing,
    required this.visible,
    required this.connections,
    required this.tunStack,
    required this.admin,
    required this.onTunStack,
    required this.onStart,
    required this.onOpenTools,
    required this.onOpenConnections,
    required this.onInspectProcess,
    required this.onOpenProfiles,
  });

  final RuntimeController runtime;
  final StoredProfile? active;
  final bool busy;
  final bool testing;
  final bool visible;
  final WindowsConnectionMonitor connections;
  final String? tunStack;
  final bool admin;
  final ValueChanged<String?> onTunStack;
  final VoidCallback onStart;
  final VoidCallback onOpenTools;
  final VoidCallback onOpenConnections;
  final ValueChanged<String> onInspectProcess;
  final VoidCallback onOpenProfiles;

  @override
  State<DesktopOverview> createState() => _DesktopOverviewState();
}

class _DesktopOverviewState extends State<DesktopOverview> {
  final _samples = <RuntimeTrafficSample>[];
  final _scroll = ScrollController();

  RuntimeController get _runtime => widget.runtime;

  @override
  void initState() {
    super.initState();
    _runtime.addListener(_onRuntimeChanged);
    _runtime.trafficNotifier.addListener(_onTrafficChanged);
  }

  @override
  void dispose() {
    _runtime.removeListener(_onRuntimeChanged);
    _runtime.trafficNotifier.removeListener(_onTrafficChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _onRuntimeChanged() {
    if (_runtime.phase != RuntimePhase.running || _runtime.isTemporaryConfig) {
      _samples.clear();
    }
    if (widget.visible) setState(() {});
  }

  void _onTrafficChanged() {
    if (_runtime.phase != RuntimePhase.running || _runtime.isTemporaryConfig) {
      return;
    }
    final sample = _runtime.trafficNotifier.value;
    if (sample == null) return;
    if (_samples.lastOrNull != sample) {
      if (_samples.lastOrNull?.at.isAfter(sample.at) ?? false) {
        _samples.clear();
      }
      final cutoff = sample.at.subtract(DesktopTrafficChart.historyLength);
      _samples.removeWhere((item) => item.at.isBefore(cutoff));
      _samples.add(sample);
    }
    if (widget.visible) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final phase = _runtime.phase;
    final running =
        phase == RuntimePhase.running && !_runtime.isTemporaryConfig;
    final locked =
        widget.busy ||
        widget.testing ||
        _runtime.isBusy ||
        _runtime.restarting ||
        _runtime.isTemporaryConfig;
    final needsAdmin = widget.tunStack != null && !widget.admin && !running;
    final active = widget.active;
    return Scrollbar(
      controller: _scroll,
      child: ListView(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(26, 23, 26, 26),
        children: [
          DesktopPageTitle(
            '网络概览',
            actions: [
              OutlinedButton.icon(
                onPressed: widget.onOpenTools,
                icon: const Icon(Icons.terminal_outlined, size: 17),
                label: const Text('诊断工具'),
              ),
            ],
          ),
          const SizedBox(height: 18),
          _NetworkHero(
            active: active,
            phase: phase,
            running: running,
            testing: widget.testing,
            needsAdmin: needsAdmin,
            onToggle: locked || active == null
                ? null
                : running
                ? _runtime.stop
                : widget.onStart,
            onOpenProfiles: widget.busy ? null : widget.onOpenProfiles,
          ),
          if (_runtime.lastError case final error?) ...[
            const SizedBox(height: 10),
            DesktopPanel(
              padding: const EdgeInsets.all(14),
              child: SelectableText(
                error,
                style: TextStyle(color: scheme.error, fontSize: 13),
              ),
            ),
          ],
          const SizedBox(height: 12),
          _RuntimeStrip(
            enabled: active != null && !locked && !running,
            tunStack: widget.tunStack,
            onTunStack: widget.onTunStack,
            port: _runtime.proxyPort,
            monitor: widget.connections,
            onOpenConnections: widget.onOpenConnections,
          ),
          const SizedBox(height: 16),
          LayoutBuilder(
            builder: (context, bounds) {
              final chart = DesktopTrafficChart(
                samples: List.of(_samples),
                running: running,
              );
              final activity = DesktopActivity(
                monitor: widget.connections,
                visible: widget.visible,
                onOpenConnections: widget.onOpenConnections,
                onInspectProcess: widget.onInspectProcess,
              );
              return bounds.maxWidth >= 760
                  ? Table(
                      columnWidths: {
                        0: const FlexColumnWidth(),
                        1: const FixedColumnWidth(14),
                        2: FixedColumnWidth(
                          (bounds.maxWidth * 0.30).clamp(260.0, 380.0),
                        ),
                      },
                      children: [
                        TableRow(
                          children: [
                            chart,
                            const SizedBox.shrink(),
                            TableCell(
                              verticalAlignment:
                                  TableCellVerticalAlignment.fill,
                              child: activity,
                            ),
                          ],
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [chart, const SizedBox(height: 14), activity],
                    );
            },
          ),
        ],
      ),
    );
  }
}

class _NetworkHero extends StatelessWidget {
  const _NetworkHero({
    required this.active,
    required this.phase,
    required this.running,
    required this.testing,
    required this.needsAdmin,
    required this.onToggle,
    required this.onOpenProfiles,
  });

  final StoredProfile? active;
  final RuntimePhase phase;
  final bool running;
  final bool testing;
  final bool needsAdmin;
  final VoidCallback? onToggle;
  final VoidCallback? onOpenProfiles;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final status = testing
        ? context.semantic.warn
        : running
        ? context.semantic.ok
        : runtimeStatusColor(context, phase);
    final label = testing
        ? '测速中'
        : switch (phase) {
            RuntimePhase.idle => '内核待机',
            RuntimePhase.starting => '启动中',
            RuntimePhase.running => '内核运行中',
            RuntimePhase.stopping => '停止中',
            RuntimePhase.error => '内核异常',
          };
    final title = testing
        ? '正在测速'
        : switch (phase) {
            RuntimePhase.running => '代理运行中',
            RuntimePhase.starting => '正在启动代理',
            RuntimePhase.stopping => '正在停止代理',
            RuntimePhase.error => '代理发生错误',
            RuntimePhase.idle => '代理未启动',
          };
    final buttonText = needsAdmin
        ? '以管理员身份启动'
        : running
        ? '停止内核'
        : '启动内核';
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.topRight,
          colors: [Color(0xFF211B36), Color(0xFF252146), Color(0xFF101525)],
          stops: [0, 0.57, 1],
        ),
        border: Border.all(color: const Color(0xFF42385D)),
        borderRadius: BorderRadius.circular(16),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: LayoutBuilder(
          builder: (context, bounds) => Stack(
            children: [
              Positioned(
                width: bounds.maxWidth * 0.59,
                right: 0,
                top: 0,
                bottom: 0,
                child: ExcludeSemantics(
                  child: IgnorePointer(
                    child: RepaintBoundary(
                      child: CustomPaint(painter: _NetworkOrbit(running)),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(25, 23, 20, 23),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: bounds.maxWidth < 550
                        ? bounds.maxWidth - 45
                        : bounds.maxWidth * 0.53,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          StatusDot(color: status, size: 7),
                          const SizedBox(width: 8),
                          Text(label, style: display(12, color: status)),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(title, style: display(36, weight: 700)),
                      const SizedBox(height: 9),
                      Text(
                        active == null
                            ? '导入或新建一份配置即可启动'
                            : '当前配置  /  ${active!.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 19),
                      Wrap(
                        spacing: 9,
                        runSpacing: 8,
                        children: [
                          DesktopHover(
                            borderRadius: BorderRadius.circular(7),
                            enabled: onToggle != null,
                            color: colors.onSurface,
                            intensity: 0.7,
                            lift: 1,
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(
                                minimumSize: const Size(0, 38),
                              ),
                              onPressed: onToggle,
                              icon: Icon(
                                needsAdmin
                                    ? Icons.admin_panel_settings_outlined
                                    : running
                                    ? Icons.stop_rounded
                                    : Icons.play_arrow_rounded,
                                size: 19,
                              ),
                              label: Text(buttonText),
                            ),
                          ),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(0, 38),
                              side: BorderSide(
                                color: colors.primary.withValues(alpha: 0.30),
                              ),
                            ),
                            onPressed: onOpenProfiles,
                            icon: const Icon(
                              Icons.swap_horiz_rounded,
                              size: 17,
                            ),
                            label: Text(active == null ? '打开配置库' : '切换配置'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RuntimeStrip extends StatelessWidget {
  const _RuntimeStrip({
    required this.enabled,
    required this.tunStack,
    required this.onTunStack,
    required this.port,
    required this.monitor,
    required this.onOpenConnections,
  });

  final bool enabled;
  final String? tunStack;
  final ValueChanged<String?> onTunStack;
  final int port;
  final WindowsConnectionMonitor monitor;
  final VoidCallback onOpenConnections;

  @override
  Widget build(BuildContext context) {
    final address = '127.0.0.1:$port';
    final colors = Theme.of(context).colorScheme;
    return DesktopPanel(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Wrap(
        spacing: 24,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('接管方式', style: hintStyle(context)),
              const SizedBox(width: 10),
              SizedBox(
                width: 150,
                child: AppDropdown<String?>(
                  compact: true,
                  expand: true,
                  value: tunStack,
                  enabled: enabled,
                  onChanged: onTunStack,
                  options: const [
                    DropdownOption(null, '本地代理端口'),
                    DropdownOption(
                      RuntimeConfig.defaultWindowsStack,
                      'TUN · Mixed',
                    ),
                    DropdownOption('system', 'TUN · System'),
                    DropdownOption('gvisor', 'TUN · gVisor'),
                  ],
                ),
              ),
            ],
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('本地代理', style: hintStyle(context)),
              const SizedBox(width: 10),
              Text(address, style: monoStyle(context, size: 12)),
              IconButton(
                tooltip: '复制本地代理地址',
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: address));
                  if (context.mounted) showToast(context, '已复制代理地址');
                },
                icon: const Icon(Icons.content_copy, size: 15),
              ),
            ],
          ),
          ListenableBuilder(
            listenable: monitor,
            builder: (context, _) => TextButton(
              onPressed: onOpenConnections,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('活动连接', style: hintStyle(context)),
                  const SizedBox(width: 10),
                  Text('${monitor.count ?? '—'}', style: mono(13, weight: 650)),
                  const SizedBox(width: 6),
                  Icon(Icons.chevron_right, size: 16, color: colors.primary),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _NetworkOrbit extends CustomPainter {
  const _NetworkOrbit(this.running);

  final bool running;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final center = Offset(size.width * 0.60, size.height * 0.52);
    final scale = math.min(size.width / 410, size.height / 205);
    final paint = Paint()..isAntiAlias = true;
    final field = Rect.fromCircle(center: center, radius: 220 * scale);
    canvas.drawRect(
      Offset.zero & size,
      paint
        ..shader = const RadialGradient(
          colors: [Color(0x533065D1), Color(0x435B36B8), Color(0x005B36B8)],
          stops: [0, 0.35, 1],
        ).createShader(field),
    );
    paint.shader = null;
    for (double x = 0; x < size.width; x += 14) {
      for (double y = 7; y < size.height; y += 14) {
        final point = Offset(x, y);
        final fade = (1 - (point - center).distance / (260 * scale)).clamp(
          0.0,
          1.0,
        );
        canvas.drawCircle(
          point,
          0.65,
          paint..color = const Color(0xFFB7A5F7).withValues(alpha: 0.22 * fade),
        );
      }
    }
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(scale);
    canvas.rotate(-0.30);
    paint
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final pulse = running ? const Color(0xFF64E6CF) : const Color(0xFFD2B7FF);
    for (final radius in [59.0, 86.0, 117.0, 147.0, 179.0]) {
      final orbit = Rect.fromCenter(
        center: Offset.zero,
        width: radius * 2,
        height: radius * 0.93,
      );
      canvas.drawOval(
        orbit,
        paint
          ..strokeWidth = 1
          ..color = const Color(0x528D7DDC),
      );
      final start = radius / 42 - 2.83;
      canvas.drawArc(
        orbit,
        start,
        0.52,
        false,
        paint
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 5
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4)
          ..color = pulse.withValues(alpha: 0.50),
      );
      canvas.drawArc(
        orbit,
        start,
        0.52,
        false,
        paint
          ..maskFilter = null
          ..strokeWidth = 1.4
          ..color = pulse.withValues(alpha: 0.70),
      );
    }
    canvas.restore();

    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(scale);
    final pad = Rect.fromCircle(center: Offset.zero, radius: 48);
    canvas.drawCircle(
      Offset.zero,
      48,
      paint
        ..style = PaintingStyle.fill
        ..shader = RadialGradient(
          colors: [
            running ? const Color(0xAA66FFDE) : const Color(0xB8B396FD),
            const Color(0x006A4AE7),
          ],
        ).createShader(pad),
    );
    final core = Path()
      ..moveTo(0, -29)
      ..lineTo(26, -14)
      ..lineTo(26, 14)
      ..lineTo(0, 29)
      ..lineTo(-26, 14)
      ..lineTo(-26, -14)
      ..close();
    final face = Rect.fromLTWH(-26, -29, 52, 58);
    canvas.drawPath(
      core,
      paint
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: running
              ? const [Color(0xFF9EFFED), Color(0xFF5C68CF), Color(0xFF45406D)]
              : const [Color(0xFFE5D7FE), Color(0xFF8A72F7), Color(0xFF3A335E)],
        ).createShader(face),
    );
    paint
      ..shader = null
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0xAAAA9DF4);
    canvas.drawPath(core, paint);
    canvas.drawPath(
      Path()
        ..moveTo(-26, -14)
        ..lineTo(0, 0)
        ..lineTo(26, -14)
        ..moveTo(0, 0)
        ..lineTo(0, 29),
      paint,
    );
    final nodes = [
      const Offset(-137, 50),
      const Offset(-105, -42),
      const Offset(76, -58),
      const Offset(148, 22),
      const Offset(106, 59),
    ];
    for (final point in nodes) {
      canvas.drawCircle(point, 7, paint..color = const Color(0x7BB1A0F5));
      canvas.drawCircle(
        point,
        2.5,
        paint
          ..style = PaintingStyle.fill
          ..color = running ? const Color(0xFFB4FFE9) : const Color(0xFFE3C5FF),
      );
      paint.style = PaintingStyle.stroke;
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _NetworkOrbit oldDelegate) =>
      oldDelegate.running != running;
}
