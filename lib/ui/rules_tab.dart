import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';

import '../core/edit/config_ops.dart';
import '../core/edit/import_plan.dart';
import '../core/edit/import_rules.dart';
import '../core/edit/online_import.dart';
import '../core/edit/rule_labels.dart';
import '../core/edit/rule_layout.dart';
import '../core/edit/rule_presets.dart';
import '../core/edit/rule_targets.dart';
import '../core/model/profile.dart';
import '../core/model/rule_zone.dart';
import '../core/model/rule_types.dart';
import '../core/net/fetch_text.dart';
import '../data/rule_cache.dart';
import '../data/app_prefs.dart';
import '../core/yaml/yaml_doc.dart';
import '../runtime/runtime_controller.dart';
import '../state/editor_state.dart';
import 'widgets/target_selector_field.dart';
import 'rule_edit_dialog.dart';
import 'dropdown.dart';
import 'fields.dart';
import 'rules/geo_import_sheet.dart';
import 'rules/online_import_sheet.dart';
import 'rules/rule_detail_dialog.dart';
import 'rules/rule_row_card.dart';
import 'theme.dart';
import 'widgets.dart';
import './widgets/app_ink.dart';
import './widgets/edit_dialog.dart';
import './widgets/delete_confirm.dart';
import './widgets/busy_dialog.dart';

class RulesTab extends StatefulWidget {
  const RulesTab({
    super.key,
    required this.state,
    this.runtime,
    this.searchFocus,
  });

  final RuntimeController? runtime;

  final EditorState state;
  final FocusNode? searchFocus;

  @override
  State<RulesTab> createState() => _RulesTabState();
}

class _RulesTabState extends State<RulesTab> {
  EditorState get s => widget.state;
  String _query = '';

  /// 在线规则集的自动更新设置（默认开、24 小时）。
  bool _autoUpdate = true;
  int _intervalHours = 24;
  bool _autoChecked = false;

  /// 正在批量刷新缓存：期间禁用按钮，避免并发打同一批 URL。
  bool _refreshing = false;

  /// 每个规则集最近一次缓存时间，用来在行里显示「缓存于 …」。
  final Map<String, DateTime?> _cacheTimes = <String, DateTime?>{};

  /// 这次会话里刷新失败的规则集，行尾标「更新失败」。
  final Set<String> _failedProviders = <String>{};

  /// 当前左滑露出「删除」的规则 index。
  int? _swipedRule;

  bool _localOpen = true;
  bool _onlineOpen = true;
  bool _terminalOpen = true;
  bool _geoOpen = true;

  @override
  void initState() {
    super.initState();
    unawaited(_loadRulePrefs());
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  String _formatCacheTime(DateTime at) {
    final local = at.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.month}/${local.day} ${two(local.hour)}:${two(local.minute)}';
  }

  void _fail() {
    final msg = s.lastError;
    if (msg == null) return;
    showToast(context, msg);
  }

  /// GEO 面板：勾选或手输 code，批量写 `GEOSITE,<code>,DEFAULT` 到 GEO 区。
  ///
  /// 目标组统一 DEFAULT；插入位置由 `insertRuleLines` 决定（GEO 区末尾，
  /// 也就是 MATCH 之前），已存在的 code 会跳过，所以反复点「添加」是幂等的。
  Future<void> _openGeoImport() async {
    final existing = <String>{
      for (final rule in s.profile.rules)
        if (rule.type == 'GEOSITE') rule.payload,
    };
    final codes = await showGeoImportSheet(context, existingCodes: existing);
    if (codes == null || codes.isEmpty || !mounted) return;
    final target = _resolveTarget(kDefaultGroupName);
    final plan = planGeositeRules(
      codes: codes,
      existingCodes: existing,
      target: target,
    );
    if (plan.rules.isEmpty) {
      _toast(
        plan.invalid.isEmpty
            ? '这些 GEO 词库都已经在配置里了'
            : '这些 code 不合法：${plan.invalid.join('、')}',
      );
      return;
    }
    final RuleImportOutcome outcome;
    try {
      final base = ConfigOps.ensureDefaultGroup(s.doc);
      outcome = insertRuleLines(base, plan.rules, createMissingGroups: false);
    } on ConfigEditException catch (e) {
      _toast(e.message);
      return;
    }
    if (!s.apply((_) => outcome.doc)) {
      _fail();
      return;
    }
    final skipped = plan.skipped.length + outcome.rulesSkipped;
    _toast(
      '已添加 ${outcome.rulesAdded} 条 GEOSITE'
      '${skipped > 0 ? '，跳过 $skipped 条已存在' : ''}（目标 $target）',
    );
  }

