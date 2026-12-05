import 'package:material_ui/material_ui.dart';

import 'theme.dart';
import 'widgets/app_ink.dart';

class DesktopPageTitle extends StatelessWidget {
  const DesktopPageTitle(this.title, {super.key, this.actions = const []});

  final String title;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Semantics(
          header: true,
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: display(26, weight: 680),
          ),
        ),
      ),
      if (actions.isNotEmpty) const SizedBox(width: 12),
      ...actions,
    ],
  );
}

class DesktopPanel extends StatelessWidget {
  const DesktopPanel({
    super.key,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.borderColor,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: borderColor ?? colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(padding: padding, child: child),
    );
  }
}

class DesktopTableRow extends StatelessWidget {
  const DesktopTableRow({
    super.key,
    required this.child,
    required this.selected,
    required this.onTap,
    this.onDoubleTap,
    this.onMenu,
  });

  final Widget child;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onDoubleTap;
  final ValueChanged<Offset>? onMenu;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      child: Material(
        color: selected ? colors.primaryContainer : Colors.transparent,
        child: AppInkWell(
          borderRadius: BorderRadius.zero,
          pressScale: false,
          onTap: onTap,
          onDoubleTap: onDoubleTap,
          onSecondaryTapDown: onMenu == null
              ? null
              : (details) => onMenu!(details.globalPosition),
          hoverColor: colors.primary.withValues(alpha: 0.07),
          focusColor: colors.primary.withValues(alpha: 0.10),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: selected ? colors.primary : Colors.transparent,
                  width: 2,
                ),
                bottom: BorderSide(color: colors.outlineVariant),
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

Future<T?> showDesktopContextMenu<T>(
  BuildContext context,
  Offset point,
  List<PopupMenuEntry<T>> items,
) {
  final box =
      Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
  return showMenu<T>(
    context: context,
    position: RelativeRect.fromSize(
      box.globalToLocal(point) & Size.zero,
      box.size,
    ),
    items: items,
  );
}
