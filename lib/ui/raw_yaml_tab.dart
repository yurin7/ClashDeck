import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../state/editor_state.dart';
import 'widgets.dart';
import 'fields.dart';
import 'theme.dart';
import './widgets/edit_dialog.dart';

/// 只读 YAML 源码视图 + 整体替换编辑。
class RawYamlTab extends StatelessWidget {
  const RawYamlTab({
    super.key,
    required this.state,
    this.inline = false,
    this.searchFocus,
    this.onRegisterFlush,
  });

  final EditorState state;
  final bool inline;
  final FocusNode? searchFocus;
  final ValueChanged<VoidCallback?>? onRegisterFlush;

  Future<void> _editRaw(BuildContext context) async {
    final ctrl = TextEditingController(text: state.doc.text);
    final result = await showAppDialog<String>(
      context,
      width: dialogWidthOf(context),
      builder: (ctx) => EditDialog(
        title: '编辑 YAML 源码',
        confirmLabel: '应用',
        content: SizedBox(
          width: double.maxFinite,
          height: 420,
          child: AppTextField(
            controller: ctrl,
            expands: true,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: '整段配置…',
            ),
          ),
        ),
        onCancel: () => Navigator.pop(ctx),
        onConfirm: () => Navigator.pop(ctx, ctrl.text),
      ),
    );
    disposeAfterDialog(ctrl);
    if (result == null || result == state.doc.text) return;
    state.replaceText(result);
    if (!context.mounted) return;
    if (!state.isValidYaml) {
      showToast(context, 'YAML 解析失败：${state.doc.error?.message ?? '未知错误'}');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (inline) {
      return _InlineYamlEditor(
        state: state,
        searchFocus: searchFocus,
        onRegisterFlush: onRegisterFlush,
      );
    }

    final scheme = Theme.of(context).colorScheme;
    final lines = state.doc.text.split('\n');
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 8, 4),
          child: Row(
            children: [
              Icon(Icons.code, size: 18, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${lines.length} 行 · 注释与未知字段都会原样保留',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: scheme.outline),
                ),
              ),
              TextButton.icon(
                onPressed: () => _editRaw(context),
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('编辑'),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SelectableText(
                state.doc.text,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _InlineYamlEditor extends StatefulWidget {
  const _InlineYamlEditor({
    required this.state,
    required this.searchFocus,
    this.onRegisterFlush,
  });

  final EditorState state;
  final FocusNode? searchFocus;
  final ValueChanged<VoidCallback?>? onRegisterFlush;

  @override
  State<_InlineYamlEditor> createState() => _InlineYamlEditorState();
}

class _InlineYamlEditorState extends State<_InlineYamlEditor> {
  late final _controller = TextEditingController(text: widget.state.doc.text);
  final _search = TextEditingController();
  final _editorFocus = FocusNode();
  String? _searchStatus;
  Timer? _debounce;
  String? _pendingText;

  @override
  void initState() {
    super.initState();
    _editorFocus.addListener(_onFocusChange);
    widget.onRegisterFlush?.call(_flushEdit);
  }

  void _onFocusChange() {
    if (!_editorFocus.hasFocus) _flushEdit();
  }

  void _scheduleEdit(String text) {
    _pendingText = text;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), _flushEdit);
  }

  void _flushEdit() {
    _debounce?.cancel();
    _debounce = null;
    final pending = _pendingText;
    _pendingText = null;
    if (pending == null || widget.state.isDisposed) return;
    if (pending != widget.state.doc.text) {
      widget.state.replaceText(pending);
    }
  }

  @override
  void didUpdateWidget(covariant _InlineYamlEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onRegisterFlush != oldWidget.onRegisterFlush) {
      oldWidget.onRegisterFlush?.call(null);
      widget.onRegisterFlush?.call(_flushEdit);
    }
    final text = widget.state.doc.text;
    // 待提交的本地防抖输入还没落到 state 前，不要用旧文本把光标/输入盖掉。
    if (_pendingText != null || _controller.text == text) return;
    final offset = _controller.selection.extentOffset.clamp(0, text.length);
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: offset),
    );
  }

  @override
  void dispose() {
    widget.onRegisterFlush?.call(null);
    _debounce?.cancel();
    _debounce = null;
    _editorFocus.removeListener(_onFocusChange);
    final pending = _pendingText;
    _pendingText = null;
    final state = widget.state;
    if (pending != null && !state.isDisposed && pending != state.doc.text) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!state.isDisposed && pending != state.doc.text) {
          state.replaceText(pending);
        }
      });
    }
    _controller.dispose();
    _search.dispose();
    _editorFocus.dispose();
    super.dispose();
  }

  void _findNext() {
    final query = _search.text;
    if (query.isEmpty) return;
    final text = _controller.text;
    final matches = RegExp(
      RegExp.escape(query),
      caseSensitive: false,
    ).allMatches(text).toList(growable: false);
    if (matches.isEmpty) {
      setState(() => _searchStatus = '无匹配');
      return;
    }
    final after = _controller.selection.end.clamp(0, text.length);
    final next = matches.indexWhere((match) => match.start >= after);
    final index = next == -1 ? 0 : next;
    final match = matches[index];
    _controller.selection = TextSelection(
      baseOffset: match.start,
      extentOffset: match.end,
    );
    _editorFocus.requestFocus();
    setState(() => _searchStatus = '${index + 1} / ${matches.length}');
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.f3): _findNext},
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              border: Border.all(color: colors.outlineVariant),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 11, 14, 10),
                  child: Row(
                    children: [
                      Flexible(
                        child: SizedBox(
                          width: 270,
                          child: AppTextField(
                            controller: _search,
                            focusNode: widget.searchFocus,
                            hint: '在 YAML 中查找',
                            prefixIcon: const Icon(Icons.search, size: 17),
                            onSubmitted: (_) => _findNext(),
                            onChanged: (_) =>
                                setState(() => _searchStatus = null),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '查找下一个（F3）',
                        onPressed: _search.text.isEmpty ? null : _findNext,
                        icon: const Icon(Icons.arrow_downward, size: 16),
                      ),
                      if (_searchStatus case final status?)
                        Text(status, style: hintStyle(context)),
                      const Spacer(),
                      Text(
                        '${'\n'.allMatches(_controller.text).length + 1} 行',
                        style: mono(11, color: colors.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const Hairline(),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: AppTextField(
                      controller: _controller,
                      focusNode: _editorFocus,
                      expands: true,
                      keyboardType: TextInputType.multiline,
                      textAlignVertical: TextAlignVertical.top,
                      autocorrect: false,
                      enableSuggestions: false,
                      style: mono(13, color: colors.onSurface),
                      onChanged: (text) {
                        _searchStatus = null;
                        _scheduleEdit(text);
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