  Future<void> _editRule({RuleEntry? initial, int? index}) async {
    final targets = ruleTargetsFor(s.profile, preferred: initial?.target);
    final draft = await showRuleEditDialog(
      context,
      initialType: initial?.type,
      initialPayload: initial?.payload,
      initialTarget: initial?.target,
      initialNoResolve: initial?.noResolve ?? false,
      targets: targets.primary,
      otherBuiltins: targets.otherBuiltins,
      isNew: initial == null || index == null,
      // 删除只在编辑已有规则时出现；和左滑删除共用同一个确认实现。
      onDelete: index == null ? null : () => _confirmDeleteRule(index),
    );
    if (draft == null || !mounted) return; // 取消 / 校验没过
    final parts = <String>[
      draft.type,
      if (!kTerminalRuleTypes.contains(draft.type)) draft.payload,
      draft.target,
      if (draft.noResolve) 'no-resolve',
      ...?initial?.options.where((o) => o != 'no-resolve'),
    ];
    final rule = parts.where((p) => p.isNotEmpty).join(',');
    // 新规则按分区插到所属区块的第一位（本地精确 / 在线 / 兜底）；
    // 顺带保证 MATCH 永远在最后一条。编辑既有规则时原地改。
    final ok = index == null
        ? s.addRule(rule)
        : s.apply((d) => ConfigOps.updateRule(d, index, rule));
    if (!ok) _fail();
  }

  /// 行尾「⋮ → 删除」的入口。
  Future<void> _confirmDelete(RuleEntry rule) async {
    await _confirmDeleteRule(rule.index);
  }

  /// 删除一条规则前的二次确认。规则行左滑与编辑弹窗里的删除共用它。
  Future<bool> _confirmDeleteRule(int index) async {
    if (!mounted) return false;
    final confirmed = await confirmDelete(
      context,
      title: '删除这条规则？',
      message: '这条规则会从当前配置里移除，删掉后只能重新添加。',
    );
    if (!confirmed || !mounted) return false;
    if (!s.deleteRule(index)) {
      _fail();
      return false;
    }
    return true;
  }

  /// 把一条规则改挂到别的策略组：只替换目标，其余 token 原样保留。
  Future<void> _moveRuleToGroup(RuleEntry rule) async {
    final targets = ruleTargetsFor(s.profile, preferred: rule.target).primary;
    final picked = await showTargetPickerSheet(
      context,
      title: '改挂到组',
      subtitle: rule.raw,
      options: targets,
      current: rule.target,
    );
    if (picked == null || picked == rule.target || !mounted) return;
    final updated = _ruleString(rule, target: picked);
    if (!s.apply((doc) => ConfigOps.updateRule(doc, rule.index, updated))) {
      _fail();
    }
  }

  /// 用规则原有 token 重新拼出规则行，只替换目标组。
  String _ruleString(RuleEntry rule, {String? target}) {
    final parts = <String>[
      rule.type,
      if (!rule.isTerminal) rule.payload,
      target ?? rule.target,
      if (rule.noResolve) 'no-resolve',
      ...rule.options.where((option) => option != 'no-resolve'),
    ];
    return parts.where((part) => part.isNotEmpty).join(',');
  }

  /// 在线面板：勾选整包规则集，或填一个自定义地址；目标一律 DEFAULT。
  Future<void> _openOnlineImport() async {
    final existing = _onlinePresets().map((preset) => preset.id).toSet();
    final request = await showOnlineImportSheet(context, existingIds: existing);
    if (request == null || !mounted) return;
    switch (request) {
      case OnlinePresetRequest():
        await _applyOnlinePresets(request.presets);
      case OnlineCustomUrlRequest():
        await _importRuleProviderFromUrl(
          request.url,
          groupName: kDefaultGroupName,
        );
    }
  }

