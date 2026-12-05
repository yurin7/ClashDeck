import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'motion.dart';
import 'theme.dart';

const desktopCaptionHeight = 36.0;
const _buttonWidth = 44.0;
const _windowChannel = MethodChannel('dev.clashdeck/windows-window');

Future<void> closeDesktopWindow() => _windowChannel.invokeMethod<void>('close');

class DesktopWindowFrame extends StatelessWidget {
  const DesktopWindowFrame({super.key, this.child});

  final Widget? child;

  @override
  Widget build(BuildContext context) => Overlay.wrap(
    child: Column(
      children: [
        SizedBox(
          height: desktopCaptionHeight,
          child: Material(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            child: Row(
              children: [
                const SizedBox(width: 14),
                Image.asset(
                  'assets/icon/app_icon.png',
                  width: 19,
                  height: 19,
                  filterQuality: FilterQuality.low,
                ),
                const SizedBox(width: 8),
                Text('ClashDeck', style: display(13, weight: 680)),
                const Spacer(),
                const DesktopWindowCaption(),
              ],
            ),
          ),
        ),
        Expanded(child: child ?? const SizedBox.shrink()),
      ],
    ),
  );
}

class DesktopWindowCaption extends StatefulWidget {
  const DesktopWindowCaption({super.key});

  @override
  State<DesktopWindowCaption> createState() => _DesktopWindowCaptionState();
}

class _DesktopWindowCaptionState extends State<DesktopWindowCaption> {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    _windowChannel.setMethodCallHandler((call) async {
      if (mounted && call.method == 'maximized' && call.arguments is bool) {
        setState(() => _maximized = call.arguments as bool);
      }
    });
  }

  @override
  void dispose() {
    _windowChannel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _button(
          '最小化',
          Icons.remove,
          () => _windowChannel.invokeMethod<void>('minimize'),
        ),
        _button(
          _maximized ? '还原窗口' : '最大化',
          _maximized ? Icons.filter_none : Icons.crop_square,
          () => _windowChannel.invokeMethod<void>('toggleMaximize'),
        ),
        _button('关闭窗口', Icons.close, closeDesktopWindow, close: true),
      ],
    );
  }

  Widget _button(
    String tooltip,
    IconData icon,
    VoidCallback onPressed, {
    bool close = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final motion = Motion.of(context);
    final duration = motion.reduceMotion ? Duration.zero : motion.fast;
    return SizedBox(
      width: _buttonWidth,
      height: desktopCaptionHeight,
      child: IconButton(
        onPressed: onPressed,
        tooltip: tooltip,
        icon: Icon(icon, size: 15),
        style: ButtonStyle(
          padding: const WidgetStatePropertyAll(EdgeInsets.zero),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            return states.contains(WidgetState.hovered)
                ? Colors.white
                : colors.onSurfaceVariant;
          }),
          overlayColor: WidgetStateProperty.resolveWith((states) {
            final pressed = states.contains(WidgetState.pressed);
            if (states.contains(WidgetState.focused)) {
              return colors.primary.withValues(alpha: 0.23);
            }
            if (pressed || states.contains(WidgetState.hovered)) {
              return close
                  ? const Color(0xFFC42B3C)
                  : colors.onSurface.withValues(alpha: pressed ? 0.16 : 0.09);
            }
            return Colors.transparent;
          }),
          shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
          splashFactory: NoSplash.splashFactory,
          animationDuration: duration,
        ),
      ),
    );
  }
}