  /// 拉取勾选的规则集 → 预览 → 写入 provider + `RULE-SET,<id>,DEFAULT`。
  ///
  /// [only] 非空表示只重试这些失败项。
  Future<void> _applyOnlinePresets(
    List<RulePreset> presets, {
    List<RulePreset> only = const <RulePreset>[],
  }) async {
    final wanted = only.isEmpty ? presets : only;
    if (wanted.isEmpty) return;
    _cancelled = false;
    _fetchDone = 0;
    _fetchTotal = wanted.length;
    _progress.value = '';
    final fetched = await _withBusy(
      '正在拉取 ${wanted.length} 个规则集…',
      () => _runWithConcurrency([
        for (final preset in wanted) () => _fetchPreset(preset),
      ]),
      progress: _progress,
      cancellable: true,
    );
    if (_cancelled) {
      _toast('已取消导入');
      return;
    }
    // 拉到就落本地缓存：内核自己拉 provider 在部分网络下会 EOF，
    // 所以规则集一律走 file provider，运行时不再依赖出网。
    final cache = await RuleCache.open();
    final target = _resolveTarget(kDefaultGroupName);
    final preview = await planOnlineImport(
      s.doc,
      fetched,
      target: target,
      cachedBody: cache.read,
    );
    if (!await _confirmPlan(preview.plan)) {
      _toast('已取消导入');
      return;
    }
    for (final item in preview.toApply) {
      final body = item.body;
      if (body == null) continue;
      await cache.write(
        item.preset.id,
        item.text == null
            ? ruleCacheBody(body.entries, body.behavior)
            : ruleCacheBodyFromRaw(item.text!, body.behavior),
        sourceUrl: item.preset.url,
      );
    }
    final result = applyOnlineImport(
      s.doc,
      preview,
      target: target,
      cachePathFor: cache.pathFor,
    );
    final failed = <String>[
      for (final item in fetched)
        if (item.body == null) '${item.preset.label}（${item.error ?? '解析失败'}）',
      ...result.failed,
    ];
    final failedPresets = <RulePreset>[
      for (final item in fetched)
        if (item.body == null) item.preset,
      ...result.failedPresets,
    ];
    if (result.isEmpty) {
      _toast(
        '一个都没导入成功：${failed.isEmpty ? '未知原因' : failed.first}',
        action: failedPresets.isEmpty
            ? null
            : SnackBarAction(
                label: '重试失败项',
                onPressed: () =>
                    _applyOnlinePresets(wanted, only: failedPresets),
              ),
      );
      return;
    }
    if (!s.apply((_) => result.doc)) {
      _fail();
      return;
    }
    await _refreshCacheTimes();
    final parts = <String>[
      '${result.applied.length} 个规则集',
      if (result.providersUpdated > 0) '更新 ${result.providersUpdated} 个同名规则集',
      if (result.groupsMade > 0) '新建 ${result.groupsMade} 个节点组',
      if (result.rulesRetargeted > 0) '改写 ${result.rulesRetargeted} 条目标',
      if (preview.skippedIds.isNotEmpty)
        '跳过 ${preview.skippedIds.length} 个内容相同的规则集',
    ];
    final failedHint = failed.isEmpty
        ? ''
        : '，失败 ${failed.length} 项（${failed.first}）';
    final hintsHint = result.hints.isEmpty ? '' : '；${result.hints.first}';
    _toast(
      '成功 ${result.applied.length} 项：${parts.join(' + ')}$failedHint$hintsHint',
      action: failedPresets.isEmpty
          ? null
          : SnackBarAction(
              label: '重试失败项',
              onPressed: () => _applyOnlinePresets(wanted, only: failedPresets),
            ),
    );
  }

  /// 从规则集地址导入：拉下来 → 猜 behavior → 写 provider + RULE-SET。
  ///
  /// [groupName] 为空时目标组就用规则集自己的名字（direct.txt → direct），
  /// 同名组不存在会新建，存在就直接附加进去。
  Future<void> _importRuleProviderFromUrl(
    String url, {
    String groupName = '',
  }) async {
    String body;
    try {
      body = await _withBusy('正在拉取规则集…', () => fetchText(url));
    } on ConfigEditException catch (e) {
      _toast(e.message);
      return;
    }
    final parsed = parseRuleProviderBody(body, url: url);
    if (parsed == null) {
      _toast('这个地址里没有可识别的规则集（既不是 payload 列表，也不是一行一条的文本）');
      return;
    }

    final name = parsed.name ?? 'rules';
    final target = groupName.isEmpty ? name : groupName;

    final RuleImportOutcome outcome;
    try {
      outcome = importRuleProvider(
        s.doc,
        body: parsed,
        name: name,
        target: target,
        url: url,
      );
    } on ConfigEditException catch (e) {
      _toast(e.message);
      return;
    }
    if (!s.apply((_) => outcome.doc)) {
      _fail();
      return;
    }
    _toast(
      '已导入「$name」：${parsed.count} 条 ${parsed.behavior} 规则，'
      '目标 $target（${outcome.summary}）',
    );
  }

  /// 导入预览确认；返回 true 才继续写入。
  Future<bool> _confirmPlan(ImportPlan plan) async {
    if (plan.isEmpty && plan.similarLines.isEmpty) return true;
    final ok = await showAppDialog<bool>(
      context,
      width: dialogWidthOf(context),
      builder: (ctx) => EditDialog(
        title: '导入预览',
        confirmLabel: '导入',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(plan.summary),
            if (plan.similarLines.isNotEmpty) ...[
              const SizedBox(height: Insets.sm),
              Text('疑似重名（默认复用已有规则集）：${plan.similarLines.join('、')}'),
            ],
          ],
        ),
        onCancel: () => Navigator.of(ctx).pop(false),
        onConfirm: () => Navigator.of(ctx).pop(true),
      ),
    );
    return ok == true;
  }

  /// 规则集/GEOSITE 的目标组：没显式选组就落到「默认」组。
  ///
  /// 不再按规则集名字新建同名组——组是用户的组织单位，规则只是指向它。
  String _resolveTarget(String? chosen) {
    final name = (chosen ?? '').trim();
    final groups = s.profile.groups;
    if (name.isNotEmpty && groups.any((g) => g.name == name)) return name;
    // 目标组可能已被删掉：回落到默认组，再退到第一个 select 组，避免写出
    // 内核不认识的 target（会变成 unknown proxy 使整份配置解析失败）。
    if (groups.any((g) => g.name == kDefaultGroupName)) {
      return kDefaultGroupName;
    }
    for (final group in groups) {
      if (group.type == 'select') return group.name;
    }
    return kDefaultGroupName;
  }

  /// 导入时按「取消」后置位，`_runWithConcurrency` 会在下一个任务前停下。
  bool _cancelled = false;
  int _fetchDone = 0;
  int _fetchTotal = 0;

  /// 已拉完多少个，喂给忙碌对话框。
  final ValueNotifier<String> _progress = ValueNotifier<String>("");

  /// 固定并发跑一批任务：一次性 19 个请求会把手机的 DNS/连接池打满。
  Future<List<T>> _runWithConcurrency<T>(
    List<Future<T> Function()> tasks, {
    int max = 4,
  }) async {
    if (tasks.isEmpty) return <T>[];
    final results = List<T?>.filled(tasks.length, null);
    var next = 0;
    Future<void> worker() async {
      while (true) {
        if (_cancelled) return;
        final index = next++;
        if (index >= tasks.length) return;
        results[index] = await tasks[index]();
        _fetchDone += 1;
        _progress.value = '已拉完 $_fetchDone/$_fetchTotal 个';
      }
    }

    await Future.wait([
      for (var i = 0; i < max && i < tasks.length; i++) worker(),
    ]);
    return [for (final item in results) item as T];
  }

  /// 拉一个规则集：内容、原文和失败原因都带回去，由导入计划决定怎么用。
  Future<FetchedPreset> _fetchPreset(RulePreset preset) async {
    try {
      final fetched = await fetchTextWithMirrors(
        preset.url,
        attemptsPerMirror: 1,
      );
      final parsed = parseRuleProviderBody(fetched.text, url: fetched.url);
      if (parsed == null) {
        return FetchedPreset(preset: preset, error: '没识别出规则集内容');
      }
      return FetchedPreset(preset: preset, body: parsed, text: fetched.text);
    } on ConfigEditException catch (e) {
      return FetchedPreset(preset: preset, error: e.message);
    }
  }

  Future<void> _loadRulePrefs() async {
    final prefs = await AppPrefs.load();
    if (!mounted) return;
    setState(() {
      _autoUpdate = prefs.ruleAutoUpdate;
      _intervalHours = prefs.ruleUpdateIntervalHours;
    });
    await _refreshCacheTimes();
    if (!_autoChecked) {
      _autoChecked = true;
      await _maybeAutoRefresh();
    }
  }

  Future<void> _refreshCacheTimes() async {
    final cache = await RuleCache.open();
    final times = <String, DateTime?>{};
    for (final preset in [...kLoyalRulesPresets, ...kAclRulesPresets]) {
      times[preset.id] = await cache.fetchedAt(preset.id);
    }
    if (!mounted) return;
    setState(() {
      _cacheTimes
        ..clear()
        ..addAll(times);
    });
  }

  /// 启动时静默刷新：缓存超过 12 小时就后台拉一遍，失败保留旧文件。
  Future<void> _maybeAutoRefresh() async {
    if (!_autoUpdate || _refreshing) return;
    DateTime? latest;
    for (final at in _cacheTimes.values) {
      if (at == null) continue;
      if (latest == null || at.isAfter(latest)) latest = at;
    }
    if (latest == null || _intervalHours <= 0) return;
    if (DateTime.now().difference(latest) < Duration(hours: _intervalHours)) {
      return;
    }
    final stale = <RulePreset>[
      for (final preset in [...kLoyalRulesPresets, ...kAclRulesPresets])
        if (_cacheTimes[preset.id] != null) preset,
    ];
    await _refreshPresets(stale, silent: true);
  }

  Future<void> _setAutoUpdate(bool enabled) async {
    setState(() => _autoUpdate = enabled);
    final prefs = await AppPrefs.load();
    await prefs.setRuleAutoUpdate(enabled);
  }

  Future<void> _setInterval(int hours) async {
    setState(() => _intervalHours = hours);
    final prefs = await AppPrefs.load();
    await prefs.setRuleUpdateIntervalHours(hours);
  }

  /// 重新拉一批规则集并写缓存。只动缓存文件，不动 YAML。
  Future<void> _refreshPresets(
    List<RulePreset> presets, {
    bool silent = false,
  }) async {
    if (presets.isEmpty || _refreshing) return;
    setState(() => _refreshing = true);
    final cache = await RuleCache.open();
    var ok = 0;
    final failed = <String>{};
    _cancelled = false;
    try {
      final fetched = await _runWithConcurrency([
        for (final preset in presets) () => _fetchPreset(preset),
      ]);
      for (final item in fetched) {
        final body = item.body;
        if (body == null) {
          failed.add(item.preset.id);
          continue;
        }
        await cache.write(
          item.preset.id,
          item.text == null
              ? ruleCacheBody(body.entries, body.behavior)
              : ruleCacheBodyFromRaw(item.text!, body.behavior),
          sourceUrl: item.preset.url,
        );
        ok++;
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
    if (!mounted) return;
    setState(() {
      _failedProviders
        ..removeAll([for (final preset in presets) preset.id])
        ..addAll(failed);
    });
    await _refreshCacheTimes();
    if (silent) return;
    if (ok == 0) {
      _toast('全部更新失败：${failed.length} 个规则集拉不下来');
      return;
    }
    _toast(failed.isEmpty ? '已更新 $ok 个规则集' : '成功 $ok 个，失败 ${failed.length} 个');
    if (widget.runtime?.phase == RuntimePhase.running) {
      _toast('规则已更新，重启内核生效');
    }
  }

  List<RulePreset> _onlinePresets() {
    final ids = <String>{
      for (final rule in s.profile.rules)
        if (rule.type == 'RULE-SET') rule.payload,
    };
    return [
      for (final preset in [...kLoyalRulesPresets, ...kAclRulesPresets])
        if (ids.contains(preset.id)) preset,
    ];
  }

  RulePreset? _presetOf(String id) {
    for (final preset in [...kLoyalRulesPresets, ...kAclRulesPresets]) {
      if (preset.id == id) return preset;
    }
    return null;
  }

  Widget? _cacheTrailing(BuildContext context, RuleEntry rule) {
    if (rule.type != 'RULE-SET') return null;
    final preset = _presetOf(rule.payload);
    if (preset == null) return null;
    final scheme = Theme.of(context).colorScheme;
    if (_failedProviders.contains(preset.id)) {
      return Pill(label: '更新失败', color: scheme.error, dense: true);
    }
    final at = _cacheTimes[preset.id];
    return Text(
      at == null ? '未缓存' : '缓存于 ${_formatCacheTime(at)}',
      style: mono(10, color: scheme.onSurfaceVariant),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  /// 只给内置预设显示单条更新入口。
  VoidCallback? _refreshFor(RuleEntry rule) {
    if (rule.type != 'RULE-SET') return null;
    final preset = _presetOf(rule.payload);
    if (preset == null) return null;
    return () {
      if (_refreshing) return;
      _refreshPresets([preset]);
    };
  }

  String get _intervalLabel =>
      _intervalHours == 168 ? '7 天' : '${_intervalHours}h';

  /// 折叠时区头右侧显示的摘要，比如「自动更新 · 24h」。
  String get _onlineSummary => _autoUpdate ? '自动更新 · $_intervalLabel' : '自动更新关';

  Widget _onlineToolbar(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final desktop = theme.platform == TargetPlatform.windows;
    final empty = _onlinePresets().isEmpty;
    return Padding(
      padding: const EdgeInsets.only(top: Insets.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Text('自动更新', style: hintStyle(context)),
          SizedBox(
            height: 32,
            child: FittedBox(
              child: Switch(
                value: _autoUpdate,
                onChanged: _refreshing ? null : (v) => _setAutoUpdate(v),
              ),
            ),
          ),
          if (desktop) const SizedBox(width: Insets.lg) else const Spacer(),
          Text('间隔', style: hintStyle(context)),
          const SizedBox(width: Insets.xs),
          SizedBox(
            width: 104,
            child: AppDropdown<String>(
              value: '$_intervalHours',
              compact: true,
              expand: true,
              enabled: !_refreshing,
              options: const [
                DropdownOption('12', '12h'),
                DropdownOption('24', '24h'),
                DropdownOption('168', '7 天'),
              ],
              onChanged: (value) => _setInterval(int.parse(value)),
            ),
          ),
          if (desktop) const Spacer() else const SizedBox(width: Insets.xs),
          OutlinedButton.icon(
            onPressed: (_refreshing || empty)
                ? null
                : () => _refreshPresets(_onlinePresets()),
            icon: const Icon(Icons.cloud_sync_outlined, size: 18),
            label: Text(_refreshing ? '更新中…' : '全部更新'),
            style: OutlinedButton.styleFrom(
              foregroundColor: scheme.primary,
              visualDensity: VisualDensity.compact,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRuleList(
    BuildContext context, {
    required List<RuleEntry> local,
    required List<RuleEntry> online,
    required List<RuleEntry> geo,
    required List<RuleEntry> terminal,
    required bool terminalLate,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final desktop = theme.platform == TargetPlatform.windows;
    final searching = desktop && _query.isNotEmpty;
    final groupNames = {for (final g in s.profile.groups) g.name};
    final sections = [
      (
        title: '本地精确规则',
        subtitle: '手写的域名 / IP / 进程规则，先于在线规则集匹配',
        rules: local,
        zone: RuleZone.local,
        open: _localOpen,
        toggle: () => setState(() => _localOpen = !_localOpen),
        add: () => _editRule(),
      ),
      (
        title: '在线规则集',
        subtitle: '按整包匹配，排在本地规则之后',
        rules: online,
        zone: RuleZone.online,
        open: _onlineOpen,
        toggle: () => setState(() => _onlineOpen = !_onlineOpen),
        add: _openOnlineImport,
      ),
      (
        title: 'GEO 数据',
        subtitle: 'GEOSITE / GEOIP，离线命中，排在规则集之后',
        rules: geo,
        zone: RuleZone.geo,
        open: _geoOpen,
        toggle: () => setState(() => _geoOpen = !_geoOpen),
        add: _openGeoImport,
      ),
      (
        title: '兜底规则',
        subtitle: 'MATCH / FINAL，必须在最后',
        rules: terminal,
        zone: RuleZone.terminal,
        open: _terminalOpen,
        toggle: () => setState(() => _terminalOpen = !_terminalOpen),
        add: null,
      ),
    ];
    return CustomScrollView(
      slivers: [
        for (final (index, section) in sections.indexed)
          if (!searching || section.rules.isNotEmpty) ...[
            if (index > 0)
              if (desktop)
                const SliverToBoxAdapter(child: SizedBox(height: Insets.md))
              else
                _zoneDivider(scheme),
            if (desktop)
              SliverToBoxAdapter(
                child: _buildDesktopZoneHeader(
                  context,
                  title: section.title,
                  subtitle: section.subtitle,
                  count: section.rules.length,
                  zone: section.zone,
                  open: searching || section.open,
                  onToggle: searching ? null : section.toggle,
                  onAdd: section.add,
                ),
              )
            else
              SliverPersistentHeader(
                pinned: true,
                delegate: _ZoneHeaderDelegate(
                  background: scheme.surface,
                  child: _buildZoneHeader(
                    context,
                    title: section.title,
                    rules: section.rules,
                    zone: section.zone,
                    open: section.open,
                    onToggle: section.toggle,
                    onAdd: section.add,
                  ),
                ),
              ),
            if (searching || section.open)
              ..._zoneSlivers(
                context,
                subtitle: section.subtitle,
                rules: section.rules,
                zone: section.zone,
                onlineOpen: section.zone == RuleZone.online,
                groupNames: groupNames,
                terminalLate: terminalLate,
                searching: searching,
              ),
          ],
      ],
    );
  }

  Widget _buildDesktopZoneHeader(
    BuildContext context, {
    required String title,
    required String subtitle,
    required int count,
    required RuleZone zone,
    required bool open,
    required VoidCallback? onToggle,
    VoidCallback? onAdd,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, tone, addLabel) = switch (zone) {
      RuleZone.local => (Icons.rule_outlined, scheme.primary, '新建规则'),
      RuleZone.online => (Icons.cloud_outlined, scheme.tertiary, '导入规则集'),
      RuleZone.geo => (Icons.public, scheme.secondary, '添加 GEO'),
      RuleZone.terminal => (Icons.flag_outlined, scheme.error, ''),
    };
    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radiuses.sm),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 7, 12, 7),
        child: Row(
          children: [
            Expanded(
              child: AppInkWell(
                onTap: onToggle,
                hoverColor: scheme.primary.withValues(alpha: 0.06),
                child: Row(
                  children: [
                    if (onToggle != null) ...[
                      Icon(
                        open ? Icons.expand_more : Icons.chevron_right,
                        size: 16,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: Insets.sm),
                    ],
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: tone.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(Radiuses.xs),
                      ),
                      child: Icon(icon, color: tone, size: 18),
                    ),
                    const SizedBox(width: Insets.md),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  title,
                                  style: display(14, weight: 650),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: Insets.sm),
                              Text(
                                '$count 条',
                                style: mono(
                                  10.5,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            zone == RuleZone.online && !open
                                ? _onlineSummary
                                : subtitle,
                            style: hintStyle(context),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (onAdd != null) ...[
              const SizedBox(width: Insets.md),
              OutlinedButton.icon(
                onPressed: onAdd,
                icon: const Icon(Icons.add, size: 16),
                label: Text(addLabel),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildZoneHeader(
    BuildContext context, {
    required String title,
    required List<RuleEntry> rules,
    required RuleZone zone,
    required bool open,
    required VoidCallback onToggle,
    VoidCallback? onAdd,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final accent = switch (zone) {
      RuleZone.local => scheme.primary,
      RuleZone.online => scheme.tertiary,
      RuleZone.geo => scheme.secondary,
      RuleZone.terminal => scheme.error,
    };
    return AppInkWell(
      onTap: onToggle,
      child: Row(
        children: [
          Icon(
            open ? Icons.expand_more : Icons.chevron_right,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: Insets.xs),
          Container(
            width: 3,
            height: 14,
            margin: const EdgeInsets.only(right: Insets.xs),
            decoration: BoxDecoration(
              color: accent,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          Expanded(
            child: Text(
              title,
              style: monoStyle(
                context,
                size: 12,
              ).copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          if (zone == RuleZone.online && !open)
            Padding(
              padding: const EdgeInsets.only(right: Insets.xs),
              child: Text(_onlineSummary, style: hintStyle(context)),
            ),
          if (onAdd != null)
            IconButton(
              onPressed: onAdd,
              tooltip: '添加…',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.add, size: 20),
            ),
          Pill(label: '${rules.length} 条', dense: true),
        ],
      ),
    );
  }

  Widget _zoneDivider(ColorScheme scheme) => SliverToBoxAdapter(
    child: Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
  );

  /// 一个区的正文：说明/工具条是独立 sliver，规则行交给惰性
  /// [SliverReorderableList] —— 只构建可见行，500+ 条规则也不会一次性全建。
  List<Widget> _zoneSlivers(
    BuildContext context, {
    required String subtitle,
    required List<RuleEntry> rules,
    required RuleZone zone,
    required bool onlineOpen,
    required Set<String> groupNames,
    bool terminalLate = false,
    bool searching = false,
  }) {
    final desktop = Theme.of(context).platform == TargetPlatform.windows;
    return [
      SliverToBoxAdapter(
        child: _buildZoneIntro(
          context,
          subtitle: subtitle,
          zone: zone,
          onlineOpen: onlineOpen,
          terminalLate: terminalLate,
        ),
      ),
      if (rules.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              Insets.lg,
              0,
              Insets.lg,
              Insets.md,
            ),
            child: Text(
              desktop ? '暂无规则' : '暂无规则 —— 点右上角「+」添加',
              style: hintStyle(context),
            ),
          ),
        )
      else if (searching)
        SliverList.builder(
          itemCount: rules.length,
          itemBuilder: (context, i) => _buildRuleRow(
            context,
            rules[i],
            i,
            groupNames: groupNames,
            reorderable: false,
          ),
        )
      else
        SliverReorderableList(
          itemCount: rules.length,
          onReorderItem: (oldIndex, newIndex) {
            if (oldIndex == newIndex) return;
            final from = rules[oldIndex].index;
            final to = rules[newIndex].index;
            if (!s.moveRule(from, to)) _fail();
          },
          itemBuilder: (context, i) =>
              _buildRuleRow(context, rules[i], i, groupNames: groupNames),
        ),
      SliverToBoxAdapter(
        child: SizedBox(height: desktop ? Insets.xs : Insets.md),
      ),
    ];
  }

  Widget _buildZoneIntro(
    BuildContext context, {
    required String subtitle,
    required RuleZone zone,
    required bool onlineOpen,
    bool terminalLate = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final desktop = theme.platform == TargetPlatform.windows;
    if (desktop && zone != RuleZone.online) {
      return const SizedBox(height: Insets.sm);
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(Insets.lg, 0, Insets.lg, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!desktop) Text(subtitle, style: hintStyle(context)),
          if (zone == RuleZone.online && onlineOpen) ...[
            const SizedBox(height: Insets.sm),
            _onlineToolbar(context),
            if (terminalLate) ...[
              const SizedBox(height: Insets.sm),
              Row(
                children: [
                  Icon(Icons.info_outline, size: 16, color: scheme.error),
                  const SizedBox(width: Insets.xs),
                  Expanded(
                    child: Text(
                      '检测到 MATCH 不在末尾，内核会先命中它后面的规则',
                      style: hintStyle(context)?.copyWith(color: scheme.error),
                    ),
                  ),
                ],
              ),
            ],
          ],
          const SizedBox(height: Insets.xs),
        ],
      ),
    );
  }

  Widget _buildRuleRow(
    BuildContext context,
    RuleEntry rule,
    int i, {
    required Set<String> groupNames,
    bool reorderable = true,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final desktop = theme.platform == TargetPlatform.windows;
    final handle = Icon(
      Icons.drag_indicator,
      size: desktop ? 17 : 20,
      color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
    );
    final ordinal = Text(
      '${i + 1}',
      style: monoStyle(context, size: 10),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final card = RuleRowCard(
      rule: rule,
      trailing: _cacheTrailing(context, rule),
      onRefresh: _refreshFor(rule),
      onDelete: desktop ? () => _confirmDelete(rule) : null,
      dragHandle: !reorderable
          ? null
          : ReorderableDragStartListener(
              index: i,
              child: MouseRegion(
                cursor: SystemMouseCursors.grab,
                child: Padding(
                  padding: const EdgeInsets.all(Insets.xs),
                  child: desktop
                      ? Tooltip(
                          message: '拖动排序',
                          child: Row(
                            children: [
                              handle,
                              const SizedBox(width: 3),
                              Flexible(child: ordinal),
                            ],
                          ),
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [handle, ordinal],
                        ),
                ),
              ),
            ),
      groupNames: groupNames,
      onTap: () => showRuleDetailDialog(
        context,
        rule: rule,
        onEdit: () => _editRule(initial: rule, index: rule.index),
        onMoveToGroup: () => _moveRuleToGroup(rule),
      ),
      onEdit: () => _editRule(initial: rule, index: rule.index),
      onMoveToGroup: () => _moveRuleToGroup(rule),
    );
    return RepaintBoundary(
      key: ValueKey('rule-${rule.index}'),
      child: Padding(
        padding: desktop
            ? const EdgeInsets.only(bottom: 6)
            : const EdgeInsets.fromLTRB(Insets.lg, 0, Insets.lg, Insets.sm),
        // 只有行本体参与左滑，露出删除；不再是整块区域一起滑。
        child: desktop
            ? card
            : SlidableRow(
                open: _swipedRule == rule.index,
                onOpenChanged: (open) =>
                    setState(() => _swipedRule = open ? rule.index : null),
                actionLabel: '删除',
                // 与 RuleRowCard 的 16 圆角一致：红块跟着卡片一起裁，不露直角。
                borderRadius: BorderRadius.circular(16),
                onAction: () => _confirmDelete(rule),
                child: card,
              ),
      ),
    );
  }

  void _toast(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    showToast(
      context,
      message,
      // 带动作的多留一会儿，够用户点「重试失败项」。
      duration: Duration(milliseconds: action == null ? 2600 : 8000),
      actionLabel: action?.label,
      onAction: action?.onPressed,
    );
  }

  /// 跑一个异步任务，期间盖一层「正在…」的对话框。
  Future<T> _withBusy<T>(
    String message,
    Future<T> Function() task, {
    ValueListenable<String>? progress,
    bool cancellable = false,
  }) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    var closed = false;
    unawaited(
      showAppDialog<void>(
        context,
        width: dialogWidthOf(context),
        barrierDismissible: false,
        builder: (_) => BusyDialog(
          message: message,
          progress: progress,
          onCancel: cancellable
              ? () {
                  _cancelled = true;
                  navigator.pop();
                }
              : null,
        ),
      ).then((_) => closed = true),
    );
    try {
      return await task();
    } finally {
      if (!closed) navigator.pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final rules = s.profile.rules;
    final theme = Theme.of(context);
    final desktop = theme.platform == TargetPlatform.windows;
    final searching = desktop && _query.isNotEmpty;
    final scheme = theme.colorScheme;
    final local = <RuleEntry>[];
    final online = <RuleEntry>[];
    final geo = <RuleEntry>[];
    final terminal = <RuleEntry>[];
    for (final rule in rules) {
      if (searching &&
          !'${rule.raw} ${ruleDisplayTitle(rule)}'.toLowerCase().contains(
            _query,
          )) {
        continue;
      }
      switch (ruleZoneOf(rule.raw)) {
        case RuleZone.local:
          local.add(rule);
        case RuleZone.online:
          online.add(rule);
        case RuleZone.geo:
          geo.add(rule);
        case RuleZone.terminal:
          terminal.add(rule);
      }
    }
    final terminalLate = RuleLayout.hasTerminalNotLast(s.doc.text);
    final list = _buildRuleList(
      context,
      local: local,
      online: online,
      geo: geo,
      terminal: terminal,
      terminalLate: terminalLate,
    );
    if (desktop) {
      final matches =
          local.length + online.length + geo.length + terminal.length;
      return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
            child: Column(
              children: [
                Row(
                  children: [
                    Flexible(
                      child: SizedBox(
                        width: 280,
                        child: AppTextField(
                          focusNode: widget.searchFocus,
                          hint: '搜索规则、域名或目标',
                          prefixIcon: const Icon(Icons.search, size: 17),
                          onChanged: (value) => setState(
                            () => _query = value.trim().toLowerCase(),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      searching
                          ? '$matches / ${rules.length} 条规则'
                          : '${rules.length} 条规则',
                      style: hintStyle(context),
                    ),
                    const Spacer(),
                  ],
                ),
                const SizedBox(height: Insets.xs),
                const DesktopRuleTableHeader(),
                Expanded(
                  child: searching && matches == 0
                      ? const Center(
                          child: EmptyHint(
                            icon: Icons.search_off,
                            title: '没有匹配的规则',
                          ),
                        )
                      : list,
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Insets.xl,
            Insets.sm,
            Insets.lg,
            Insets.xs,
          ),
          child: Row(
            children: [
              Icon(Icons.rule_folder_outlined, size: 18, color: scheme.primary),
              const SizedBox(width: Insets.sm),
              Expanded(
                child: Text(
                  '拖动右侧手柄排序，点击一行编辑；MATCH 必须在最后',
                  style: hintStyle(context),
                ),
              ),
              Pill(label: '${rules.length} 条', dense: true),
            ],
          ),
        ),
        Expanded(child: list),
      ],
    );
  }
}

class _ZoneHeaderDelegate extends SliverPersistentHeaderDelegate {
  const _ZoneHeaderDelegate({required this.child, required this.background});

  final Widget child;
  final Color background;

  @override
  double get minExtent => 46;

  @override
  double get maxExtent => 46;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    // 吸顶头高度由 delegate 固定，子级必须撑满，否则 SliverGeometry 的
    // layoutExtent 会大于 paintExtent 而触发断言。
    return Material(
      color: background,
      child: SizedBox(
        height: maxExtent,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Insets.lg),
          child: Align(alignment: Alignment.centerLeft, child: child),
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(_ZoneHeaderDelegate oldDelegate) =>
      !identical(oldDelegate.child, child) ||
      oldDelegate.background != background;
}
